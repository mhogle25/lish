const std = @import("std");
const exec = @import("../exec.zig");
const val = @import("../value.zig");
const helpers = @import("helpers.zig");

const Value = val.Value;
const Number = val.Number;
const Args = exec.Args;
const ExecutionError = exec.ExecutionError;
const Registry = exec.Registry;
const Operation = exec.Operation;
const Param = exec.Param;
const Allocator = std.mem.Allocator;

const number_variadic = [_]Param{ .{ .name = "a", .type = .number }, .{ .name = "b", .type = .number, .arity = .variadic } };
const ab_variadic = [_]Param{ .{ .name = "a", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, .{ .name = "b", .type = .{ .one_of = .{ .members = &.{ .any, .none } } }, .arity = .variadic } };
const ab = [_]Param{ .{ .name = "a", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, .{ .name = "b", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } } };

const LESS_ID = "<";
const LESS_OR_EQUAL_ID = "<=";
const GREATER_ID = ">";
const GREATER_OR_EQUAL_ID = ">=";
const IS_ID = "is";
const ISNT_ID = "isnt";
const COMPARE_ID = "compare";

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const group = registry.group(allocator, "comparison");
    try group.register(LESS_ID, Operation.fromFn(lessThanOp, .{
        .signature = .{ .params = &number_variadic, .returns = .{ .one_of = .{ .members = &.{ .some, .none } } } },
        .description = "Returns $some when the arguments are strictly increasing, else $none.",
    }));

    try group.register(LESS_OR_EQUAL_ID, Operation.fromFn(lessThanOrEqualOp, .{
        .signature = .{ .params = &number_variadic, .returns = .{ .one_of = .{ .members = &.{ .some, .none } } } },
        .description = "Returns $some when the arguments are non-decreasing, else $none.",
    }));

    try group.register(GREATER_ID, Operation.fromFn(greaterThanOp, .{
        .signature = .{ .params = &number_variadic, .returns = .{ .one_of = .{ .members = &.{ .some, .none } } } },
        .description = "Returns $some when the arguments are strictly decreasing, else $none.",
    }));

    try group.register(GREATER_OR_EQUAL_ID, Operation.fromFn(greaterThanOrEqualOp, .{
        .signature = .{ .params = &number_variadic, .returns = .{ .one_of = .{ .members = &.{ .some, .none } } } },
        .description = "Returns $some when the arguments are non-increasing, else $none.",
    }));

    try group.register(IS_ID, Operation.fromFn(isOp, .{
        .signature = .{ .params = &ab_variadic, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Equality test; returns the first value when all arguments are equal, else $none.",
    }));

    try group.register(ISNT_ID, Operation.fromFn(isntOp, .{
        .signature = .{ .params = &ab, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Inequality test; returns the left value when the two differ, else $none.",
    }));

    try group.register(COMPARE_ID, Operation.fromFn(compareOp, .{
        .signature = .{ .params = comptime &.{ .{ .name = "a", .type = .{ .one_of = .{ .members = &.{ .number, .string } } } }, .{ .name = "b", .type = .{ .one_of = .{ .members = &.{ .number, .string } } } } }, .returns = .int },
        .description = "Three-way compare; returns -1, 0, or 1 ordering two numbers or strings.",
    }));
}

fn lessThanOp(args: Args) ExecutionError!?Value {
    return helpers.numericComparison(args, LESS_ID, compareLessThanInt, compareLessThanFloat);
}

fn compareLessThanInt(left: i64, right: i64) bool {
    return left < right;
}

fn compareLessThanFloat(left: f64, right: f64) bool {
    return left < right;
}

fn lessThanOrEqualOp(args: Args) ExecutionError!?Value {
    return helpers.numericComparison(args, LESS_OR_EQUAL_ID, compareLessThanOrEqualInt, compareLessThanOrEqualFloat);
}

fn compareLessThanOrEqualInt(left: i64, right: i64) bool {
    return left <= right;
}

fn compareLessThanOrEqualFloat(left: f64, right: f64) bool {
    return left <= right;
}

fn greaterThanOp(args: Args) ExecutionError!?Value {
    return helpers.numericComparison(args, GREATER_ID, compareGreaterThanInt, compareGreaterThanFloat);
}

fn compareGreaterThanInt(left: i64, right: i64) bool {
    return left > right;
}

fn compareGreaterThanFloat(left: f64, right: f64) bool {
    return left > right;
}

fn greaterThanOrEqualOp(args: Args) ExecutionError!?Value {
    return helpers.numericComparison(args, GREATER_OR_EQUAL_ID, compareGreaterThanOrEqualInt, compareGreaterThanOrEqualFloat);
}

fn compareGreaterThanOrEqualInt(left: i64, right: i64) bool {
    return left >= right;
}

fn compareGreaterThanOrEqualFloat(left: f64, right: f64) bool {
    return left >= right;
}

fn isOp(args: Args) ExecutionError!?Value {
    try args.expectMinCount(IS_ID, 2);
    const values = try args.getAll();
    const first = values[0];
    for (values[1..]) |other| {
        if (!try val.optionalEql(first, other, args.env.allocator)) return null;
    }
    return first orelse val.some();
}

fn isntOp(args: Args) ExecutionError!?Value {
    try args.expectCount(ISNT_ID, 2);
    const left = try args.at(0).get();
    const right = try args.at(1).get();

    if (try val.optionalEql(left, right, args.env.allocator)) return null;
    return left orelse val.some();
}

fn compareOp(args: Args) ExecutionError!?Value {
    try args.expectCount(COMPARE_ID, 2);
    const left = try args.at(0).resolve(COMPARE_ID);
    const right = try args.at(1).resolve(COMPARE_ID);

    if (Number.pairValues(left, right)) |both| return orderValue(both.order());

    if (left.asString()) |left_string| {
        if (right.asString()) |right_string| return orderValue(std.mem.order(u8, left_string, right_string));
    }

    return null;
}

fn orderValue(order: std.math.Order) Value {
    return .{ .int = switch (order) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    } };
}

const testing = @import("testing.zig");

test "comparison: less than" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const truthy = try testing.evaluateWithBuiltins(arena.allocator(), "< 1 2");
    try std.testing.expect(truthy != null);
    const falsy = try testing.evaluateWithBuiltins(arena.allocator(), "< 2 1");
    try std.testing.expect(falsy == null);
}

test "comparison: chained" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ascending = try testing.evaluateWithBuiltins(arena.allocator(), "< 1 2 3");
    try std.testing.expect(ascending != null);
    const not_ascending = try testing.evaluateWithBuiltins(arena.allocator(), "< 1 3 2");
    try std.testing.expect(not_ascending == null);
}

test "comparison: is and isnt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const equal = try testing.evaluateWithBuiltins(arena.allocator(), "is 5 5");
    try std.testing.expect(equal != null);
    const not_equal = try testing.evaluateWithBuiltins(arena.allocator(), "is 5 6");
    try std.testing.expect(not_equal == null);
    const different = try testing.evaluateWithBuiltins(arena.allocator(), "isnt 5 6");
    try std.testing.expect(different != null);
}

test "comparison: isnt returns left value when truthy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const left_int = try testing.evaluateWithBuiltins(arena.allocator(), "isnt 5 6");
    try std.testing.expectEqual(@as(i64, 5), left_int.?.int);
    const left_zero = try testing.evaluateWithBuiltins(arena.allocator(), "isnt 0 1");
    try std.testing.expectEqual(@as(i64, 0), left_zero.?.int);
    const equal = try testing.evaluateWithBuiltins(arena.allocator(), "isnt 5 5");
    try std.testing.expect(equal == null);
    const left_null = try testing.evaluateWithBuiltins(arena.allocator(), "isnt $none 5");
    try std.testing.expect(left_null != null);
}

test "comparison: compare" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const less = try testing.evaluateWithBuiltins(arena.allocator(), "compare 1 2");
    try std.testing.expectEqual(@as(i64, -1), less.?.int);
    const greater = try testing.evaluateWithBuiltins(arena.allocator(), "compare 2 1");
    try std.testing.expectEqual(@as(i64, 1), greater.?.int);
    const equal = try testing.evaluateWithBuiltins(arena.allocator(), "compare 5 5");
    try std.testing.expectEqual(@as(i64, 0), equal.?.int);
}

test "comparison: compare puts NaN after every other number, and two NaNs are equal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { source: []const u8, expected: i64 }{
        .{ .source = "compare (** -1 0.5) 1", .expected = 1 },
        .{ .source = "compare 1 (** -1 0.5)", .expected = -1 },
        .{ .source = "compare (** -1 0.5) (** -1 0.5)", .expected = 0 },
        .{ .source = "compare (** -1 0.5) (** 10.0 300)", .expected = 1 },
        .{ .source = "compare -5 (** -1 0.5)", .expected = -1 },
    };
    for (cases) |case| {
        const result = try testing.evaluateWithBuiltins(arena.allocator(), case.source);
        try std.testing.expectEqual(case.expected, result.?.int);
    }
}

test "comparison: compare mixes ints and floats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const less = try testing.evaluateWithBuiltins(arena.allocator(), "compare 1 1.5");
    try std.testing.expectEqual(@as(i64, -1), less.?.int);
    const greater = try testing.evaluateWithBuiltins(arena.allocator(), "compare 2.5 2");
    try std.testing.expectEqual(@as(i64, 1), greater.?.int);
    const equal = try testing.evaluateWithBuiltins(arena.allocator(), "compare 2 2.0");
    try std.testing.expectEqual(@as(i64, 0), equal.?.int);
}

test "comparison: compare orders ints past 2^53 exactly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const greater = try testing.evaluateWithBuiltins(arena.allocator(), "compare 9007199254740993 9007199254740992");
    try std.testing.expectEqual(@as(i64, 1), greater.?.int);
    const less = try testing.evaluateWithBuiltins(arena.allocator(), "compare 9007199254740992 9007199254740993");
    try std.testing.expectEqual(@as(i64, -1), less.?.int);
    const equal = try testing.evaluateWithBuiltins(arena.allocator(), "compare 9007199254740993 9007199254740993");
    try std.testing.expectEqual(@as(i64, 0), equal.?.int);
}

test "comparison: compare incompatible types returns none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "compare 1 \"hello\"");
    try std.testing.expect(result == null);
}

test "comparison: is compares deeply nested values without native recursion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const equal = try testing.evaluateWithBuiltins(arena.allocator(), "is (fold acc 0 x 50000 (list :acc)) (fold acc 0 x 50000 (list :acc))");
    try std.testing.expect(equal != null);

    const differs = try testing.evaluateWithBuiltins(arena.allocator(), "is (fold acc 0 x 50000 (list :acc)) (fold acc 1 x 50000 (list :acc))");
    try std.testing.expect(differs == null);
}
