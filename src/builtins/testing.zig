const std = @import("std");
const exec = @import("../exec.zig");
const val = @import("../value.zig");
const parser = @import("../parser.zig");
const validation = @import("../validation.zig");
const builtins = @import("../builtins.zig");
const stdlib = @import("../stdlib.zig");

const Value = val.Value;
const ExecutionError = exec.ExecutionError;
const Registry = exec.Registry;
const Allocator = std.mem.Allocator;

pub fn makeTestEnv(allocator: Allocator, registry: *Registry) exec.Env {
    return .{ .registry = registry, .allocator = allocator };
}

pub fn evaluateWithBuiltins(allocator: Allocator, source: []const u8) ExecutionError!?Value {
    var registry = Registry.init(allocator);
    builtins.registerAll(&registry, allocator) catch return error.OutOfMemory;

    var env = makeTestEnv(allocator, &registry);

    const ast_root = try parser.parse(allocator, source);
    const result = try validation.validate(allocator, ast_root);

    return switch (result) {
        .ok => |unit| try runUnit(&env, unit),
        .err => error.RuntimeError,
    };
}

pub fn evaluateWithStdlib(allocator: Allocator, source: []const u8) ExecutionError!?Value {
    var registry = Registry.init(allocator);
    builtins.registerAll(&registry, allocator) catch return error.OutOfMemory;
    stdlib.register(&registry, allocator) catch return error.OutOfMemory;

    var env = makeTestEnv(allocator, &registry);

    const ast_root = try parser.parse(allocator, source);
    const result = try validation.validate(allocator, ast_root);

    return switch (result) {
        .ok => |unit| try runUnit(&env, unit),
        .err => error.RuntimeError,
    };
}

pub fn runtimeErrorMessage(allocator: Allocator, source: []const u8) ![]const u8 {
    var registry = Registry.init(allocator);
    try builtins.registerAll(&registry, allocator);
    var env = makeTestEnv(allocator, &registry);

    const ast_root = try parser.parse(allocator, source);
    const unit = switch (try validation.validate(allocator, ast_root)) {
        .ok => |unit| unit,
        .err => return error.TestUnexpectedResult,
    };
    _ = runUnit(&env, unit) catch |err| switch (err) {
        error.RuntimeError => return (env.runtime_error orelse return error.TestUnexpectedResult).message,
        else => return err,
    };
    return error.TestUnexpectedResult;
}

fn runUnit(env: *exec.Env, unit: exec.Unit) ExecutionError!?Value {
    const frame = try env.enterUnit(unit.unit_id, unit.site_count);
    defer env.exitUnit(frame);
    return unit.root.run(env, &exec.Scope.EMPTY);
}
