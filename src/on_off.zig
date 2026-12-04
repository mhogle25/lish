//! The macros `on` and `off`, so a config file can say `(highlight $off)`. An optional
//! fragment, like `stdlib`: scripts use `$some` and `$none`, so only config contexts add it.

const std = @import("std");
const exec = @import("exec.zig");
const process = @import("process.zig");

const Registry = exec.Registry;
const Allocator = std.mem.Allocator;

pub const SOURCE =
    \\on | some ;
    \\off | none ;
;

pub fn register(registry: *Registry, _: Allocator) exec.RegisterOperationError!void {
    try process.loadMacroBundle(registry, SOURCE);
}

const builtins = @import("builtins.zig");
const stdlib = @import("stdlib.zig");

test "on_off: $on gives some and $off gives none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var registry = Registry.init(allocator);
    try builtins.registerAll(&registry, allocator);
    try register(&registry, allocator);
    var env = exec.Env{ .registry = &registry, .allocator = allocator };

    const items = switch (try process.processRaw(&env, "list $on $off", null)) {
        .ok => |value| (value orelse return error.TestExpectedValue).list,
        .validation_err, .runtime_err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expect(items[0] != null);
    try std.testing.expect(items[1] == null);
}

test "on_off: registers only its two macros, with no clash with every built-in op and the stdlib" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var registry = Registry.init(allocator);
    try register(&registry, allocator);
    try std.testing.expectEqual(@as(usize, 0), registry.operationCount());
    try std.testing.expectEqual(@as(usize, 2), registry.macroCount());

    try builtins.registerAll(&registry, allocator);
    try stdlib.register(&registry, allocator);
}
