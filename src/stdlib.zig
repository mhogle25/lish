//! lish's standard library of macros, shipped as one bundled macro file. It's an
//! optional fragment, like `random`: an environment has it only if it registers it.

const std = @import("std");
const exec = @import("exec.zig");
const process = @import("process.zig");

const Registry = exec.Registry;
const Allocator = std.mem.Allocator;

pub const SOURCE = @embedFile("stdlib" ++ process.MACRO_EXTENSION);

pub fn register(registry: *Registry, _: Allocator) exec.RegisterOperationError!void {
    try process.loadMacroBundle(registry, SOURCE);
}

test "stdlib: registers its macros into an empty registry, and nothing else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var registry = Registry.init(allocator);
    try register(&registry, allocator);
    try std.testing.expect(registry.getMacro("square") != null);
    try std.testing.expect(registry.getMacro("clamp01") != null);
    try std.testing.expectEqual(@as(usize, 0), registry.operationCount());
}

const builtins = @import("builtins.zig");
const random = @import("random.zig");
const session_mod = @import("session.zig");

test "stdlib: registers alongside every built-in op and the random ops with no clash" {
    var refused_name: ?[]const u8 = null;
    var session = try session_mod.Session.init(std.testing.allocator, .{
        .io = std.testing.io,
        .registry = .{ .build = &.{ &builtins.registerAll, &random.registerAll, &register } },
        .refused_name = &refused_name,
    });
    defer session.deinit();

    try std.testing.expectEqual(@as(?[]const u8, null), refused_name);
}

test "stdlib: a frozen registry refuses it, and a child of one runs its macros" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var base = Registry.init(allocator);
    try builtins.registerAll(&base, allocator);
    try register(&base, allocator);
    base.freeze();
    try std.testing.expectError(error.RegistryFrozen, register(&base, allocator));

    var child = try Registry.initChild(allocator, &base);
    var session = try session_mod.Session.init(std.testing.allocator, .{ .io = std.testing.io, .registry = .{ .use = &child } });
    defer session.deinit();
    switch (try session.execute("clamp01 2")) {
        .ok => |value| try std.testing.expectEqual(@as(i64, 1), (value orelse return error.TestExpectedValue).int),
        .validation_err, .runtime_err => return error.TestUnexpectedResult,
    }
}
