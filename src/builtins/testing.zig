const std = @import("std");
const exec = @import("../exec.zig");
const val = @import("../value.zig");
const parser = @import("../parser.zig");
const validation = @import("../validation.zig");
const builtins = @import("../builtins.zig");
const stdlib = @import("../stdlib.zig");

const Value = val.Value;
const ExecError = exec.ExecError;
const Registry = exec.Registry;
const Allocator = std.mem.Allocator;

pub fn makeTestEnv(alloc: Allocator, registry: *Registry) exec.Env {
    return .{ .registry = registry, .allocator = alloc };
}

pub fn evalWithBuiltins(alloc: Allocator, source: []const u8) ExecError!?Value {
    var registry = Registry.init(alloc);
    builtins.registerAll(&registry, alloc) catch return error.OutOfMemory;

    var env = makeTestEnv(alloc, &registry);

    const ast_root = try parser.parse(alloc, source);
    const result = try validation.validate(alloc, ast_root);

    return switch (result) {
        .ok => |unit| try runUnit(&env, unit),
        .err => error.RuntimeError,
    };
}

pub fn evalWithStdlib(alloc: Allocator, source: []const u8) ExecError!?Value {
    var registry = Registry.init(alloc);
    builtins.registerAll(&registry, alloc) catch return error.OutOfMemory;
    stdlib.register(&registry, alloc) catch return error.OutOfMemory;

    var env = makeTestEnv(alloc, &registry);

    const ast_root = try parser.parse(alloc, source);
    const result = try validation.validate(alloc, ast_root);

    return switch (result) {
        .ok => |unit| try runUnit(&env, unit),
        .err => error.RuntimeError,
    };
}

pub fn runtimeErrorMessage(alloc: Allocator, source: []const u8) ![]const u8 {
    var registry = Registry.init(alloc);
    try builtins.registerAll(&registry, alloc);
    var env = makeTestEnv(alloc, &registry);

    const ast_root = try parser.parse(alloc, source);
    const unit = switch (try validation.validate(alloc, ast_root)) {
        .ok => |unit| unit,
        .err => return error.TestUnexpectedResult,
    };
    _ = runUnit(&env, unit) catch |err| switch (err) {
        error.RuntimeError => return (env.runtime_error orelse return error.TestUnexpectedResult).message,
        else => return err,
    };
    return error.TestUnexpectedResult;
}

fn runUnit(env: *exec.Env, unit: exec.Unit) ExecError!?Value {
    const frame = try env.enterUnit(unit.unit_id, unit.site_count);
    defer env.exitUnit(frame);
    return unit.root.proc(env, &exec.Scope.EMPTY);
}
