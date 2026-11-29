//! lish's standard library of macros, shipped as one bundled macro file. It's an
//! optional fragment, like `random`: an environment has it only if it registers it.

const std = @import("std");
const exec = @import("exec.zig");
const process = @import("process.zig");

const Registry = exec.Registry;
const Allocator = std.mem.Allocator;

pub const SOURCE = @embedFile("stdlib" ++ process.MACRO_EXTENSION);

pub fn register(registry: *Registry, _: Allocator) Allocator.Error!void {
    try process.loadMacroBundle(registry, SOURCE);
}

test "stdlib: registers its macros into an empty registry, and nothing else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var registry = Registry.init(alloc);
    try register(&registry, alloc);
    try std.testing.expect(registry.getMacro("square") != null);
    try std.testing.expect(registry.getMacro("clamp01") != null);
    try std.testing.expectEqual(@as(usize, 0), registry.operations.count());
}
