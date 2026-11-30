const std = @import("std");
const exec_mod = @import("exec.zig");
const process_mod = @import("process.zig");
const validation_mod = @import("validation.zig");

const Allocator = std.mem.Allocator;
const Registry = exec_mod.Registry;
const Env = exec_mod.Env;
const Scope = exec_mod.Scope;
const ExpressionCache = process_mod.ExpressionCache;
const ProcessResult = process_mod.ProcessResult;
const MacroPathResult = process_mod.MacroPathResult;
const RegistryFragment = process_mod.RegistryFragment;
const ValidationError = validation_mod.ValidationError;

/// Default eval-arena capacity retained across resets (SessionConfig.eval_retain_limit).
pub const DEFAULT_EVAL_RETAIN_LIMIT: usize = 4 * 1024 * 1024;

/// Returned by execute() when the same session is already running, e.g. when an op calls it.
pub const NESTED_EXECUTE_MESSAGE = "execute() called while this session is already running; from inside an op, run lish with processRaw or loadLishFile on the op's env or on a separate Env";

/// When transient runtime values (the eval arena) are reclaimed.
pub const EvalReset = enum {
    /// Reset before every execute(): a result is valid only until the next
    /// execute(). Bounded memory, no caller effort. The default.
    per_execute,
    /// Never reset automatically: results stay valid until the caller calls
    /// resetEval(). Lets a batch of results be combined without per-value dupe(),
    /// at the cost of the caller managing reclamation.
    manual,
};

pub const RegistrySource = union(enum) {
    /// The session builds its own registry from these fragments.
    build: []const RegistryFragment,
    /// The session runs in this registry, which must outlive it.
    use: *Registry,
};

pub const SessionConfig = struct {
    io: std.Io,
    registry: RegistrySource = .{ .build = &.{} },
    /// When set and a fragment's registration is refused, receives the refused name.
    refused_name: ?*?[]const u8 = null,
    /// Parsed inputs kept for reuse; 0 disables the cache.
    expression_cache_capacity: usize = 256,
    stdout: ?*std.Io.Writer = null,
    stderr: ?*std.Io.Writer = null,
    bounds: exec_mod.Bounds = .{},
    eval_reset: EvalReset = .per_execute,
    /// Eval-arena capacity kept warm across resets; growth beyond it is released
    /// back to the OS. Null retains everything (footprint stays at the worst run).
    eval_retain_limit: ?usize = DEFAULT_EVAL_RETAIN_LIMIT,
};

pub const Session = struct {
    io: std.Io,
    registry: *Registry,
    owns_registry: bool,
    env: Env,
    expression_cache: ExpressionCache,
    parse_arena: std.heap.ArenaAllocator, // persistent: cached parses
    eval_arena: std.heap.ArenaAllocator, // transient: reset each execute()
    eval_reset: EvalReset,
    eval_retain_limit: ?usize,
    eval_quota: exec_mod.EvalQuota,
    session_allocator: Allocator,
    /// True while execute() is evaluating; a nested execute() is refused rather than resetting the run in progress.
    running: bool,

    pub fn init(allocator: Allocator, config: SessionConfig) !Session {
        const registry = switch (config.registry) {
            .use => |registry| registry,
            .build => |fragments| try buildRegistry(allocator, fragments, config.refused_name),
        };
        const owns_registry = config.registry == .build;
        errdefer if (owns_registry) destroyRegistry(allocator, registry);

        var expression_cache = try ExpressionCache.init(allocator, config.expression_cache_capacity);
        errdefer expression_cache.deinit();

        return .{
            .io = config.io,
            .registry = registry,
            .owns_registry = owns_registry,
            .env = .{
                .registry = registry,
                .allocator = undefined, // set in execute() via self.arena
                .io = config.io,
                .stdout = config.stdout,
                .stderr = config.stderr,
                .bounds = config.bounds,
            },
            .expression_cache = expression_cache,
            .parse_arena = std.heap.ArenaAllocator.init(allocator),
            .eval_arena = std.heap.ArenaAllocator.init(allocator),
            .eval_reset = config.eval_reset,
            .eval_retain_limit = config.eval_retain_limit,
            .eval_quota = undefined, // set in prepareEnv via self pointer
            .session_allocator = allocator,
            .running = false,
        };
    }

    pub fn deinit(self: *Session) void {
        self.expression_cache.deinit();
        self.parse_arena.deinit();
        self.eval_arena.deinit();
        if (self.owns_registry) destroyRegistry(self.session_allocator, self.registry);
    }

    pub fn execute(self: *Session, input: []const u8) Allocator.Error!ProcessResult {
        return self.run(input, null);
    }

    pub fn executeWithScope(self: *Session, input: []const u8, scope: *const Scope) Allocator.Error!ProcessResult {
        return self.run(input, scope);
    }

    fn run(self: *Session, input: []const u8, scope: ?*const Scope) Allocator.Error!ProcessResult {
        if (self.running) return .{ .runtime_err = .{ .category = .internal, .message = NESTED_EXECUTE_MESSAGE } };

        self.running = true;
        defer self.running = false;

        self.prepareEnv();
        return process_mod.processRawCached(&self.env, self.parse_arena.allocator(), &self.expression_cache, input, scope);
    }

    fn prepareEnv(self: *Session) void {
        if (self.eval_reset == .per_execute) {
            self.reclaimEvalArena();
        }
        self.eval_quota = .{ .backing = self.eval_arena.allocator(), .env = &self.env };
        self.env.allocator = self.eval_quota.allocator();
        self.env.runtime_error = null;
        self.env.call_depth = 0;
        self.env.fuel_remaining = self.env.bounds.fuel;
        self.env.eval_bytes_used = 0;
        self.env.memory_budget_tripped = false;
    }

    pub fn loadMacroPath(self: *Session, path: []const u8) exec_mod.RegisterMacrosError!MacroPathResult {
        return process_mod.loadMacroPath(self.io, self.session_allocator, self.registry, path);
    }

    pub fn clearCache(self: *Session) void {
        self.expression_cache.clear();
    }

    pub fn resetEval(self: *Session) void {
        self.reclaimEvalArena();
    }

    fn reclaimEvalArena(self: *Session) void {
        const mode: std.heap.ArenaAllocator.ResetMode = if (self.eval_retain_limit) |limit|
            .{ .retain_with_limit = limit }
        else
            .retain_capacity;
        _ = self.eval_arena.reset(mode);
    }

    pub fn resetArena(self: *Session) void {
        self.expression_cache.clear();
        _ = self.parse_arena.reset(.retain_capacity);
    }
};

fn buildRegistry(allocator: Allocator, fragments: []const RegistryFragment, refused_name: ?*?[]const u8) exec_mod.RegisterOperationError!*Registry {
    const registry = try allocator.create(Registry);
    errdefer allocator.destroy(registry);
    registry.* = Registry.init(allocator);
    errdefer registry.deinit(allocator);

    process_mod.loadFragments(registry, allocator, fragments) catch |err| {
        if (refused_name) |destination| destination.* = registry.refused_name;
        return err;
    };
    return registry;
}

fn destroyRegistry(allocator: Allocator, registry: *Registry) void {
    registry.deinit(allocator);
    allocator.destroy(registry);
}

const builtins = @import("builtins.zig");
const stdlib = @import("stdlib.zig");
const Value = @import("value.zig").Value;

var reentrant_session: *Session = undefined;

const reentry_meta: exec_mod.Operation.Meta = .{
    .signature = .{ .params = &.{.{ .name = "value", .arity = .optional }}, .returns = .any },
    .description = "test",
};

fn reenterHoldingOp(args: exec_mod.Args) exec_mod.ExecError!?Value {
    const held_value = (try args.at(0).get()) orelse return args.env.fail(.internal, "reenter-holding needs a value");
    const held = held_value.asString() orelse return args.env.fail(.internal, "reenter-holding needs a string");
    const nested = try reentrant_session.execute("concat \"XXXXXXXXXX\" \"Y\"");
    if (nested != .runtime_err) return args.env.fail(.internal, "nested execute() was not refused");
    return .{ .string = held };
}

fn reenterReportingOp(args: exec_mod.Args) exec_mod.ExecError!?Value {
    const nested = try reentrant_session.execute("+ 1 2");
    return switch (nested) {
        .runtime_err => |err| .{ .string = if (err.category == .internal) err.message else "wrong category" },
        else => args.env.fail(.internal, "nested execute() was not refused"),
    };
}

fn reenterWithScopeOp(args: exec_mod.Args) exec_mod.ExecError!?Value {
    const nested = try reentrant_session.executeWithScope("+ 1 2", &Scope.EMPTY);
    if (nested != .runtime_err) return args.env.fail(.internal, "nested executeWithScope() was not refused");
    return .{ .int = 1 };
}

fn initReentrantSession() !Session {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
    });
    try session.registry.registerOperation(std.testing.allocator, "reenter-holding", exec_mod.Operation.fromFn(reenterHoldingOp, reentry_meta));
    try session.registry.registerOperation(std.testing.allocator, "reenter-reporting", exec_mod.Operation.fromFn(reenterReportingOp, reentry_meta));
    try session.registry.registerOperation(std.testing.allocator, "reenter-with-scope", exec_mod.Operation.fromFn(reenterWithScopeOp, reentry_meta));
    return session;
}

fn sevenOp(_: exec_mod.Args) exec_mod.ExecError!?Value {
    return .{ .int = 7 };
}

fn threeOp(_: exec_mod.Args) exec_mod.ExecError!?Value {
    return .{ .int = 3 };
}

fn expectInteger(session: *Session, source: []const u8, expected: i64) !void {
    switch (try session.execute(source)) {
        .ok => |value| try std.testing.expectEqual(expected, (value orelse return error.TestExpectedValue).int),
        .validation_err, .runtime_err => return error.TestUnexpectedResult,
    }
}

test "session: sessions in two children of one frozen parent each keep their own names" {
    const allocator = std.testing.allocator;
    var base = Registry.init(allocator);
    defer base.deinit(allocator);
    try builtins.registerAll(&base, allocator);
    try stdlib.register(&base, allocator);
    base.freeze();

    const attack_meta: exec_mod.Operation.Meta = .{ .signature = .{ .params = &.{}, .returns = .int }, .description = "Attack strength." };
    var goblin = try Registry.initChild(allocator, &base);
    defer goblin.deinit(allocator);
    try goblin.registerOperation(allocator, "attack", exec_mod.Operation.fromFn(sevenOp, attack_meta));
    var slime = try Registry.initChild(allocator, &base);
    defer slime.deinit(allocator);
    try slime.registerOperation(allocator, "attack", exec_mod.Operation.fromFn(threeOp, attack_meta));

    var goblin_session = try Session.init(allocator, .{ .io = std.testing.io, .registry = .{ .use = &goblin } });
    defer goblin_session.deinit();
    var slime_session = try Session.init(allocator, .{ .io = std.testing.io, .registry = .{ .use = &slime } });
    defer slime_session.deinit();

    for (0..2) |_| {
        try expectInteger(&goblin_session, "+ (attack) (clamp01 2)", 8);
        try expectInteger(&slime_session, "+ (attack) (clamp01 2)", 4);
    }
}

test "session: a session in a frozen registry can't load macro files into it" {
    var base = Registry.init(std.testing.allocator);
    defer base.deinit(std.testing.allocator);
    base.freeze();

    var session = try Session.init(std.testing.allocator, .{ .io = std.testing.io, .registry = .{ .use = &base } });
    defer session.deinit();
    try std.testing.expectError(error.RegistryFrozen, session.loadMacroPath("no/such/path"));
}

test "session: a refused fragment fails init, hands out the refused name, and frees what it built" {
    const fragments = &.{ &builtins.registerAll, &builtins.arithmetic.register };

    var refused_name: ?[]const u8 = null;
    try std.testing.expectError(error.OperationAlreadyDefined, Session.init(std.testing.allocator, .{
        .io = std.testing.io,
        .registry = .{ .build = fragments },
        .refused_name = &refused_name,
    }));
    const name = refused_name orelse return error.TestExpectedRefusedName;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var arithmetic_only = Registry.init(arena.allocator());
    try builtins.arithmetic.register(&arithmetic_only, arena.allocator());
    try std.testing.expect(arithmetic_only.getOperation(name) != null);

    try std.testing.expectError(error.OperationAlreadyDefined, Session.init(std.testing.allocator, .{
        .io = std.testing.io,
        .registry = .{ .build = fragments },
    }));
}

test "session: both caches at capacity 0 still execute correctly, repeatedly" {
    var registry = Registry.initCapacity(std.testing.allocator, 0);
    defer registry.deinit(std.testing.allocator);
    try builtins.registerAll(&registry, std.testing.allocator);

    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .use = &registry },
        .expression_cache_capacity = 0,
    });
    defer session.deinit();

    for (0..2) |_| {
        const result = try session.execute("+ 1 2");
        switch (result) {
            .ok => |maybe_value| try std.testing.expectEqual(@as(i64, 3), maybe_value.?.int),
            .validation_err => return error.TestUnexpectedResult,
            .runtime_err => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqual(@as(usize, 0), session.expression_cache.count());
}

test "session: basic execute" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
    });
    defer session.deinit();

    const result = try session.execute("+ 1 2");
    switch (result) {
        .ok => |maybe_value| {
            try std.testing.expectEqual(@as(i64, 3), maybe_value.?.int);
        },
        .validation_err => return error.TestUnexpectedResult,
        .runtime_err => return error.TestUnexpectedResult,
    }
}

test "session: multiple executions reuse cache" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
    });
    defer session.deinit();

    const result1 = try session.execute("+ 10 20");
    switch (result1) {
        .ok => |maybe_value| try std.testing.expectEqual(@as(i64, 30), maybe_value.?.int),
        .validation_err => return error.TestUnexpectedResult,
        .runtime_err => return error.TestUnexpectedResult,
    }

    const result2 = try session.execute("+ 10 20");
    switch (result2) {
        .ok => |maybe_value| try std.testing.expectEqual(@as(i64, 30), maybe_value.?.int),
        .validation_err => return error.TestUnexpectedResult,
        .runtime_err => return error.TestUnexpectedResult,
    }

    try std.testing.expectEqual(@as(usize, 1), session.expression_cache.count());
}

test "session: a worked-out op or macro name calls the same thing as a written one, run after run" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{ &builtins.registerAll, &stdlib.register } },
    });
    defer session.deinit();

    const cases = [_]struct { source: []const u8, expected: i64 }{
        .{ .source = "let op \"+\" (:op 1 2)", .expected = 3 },
        .{ .source = "let m \"square\" (:m 4)", .expected = 16 },
        .{ .source = "(concat \"sq\" \"uare\") 5", .expected = 25 },
    };
    for (0..2) |_| {
        for (cases) |case| {
            const result = try session.execute(case.source);
            switch (result) {
                .ok => |maybe_value| try std.testing.expectEqual(case.expected, maybe_value.?.int),
                .validation_err => return error.TestUnexpectedResult,
                .runtime_err => return error.TestUnexpectedResult,
            }
        }
    }
}

test "session: a remembered op or macro call gives the right answer on every pass of a loop" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{ &builtins.registerAll, &stdlib.register } },
    });
    defer session.deinit();

    const cases = [_]struct { source: []const u8, expected: [3]i64 }{
        .{ .source = "map x [1 2 3] (+ :x 1)", .expected = .{ 2, 3, 4 } },
        .{ .source = "map x [1 2 3] (square :x)", .expected = .{ 1, 4, 9 } },
    };
    for (0..2) |_| {
        for (cases) |case| {
            const result = try session.execute(case.source);
            switch (result) {
                .ok => |maybe_value| {
                    const items = maybe_value.?.list;
                    try std.testing.expectEqual(@as(usize, 3), items.len);
                    for (case.expected, items) |expected, item| try std.testing.expectEqual(expected, item.?.int);
                },
                .validation_err => return error.TestUnexpectedResult,
                .runtime_err => return error.TestUnexpectedResult,
            }
        }
    }
}

test "session: an unknown name, written or worked out, is an error naming it, run after run" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
    });
    defer session.deinit();

    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "nosuchop 1", .message = "Unknown operation or macro: 'nosuchop'" },
        .{ .source = "let op \"nosuch\" (:op 1)", .message = "Unknown operation or macro: 'nosuch'" },
    };
    for (0..2) |_| {
        for (cases) |case| {
            const result = try session.execute(case.source);
            switch (result) {
                .runtime_err => |runtime_error| try std.testing.expectEqualStrings(case.message, runtime_error.message),
                .ok => return error.TestUnexpectedResult,
                .validation_err => return error.TestUnexpectedResult,
            }
        }
    }
}

test "session: runtime error does not break subsequent executions" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
    });
    defer session.deinit();

    const bad_result = try session.execute("nonexistent 1 2");
    switch (bad_result) {
        .runtime_err => {},
        else => return error.TestUnexpectedResult,
    }

    const good_result = try session.execute("+ 1 2");
    switch (good_result) {
        .ok => |maybe_value| try std.testing.expectEqual(@as(i64, 3), maybe_value.?.int),
        else => return error.TestUnexpectedResult,
    }
}

test "session: clear cache" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
    });
    defer session.deinit();

    _ = try session.execute("+ 1 2");
    try std.testing.expectEqual(@as(usize, 1), session.expression_cache.count());

    session.clearCache();
    try std.testing.expectEqual(@as(usize, 0), session.expression_cache.count());
}

test "session: eval arena is reclaimed across executions" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
    });
    defer session.deinit();

    _ = try session.execute("range 0 500");
    const baseline = session.eval_arena.queryCapacity();

    for (0..100) |_| _ = try session.execute("range 0 500");
    try std.testing.expectEqual(baseline, session.eval_arena.queryCapacity());
}

test "session: manual eval reset keeps results alive across executions" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
        .eval_reset = .manual,
    });
    defer session.deinit();

    const first = (try session.execute("range 0 3")).ok.?;
    const second = (try session.execute("range 10 13")).ok.?;

    try std.testing.expectEqual(@as(i64, 0), (try first.getL())[0].?.int);
    try std.testing.expectEqual(@as(i64, 10), (try second.getL())[0].?.int);

    session.resetEval();
    const after = (try session.execute("range 0 3")).ok.?;
    try std.testing.expectEqual(@as(i64, 0), (try after.getL())[0].?.int);
}

test "session: eval arena shrinks back to the retain limit after a big run" {
    const limit = 256 * 1024;
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
        .eval_retain_limit = limit,
    });
    defer session.deinit();

    _ = try session.execute("range 0 100000");
    try std.testing.expect(session.eval_arena.queryCapacity() > limit);

    _ = try session.execute("+ 1 2");
    try std.testing.expect(session.eval_arena.queryCapacity() <= limit);
}

test "session: null retain limit keeps the high-water mark" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
        .eval_retain_limit = null,
    });
    defer session.deinit();

    _ = try session.execute("range 0 100000");
    const peak = session.eval_arena.queryCapacity();

    _ = try session.execute("+ 1 2");
    try std.testing.expectEqual(peak, session.eval_arena.queryCapacity());
}

test "session: max_eval_bytes turns gradual runaway allocation into a runtime error" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
        .bounds = .{ .max_eval_bytes = 64 * 1024 },
    });
    defer session.deinit();

    const result = try session.execute("fold acc 0 x 1000000 (list :acc :x)");
    switch (result) {
        .runtime_err => |err| try std.testing.expectEqual(exec_mod.ErrorCategory.memory_exhausted, err.category),
        else => return error.TestUnexpectedResult,
    }

    const ok = try session.execute("+ 1 2");
    try std.testing.expectEqual(@as(i64, 3), ok.ok.?.int);
}

test "session: max_eval_bytes denies one oversized allocation cleanly" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
        .bounds = .{ .max_eval_bytes = 64 * 1024 },
    });
    defer session.deinit();

    const result = try session.execute("range 0 1000000");
    switch (result) {
        .runtime_err => |err| try std.testing.expectEqual(exec_mod.ErrorCategory.memory_exhausted, err.category),
        else => return error.TestUnexpectedResult,
    }
}

test "session: null max_eval_bytes leaves big evaluations alone" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
    });
    defer session.deinit();

    const result = try session.execute("length (range 0 100000)");
    try std.testing.expectEqual(@as(i64, 100001), result.ok.?.int);
}

test "session: execute() from inside an op is refused and leaves the outer run intact" {
    var session = try initReentrantSession();
    defer session.deinit();
    reentrant_session = &session;

    const result = try session.execute("reenter-holding (concat \"hello \" \"world\")");
    try std.testing.expectEqualStrings("hello world", result.ok.?.string);
    try std.testing.expectEqual(@as(usize, 0), session.env.call_depth);
    try std.testing.expect(!session.running);

    const after = try session.execute("+ 1 2");
    try std.testing.expectEqual(@as(i64, 3), after.ok.?.int);
}

test "session: a refused nested execute() says what to use instead" {
    var session = try initReentrantSession();
    defer session.deinit();
    reentrant_session = &session;

    const result = try session.execute("reenter-reporting");
    try std.testing.expectEqualStrings(NESTED_EXECUTE_MESSAGE, result.ok.?.string);
}

test "session: executeWithScope() from inside an op is refused too" {
    var session = try initReentrantSession();
    defer session.deinit();
    reentrant_session = &session;

    const result = try session.executeWithScope("reenter-with-scope", &Scope.EMPTY);
    try std.testing.expectEqual(@as(i64, 1), result.ok.?.int);
}

test "session: a runtime error does not leave the session marked as running" {
    var session = try Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&builtins.registerAll} },
    });
    defer session.deinit();

    _ = try session.execute("nonexistent 1 2");
    try std.testing.expect(!session.running);

    const after = try session.execute("+ 1 2");
    try std.testing.expectEqual(@as(i64, 3), after.ok.?.int);
}
