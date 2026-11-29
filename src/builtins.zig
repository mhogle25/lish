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

/// Pure operation groups, in registration order. Each `register` names its own
/// category (via `registry.group`); this list only fixes ordering. Excludes
/// `output` (side-effecting).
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
    const alloc = arena.allocator();

    var core = Registry.init(alloc);
    try registerCore(&core, alloc);
    try std.testing.expect(core.getOperation("+") != null);
    try std.testing.expect(core.getOperation("say") == null);
    try std.testing.expectEqual(@as(usize, 0), core.macroCount());

    var all = Registry.init(alloc);
    try registerAll(&all, alloc);
    try std.testing.expect(all.getOperation("say") != null);
    try std.testing.expectEqual(@as(usize, 0), all.macroCount());

    try stdlib.register(&all, alloc);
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
