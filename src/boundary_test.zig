// Pressure tests: feed boundary values to every numeric/collection/random op.
// A safety-check trap (overflow, OOB, bad @intCast) aborts the test binary, so an
// input that traps fails the suite -- reaching the end of a sweep is the assertion.

const std = @import("std");
const exec = @import("exec.zig");
const val = @import("value.zig");
const parser = @import("parser.zig");
const validation = @import("validation.zig");
const builtins = @import("builtins.zig");
const random = @import("random.zig");

const Value = val.Value;

const MAX = "9223372036854775807"; // i64 max
const NEAR_MAX = "9223372036854775806"; // i64 max - 1
const MIN = "-9223372036854775808"; // i64 min
const NEAR_MIN = "-9223372036854775806"; // i64 min + 2

const Options = struct {
    with_random: bool = false,
    max_list_length: ?usize = null,
};

fn evaluate(allocator: std.mem.Allocator, io: ?std.Io, options: Options, source: []const u8) exec.ExecutionError!?Value {
    var failure: ?exec.ErrorCategory = null;
    return evaluateNoting(allocator, io, options, source, &failure);
}

/// Runs `source`, leaving a runtime error's category in `failure`.
fn evaluateNoting(allocator: std.mem.Allocator, io: ?std.Io, options: Options, source: []const u8, failure: *?exec.ErrorCategory) exec.ExecutionError!?Value {
    var registry = exec.Registry.init(allocator);
    builtins.registerAll(&registry, allocator) catch return error.OutOfMemory;
    if (options.with_random) random.registerAll(&registry, allocator) catch return error.OutOfMemory;

    var env = exec.Env{ .registry = &registry, .allocator = allocator, .io = io };
    env.bounds.max_list_length = options.max_list_length;
    defer failure.* = if (env.runtime_error) |problem| problem.category else null;

    const ast_root = try parser.parse(allocator, source);
    const result = try validation.validate(allocator, ast_root);
    return switch (result) {
        .ok => |unit| runUnit(&env, unit),
        .err => error.RuntimeError,
    };
}

fn runUnit(env: *exec.Env, unit: exec.Unit) !?Value {
    const frame = try env.enterUnit(unit.unit_id, unit.site_count);
    defer env.exitUnit(frame);
    return unit.root.run(env, &exec.Scope.EMPTY);
}

fn sweepNoTrap(allocator: std.mem.Allocator, io: ?std.Io, options: Options, cases: []const []const u8) !void {
    for (cases) |source| {
        var failure: ?exec.ErrorCategory = null;
        _ = evaluateNoting(allocator, io, options, source, &failure) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        };

        const reason = switch (failure orelse continue) {
            .unknown_op => "runs no op",
            .type_mismatch => "gives an op a value of the wrong type",
            else => continue,
        };
        std.debug.print("this sweep line {s}, so it tests nothing: {s}\n", .{ reason, source });
        return error.TestUnexpectedResult;
    }
}

test "boundary sweep: arithmetic never traps at the i64 extremes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try sweepNoTrap(arena.allocator(), null, .{}, &.{
        "+ " ++ MAX ++ " " ++ MAX,
        "- " ++ MIN ++ " " ++ MAX,
        "* " ++ MIN ++ " " ++ MIN,
        "* " ++ MAX ++ " " ++ MIN,
        "** " ++ MAX ++ " " ++ MAX,
        "** " ++ MIN ++ " 3",
        "** -10 19",
        "/ " ++ MIN ++ " -1",
        "% " ++ MIN ++ " -1",
        "/ 5 0",
        "% 5 0",
        "abs " ++ MIN,
        "- 0 " ++ MIN, // negate(minInt)
        "+% " ++ MAX ++ " 1",
        "-% " ++ MIN ++ " 1",
        "*% " ++ MAX ++ " " ++ MAX,
        "**% 2 64",
        "+? " ++ MAX ++ " 1",
        "-? " ++ MIN ++ " 1",
        "*? " ++ MAX ++ " " ++ MAX,
        "**? " ++ MAX ++ " " ++ MAX,
    });
}

test "boundary sweep: math and comparison ops never trap at the extremes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try sweepNoTrap(arena.allocator(), null, .{}, &.{
        "even " ++ MIN,
        "odd " ++ MAX,
        "min " ++ MIN ++ " " ++ MAX,
        "max " ++ MIN ++ " " ++ MAX,
        "compare " ++ MIN ++ " " ++ MAX,
        "sqrt -1",
        "log 0",
        "e** 1000.0",
        "int " ++ MAX,
        "float " ++ MIN,
    });
}

test "boundary sweep: shifts and bitwise never trap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try sweepNoTrap(arena.allocator(), null, .{}, &.{
        "<< 1 " ++ MAX,
        "<< 1 " ++ MIN,
        ">> " ++ MAX ++ " 1",
        "<< " ++ MIN ++ " 1",
        "<< 1 -1",
        ">> 1 " ++ MIN,
        "& " ++ MIN ++ " " ++ MAX,
        "| " ++ MIN ++ " " ++ MAX,
        "^ " ++ MIN ++ " " ++ MAX,
        "~ " ++ MIN,
    });
}

test "boundary sweep: float-to-int coercion never traps on inf/nan/huge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try sweepNoTrap(arena.allocator(), null, .{}, &.{
        "int (/ 1.0 0.0)",
        "int (/ -1.0 0.0)",
        "int (/ 0.0 0.0)",
        "floor (/ 1.0 0.0)",
        "ceil (/ -1.0 0.0)",
        "round (/ 0.0 0.0)",
        "int (** 10.0 300)",
        "int (- 0.0 (** 10.0 300))",
        "** 2.0 100000",
    });
}

test "boundary sweep: collection ops never trap on extreme indices or empties" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try sweepNoTrap(arena.allocator(), null, .{}, &.{
        "at " ++ MAX ++ " [1 2 3]",
        "at " ++ MIN ++ " [1 2 3]",
        "at -1 [1 2 3]",
        "at " ++ MAX ++ " \"abc\"",
        "at -1 \"abc\"",
        "take " ++ MAX ++ " [1 2 3]",
        "take 0 [1 2 3]",
        "drop " ++ MAX ++ " [1 2 3]",
        "drop 0 [1 2 3]",
        "slice 0 " ++ MAX ++ " [1 2 3]",
        "slice 0 " ++ MAX ++ " \"abc\"",
        "first []",
        "last []",
        "rest []",
        "first \"\"",
        "last \"\"",
        "reverse []",
        "flatten []",
        "zip [] []",
        "zip [1 2] [3]",
        "length []",
    });
}

test "boundary sweep: range/until reach the i64 bounds without trapping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try sweepNoTrap(arena.allocator(), null, .{}, &.{
        "range " ++ NEAR_MAX ++ " " ++ MAX,
        "range 0 5",
        "range 5 0",
        "until " ++ NEAR_MAX ++ " " ++ MAX,
        "until 0 5",
        "range " ++ NEAR_MIN ++ " " ++ MIN ++ " -1",
        "until " ++ NEAR_MIN ++ " " ++ MIN ++ " -1",
    });
}

test "boundary sweep: random ops never trap at the i64 extremes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    try sweepNoTrap(arena.allocator(), io, .{ .with_random = true }, &.{
        "? " ++ MIN ++ " " ++ MAX,
        "?< " ++ MIN ++ " " ++ MAX,
        "? " ++ MIN ++ " " ++ MIN,
        "? " ++ MAX ++ " " ++ MAX,
        "?< -1 " ++ MAX,
        "? 0 " ++ MAX,
        "?< 0 " ++ MAX,
        "?? 1",
    });
}

test "range reaches the i64 boundary and yields the endpoint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try evaluate(arena.allocator(), null, .{}, "range " ++ NEAR_MAX ++ " " ++ MAX);
    try std.testing.expectEqual(@as(usize, 2), result.?.list.len);
    try std.testing.expectEqual(std.math.maxInt(i64), result.?.list[1].?.int);
}

test "an enormous range errors under a list-length bound instead of hanging" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.RuntimeError, evaluate(arena.allocator(), null, .{ .max_list_length = 1000 }, "range 0 " ++ MAX));
}

test "random over the full i64 range returns an in-range value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    for (0..200) |_| {
        const result = try evaluate(arena.allocator(), io, .{ .with_random = true }, "? " ++ MIN ++ " " ++ MAX);
        try std.testing.expect(result.? == .int);
    }
}
