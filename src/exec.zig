const std = @import("std");
const val = @import("value.zig");
const token = @import("token.zig");
const cache = @import("cache.zig");

const Value = val.Value;
const LishType = val.LishType;
const Allocator = std.mem.Allocator;

// Error types

pub const ExecError = Allocator.Error || error{RuntimeError};

// Position and source tracking

/// Byte-offset span into a source. Line/column computed on demand by the host
/// from these offsets plus the source content.
pub const Position = struct {
    start: u32,
    end: u32,

    /// Synthetic position for thunks not constructed from source (e.g.,
    /// scope bindings created at runtime by setValue).
    pub const synthetic: Position = .{ .start = 0, .end = 0 };
};

// Runtime errors

/// lish signals a non-happy path in one of three tiers; pick by asking "would
/// the caller sensibly handle this, or did they make a mistake?":
///   - $none:      legitimate absence in the op's domain (out-of-bounds index,
///                 no match, predicate false). Composable; the caller may handle it.
///   - Result err: a recoverable failure carrying a reason (the [err msg] type).
///   - panic:      a contract violation (wrong runtime type/shape, "impossible"
///                 case). Not meant to be caught. So a wrong type is a panic,
///                 never a silent $none.
///
/// ErrorCategory tags tier-3 panics so hosts can distinguish (e.g.) "fuel
/// exhausted" from "type mismatch" without parsing the message text.
pub const ErrorCategory = enum {
    fuel_exhausted, // bounds: fuel
    memory_exhausted, // bounds: max_eval_bytes
    recursion_depth_exceeded, // bounds: call depth
    list_too_large, // bounds: max_list_length
    string_too_large, // bounds: max_string_length
    unknown_op, // name not registered in current registry chain
    arity_mismatch, // wrong number of arguments
    type_mismatch, // value of wrong runtime type
    bounds_violation, // index access out of valid range
    arithmetic, // divide by zero, integer overflow, etc.
    invalid_argument, // right type, unacceptable value
    out_of_space, // fixed scratch buffer exhausted
    user, // explicit script-raised (panic)
    internal, // interpreter bug / shouldn't-happen
};

/// Structured runtime error stored on Env.runtime_error after env.fail().
/// Where it happened is captured automatically from Env at the moment of failure.
pub const RuntimeErr = struct {
    category: ErrorCategory,
    message: []const u8,
    /// null when `position` is in the text that was run.
    macro: ?*const Macro = null,
    position: ?Position = null,
    /// Innermost first.
    steps: []const ErrorStep = &.{},
    steps_incomplete: bool = false,
};

pub const ErrorStep = struct {
    /// null when `position` is in the text that was run.
    macro: ?*const Macro,
    position: ?Position,
    /// 0 when the step happened once.
    repeats: usize = 0,

    fn isSamePlace(self: ErrorStep, other: ErrorStep) bool {
        return self.macro == other.macro and std.meta.eql(self.position, other.position);
    }
};

// Thunk

pub const Thunk = struct {
    position: Position,
    body: ThunkBody,

    pub fn proc(self: *const Thunk, env: *Env, scope: *const Scope) ExecError!?Value {
        const saved_position = env.current_position;
        env.current_position = self.position;
        defer env.current_position = saved_position;

        return switch (self.body) {
            .value_literal => |stored_value| stored_value,
            .scope_thunk => |id_thunk| {
                const id_value = try id_thunk.proc(env, scope) orelse
                    return env.fail(.invalid_argument, "Scope thunk ID resolved to none");

                var id_buf: [256]u8 = undefined;
                const id_string = id_value.getS(&id_buf) catch return env.failFmt(.out_of_space, "Scope id: a {s} does not fit in the {d}-byte buffer", .{ id_value.typeName(), id_buf.len });

                const entry = scope.get(id_string) orelse
                    return env.failFmt(.unknown_op, "Scope entry not found: '{s}'", .{id_string});

                return entry.run(env);
            },
            .expression => |expression| env.processExpression(expression, scope),
        };
    }
};

pub const ThunkBody = union(enum) {
    value_literal: ?Value,
    scope_thunk: *const Thunk,
    expression: Expression,
};

// Expression

/// A call site with no slot: runtime-built expressions (e.g. `apply`) and anything
/// never lowered. Always dispatched dynamically, never memoized.
pub const NO_SITE: u32 = std.math.maxInt(u32);

pub const Callable = union(enum) {
    op: Operation,
    macro: *const Macro,
};

/// `dynamic` is a computed or unknown name, looked up on every call; a site not yet looked up holds null.
pub const Resolution = union(enum) {
    callable: Callable,
    dynamic,
};

pub const Expression = struct {
    /// The call-site name: usually a string literal thunk (`+`, `map`), but may
    /// be a computed thunk. Resolution reads this; it is never overwritten.
    name: *const Thunk,
    args: []const *const Thunk,
    /// Call-site id local to this expression's unit (0..unit.site_count), indexing
    /// the active unit's slot array. `NO_SITE` for runtime-built expressions.
    site: u32 = NO_SITE,
};

/// One lowered AST (a top-level parse or a macro body). Its expressions share a
/// slot array, indexed by local `site` ids. `unit_id` keys the resolution cache;
/// `site_count` sizes the array.
pub const Unit = struct {
    root: *const Thunk,
    unit_id: u64,
    site_count: u32,
};

/// Process-wide unit identities, one per lowered unit. 64 bits so the count never
/// wraps: a reused id would hand a new unit an old unit's remembered lookups.
var unit_id_counter: std.atomic.Value(u64) = .init(0);

pub fn nextUnitId() u64 {
    return unit_id_counter.fetchAdd(1, .monotonic);
}

// Scope

/// Lives in a macro call's frame; the deferred arguments pointing at it never outlive the call.
pub const Caller = struct {
    unit_slots: []?Resolution,
    macro: ?*const Macro,

    pub const top_level: Caller = .{ .unit_slots = &.{}, .macro = null };
};

/// A scope binding is one of two things, and lookup distinguishes them with no
/// thunk wrapper in between:
///   - `value`:   a pre-evaluated value (value params, `let`/`loop`/`fold`/`reduce`
///                bindings). Returned directly; never dispatches.
///   - `closure`: a deferred thunk plus the scope it reads and where it was
///                written (`Caller`), captured at bind time (a deferred macro arg
///                belongs to the caller, not the macro body).
pub const ScopeEntry = union(enum) {
    value: ?Value,
    closure: struct {
        thunk: *const Thunk,
        scope: *const Scope,
        caller: *const Caller,
    },

    pub fn run(self: ScopeEntry, env: *Env) ExecError!?Value {
        switch (self) {
            .value => |stored| return stored,
            .closure => |c| {
                const saved_slots = env.unit_slots;
                const saved_macro = env.current_macro;
                const used_at = env.current_position;
                env.unit_slots = c.caller.unit_slots;
                env.current_macro = c.caller.macro;
                defer env.unit_slots = saved_slots;
                defer env.current_macro = saved_macro;
                return c.thunk.proc(env, c.scope) catch |err| {
                    if (err == error.RuntimeError) env.leaveText(saved_macro, used_at);
                    return err;
                };
            },
        }
    }
};

const INLINE_CAP = 8;

const InlineEntry = struct {
    key: []const u8,
    entry: ScopeEntry,
};

pub const Scope = struct {
    parent: ?*const Scope = null,
    inline_entries: [INLINE_CAP]InlineEntry = undefined,
    inline_count: usize = 0,
    hashed_entries: std.StringHashMapUnmanaged(ScopeEntry) = .empty,

    pub fn get(self: *const Scope, key: []const u8) ?ScopeEntry {
        if (self.getOwn(key)) |entry| return entry;

        if (self.parent) |parent| return parent.get(key);

        return null;
    }

    fn getOwn(self: *const Scope, key: []const u8) ?ScopeEntry {
        if (self.isHashed()) return self.hashed_entries.get(key);

        for (self.inline_entries[0..self.inline_count]) |*entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.entry;
        }
        return null;
    }

    fn isHashed(self: *const Scope) bool {
        return self.hashed_entries.count() > 0;
    }

    pub fn setValue(self: *Scope, allocator: Allocator, key: []const u8, value: ?Value) Allocator.Error!void {
        const entry = try self.getOrPut(allocator, key);
        entry.* = .{ .value = value };
    }

    /// The pointer is good until the scope gains another name: growing can move every entry.
    pub fn getOrPut(self: *Scope, allocator: Allocator, key: []const u8) Allocator.Error!*ScopeEntry {
        if (self.isHashed()) {
            const slot = try self.hashed_entries.getOrPut(allocator, key);
            if (!slot.found_existing) slot.value_ptr.* = .{ .value = null };
            return slot.value_ptr;
        }

        for (self.inline_entries[0..self.inline_count]) |*existing| {
            if (std.mem.eql(u8, existing.key, key)) return &existing.entry;
        }

        return self.addNewName(allocator, key);
    }

    fn putNoClobber(self: *Scope, allocator: Allocator, key: []const u8, entry: ScopeEntry) Allocator.Error!void {
        const new_entry = try self.addNewName(allocator, key);
        new_entry.* = entry;
    }

    fn addNewName(self: *Scope, allocator: Allocator, key: []const u8) Allocator.Error!*ScopeEntry {
        if (!self.isHashed() and self.inline_count < INLINE_CAP) {
            const slot = &self.inline_entries[self.inline_count];
            slot.* = .{ .key = key, .entry = .{ .value = null } };
            self.inline_count += 1;
            return &slot.entry;
        }

        if (!self.isHashed()) try self.switchToHashed(allocator);

        const slot = try self.hashed_entries.getOrPut(allocator, key);
        slot.value_ptr.* = .{ .value = null };
        return slot.value_ptr;
    }

    fn switchToHashed(self: *Scope, allocator: Allocator) Allocator.Error!void {
        try self.hashed_entries.ensureTotalCapacity(allocator, @intCast(self.inline_count));

        for (self.inline_entries[0..self.inline_count]) |*existing| {
            self.hashed_entries.putAssumeCapacityNoClobber(existing.key, existing.entry);
        }
        self.inline_count = 0;
    }

    pub fn deinit(self: *Scope, allocator: Allocator) void {
        self.hashed_entries.deinit(allocator);
    }

    pub const EMPTY: Scope = .{};
};

// Arg

pub const Arg = struct {
    thunk: *const Thunk,
    env: *Env,
    scope: *const Scope,

    pub fn get(self: Arg) ExecError!?Value {
        return self.thunk.proc(self.env, self.scope);
    }

    pub fn resolve(self: Arg, op: []const u8) ExecError!Value {
        return try self.get() orelse return failValueMissing(self.env, op);
    }

    /// For names and keys: the text must fit in `buf`. Text to show or work on uses `resolveText`.
    pub fn resolveString(self: Arg, op: []const u8, buf: []u8) ExecError![]const u8 {
        const result = try self.resolve(op);
        return result.getS(buf) catch return failTooLong(self.env, op, result, buf.len);
    }

    /// Any value as text: a number in `buffer` when it fits, else allocated; a list allocated, bounded by `max_string_length`.
    pub fn resolveText(self: Arg, op: []const u8, buffer: []u8) ExecError![]const u8 {
        return textOf(self.env, op, try self.resolve(op), buffer);
    }

    pub fn resolveInt(self: Arg, op: []const u8) ExecError!i64 {
        const result = try self.resolve(op);
        return result.getI() catch return failWrongType(self.env, op, "a number", result);
    }

    pub fn resolveFloat(self: Arg, op: []const u8) ExecError!f64 {
        const result = try self.resolve(op);
        return result.getF() catch return failWrongType(self.env, op, "a number", result);
    }

    pub fn resolveList(self: Arg, op: []const u8) ExecError![]const ?Value {
        const result = try self.resolve(op);
        return result.getL() catch return failWrongType(self.env, op, "a list", result);
    }
};

// Args

fn argumentNoun(count: usize) []const u8 {
    return if (count == 1) "argument" else "arguments";
}

fn failCount(env: *Env, op: []const u8, bound: []const u8, expected: usize, got: usize) error{RuntimeError} {
    @branchHint(.cold);
    return env.failFmt(.arity_mismatch, "'{s}' expects {s}{d} {s}, got {d}", .{ op, bound, expected, argumentNoun(expected), got });
}

fn failValueMissing(env: *Env, op: []const u8) error{RuntimeError} {
    @branchHint(.cold);
    return env.failFmt(.type_mismatch, "'{s}' expects a value, got none", .{op});
}

fn failWrongType(env: *Env, op: []const u8, wanted: []const u8, got: Value) error{RuntimeError} {
    @branchHint(.cold);
    return env.failFmt(.type_mismatch, "'{s}' expects {s}, got {s}", .{ op, wanted, got.typeName() });
}

/// Room for the text of almost any number; a longer one (a huge float) is allocated instead.
pub const NUMBER_TEXT_BYTES = 64;

/// A value as text: a number in `buffer` when it fits, else allocated; a list allocated, bounded by `max_string_length`.
pub fn textOf(env: *Env, op: []const u8, value: Value, buffer: []u8) ExecError![]const u8 {
    return switch (value) {
        .string => |text| text,
        .int => |int| try numberText(env, buffer, int),
        .float => |float| try numberText(env, buffer, float),
        .list => value.sourceText(env.allocator, env.bounds.max_string_length) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StringTooLarge => env.failFmt(.string_too_large, "'{s}': list text longer than max_string_length ({?d})", .{ op, env.bounds.max_string_length }),
        },
    };
}

fn numberText(env: *Env, buffer: []u8, number: anytype) Allocator.Error![]const u8 {
    return std.fmt.bufPrint(buffer, "{d}", .{number}) catch |err| switch (err) {
        error.NoSpaceLeft => env.allocator.print("{d}", .{number}),
    };
}

fn failTooLong(env: *Env, op: []const u8, got: Value, buffer_length: usize) error{RuntimeError} {
    @branchHint(.cold);
    return env.failFmt(.out_of_space, "'{s}' got a {s} that doesn't fit in its {d}-byte buffer", .{ op, got.typeName(), buffer_length });
}

pub const Args = struct {
    items: []const *const Thunk,
    env: *Env,
    scope: *const Scope,

    pub fn count(self: Args) usize {
        return self.items.len;
    }

    pub fn at(self: Args, index: usize) Arg {
        return .{ .thunk = self.items[index], .env = self.env, .scope = self.scope };
    }

    pub fn single(self: Args, op: []const u8) ExecError!Arg {
        try self.expectCount(op, 1);
        return self.at(0);
    }

    pub fn resolveSingle(self: Args, op: []const u8) ExecError!Value {
        const arg = try self.single(op);
        return arg.resolve(op);
    }

    pub fn getAll(self: Args) ExecError![]const ?Value {
        const results = try self.env.allocator.alloc(?Value, self.items.len);
        for (self.items, 0..) |_, i| {
            results[i] = try self.at(i).get();
        }
        return results;
    }

    pub fn resolveAll(self: Args, op: []const u8) ExecError![]const Value {
        const results = try self.env.allocator.alloc(Value, self.items.len);
        for (self.items, 0..) |_, i| {
            results[i] = try self.at(i).resolve(op);
        }
        return results;
    }

    pub fn expectCount(self: Args, op: []const u8, expected: usize) ExecError!void {
        if (self.items.len != expected) return failCount(self.env, op, "", expected, self.items.len);
    }

    pub fn expectMinCount(self: Args, op: []const u8, minimum: usize) ExecError!void {
        if (self.items.len < minimum) return failCount(self.env, op, "at least ", minimum, self.items.len);
    }
};

// Operation

/// One parameter in an operation's call signature. `role` is what the parameter
/// is semantically (a plain value, a name a binding form introduces, or a body
/// the binding is in scope for); `arity` is how it is supplied.
pub const Param = struct {
    name: []const u8,
    type: LishType = .any,
    role: Role = .value,
    arity: Arity = .single,

    pub const Role = enum { value, binding, body };
    pub const Arity = enum { single, optional, variadic };
};

/// An operation's call shape, authored as structured data. The display string
/// (`"map name list body -> list"`) is rendered from it, and tooling reads the
/// parameter roles directly (binding/scope analysis, signature help).
pub const Signature = struct {
    params: []const Param = &.{},
    returns: LishType,
    /// `let`-style: the params repeat as (binding, value) pairs before the body.
    /// The flat `params` list cannot express this; only `let` sets it.
    binding_pairs: bool = false,

    pub fn render(self: Signature, writer: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
        try writer.writeAll(name);
        for (self.params) |param| {
            try writer.writeByte(' ');
            if (param.arity == .optional) try writer.writeByte('[');
            try writer.writeAll(param.name);
            if (param.type != .any) {
                try writer.writeByte(':');
                try param.type.render(writer);
            }
            if (param.arity == .optional) try writer.writeByte(']');
            if (param.arity == .variadic) try writer.writeAll(" ...");
        }
        try writer.writeAll(" -> ");
        try self.returns.render(writer);
    }
};

pub const Operation = struct {
    function: Function,
    signature: Signature,
    description: []const u8,

    /// Group this op belongs to (e.g. "arithmetic"), or null if registered
    /// outside a group. Not part of `Meta`: it is a property of the group doing
    /// the registering, stamped by `GroupRegistrar.register`, so call sites name
    /// the category once per group rather than once per op. Surfaced by
    /// introspection.
    category: ?[]const u8 = null,

    /// Documentation required for every operation at construction. Surfaced by
    /// the LSP (hover) and by `lish.introspect` (`lish --dump-ops`). Required,
    /// not optional: an op you cannot describe is an op nobody can discover.
    pub const Meta = struct {
        /// Call shape as structured data; the display string is rendered from it.
        signature: Signature,
        /// One-line human summary.
        description: []const u8,
    };

    pub const Function = union(enum) {
        plain: *const fn (Args) ExecError!?Value,
        bound: struct {
            context: *anyopaque,
            call: *const fn (*anyopaque, Args) ExecError!?Value,
        },
    };

    pub fn call(self: Operation, args: Args) ExecError!?Value {
        return switch (self.function) {
            .plain => |function| function(args),
            .bound => |bound| bound.call(bound.context, args),
        };
    }

    pub fn fromFn(comptime func: fn (Args) ExecError!?Value, meta: Meta) Operation {
        return .{
            .function = .{ .plain = func },
            .signature = meta.signature,
            .description = meta.description,
        };
    }

    pub fn fromBoundFn(
        comptime Context: type,
        comptime func: fn (*Context, Args) ExecError!?Value,
        context: *Context,
        meta: Meta,
    ) Operation {
        return .{
            .function = .{ .bound = .{
                .context = context,
                .call = struct {
                    fn call(untyped: *anyopaque, args: Args) ExecError!?Value {
                        const typed: *Context = @ptrCast(@alignCast(untyped));
                        return func(typed, args);
                    }
                }.call,
            } },
            .signature = meta.signature,
            .description = meta.description,
        };
    }
};

// Macro

pub const MacroParameterType = enum {
    value,
    deferred,
};

pub const MacroParameter = struct {
    id: []const u8,
    param_type: MacroParameterType,
};

pub const Macro = struct {
    id: []const u8,
    id_position: Position,
    /// The whole file or string the macro was loaded from; positions are offsets into it.
    text: []const u8,
    parameters: []const MacroParameter,
    body: Expression,
    body_position: Position,
    /// The body is its own unit: `unit_id` keys the resolution cache, `site_count`
    /// sizes its slots. Default 0 for test-built macros (un-cached, dynamic).
    unit_id: u64 = 0,
    site_count: u32 = 0,
    /// One-line docstring (the `##` comment run directly above the macro head), or
    /// empty. Surfaced by hover and `--dump-macros`, mirroring an op's description.
    description: []const u8 = "",

    pub fn writeSignature(self: *const Macro, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(self.id);
        for (self.parameters) |param| {
            try writer.writeByte(' ');
            if (param.param_type == .deferred) try writer.writeByte(token.DEFERRED);
            try writer.writeAll(param.id);
        }
    }

    fn hasRepeatedParameter(self: *const Macro) bool {
        for (self.parameters, 0..) |parameter, i| {
            for (self.parameters[i + 1 ..]) |later| {
                if (std.mem.eql(u8, parameter.id, later.id)) return true;
            }
        }
        return false;
    }

    fn run(
        self: *const Macro,
        arg_thunks: []const *const Thunk,
        env: *Env,
        caller_scope: *const Scope,
    ) ExecError!?Value {
        if (self.parameters.len != arg_thunks.len) {
            return env.failFmt(
                .invalid_argument,
                "'{s}' expects {d} {s}, got {d}",
                .{ self.id, self.parameters.len, argumentNoun(self.parameters.len), arg_thunks.len },
            );
        }

        var macro_scope = Scope{};
        defer macro_scope.deinit(env.allocator);

        const caller: Caller = .{ .unit_slots = env.unit_slots, .macro = env.current_macro };

        for (self.parameters, arg_thunks) |param, arg_thunk| {
            switch (param.param_type) {
                .value => {
                    const evaluated = try arg_thunk.proc(env, caller_scope);
                    try macro_scope.putNoClobber(env.allocator, param.id, .{ .value = evaluated });
                },
                .deferred => {
                    try macro_scope.putNoClobber(env.allocator, param.id, .{ .closure = .{ .thunk = arg_thunk, .scope = caller_scope, .caller = &caller } });
                },
            }
        }

        const frame = try env.enterUnit(self.unit_id, self.site_count);
        defer env.exitUnit(frame);

        const saved_macro = env.current_macro;
        env.current_macro = self;
        defer env.current_macro = saved_macro;

        const saved_position = env.current_position;
        env.current_position = self.body_position;
        defer env.current_position = saved_position;

        return env.processExpression(self.body, &macro_scope) catch |err| {
            if (err == error.RuntimeError) env.leaveText(saved_macro, saved_position);
            return err;
        };
    }
};

// Registry

/// Registers operations into a registry under a fixed category, carrying the
/// registry and allocator so neither is repeated per call. Obtain one from
/// `Registry.group`; this is how an op gets its `category` stamped (the category
/// is a property of the group doing the registering, not of each call site).
pub const GroupRegistrar = struct {
    registry: *Registry,
    allocator: Allocator,
    category: []const u8,

    pub fn register(self: GroupRegistrar, id: []const u8, operation: Operation) RegisterOperationError!void {
        var op = operation;
        op.category = self.category;
        try self.registry.registerOperation(self.allocator, id, op);
    }
};

/// Default resolution-cache capacity, in units. Above the distinct units one
/// evaluation pins at once (root + macros on the stack), so steady state evicts nothing.
pub const DEFAULT_RESOLUTION_CAPACITY: usize = 256;

pub const RegisterMacroError = Allocator.Error || error{ DuplicateParameterName, NameIsOperation, MacroAlreadyDefined, RegistryFrozen };

pub const RegisterMacrosError = Allocator.Error || error{RegistryFrozen};

pub const RegisterOperationError = Allocator.Error || error{ OperationAlreadyDefined, NameIsMacro, RegistryFrozen };

pub const MacroRefusal = struct {
    macro: *const Macro,
    reason: Reason,

    pub const Reason = enum { repeated_parameter, name_is_operation, name_already_defined };
};

pub const MacroGroupResult = union(enum) {
    registered,
    refused: []const MacroRefusal,
};

pub const Registry = struct {
    operations: std.StringHashMapUnmanaged(Operation) = .{},
    macros: std.StringHashMapUnmanaged(*const Macro) = .{},
    macro_arena: std.heap.ArenaAllocator,
    /// Name->definition binding, kept off the AST: a pin-aware LRU of per-unit slot
    /// arrays (see `cache.ResolutionCache`), persistent across evaluations.
    resolution: cache.ResolutionCache,
    /// The name of the op whose registration was last refused; null until one is.
    refused_name: ?[]const u8 = null,
    /// Where a name not found here is looked up next; it must outlive this registry.
    parent: ?*const Registry = null,
    /// A frozen registry takes no new names, and only a frozen one can have children.
    frozen: bool = false,

    pub fn init(allocator: Allocator) Registry {
        return initCapacity(allocator, DEFAULT_RESOLUTION_CAPACITY);
    }

    pub fn initCapacity(allocator: Allocator, resolution_capacity: usize) Registry {
        return .{
            .operations = .{},
            .macros = .{},
            .macro_arena = std.heap.ArenaAllocator.init(allocator),
            .resolution = cache.ResolutionCache.init(allocator, resolution_capacity),
            .refused_name = null,
            .parent = null,
            .frozen = false,
        };
    }

    pub fn initChild(allocator: Allocator, parent: *const Registry) error{ParentNotFrozen}!Registry {
        if (!parent.frozen) return error.ParentNotFrozen;

        var child = init(allocator);
        child.parent = parent;
        return child;
    }

    pub fn freeze(self: *Registry) void {
        self.frozen = true;
    }

    // TODO: fine-grained, pin-safe invalidation (a `name -> units` reverse index) if ops ever load ops/macros during eval
    pub fn clearResolution(self: *Registry) void {
        self.resolution.clear();
    }

    pub fn macroAllocator(self: *Registry) Allocator {
        return self.macro_arena.allocator();
    }

    pub fn getOperation(self: *const Registry, id: []const u8) ?Operation {
        var registry: ?*const Registry = self;
        while (registry) |current| : (registry = current.parent) {
            if (current.operations.get(id)) |operation| return operation;
        }
        return null;
    }

    pub fn getMacro(self: *const Registry, id: []const u8) ?*const Macro {
        var registry: ?*const Registry = self;
        while (registry) |current| : (registry = current.parent) {
            if (current.macros.get(id)) |macro| return macro;
        }
        return null;
    }

    pub fn operationCount(self: *const Registry) usize {
        var count: usize = 0;
        var registry: ?*const Registry = self;
        while (registry) |current| : (registry = current.parent) count += current.operations.count();
        return count;
    }

    pub fn macroCount(self: *const Registry) usize {
        var count: usize = 0;
        var registry: ?*const Registry = self;
        while (registry) |current| : (registry = current.parent) count += current.macros.count();
        return count;
    }

    /// Every op this registry can call, its own and its ancestors'. Each name comes once.
    pub fn operationIterator(self: *const Registry) OperationIterator {
        return .{ .registry = self, .entries = self.operations.iterator() };
    }

    /// Every macro this registry can call, its own and its ancestors'. Each name comes once.
    pub fn macroIterator(self: *const Registry) MacroIterator {
        return .{ .registry = self, .entries = self.macros.iterator() };
    }

    pub fn registerOperation(self: *Registry, allocator: Allocator, id: []const u8, operation: Operation) RegisterOperationError!void {
        if (self.frozen) return error.RegistryFrozen;
        if (self.getMacro(id) != null) {
            self.refused_name = id;
            return error.NameIsMacro;
        }
        if (self.getOperation(id) != null) {
            self.refused_name = id;
            return error.OperationAlreadyDefined;
        }

        try self.operations.put(allocator, id, operation);
        self.clearResolution();
    }

    pub fn group(self: *Registry, allocator: Allocator, category: []const u8) GroupRegistrar {
        return .{ .registry = self, .allocator = allocator, .category = category };
    }

    pub fn registerMacro(self: *Registry, id: []const u8, macro: *const Macro) RegisterMacroError!void {
        if (self.frozen) return error.RegistryFrozen;
        if (macro.hasRepeatedParameter()) return error.DuplicateParameterName;
        if (self.getOperation(id) != null) return error.NameIsOperation;
        if (self.getMacro(id) != null) return error.MacroAlreadyDefined;

        try self.macros.put(self.macroAllocator(), id, macro);
        self.clearResolution();
    }

    /// All of `macros` are registered, or none are.
    pub fn registerMacros(self: *Registry, allocator: Allocator, macros: []const Macro) RegisterMacrosError!MacroGroupResult {
        if (self.frozen) return error.RegistryFrozen;

        var refusals: std.ArrayList(MacroRefusal) = .empty;
        errdefer {
            refusals.deinit(allocator);
            self.unregisterGroup(macros);
        }

        for (macros) |*macro| {
            self.registerMacro(macro.id, macro) catch |err| {
                const reason: MacroRefusal.Reason = switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.RegistryFrozen => return error.RegistryFrozen,
                    error.DuplicateParameterName => .repeated_parameter,
                    error.NameIsOperation => .name_is_operation,
                    error.MacroAlreadyDefined => .name_already_defined,
                };
                try refusals.append(allocator, .{ .macro = macro, .reason = reason });
            };
        }

        if (refusals.items.len == 0) return .registered;
        const refused = try refusals.toOwnedSlice(allocator);
        self.unregisterGroup(macros);
        return .{ .refused = refused };
    }

    fn unregisterGroup(self: *Registry, macros: []const Macro) void {
        for (macros) |*macro| {
            const stored = self.macros.get(macro.id) orelse continue;
            if (stored == macro) _ = self.macros.remove(macro.id);
        }
        self.clearResolution();
    }

    pub fn deinit(self: *Registry, allocator: Allocator) void {
        self.operations.deinit(allocator);
        self.resolution.deinit();
        self.macro_arena.deinit();
    }

    pub fn resolveId(self: *const Registry, name: []const u8) ?Callable {
        if (self.getOperation(name)) |op| return .{ .op = op };
        if (self.getMacro(name)) |macro| return .{ .macro = macro };
        return null;
    }
};

pub const OperationIterator = NameIterator(Operation, "operations");
pub const MacroIterator = NameIterator(*const Macro, "macros");

/// Walks one of a registry's maps, then the same map in each parent in turn.
fn NameIterator(comptime Definition: type, comptime map_name: []const u8) type {
    return struct {
        const Map = std.StringHashMapUnmanaged(Definition);

        registry: *const Registry,
        entries: Map.Iterator,

        pub fn next(self: *@This()) ?Map.Entry {
            while (true) {
                if (self.entries.next()) |entry| return entry;
                const parent = self.registry.parent orelse return null;
                self.registry = parent;
                self.entries = @field(parent, map_name).iterator();
            }
        }
    };
}

// Runtime resource limits

/// Per-evaluation resource limits. Null fields mean "unlimited".
/// `max_call_depth` always applies (no null option) since deep recursion
/// can crash the host process via Zig stack overflow.
pub const Bounds = struct {
    /// Maximum nesting depth of `processExpression` calls. Catches runaway
    /// macro recursion before it overflows the Zig stack.
    max_call_depth: usize = 1024,

    /// Maximum fuel per top-level evaluation (see `Env.spendFuel`).
    /// Null = unlimited. The host resets this counter before each execute.
    fuel: ?usize = null,

    /// Maximum bytes the eval allocator may hand out per top-level evaluation.
    /// Enforced by EvalQuota (Session wires it). Null = unlimited.
    max_eval_bytes: ?usize = null,

    /// Maximum element count for any list constructed at runtime
    /// (`list`, `range`, `until`, `fill`, `fillby`, `map`, `filter`, `flat`,
    /// `flatten`, `zip`, `sort`, `sortby`, `sortwith`, `split`, `reduce`).
    /// Null = unlimited.
    max_list_length: ?usize = null,

    /// Maximum byte length for any string constructed at runtime
    /// (`concat`, `join`, `format`, `replace`, `reverse`, `string`).
    /// Null = unlimited.
    max_string_length: ?usize = null,
};

/// Headroom past max_eval_bytes so the budget-exhausted error can still format.
const EVAL_BUDGET_GRACE: usize = 4 * 1024;

/// Counting allocator enforcing Bounds.max_eval_bytes: wrap the eval arena with
/// this (Session does) so a runaway evaluation fails cleanly instead of growing
/// until the OS kills the process.
pub const EvalQuota = struct {
    backing: Allocator,
    env: *Env,

    pub fn allocator(self: *EvalQuota) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn denies(self: *EvalQuota, additional: usize) bool {
        const limit = self.env.bounds.max_eval_bytes orelse return false;
        if (self.env.eval_bytes_used + additional <= limit + EVAL_BUDGET_GRACE) return false;

        self.env.memory_budget_tripped = true;
        return true;
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *EvalQuota = @ptrCast(@alignCast(context));
        if (self.denies(len)) return null;

        const result = self.backing.rawAlloc(len, alignment, ret_addr);
        if (result != null) self.env.eval_bytes_used += len;
        return result;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *EvalQuota = @ptrCast(@alignCast(context));
        const growth = new_len -| memory.len;
        if (growth > 0 and self.denies(growth)) return false;

        const resized = self.backing.rawResize(memory, alignment, new_len, ret_addr);
        if (resized) self.env.eval_bytes_used += growth;
        return resized;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *EvalQuota = @ptrCast(@alignCast(context));
        const growth = new_len -| memory.len;
        if (growth > 0 and self.denies(growth)) return null;

        const result = self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        if (result != null) self.env.eval_bytes_used += growth;
        return result;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *EvalQuota = @ptrCast(@alignCast(context));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

// Env

pub const Env = struct {
    registry: *Registry,
    allocator: Allocator,
    io: ?std.Io = null,
    runtime_error: ?RuntimeErr = null,
    stdout: ?*std.Io.Writer = null,
    stderr: ?*std.Io.Writer = null,

    /// Resource limits applied during evaluation.
    bounds: Bounds = .{},

    /// Current recursion depth, incremented at processExpression entry,
    /// decremented on exit. Should be 0 between top-level evaluations.
    call_depth: usize = 0,

    /// Remaining fuel for the current evaluation. Initialized from
    /// `bounds.fuel` at the start of each top-level execute.
    /// Null = unlimited (no decrement, no check).
    fuel_remaining: ?usize = null,

    /// Bytes handed out by the eval allocator this evaluation (see EvalQuota).
    eval_bytes_used: usize = 0,

    /// Set when EvalQuota denies an allocation over bounds.max_eval_bytes.
    memory_budget_tripped: bool = false,

    /// Source position of the Thunk currently being evaluated. Updated on
    /// every Thunk.proc entry, restored on exit. Read by env.fail to attach
    /// the innermost position to runtime errors.
    current_position: ?Position = null,

    /// null while running the text that was run.
    current_macro: ?*const Macro = null,

    error_steps: std.ArrayList(ErrorStep) = .empty,

    /// Slot array of the unit currently executing; an expression's `site` indexes
    /// it. Empty means dispatch dynamically (un-cached unit or runtime-built site).
    unit_slots: []?Resolution = &.{},

    /// What `exitUnit` restores: the previous slots, and whether a pin is held.
    pub const UnitFrame = struct {
        previous: []?Resolution,
        unit_id: u64,
        pinned: bool,
    };

    pub fn enterUnit(self: *Env, unit_id: u64, site_count: u32) Allocator.Error!UnitFrame {
        const previous = self.unit_slots;
        if (site_count > 0) {
            if (try self.registry.resolution.enter(unit_id, site_count)) |slots| {
                self.unit_slots = slots;
                return .{ .previous = previous, .unit_id = unit_id, .pinned = true };
            }
        }
        self.unit_slots = &.{};
        return .{ .previous = previous, .unit_id = unit_id, .pinned = false };
    }

    pub fn exitUnit(self: *Env, frame: UnitFrame) void {
        if (frame.pinned) self.registry.resolution.unpin(frame.unit_id);
        self.unit_slots = frame.previous;
    }

    pub fn processExpression(self: *Env, expression: Expression, scope: *const Scope) ExecError!?Value {
        self.call_depth += 1;
        defer self.call_depth -= 1;
        if (self.call_depth > self.bounds.max_call_depth) {
            return self.failFmt(.recursion_depth_exceeded, "Recursion depth exceeded (max {d})", .{self.bounds.max_call_depth});
        }

        try self.spendFuel();

        if (self.bounds.max_eval_bytes) |limit| {
            if (self.eval_bytes_used > limit) {
                return self.failFmt(.memory_exhausted, "Memory budget exhausted ({d} bytes allocated, max {d})", .{ self.eval_bytes_used, limit });
            }
        }

        if (expression.site >= self.unit_slots.len) return self.dispatchDynamic(expression, scope);

        const slot = &self.unit_slots[expression.site];
        switch (slotResolution(slot, self.registry, expression.name)) {
            .callable => |callable| return self.call(callable, expression.args, scope),
            .dynamic => return self.dispatchDynamic(expression, scope),
        }
    }

    fn dispatchDynamic(self: *Env, expression: Expression, scope: *const Scope) ExecError!?Value {
        const id_value = try expression.name.proc(self, scope) orelse
            return self.fail(.invalid_argument, "Expression ID resolved to none");
        const id_string = switch (id_value) {
            .string => |s| s,
            .int => |n| return self.failFmt(.type_mismatch, "Expected operation name, got int: {d}", .{n}),
            .float => |n| return self.failFmt(.type_mismatch, "Expected operation name, got float: {d}", .{n}),
            .list => return self.fail(.type_mismatch, "Expected operation name, got list"),
        };
        const callable = self.registry.resolveId(id_string) orelse
            return self.failFmt(.unknown_op, "Unknown operation or macro: '{s}'", .{id_string});
        return self.call(callable, expression.args, scope);
    }

    fn call(self: *Env, callable: Callable, arg_thunks: []const *const Thunk, scope: *const Scope) ExecError!?Value {
        return switch (callable) {
            .op => |operation| operation.call(.{ .items = arg_thunks, .env = self, .scope = scope }),
            .macro => |macro| macro.run(arg_thunks, self, scope),
        };
    }

    /// One unit per evaluated expression and per turn of a built-in loop that runs a body.
    pub fn spendFuel(self: *Env) error{RuntimeError}!void {
        if (self.fuel_remaining) |*fuel| {
            if (fuel.* == 0) return self.fail(.fuel_exhausted, "Fuel exhausted");
            fuel.* -= 1;
        }
    }

    pub fn fail(self: *Env, category: ErrorCategory, message: []const u8) error{RuntimeError} {
        self.error_steps = .empty;
        self.runtime_error = .{
            .category = category,
            .message = message,
            .macro = self.current_macro,
            .position = self.current_position,
        };
        return error.RuntimeError;
    }

    pub fn failFmt(self: *Env, category: ErrorCategory, comptime fmt: []const u8, args: anytype) error{RuntimeError} {
        const message = self.allocator.print(fmt, args) catch "error (allocation failed)";
        return self.fail(category, message);
    }

    fn leaveText(self: *Env, entered_from_macro: ?*const Macro, entered_from: ?Position) void {
        const problem = &(self.runtime_error orelse return);
        self.recordStep(problem, .{ .macro = problem.macro, .position = problem.position });
        problem.macro = entered_from_macro;
        problem.position = entered_from;
    }

    fn recordStep(self: *Env, problem: *RuntimeErr, step: ErrorStep) void {
        const recorded = self.error_steps.items;
        if (recorded.len > 0 and recorded[recorded.len - 1].isSamePlace(step)) {
            recorded[recorded.len - 1].repeats += 1;
            return;
        }
        self.error_steps.append(self.allocator, step) catch {
            problem.steps_incomplete = true;
            return;
        };
        problem.steps = self.error_steps.items;
    }
};

// Thunk construction helpers

pub fn makeValueLiteral(allocator: Allocator, position: Position, value: ?Value) Allocator.Error!*Thunk {
    const thunk = try allocator.create(Thunk);
    thunk.* = .{ .position = position, .body = .{ .value_literal = value } };
    return thunk;
}

pub fn makeScopeThunk(allocator: Allocator, position: Position, id_thunk: *const Thunk) Allocator.Error!*Thunk {
    const thunk = try allocator.create(Thunk);
    thunk.* = .{ .position = position, .body = .{ .scope_thunk = id_thunk } };
    return thunk;
}

pub fn makeExpression(allocator: Allocator, position: Position, id: *const Thunk, args: []const *const Thunk) Allocator.Error!*Thunk {
    const duped_args = try allocator.dupe(*const Thunk, args);
    const thunk = try allocator.create(Thunk);
    thunk.* = .{ .position = position, .body = .{ .expression = .{ .name = id, .args = duped_args } } };
    return thunk;
}

// Resolution

fn slotResolution(slot: *?Resolution, registry: *const Registry, name: *const Thunk) Resolution {
    if (slot.*) |known| return known;
    const resolution = resolveSite(registry, name);
    slot.* = resolution;
    return resolution;
}

fn resolveSite(registry: *const Registry, name: *const Thunk) Resolution {
    const literal = switch (name.body) {
        .value_literal => |v| v orelse return .dynamic,
        else => return .dynamic,
    };
    const id = switch (literal) {
        .string => |s| s,
        else => return .dynamic,
    };
    const callable = registry.resolveId(id) orelse return .dynamic;
    return .{ .callable = callable };
}

// Tests

const TEST_ADD_ID = "add";
const TEST_DOUBLE_ID = "double";

const test_scope_names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j" };

test "unit ids: the counter doesn't wrap at 2^32" {
    if (unit_id_counter.load(.monotonic) < std.math.maxInt(u32)) unit_id_counter.store(std.math.maxInt(u32), .monotonic);
    const last_32_bit = nextUnitId();
    try std.testing.expect(nextUnitId() > last_32_bit);
}

test "Macro.writeSignature renders params, marking deferred with ~" {
    const params = [_]MacroParameter{
        .{ .id = "lo", .param_type = .value },
        .{ .id = "hi", .param_type = .value },
        .{ .id = "body", .param_type = .deferred },
    };
    const macro = Macro{ .id = "guard", .id_position = Position.synthetic, .text = "guard lo hi ~body | :body ;", .parameters = &params, .body = undefined, .body_position = Position.synthetic };

    var buf: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try macro.writeSignature(&writer);
    try std.testing.expectEqualStrings("guard lo hi ~body", writer.buffered());
}

test "value literal thunk returns stored value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const thunk = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 42 });
    const result = try thunk.proc(&env, &scope);
    try std.testing.expectEqual(@as(i64, 42), result.?.int);
}

test "value literal none thunk returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const thunk = try makeValueLiteral(alloc, Position.synthetic, null);
    const result = try thunk.proc(&env, &scope);
    try std.testing.expect(result == null);
}

test "scope: setting an existing name replaces its value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scope = Scope{};
    try scope.setValue(alloc, "x", .{ .int = 1 });
    try scope.setValue(alloc, "x", .{ .int = 2 });

    try std.testing.expectEqual(@as(i64, 2), scope.get("x").?.value.?.int);
    try std.testing.expectEqual(@as(usize, 1), scope.inline_count);
}

test "scope: setting an existing name replaces a closure with a value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const value_thunk = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 1 });
    var scope = Scope{};
    (try scope.getOrPut(alloc, "x")).* = .{ .closure = .{ .thunk = value_thunk, .scope = &Scope.EMPTY, .caller = &Caller.top_level } };
    try scope.setValue(alloc, "x", .{ .int = 2 });

    try std.testing.expectEqual(@as(i64, 2), scope.get("x").?.value.?.int);
}

test "scope: stays inline up to the inline capacity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const names = test_scope_names[0..INLINE_CAP];
    var scope = Scope{};
    for (names, 0..) |name, i| try scope.setValue(alloc, name, .{ .int = @intCast(i) });

    try std.testing.expectEqual(@as(usize, INLINE_CAP), scope.inline_count);
    try std.testing.expect(!scope.isHashed());
    for (names, 0..) |name, i| try std.testing.expectEqual(@as(i64, @intCast(i)), scope.get(name).?.value.?.int);
}

test "scope: rebinding a name at the inline capacity does not switch to hashing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const names = test_scope_names[0..INLINE_CAP];
    var scope = Scope{};
    for (names, 0..) |name, i| try scope.setValue(alloc, name, .{ .int = @intCast(i) });
    try scope.setValue(alloc, names[0], .{ .int = 100 });

    try std.testing.expectEqual(@as(usize, INLINE_CAP), scope.inline_count);
    try std.testing.expect(!scope.isHashed());
    try std.testing.expectEqual(@as(i64, 100), scope.get(names[0]).?.value.?.int);
}

test "scope: one name past the inline capacity moves every name to the hash map" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const names = test_scope_names[0 .. INLINE_CAP + 1];
    const value_thunk = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 1 });
    var scope = Scope{};
    (try scope.getOrPut(alloc, names[0])).* = .{ .closure = .{ .thunk = value_thunk, .scope = &Scope.EMPTY, .caller = &Caller.top_level } };
    for (names[1..], 1..) |name, i| try scope.setValue(alloc, name, .{ .int = @intCast(i) });

    try std.testing.expectEqual(@as(usize, 0), scope.inline_count);
    try std.testing.expectEqual(@as(u32, INLINE_CAP + 1), scope.hashed_entries.count());
    try std.testing.expect(scope.get(names[0]).? == .closure);
    for (names[1..], 1..) |name, i| try std.testing.expectEqual(@as(i64, @intCast(i)), scope.get(name).?.value.?.int);
}

test "scope: a hashed scope replaces names and falls back to its parent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parent = Scope{};
    try parent.setValue(alloc, "outer", .{ .int = 7 });

    const names = test_scope_names[0..];
    var scope = Scope{ .parent = &parent };
    for (names, 0..) |name, i| try scope.setValue(alloc, name, .{ .int = @intCast(i) });
    try scope.setValue(alloc, names[0], .{ .int = 100 });
    try scope.setValue(alloc, names[names.len - 1], .{ .int = 200 });

    try std.testing.expect(scope.isHashed());
    try std.testing.expectEqual(@as(u32, names.len), scope.hashed_entries.count());
    try std.testing.expectEqual(@as(i64, 100), scope.get(names[0]).?.value.?.int);
    try std.testing.expectEqual(@as(i64, 200), scope.get(names[names.len - 1]).?.value.?.int);
    try std.testing.expectEqual(@as(i64, 7), scope.get("outer").?.value.?.int);
    try std.testing.expect(scope.get("missing") == null);
}

test "scope: putNoClobber adds names inline and switches to hashing past the capacity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const names = test_scope_names[0 .. INLINE_CAP + 1];
    var scope = Scope{};
    for (names[0..INLINE_CAP], 0..) |name, i| try scope.putNoClobber(alloc, name, .{ .value = .{ .int = @intCast(i) } });
    try std.testing.expectEqual(@as(usize, INLINE_CAP), scope.inline_count);
    try std.testing.expect(!scope.isHashed());

    try scope.putNoClobber(alloc, names[INLINE_CAP], .{ .value = .{ .int = INLINE_CAP } });
    try std.testing.expect(scope.isHashed());
    for (names, 0..) |name, i| try std.testing.expectEqual(@as(i64, @intCast(i)), scope.get(name).?.value.?.int);
}

test "scope: a name added with putNoClobber can later be replaced with setValue" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scope = Scope{};
    try scope.putNoClobber(alloc, "x", .{ .value = .{ .int = 1 } });
    try scope.setValue(alloc, "x", .{ .int = 2 });

    try std.testing.expectEqual(@as(i64, 2), scope.get("x").?.value.?.int);
    try std.testing.expectEqual(@as(usize, 1), scope.inline_count);
}

test "scope: getOrPut adds a missing name as none and returns its entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scope = Scope{};
    const entry = try scope.getOrPut(alloc, "x");
    try std.testing.expect(entry.value == null);

    entry.* = .{ .value = .{ .int = 5 } };
    try std.testing.expectEqual(@as(i64, 5), scope.get("x").?.value.?.int);
    try std.testing.expectEqual(@as(usize, 1), scope.inline_count);
}

test "scope: getOrPut returns the existing entry for a bound name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scope = Scope{};
    try scope.setValue(alloc, "x", .{ .int = 1 });
    const entry = try scope.getOrPut(alloc, "x");
    try std.testing.expectEqual(@as(i64, 1), entry.value.?.int);

    entry.* = .{ .value = .{ .int = 2 } };
    try std.testing.expectEqual(@as(i64, 2), scope.get("x").?.value.?.int);
    try std.testing.expectEqual(@as(usize, 1), scope.inline_count);
}

test "scope: getOrPut on the same name twice gives one entry, so the later write wins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scope = Scope{};
    const first = try scope.getOrPut(alloc, "x");
    const second = try scope.getOrPut(alloc, "x");
    try std.testing.expect(first == second);

    first.* = .{ .value = .{ .int = 1 } };
    second.* = .{ .value = .{ .int = 2 } };
    try std.testing.expectEqual(@as(i64, 2), scope.get("x").?.value.?.int);
}

test "scope: getOrPut on a full inline scope switches to hashing and keeps every name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const names = test_scope_names[0 .. INLINE_CAP + 1];
    var scope = Scope{};
    for (names[0..INLINE_CAP], 0..) |name, i| try scope.setValue(alloc, name, .{ .int = @intCast(i) });

    const entry = try scope.getOrPut(alloc, names[INLINE_CAP]);
    try std.testing.expect(scope.isHashed());
    try std.testing.expect(entry.value == null);

    entry.* = .{ .value = .{ .int = INLINE_CAP } };
    for (names, 0..) |name, i| try std.testing.expectEqual(@as(i64, @intCast(i)), scope.get(name).?.value.?.int);
}

test "scope: getOrPut in a hashed scope finds existing names and adds missing ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const names = test_scope_names[0..];
    var scope = Scope{};
    for (names, 0..) |name, i| try scope.setValue(alloc, name, .{ .int = @intCast(i) });

    const existing = try scope.getOrPut(alloc, names[3]);
    try std.testing.expectEqual(@as(i64, 3), existing.value.?.int);

    const added = try scope.getOrPut(alloc, "new");
    try std.testing.expect(added.value == null);
    try std.testing.expectEqual(@as(u32, names.len + 1), scope.hashed_entries.count());
}

test "scope: a parent's name is shadowed, not replaced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parent = Scope{};
    try parent.setValue(alloc, "x", .{ .int = 1 });
    var child = Scope{ .parent = &parent };
    try child.setValue(alloc, "x", .{ .int = 2 });

    try std.testing.expectEqual(@as(i64, 2), child.get("x").?.value.?.int);
    try std.testing.expectEqual(@as(i64, 1), parent.get("x").?.value.?.int);
}

test "scope thunk resolves entry from scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    var env = Env{ .registry = &registry, .allocator = alloc };

    const value_thunk = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 99 });
    const empty_scope = try alloc.create(Scope);
    empty_scope.* = Scope.EMPTY;
    var scope = Scope{};
    (try scope.getOrPut(alloc, "x")).* = .{ .closure = .{ .thunk = value_thunk, .scope = empty_scope, .caller = &Caller.top_level } };

    const id_thunk = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "x" });
    const lookup_thunk = try makeScopeThunk(alloc, Position.synthetic, id_thunk);

    const result = try lookup_thunk.proc(&env, &scope);
    try std.testing.expectEqual(@as(i64, 99), result.?.int);
}

test "scope thunk fails for missing entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const id_thunk = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "missing" });
    const lookup_thunk = try makeScopeThunk(alloc, Position.synthetic, id_thunk);

    const result = lookup_thunk.proc(&env, &scope);
    try std.testing.expectError(error.RuntimeError, result);
    try std.testing.expectEqualStrings("Scope entry not found: 'missing'", env.runtime_error.?.message);
}

test "resolveInt names the type it actually received" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const thunk = try makeValueLiteral(alloc, Position.synthetic, .{ .list = &.{} });
    const arg = Arg{ .thunk = thunk, .env = &env, .scope = &scope };

    try std.testing.expectError(error.RuntimeError, arg.resolveInt("test-op"));
    try std.testing.expectEqualStrings("'test-op' expects a number, got list", env.runtime_error.?.message);
}

test "expression evaluates operation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    try registry.registerOperation(alloc, TEST_DOUBLE_ID, Operation.fromFn(testDoubleOp, .{
        .signature = .{ .params = comptime &.{Param{ .name = "n" }}, .returns = .int },
        .description = "Test op: double an integer.",
    }));

    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const id = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "double" });
    const arg = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 21 });
    const expr_thunk = try makeExpression(alloc, Position.synthetic, id, &.{arg});

    const result = try expr_thunk.proc(&env, &scope);
    try std.testing.expectEqual(@as(i64, 42), result.?.int);
}

fn testDoubleOp(args: Args) ExecError!?Value {
    const arg_value = try args.at(0).resolveInt(TEST_DOUBLE_ID);
    return .{ .int = arg_value * 2 };
}

test "expression fails when op id is int" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const id = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 42 });
    const expr_thunk = try makeExpression(alloc, Position.synthetic, id, &.{});

    const result = expr_thunk.proc(&env, &scope);
    try std.testing.expectError(error.RuntimeError, result);
    try std.testing.expectEqualStrings("Expected operation name, got int: 42", env.runtime_error.?.message);
}

test "expression fails when op id is float" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const id = try makeValueLiteral(alloc, Position.synthetic, .{ .float = 3.14 });
    const expr_thunk = try makeExpression(alloc, Position.synthetic, id, &.{});

    const result = expr_thunk.proc(&env, &scope);
    try std.testing.expectError(error.RuntimeError, result);
    try std.testing.expectEqualStrings("Expected operation name, got float: 3.14", env.runtime_error.?.message);
}

test "expression fails when op id is list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const items = [_]?Value{.{ .int = 1 }};
    const id = try makeValueLiteral(alloc, Position.synthetic, .{ .list = &items });
    const expr_thunk = try makeExpression(alloc, Position.synthetic, id, &.{});

    const result = expr_thunk.proc(&env, &scope);
    try std.testing.expectError(error.RuntimeError, result);
    try std.testing.expectEqualStrings("Expected operation name, got list", env.runtime_error.?.message);
}

test "expression fails for unknown operation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const id = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "nonexistent" });
    const expr_thunk = try makeExpression(alloc, Position.synthetic, id, &.{});

    const result = expr_thunk.proc(&env, &scope);
    try std.testing.expectError(error.RuntimeError, result);
}

test "nested expression evaluation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    try registry.registerOperation(alloc, TEST_ADD_ID, Operation.fromFn(testAddOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "a" }, Param{ .name = "b" } }, .returns = .int },
        .description = "Test op: add two integers.",
    }));

    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const add_id_inner = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "add" });
    const one = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 1 });
    const two = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 2 });
    const inner_expr = try makeExpression(alloc, Position.synthetic, add_id_inner, &.{ one, two });

    const add_id_outer = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "add" });
    const three = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 3 });
    const outer_expr = try makeExpression(alloc, Position.synthetic, add_id_outer, &.{ inner_expr, three });

    const result = try outer_expr.proc(&env, &scope);
    try std.testing.expectEqual(@as(i64, 6), result.?.int);
}

fn testAddOp(args: Args) ExecError!?Value {
    const left = try args.at(0).resolveInt(TEST_ADD_ID);
    const right = try args.at(1).resolveInt(TEST_ADD_ID);
    return .{ .int = left + right };
}

const TestCounter = struct {
    count: i64,

    fn init() TestCounter {
        return .{ .count = 0 };
    }
};

fn testCountOp(counter: *TestCounter, _: Args) ExecError!?Value {
    counter.count += 1;
    return .{ .int = counter.count };
}

test "a bound op gets its own host data, and ops bound to different data don't mix them up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var first_counter = TestCounter.init();
    var second_counter = TestCounter.init();
    const meta: Operation.Meta = .{ .signature = .{ .returns = .int }, .description = "Test op: count calls." };

    var registry = Registry.init(alloc);
    try registry.registerOperation(alloc, "count-first", Operation.fromBoundFn(TestCounter, testCountOp, &first_counter, meta));
    try registry.registerOperation(alloc, "count-second", Operation.fromBoundFn(TestCounter, testCountOp, &second_counter, meta));

    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const first_name = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "count-first" });
    const second_name = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "count-second" });
    const count_first = try makeExpression(alloc, Position.synthetic, first_name, &.{});
    const count_second = try makeExpression(alloc, Position.synthetic, second_name, &.{});

    try std.testing.expectEqual(@as(i64, 1), (try count_first.proc(&env, &scope)).?.int);
    try std.testing.expectEqual(@as(i64, 2), (try count_first.proc(&env, &scope)).?.int);
    try std.testing.expectEqual(@as(i64, 1), (try count_second.proc(&env, &scope)).?.int);

    try std.testing.expectEqual(@as(i64, 2), first_counter.count);
    try std.testing.expectEqual(@as(i64, 1), second_counter.count);
}

fn makeTestMacro(allocator: Allocator, id: []const u8, parameters: []const MacroParameter) Allocator.Error!*Macro {
    const name = try makeValueLiteral(allocator, Position.synthetic, .{ .string = "add" });
    const macro = try allocator.create(Macro);
    macro.* = .{ .id = id, .id_position = Position.synthetic, .text = "", .parameters = parameters, .body = .{ .name = name, .args = &.{} }, .body_position = Position.synthetic };

    var text: std.Io.Writer.Allocating = .init(allocator);
    macro.writeSignature(&text.writer) catch return error.OutOfMemory;
    text.writer.writeAll(" | add ;") catch return error.OutOfMemory;
    macro.text = text.written();
    return macro;
}

test "registry: registerMacro rejects a repeated parameter name and registers nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    const plain_twice = [_]MacroParameter{
        .{ .id = "a", .param_type = .value },
        .{ .id = "a", .param_type = .value },
    };
    const plain_and_deferred = [_]MacroParameter{
        .{ .id = "a", .param_type = .value },
        .{ .id = "b", .param_type = .value },
        .{ .id = "a", .param_type = .deferred },
    };

    try std.testing.expectError(error.DuplicateParameterName, registry.registerMacro("pick", try makeTestMacro(alloc, "pick", &plain_twice)));
    try std.testing.expectError(error.DuplicateParameterName, registry.registerMacro("pick", try makeTestMacro(alloc, "pick", &plain_and_deferred)));
    try std.testing.expect(!registry.macros.contains("pick"));
}

test "registry: registerMacro accepts distinct parameter names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    const distinct = [_]MacroParameter{
        .{ .id = "a", .param_type = .value },
        .{ .id = "b", .param_type = .deferred },
    };

    try registry.registerMacro("pick", try makeTestMacro(alloc, "pick", &distinct));
    try std.testing.expect(registry.macros.contains("pick"));
}

fn registryWithAddOp(alloc: Allocator) RegisterOperationError!Registry {
    var registry = Registry.init(alloc);
    try registry.registerOperation(alloc, TEST_ADD_ID, Operation.fromFn(testAddOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "a" }, Param{ .name = "b" } }, .returns = .int },
        .description = "Test op: add two integers.",
    }));
    return registry;
}

test "registry: a macro can't take an op's name or a name already in use" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var registry = try registryWithAddOp(alloc);

    try std.testing.expectError(error.NameIsOperation, registry.registerMacro("add", try makeTestMacro(alloc, "add", &.{})));
    try std.testing.expect(!registry.macros.contains("add"));

    const first = try makeTestMacro(alloc, "twice", &.{});
    try registry.registerMacro("twice", first);
    try std.testing.expectError(error.MacroAlreadyDefined, registry.registerMacro("twice", try makeTestMacro(alloc, "twice", &.{})));
    try std.testing.expectEqual(@as(?*const Macro, first), registry.getMacro("twice"));
}

test "registry: an op can't take an op's name or a macro's name, and the first definition stays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var registry = try registryWithAddOp(alloc);
    try std.testing.expectEqual(@as(?[]const u8, null), registry.refused_name);

    const replacement = testOperation("A second add.");
    try std.testing.expectError(error.OperationAlreadyDefined, registry.registerOperation(alloc, "add", replacement));
    try std.testing.expectEqualStrings("add", registry.refused_name.?);
    try std.testing.expectEqualStrings("Test op: add two integers.", registry.getOperation("add").?.description);

    const macro = try makeTestMacro(alloc, "twice", &.{});
    try registry.registerMacro("twice", macro);
    try std.testing.expectError(error.NameIsMacro, registry.registerOperation(alloc, "twice", replacement));
    try std.testing.expectEqualStrings("twice", registry.refused_name.?);
    try std.testing.expect(registry.getOperation("twice") == null);
    try std.testing.expectEqual(@as(?*const Macro, macro), registry.getMacro("twice"));
}

fn testOperation(description: []const u8) Operation {
    return Operation.fromFn(testAddOp, .{ .signature = .{ .params = &.{}, .returns = .int }, .description = description });
}

fn registerFreshThenTaken(registry: *Registry, allocator: Allocator) RegisterOperationError!void {
    const g = registry.group(allocator, "test");
    try g.register("fresh", testOperation("Registered before the refusal."));
    try g.register("add", testOperation("Refused."));
    try g.register("never", testOperation("Never reached."));
}

test "registry: a group refused partway keeps what it registered before the refusal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var registry = try registryWithAddOp(alloc);

    try std.testing.expectError(error.OperationAlreadyDefined, registerFreshThenTaken(&registry, alloc));
    try std.testing.expectEqualStrings("add", registry.refused_name.?);
    try std.testing.expect(registry.getOperation("fresh") != null);
    try std.testing.expect(registry.getOperation("never") == null);
}

fn frozenBaseWithAddAndTwice(alloc: Allocator) !Registry {
    var base = try registryWithAddOp(alloc);
    try base.registerMacro("twice", try makeTestMacro(alloc, "twice", &.{}));
    base.freeze();
    return base;
}

test "registry: a child finds its parent's ops and macros, and a parent never sees its child's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var base = try frozenBaseWithAddAndTwice(alloc);

    var child = try Registry.initChild(alloc, &base);
    try child.registerOperation(alloc, "attack", testOperation("Only the child has it."));

    try std.testing.expectEqualStrings("Test op: add two integers.", child.getOperation("add").?.description);
    try std.testing.expectEqual(base.getMacro("twice"), child.getMacro("twice"));
    try std.testing.expect(child.resolveId("attack") != null);
    try std.testing.expect(base.getOperation("attack") == null);
}

test "registry: siblings each keep their own name, and a grandchild sees all three registries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var base = try frozenBaseWithAddAndTwice(alloc);

    var goblin = try Registry.initChild(alloc, &base);
    var slime = try Registry.initChild(alloc, &base);
    try goblin.registerOperation(alloc, "attack", testOperation("Goblin attack."));
    try slime.registerOperation(alloc, "attack", testOperation("Slime attack."));
    try std.testing.expectEqualStrings("Goblin attack.", goblin.getOperation("attack").?.description);
    try std.testing.expectEqualStrings("Slime attack.", slime.getOperation("attack").?.description);

    goblin.freeze();
    var chief = try Registry.initChild(alloc, &goblin);
    try chief.registerOperation(alloc, "rally", testOperation("Only the chief has it."));
    try std.testing.expect(chief.getOperation("add") != null);
    try std.testing.expect(chief.getMacro("twice") != null);
    try std.testing.expectEqualStrings("Goblin attack.", chief.getOperation("attack").?.description);
    try std.testing.expect(goblin.getOperation("rally") == null);
}

test "registry: a name from a parent or any registry above it can't be taken, and the refused name is recorded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var base = try frozenBaseWithAddAndTwice(alloc);
    var child = try Registry.initChild(alloc, &base);

    try std.testing.expectError(error.OperationAlreadyDefined, child.registerOperation(alloc, "add", testOperation("A second add.")));
    try std.testing.expectEqualStrings("add", child.refused_name.?);
    try std.testing.expectError(error.NameIsMacro, child.registerOperation(alloc, "twice", testOperation("An op named twice.")));
    try std.testing.expectEqualStrings("twice", child.refused_name.?);
    try std.testing.expectError(error.NameIsOperation, child.registerMacro("add", try makeTestMacro(alloc, "add", &.{})));
    try std.testing.expectError(error.MacroAlreadyDefined, child.registerMacro("twice", try makeTestMacro(alloc, "twice", &.{})));

    child.freeze();
    var grandchild = try Registry.initChild(alloc, &child);
    try std.testing.expectError(error.OperationAlreadyDefined, grandchild.registerOperation(alloc, "add", testOperation("A third add.")));
    try std.testing.expectEqualStrings("Test op: add two integers.", grandchild.getOperation("add").?.description);
}

test "registry: a frozen registry takes no new names, and only a frozen one can have children" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var registry = try registryWithAddOp(alloc);
    try std.testing.expectError(error.ParentNotFrozen, Registry.initChild(alloc, &registry));

    registry.freeze();
    try std.testing.expectError(error.RegistryFrozen, registry.registerOperation(alloc, "late", testOperation("Too late.")));
    try std.testing.expectEqual(@as(?[]const u8, null), registry.refused_name);
    try std.testing.expectError(error.RegistryFrozen, registry.registerMacro("late", try makeTestMacro(alloc, "late", &.{})));
    const group = [_]Macro{(try makeTestMacro(alloc, "late", &.{})).*};
    try std.testing.expectError(error.RegistryFrozen, registry.registerMacros(alloc, &group));
    try std.testing.expect(registry.resolveId("late") == null);

    _ = try Registry.initChild(alloc, &registry);
}

test "registry: a refused macro group leaves a frozen registry's remembered lookups alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    _ = try registry.resolution.enter(42, 1);
    registry.resolution.unpin(42);
    registry.freeze();

    const group = [_]Macro{(try makeTestMacro(alloc, "late", &.{})).*};
    try std.testing.expectError(error.RegistryFrozen, registry.registerMacros(alloc, &group));
    try std.testing.expectEqual(@as(u32, 1), registry.resolution.map.count());
}

test "registry: listing a child gives every name up the chain exactly once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var base = try frozenBaseWithAddAndTwice(alloc);

    var child = try Registry.initChild(alloc, &base);
    try child.registerOperation(alloc, "attack", testOperation("Only the child has it."));
    try child.registerMacro("volley", try makeTestMacro(alloc, "volley", &.{}));

    try std.testing.expectEqual(@as(usize, 2), child.operationCount());
    try std.testing.expectEqual(@as(usize, 2), child.macroCount());
    try expectListed(alloc, child.operationIterator(), &.{ "add", "attack" });
    try expectListed(alloc, child.macroIterator(), &.{ "twice", "volley" });

    const empty = try Registry.initChild(alloc, &base);
    try expectListed(alloc, empty.operationIterator(), &.{"add"});
    try expectListed(alloc, base.operationIterator(), &.{"add"});
}

/// `iterator` is an `OperationIterator` or a `MacroIterator`.
fn expectListed(alloc: Allocator, iterator: anytype, expected: []const []const u8) !void {
    var entries = iterator;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    while (entries.next()) |entry| {
        const result = try seen.getOrPut(alloc, entry.key_ptr.*);
        try std.testing.expect(!result.found_existing);
    }
    try std.testing.expectEqual(expected.len, seen.count());
    for (expected) |name| try std.testing.expect(seen.contains(name));
}

test "registry: freeing a child leaves its parent whole" {
    const allocator = std.testing.allocator;
    var base = Registry.init(allocator);
    defer base.deinit(allocator);
    try base.registerOperation(allocator, "add", testOperation("The base's add."));
    base.freeze();

    var child = try Registry.initChild(allocator, &base);
    try child.registerOperation(allocator, "attack", testOperation("The child's attack."));
    child.deinit(allocator);

    try std.testing.expectEqualStrings("The base's add.", base.getOperation("add").?.description);
    try std.testing.expectEqual(@as(usize, 1), base.operationCount());
}

test "registry: registerMacros registers a whole group, or none of it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var registry = try registryWithAddOp(alloc);

    const earlier = try makeTestMacro(alloc, "taken", &.{});
    try registry.registerMacro("taken", earlier);

    const fresh = (try makeTestMacro(alloc, "fresh", &.{})).*;
    const taken = (try makeTestMacro(alloc, "taken", &.{})).*;
    const add = (try makeTestMacro(alloc, "add", &.{})).*;
    const repeat = (try makeTestMacro(alloc, "repeat", &.{})).*;
    const group = [_]Macro{ fresh, taken, add, repeat, repeat };

    switch (try registry.registerMacros(std.testing.allocator, &group)) {
        .refused => |refusals| {
            defer std.testing.allocator.free(refusals);
            try std.testing.expectEqual(@as(usize, 3), refusals.len);
            try std.testing.expectEqual(MacroRefusal.Reason.name_already_defined, refusals[0].reason);
            try std.testing.expectEqualStrings("taken", refusals[0].macro.id);
            try std.testing.expectEqual(MacroRefusal.Reason.name_is_operation, refusals[1].reason);
            try std.testing.expectEqual(MacroRefusal.Reason.name_already_defined, refusals[2].reason);
            try std.testing.expectEqual(&group[4], refusals[2].macro);
        },
        .registered => return error.TestUnexpectedResult,
    }
    try std.testing.expect(registry.getMacro("fresh") == null);
    try std.testing.expect(registry.getMacro("repeat") == null);
    try std.testing.expectEqual(@as(?*const Macro, earlier), registry.getMacro("taken"));

    const fine = [_]Macro{ fresh, repeat };
    try std.testing.expectEqual(MacroGroupResult.registered, try registry.registerMacros(std.testing.allocator, &fine));
    try std.testing.expect(registry.getMacro("fresh") != null);
    try std.testing.expect(registry.getMacro("repeat") != null);
}

test "macro with value parameters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    try registry.registerOperation(alloc, TEST_ADD_ID, Operation.fromFn(testAddOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "a" }, Param{ .name = "b" } }, .returns = .int },
        .description = "Test op: add two integers.",
    }));

    const params = [_]MacroParameter{
        .{ .id = "x", .param_type = .value },
    };

    const add_id = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "add" });
    const x_id = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "x" });
    const x_ref = try makeScopeThunk(alloc, Position.synthetic, x_id);
    const one = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 1 });

    const macro = try alloc.create(Macro);
    macro.* = .{
        .id = "add-one",
        .text = "add-one x | add :x 1 ;",
        .parameters = &params,
        .body = .{ .name = add_id, .args = try alloc.dupe(*const Thunk, &.{ x_ref, one }) },
        .body_position = Position.synthetic,
        .id_position = Position.synthetic,
    };
    try registry.registerMacro("add-one", macro);

    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const call_id = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "add-one" });
    const five = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 5 });
    const call_thunk = try makeExpression(alloc, Position.synthetic, call_id, &.{five});

    const result = try call_thunk.proc(&env, &scope);
    try std.testing.expectEqual(@as(i64, 6), result.?.int);
}

test "macro with deferred parameter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    try registry.registerOperation(alloc, "passthrough", Operation.fromFn(testPassthroughOp, .{
        .signature = .{ .params = comptime &.{Param{ .name = "x" }}, .returns = .any },
        .description = "Test op: return its argument unchanged.",
    }));

    const params = [_]MacroParameter{
        .{ .id = "thunk", .param_type = .deferred },
    };

    const identity_id = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "passthrough" });
    const thunk_id = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "thunk" });
    const thunk_ref = try makeScopeThunk(alloc, Position.synthetic, thunk_id);

    const macro = try alloc.create(Macro);
    macro.* = .{
        .id = "run-deferred",
        .text = "run-deferred ~thunk | passthrough :thunk ;",
        .parameters = &params,
        .body = .{ .name = identity_id, .args = try alloc.dupe(*const Thunk, &.{thunk_ref}) },
        .body_position = Position.synthetic,
        .id_position = Position.synthetic,
    };
    try registry.registerMacro("run-deferred", macro);

    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const call_id = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "run-deferred" });
    const forty_two = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 42 });
    const call_thunk = try makeExpression(alloc, Position.synthetic, call_id, &.{forty_two});

    const result = try call_thunk.proc(&env, &scope);
    try std.testing.expectEqual(@as(i64, 42), result.?.int);
}

fn testPassthroughOp(args: Args) ExecError!?Value {
    return args.at(0).get();
}

test "macro arity mismatch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    const params = [_]MacroParameter{
        .{ .id = "x", .param_type = .value },
        .{ .id = "y", .param_type = .value },
    };
    const dummy_id = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "proc" });
    const macro = try alloc.create(Macro);
    macro.* = .{
        .id = "needs-two",
        .text = "needs-two x y | proc ;",
        .parameters = &params,
        .body = .{ .name = dummy_id, .args = &.{} },
        .body_position = Position.synthetic,
        .id_position = Position.synthetic,
    };
    try registry.registerMacro("needs-two", macro);

    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const call_id = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "needs-two" });
    const one = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 1 });
    const call_thunk = try makeExpression(alloc, Position.synthetic, call_id, &.{one});

    const result = call_thunk.proc(&env, &scope);
    try std.testing.expectError(error.RuntimeError, result);
}

test "args validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    var env = Env{ .registry = &registry, .allocator = alloc };
    const scope = Scope.EMPTY;

    const thunk_a = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 10 });
    const thunk_b = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 20 });
    const items = try alloc.alloc(*const Thunk, 2);
    items[0] = thunk_a;
    items[1] = thunk_b;

    const args = Args{ .items = items, .env = &env, .scope = &scope };

    try std.testing.expectEqual(@as(usize, 2), args.count());
    try std.testing.expectEqual(@as(i64, 10), try args.at(0).resolveInt("test-op"));
    try std.testing.expectEqual(@as(i64, 20), try args.at(1).resolveInt("test-op"));

    try std.testing.expectError(error.RuntimeError, args.single("test-op"));
    try std.testing.expectEqualStrings("'test-op' expects 1 argument, got 2", env.runtime_error.?.message);
}

test "scope entry closure captures scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    try registry.registerOperation(alloc, TEST_ADD_ID, Operation.fromFn(testAddOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "a" }, Param{ .name = "b" } }, .returns = .int },
        .description = "Test op: add two integers.",
    }));

    var env = Env{ .registry = &registry, .allocator = alloc };

    const y_value = try makeValueLiteral(alloc, Position.synthetic, .{ .int = 10 });
    const inner_scope = try alloc.create(Scope);
    inner_scope.* = .{};
    const empty_scope = try alloc.create(Scope);
    empty_scope.* = Scope.EMPTY;
    (try inner_scope.getOrPut(alloc, "y")).* = .{ .closure = .{ .thunk = y_value, .scope = empty_scope, .caller = &Caller.top_level } };

    const y_id = try makeValueLiteral(alloc, Position.synthetic, .{ .string = "y" });
    const y_ref = try makeScopeThunk(alloc, Position.synthetic, y_id);

    var outer_scope = Scope{};
    (try outer_scope.getOrPut(alloc, "my-val")).* = .{ .closure = .{ .thunk = y_ref, .scope = inner_scope, .caller = &Caller.top_level } };

    const entry = outer_scope.get("my-val").?;
    const result = try entry.run(&env);
    try std.testing.expectEqual(@as(i64, 10), result.?.int);
}

test "a step that can't be recorded marks the steps incomplete instead of vanishing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = Registry.init(arena.allocator());

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var env = Env{ .registry = &registry, .allocator = failing.allocator() };

    try std.testing.expectEqual(error.RuntimeError, env.fail(.internal, "boom"));
    env.leaveText(null, null);
    try std.testing.expect(env.runtime_error.?.steps_incomplete);
    try std.testing.expectEqual(@as(usize, 0), env.runtime_error.?.steps.len);
}
