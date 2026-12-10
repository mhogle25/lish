const std = @import("std");
const exec = @import("../exec.zig");
const val = @import("../value.zig");
const helpers = @import("helpers.zig");

const Value = val.Value;
const Number = val.Number;
const NumberPair = val.NumberPair;
const Args = exec.Args;
const ExecutionError = exec.ExecutionError;
const Registry = exec.Registry;
const Operation = exec.Operation;
const Param = exec.Param;
const Allocator = std.mem.Allocator;

const MIN_ID = "min";
const MAX_ID = "max";
const ABS_ID = "abs";
const FLOOR_ID = "floor";
const CEIL_ID = "ceil";
const ROUND_ID = "round";
const EVEN_ID = "even";
const ODD_ID = "odd";
const SQRT_ID = "sqrt";
const SIN_ID = "sin";
const COS_ID = "cos";
const ATAN2_ID = "atan2";
const LOG_ID = "log";
const EXPONENTIAL_ID = "e**";

const ab_variadic = [_]Param{ .{ .name = "a", .type = .number }, .{ .name = "b", .type = .number, .arity = .variadic } };
const x_param = [_]Param{.{ .name = "x", .type = .number }};
const n_param = [_]Param{.{ .name = "n", .type = .int }};

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const group = registry.group(allocator, "math");
    try group.register(MIN_ID, Operation.fromFn(minOp, .{
        .signature = .{ .params = &ab_variadic, .returns = .number },
        .description = "Smallest of the arguments.",
    }));

    try group.register(MAX_ID, Operation.fromFn(maxOp, .{
        .signature = .{ .params = &ab_variadic, .returns = .number },
        .description = "Largest of the arguments.",
    }));

    try group.register(ABS_ID, Operation.fromFn(absOp, .{
        .signature = .{ .params = &x_param, .returns = .number },
        .description = "Absolute value.",
    }));

    try group.register(FLOOR_ID, Operation.fromFn(floorOp, .{
        .signature = .{ .params = &x_param, .returns = .int },
        .description = "Round down to the nearest integer.",
    }));

    try group.register(CEIL_ID, Operation.fromFn(ceilOp, .{
        .signature = .{ .params = &x_param, .returns = .int },
        .description = "Round up to the nearest integer.",
    }));

    try group.register(ROUND_ID, Operation.fromFn(roundOp, .{
        .signature = .{ .params = &x_param, .returns = .int },
        .description = "Round to the nearest integer.",
    }));

    try group.register(EVEN_ID, Operation.fromFn(evenOp, .{
        .signature = .{ .params = &n_param, .returns = .{ .one_of = .{ .members = &.{ .some, .none } } } },
        .description = "Returns $some when the integer is even, else $none.",
    }));

    try group.register(ODD_ID, Operation.fromFn(oddOp, .{
        .signature = .{ .params = &n_param, .returns = .{ .one_of = .{ .members = &.{ .some, .none } } } },
        .description = "Returns $some when the integer is odd, else $none.",
    }));

    try group.register(SQRT_ID, Operation.fromFn(sqrtOp, .{
        .signature = .{ .params = &x_param, .returns = .float },
        .description = "Square root.",
    }));

    try group.register(SIN_ID, Operation.fromFn(sinOp, .{
        .signature = .{ .params = &x_param, .returns = .float },
        .description = "Sine of an angle in radians.",
    }));

    try group.register(COS_ID, Operation.fromFn(cosOp, .{
        .signature = .{ .params = &x_param, .returns = .float },
        .description = "Cosine of an angle in radians.",
    }));

    try group.register(ATAN2_ID, Operation.fromFn(atan2Op, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "y", .type = .number }, Param{ .name = "x", .type = .number } }, .returns = .float },
        .description = "Arctangent of y/x, using the signs of both to choose the quadrant.",
    }));

    try group.register(LOG_ID, Operation.fromFn(logOp, .{
        .signature = .{ .params = &x_param, .returns = .float },
        .description = "Natural logarithm.",
    }));

    try group.register(EXPONENTIAL_ID, Operation.fromFn(exponentialOp, .{
        .signature = .{ .params = &x_param, .returns = .float },
        .description = "e raised to the given power.",
    }));
}

fn minOp(args: Args) ExecutionError!?Value {
    return helpers.numericFold(args, MIN_ID, minInt, minFloat);
}

fn maxOp(args: Args) ExecutionError!?Value {
    return helpers.numericFold(args, MAX_ID, maxInt, maxFloat);
}

fn minInt(left: i64, right: i64) i64 {
    return @min(left, right);
}

fn maxInt(left: i64, right: i64) i64 {
    return @max(left, right);
}

fn minFloat(left: f64, right: f64) f64 {
    return if ((NumberPair{ .floats = .{ .left = right, .right = left } }).lessThan()) right else left;
}

fn maxFloat(left: f64, right: f64) f64 {
    return if ((NumberPair{ .floats = .{ .left = left, .right = right } }).lessThan()) right else left;
}

fn absOp(args: Args) ExecutionError!?Value {
    try args.expectCount(ABS_ID, 1);
    const value = try args.at(0).resolve(ABS_ID);
    return switch (value) {
        .int => |int_value| .{ .int = if (int_value == std.math.minInt(i64)) std.math.maxInt(i64) else if (int_value < 0) -int_value else int_value },
        .float => |float_value| .{ .float = @abs(float_value) },
        else => args.env.failFmt(.type_mismatch, "'" ++ ABS_ID ++ "' expects a number, got {s}", .{value.typeName()}),
    };
}

const Rounding = enum { floor, ceil, round };

fn roundedOp(args: Args, comptime op: []const u8, comptime rounding: Rounding) ExecutionError!?Value {
    try args.expectCount(op, 1);
    const value = try args.at(0).resolve(op);
    return switch (value) {
        .int => value,
        .float => |float| .{ .int = val.floatToInt(rounded(float, rounding)) },
        else => args.env.failFmt(.type_mismatch, "'" ++ op ++ "' expects a number, got {s}", .{value.typeName()}),
    };
}

fn rounded(float: f64, comptime rounding: Rounding) f64 {
    return switch (rounding) {
        .floor => @floor(float),
        .ceil => @ceil(float),
        .round => @round(float),
    };
}

fn floorOp(args: Args) ExecutionError!?Value {
    return roundedOp(args, FLOOR_ID, .floor);
}

fn ceilOp(args: Args) ExecutionError!?Value {
    return roundedOp(args, CEIL_ID, .ceil);
}

fn roundOp(args: Args) ExecutionError!?Value {
    return roundedOp(args, ROUND_ID, .round);
}

fn evenOp(args: Args) ExecutionError!?Value {
    try args.expectCount(EVEN_ID, 1);
    const value = try args.at(0).resolve(EVEN_ID);
    const number = value.getI() catch return args.env.failFmt(.type_mismatch, "'" ++ EVEN_ID ++ "' expects an integer, got {s}", .{value.typeName()});
    return val.toCondition(@mod(number, 2) == 0);
}

fn oddOp(args: Args) ExecutionError!?Value {
    try args.expectCount(ODD_ID, 1);
    const value = try args.at(0).resolve(ODD_ID);
    const number = value.getI() catch return args.env.failFmt(.type_mismatch, "'" ++ ODD_ID ++ "' expects an integer, got {s}", .{value.typeName()});
    return val.toCondition(@mod(number, 2) != 0);
}

fn sqrtOp(args: Args) ExecutionError!?Value {
    try args.expectCount(SQRT_ID, 1);
    const x = try args.at(0).resolveFloat(SQRT_ID);
    return .{ .float = @sqrt(x) };
}

fn sinOp(args: Args) ExecutionError!?Value {
    try args.expectCount(SIN_ID, 1);
    const x = try args.at(0).resolveFloat(SIN_ID);
    return .{ .float = @sin(x) };
}

fn cosOp(args: Args) ExecutionError!?Value {
    try args.expectCount(COS_ID, 1);
    const x = try args.at(0).resolveFloat(COS_ID);
    return .{ .float = @cos(x) };
}

fn atan2Op(args: Args) ExecutionError!?Value {
    try args.expectCount(ATAN2_ID, 2);
    const y = try args.at(0).resolveFloat(ATAN2_ID);
    const x = try args.at(1).resolveFloat(ATAN2_ID);
    return .{ .float = std.math.atan2(y, x) };
}

fn logOp(args: Args) ExecutionError!?Value {
    try args.expectCount(LOG_ID, 1);
    const x = try args.at(0).resolveFloat(LOG_ID);
    return .{ .float = @log(x) };
}

fn exponentialOp(args: Args) ExecutionError!?Value {
    try args.expectCount(EXPONENTIAL_ID, 1);
    const x = try args.at(0).resolveFloat(EXPONENTIAL_ID);
    return .{ .float = @exp(x) };
}

const testing = @import("testing.zig");

test "math: min" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "min 3 1 2");
    try std.testing.expectEqual(@as(i64, 1), result.?.int);
}

test "math: min float promotion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "min 3 1.5 2");
    try std.testing.expectEqual(@as(f64, 1.5), result.?.float);
}

test "math: max" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "max 3 1 2");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "math: max float promotion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "max 3 4.5 2");
    try std.testing.expectEqual(@as(f64, 4.5), result.?.float);
}

test "math: abs positive" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "abs 5");
    try std.testing.expectEqual(@as(i64, 5), result.?.int);
}

test "math: abs negative" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "abs (- 0 5)");
    try std.testing.expectEqual(@as(i64, 5), result.?.int);
}

test "math: abs float" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "abs -3.5");
    try std.testing.expectEqual(@as(f64, 3.5), result.?.float);
}

test "math: floor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "floor 3.7");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "math: floor int identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "floor 5");
    try std.testing.expectEqual(@as(i64, 5), result.?.int);
}

test "math: ceil" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "ceil 3.2");
    try std.testing.expectEqual(@as(i64, 4), result.?.int);
}

test "math: round" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "round 3.5");
    try std.testing.expectEqual(@as(i64, 4), result.?.int);
}

test "math: round down" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "round 3.4");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "math: abs of i64 min saturates to i64 max instead of wrapping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "abs -9223372036854775808");
    try std.testing.expectEqual(std.math.maxInt(i64), result.?.int);
}

test "math: floor/ceil/round saturate on a non-finite float instead of crashing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const floored = try testing.evaluateWithBuiltins(arena.allocator(), "floor (/ 1.0 0.0)");
    try std.testing.expectEqual(std.math.maxInt(i64), floored.?.int);
    const nan_rounded = try testing.evaluateWithBuiltins(arena.allocator(), "round (/ 0.0 0.0)");
    try std.testing.expectEqual(@as(i64, 0), nan_rounded.?.int);
}

test "math: even true" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "even 4");
    try std.testing.expect(result != null);
}

test "math: even false" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "even 3");
    try std.testing.expect(result == null);
}

test "math: even negative" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "even (- 0 4)");
    try std.testing.expect(result != null);
}

test "math: odd true" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "odd 3");
    try std.testing.expect(result != null);
}

test "math: odd false" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "odd 4");
    try std.testing.expect(result == null);
}

test "math: sqrt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "sqrt 9");
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), result.?.float, 1e-12);
}

test "math: sin of zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "sin 0");
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), result.?.float, 1e-12);
}

test "math: cos of zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "cos 0");
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), result.?.float, 1e-12);
}

test "math: sin of pi" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithStdlib(arena.allocator(), "sin (pi)");
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), result.?.float, 1e-12);
}

test "math: atan2 quadrants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "atan2 1 0");
    try std.testing.expectApproxEqAbs(@as(f64, std.math.pi / 2.0), result.?.float, 1e-12);
}

test "math: log natural" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "log 1");
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), result.?.float, 1e-12);
}

test "math: e** raises e to the given power" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const zero = try testing.evaluateWithBuiltins(arena.allocator(), "e** 0");
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), zero.?.float, 1e-12);

    const one = try testing.evaluateWithBuiltins(arena.allocator(), "e** 1");
    try std.testing.expectApproxEqAbs(std.math.e, one.?.float, 1e-12);
}

test "math: e**/log inverse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "log (e** 2.5)");
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), result.?.float, 1e-12);
}

test "math: exp is not an op" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Unknown operation or macro: 'exp'", try testing.runtimeErrorMessage(arena.allocator(), "exp 1"));
}

fn sameNumber(left: Value, right: Value) bool {
    const left_number = left.asNumber() orelse return false;
    const right_number = right.asNumber() orelse return false;
    const left_float = left_number.toFloat();
    const right_float = right_number.toFloat();
    if (std.math.isNan(left_float) or std.math.isNan(right_float)) return std.math.isNan(left_float) and std.math.isNan(right_float);
    return left_float == right_float;
}

test "math: min and max always agree with the first and last of sort, NaN included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const lists = [_][]const u8{
        "[3 1 2]",
        "[3 (** -1 0.5) 1 2]",
        "[(** -1 0.5) 3 1 2]",
        "[3 1 2 (** -1 0.5)]",
        "[(** -1 0.5) (** -1 0.5)]",
        "[1 2.5 -4]",
        "[2.5 (** -1 0.5) -4 7]",
    };
    for (lists) |list| {
        const min = (try testing.evaluateWithBuiltins(allocator, try std.fmt.allocPrint(allocator, "apply \"min\" {s}", .{list}))).?;
        const first = (try testing.evaluateWithBuiltins(allocator, try std.fmt.allocPrint(allocator, "first (sort {s})", .{list}))).?;
        try std.testing.expect(sameNumber(min, first));

        const max = (try testing.evaluateWithBuiltins(allocator, try std.fmt.allocPrint(allocator, "apply \"max\" {s}", .{list}))).?;
        const last = (try testing.evaluateWithBuiltins(allocator, try std.fmt.allocPrint(allocator, "last (sort {s})", .{list}))).?;
        try std.testing.expect(sameNumber(max, last));
    }
}
