const std = @import("std");
const exec = @import("exec.zig");

const Registry = exec.Registry;
const Allocator = std.mem.Allocator;

// Sub-module imports

pub const constants = @import("builtins/constants.zig");
pub const arithmetic = @import("builtins/arithmetic.zig");
pub const comparison = @import("builtins/comparison.zig");
pub const logic = @import("builtins/logic.zig");
pub const control = @import("builtins/control.zig");
pub const strings = @import("builtins/strings.zig");
pub const lists = @import("builtins/lists.zig");
pub const higher_order = @import("builtins/higher_order.zig");
pub const meta = @import("builtins/meta.zig");
pub const math = @import("builtins/math.zig");
pub const types = @import("builtins/types.zig");
pub const sequencing = @import("builtins/sequencing.zig");
pub const binding = @import("builtins/binding.zig");
pub const output = @import("builtins/output.zig");

// Registration

const RegisterFn = *const fn (*Registry, Allocator) exec.RegisterOperationError!void;

/// Registration order only (each `register` names its category); `output` is left out because it has side effects.
const core_groups = [_]RegisterFn{
    constants.register,
    arithmetic.register,
    comparison.register,
    logic.register,
    control.register,
    strings.register,
    lists.register,
    higher_order.register,
    meta.register,
    math.register,
    types.register,
    sequencing.register,
    binding.register,
};

pub fn registerAll(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    try registerCore(registry, allocator);
    try registerOutput(registry, allocator);
}

pub fn registerCore(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    for (core_groups) |register| try register(registry, allocator);
}

pub fn registerOutput(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    try output.register(registry, allocator);
}

test {
    _ = constants;
    _ = arithmetic;
    _ = comparison;
    _ = logic;
    _ = control;
    _ = strings;
    _ = lists;
    _ = higher_order;
    _ = meta;
    _ = math;
    _ = types;
    _ = sequencing;
    _ = binding;
    _ = output;
}

const stdlib = @import("stdlib.zig");
const session_mod = @import("session.zig");

test "builtins: registerCore and registerAll register operations and no stdlib macros" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var core = Registry.init(allocator);
    try registerCore(&core, allocator);
    try std.testing.expect(core.getOperation("+") != null);
    try std.testing.expect(core.getOperation("say") == null);
    try std.testing.expectEqual(@as(usize, 0), core.macroCount());

    var all = Registry.init(allocator);
    try registerAll(&all, allocator);
    try std.testing.expect(all.getOperation("say") != null);
    try std.testing.expectEqual(@as(usize, 0), all.macroCount());

    try stdlib.register(&all, allocator);
    try std.testing.expect(all.getMacro("clamp") != null);
}

test "builtins: one public group works as a session's only fragment" {
    var session = try session_mod.Session.init(std.testing.allocator, .{
        .io = std.testing.io,
        .registry = .{ .build = &.{&arithmetic.register} },
    });
    defer session.deinit();

    switch (try session.execute("+ 1 2")) {
        .ok => |value| try std.testing.expectEqual(@as(i64, 3), value.?.int),
        .validation_err, .runtime_err => return error.TestUnexpectedResult,
    }
    switch (try session.execute("concat \"a\" \"b\"")) {
        .runtime_err => |problem| try std.testing.expectEqual(exec.ErrorCategory.unknown_op, problem.category),
        .ok, .validation_err => return error.TestUnexpectedResult,
    }
}

const process = @import("process.zig");
const random = @import("random.zig");

const ArgumentRange = struct {
    fewest: usize,
    /// null when the op takes any number of arguments.
    most: ?usize,
};

fn argumentRange(signature: exec.Signature) ArgumentRange {
    var range: ArgumentRange = .{ .fewest = 0, .most = if (signature.binding_pairs) null else 0 };
    for (signature.params) |param| switch (param.arity) {
        .single => {
            range.fewest += 1;
            if (range.most) |most| range.most = most + 1;
        },
        .optional => if (range.most) |most| {
            range.most = most + 1;
        },
        .variadic => range.most = null,
    };
    return range;
}

fn callWith(memory: Allocator, name: []const u8, count: usize, argument: []const u8) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(memory);
    try text.writer.writeAll(name);
    for (0..count) |_| try text.writer.print(" {s}", .{argument});
    return text.written();
}

/// Problems with an op's own arguments; other errors (a panic's text, fuel running out) needn't name the op.
const ARGUMENT_PROBLEMS = [_]exec.ErrorCategory{ .arity_mismatch, .type_mismatch, .invalid_argument, .out_of_space };

test "builtins: every op's argument errors name the op it was registered under" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var registry = Registry.init(allocator);
    try registerAll(&registry, allocator);
    try random.registerAll(&registry, allocator);
    var env = exec.Env{ .registry = &registry, .allocator = allocator, .io = std.testing.io, .bounds = .{ .max_list_length = 10_000 } };

    var never_failed: std.ArrayList([]const u8) = .empty;
    var operations = registry.operationIterator();
    while (operations.next()) |entry| {
        const name = entry.key_ptr.*;
        const range = argumentRange(entry.value_ptr.signature);

        var calls: std.ArrayList([]const u8) = .empty;
        if (range.most) |most| {
            try calls.append(allocator, try callWith(allocator, name, most + 1, "(+ 0 1)"));
        } else if (range.fewest > 0) {
            try calls.append(allocator, try callWith(allocator, name, range.fewest - 1, "(+ 0 1)"));
        }
        const fitting = @max(range.fewest, 1);
        const fits = if (range.most) |most| fitting <= most else true;
        if (fits) for ([_][]const u8{ "(+ 0 1)", "(list)", "(none)" }) |argument| {
            try calls.append(allocator, try callWith(allocator, name, fitting, argument));
        };

        var failed = false;
        for (calls.items) |call| {
            env.runtime_error = null;
            env.call_depth = 0;
            env.fuel_remaining = 10_000;
            switch (try process.processRaw(&env, call, null)) {
                .runtime_err => |problem| {
                    failed = true;
                    if (std.mem.indexOfScalar(exec.ErrorCategory, &ARGUMENT_PROBLEMS, problem.category) == null) continue;
                    const quoted = try std.fmt.allocPrint(allocator, "'{s}'", .{name});
                    if (std.mem.indexOf(u8, problem.message, quoted) == null) {
                        std.debug.print("'{s}' failed without naming itself: {s}\n", .{ call, problem.message });
                        return error.TestErrorDoesNotNameItsOp;
                    }
                },
                .ok => {},
                .validation_err => return error.TestUnexpectedResult,
            }
        }
        if (!failed) try never_failed.append(allocator, name);
    }

    const accepts_anything = [_][]const u8{ "error", "flat", "flatten", "list", "proc", "say" };
    std.mem.sort([]const u8, never_failed.items, {}, nameLessThan);
    try std.testing.expectEqual(accepts_anything.len, never_failed.items.len);
    for (accepts_anything, never_failed.items) |expected, found| try std.testing.expectEqualStrings(expected, found);
}

fn nameLessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn expectFuelRunsOut(env: *exec.Env, call: []const u8, fuel: usize) !void {
    env.runtime_error = null;
    env.call_depth = 0;
    env.fuel_remaining = fuel;
    switch (try process.processRaw(env, call, null)) {
        .runtime_err => |problem| {
            if (problem.category != .fuel_exhausted) std.debug.print("'{s}' failed differently: {s}\n", .{ call, problem.message });
            try std.testing.expectEqual(exec.ErrorCategory.fuel_exhausted, problem.category);
        },
        .ok, .validation_err => {
            std.debug.print("'{s}' finished within {d} fuel\n", .{ call, fuel });
            return error.TestFuelDidNotRunOut;
        },
    }
}

test "builtins: every turn of a built-in loop spends fuel, even when its body is a plain value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var registry = Registry.init(allocator);
    try registerAll(&registry, allocator);
    var env = exec.Env{ .registry = &registry, .allocator = allocator };

    const plain_bodies = [_][]const u8{
        "while 1 1",                     "loop 1000 1",               "loop i 1000 1",
        "map x (range 1 1000) 1",        "for x (range 1 1000) 1",    "filter x (range 1 1000) 1",
        "reduce a 0 x (range 1 1000) 1", "fold a 0 i 1000 1",         "all x (range 1 1000) 1",
        "count x (range 1 1000) 1",      "sortby x (range 1 1000) 1", "sortwith a b (range 1 1000) 1",
        "fillby 1000 1",                 "fillby i 1000 1",
    };
    for (plain_bodies) |call| try expectFuelRunsOut(&env, call, 500);

    // Their bodies must be false to keep looping, and $none is itself a call: 1,000 turns
    // fit in 1,500 fuel only if the turns themselves are free.
    for ([_][]const u8{ "any x (range 1 1000) $none", "findby x (range 1 1000) $none" }) |call| try expectFuelRunsOut(&env, call, 1500);
}
