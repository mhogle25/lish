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

const WRAPPING_SUFFIX = "%";
const CHECKED_SUFFIX = "?";

const ADD_ID = "+";
const SUBTRACT_ID = "-";
const MULTIPLY_ID = "*";
const DIVIDE_ID = "/";
const MODULO_ID = "%";
const POWER_ID = "**";
const ADD_WRAP_ID = ADD_ID ++ WRAPPING_SUFFIX;
const SUBTRACT_WRAP_ID = SUBTRACT_ID ++ WRAPPING_SUFFIX;
const MULTIPLY_WRAP_ID = MULTIPLY_ID ++ WRAPPING_SUFFIX;
const POWER_WRAP_ID = POWER_ID ++ WRAPPING_SUFFIX;
const ADD_CHECKED_ID = ADD_ID ++ CHECKED_SUFFIX;
const SUBTRACT_CHECKED_ID = SUBTRACT_ID ++ CHECKED_SUFFIX;
const MULTIPLY_CHECKED_ID = MULTIPLY_ID ++ CHECKED_SUFFIX;
const POWER_CHECKED_ID = POWER_ID ++ CHECKED_SUFFIX;
const BITWISE_AND_ID = "&";
const BITWISE_OR_ID = "|";
const BITWISE_XOR_ID = "^";
const BITWISE_NOT_ID = "~";
const SHIFT_LEFT_ID = "<<";
const SHIFT_RIGHT_ID = ">>";

const number_fold = [_]Param{ .{ .name = "a", .type = .number }, .{ .name = "b", .type = .number, .arity = .variadic } };
const int_fold = [_]Param{ .{ .name = "a", .type = .int }, .{ .name = "b", .type = .int, .arity = .variadic } };
const shift = [_]Param{ .{ .name = "base", .type = .int }, .{ .name = "distance", .type = .int, .arity = .variadic } };

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const group = registry.group(allocator, "arithmetic");
    try group.register(ADD_ID, Operation.fromFn(addOp, .{
        .signature = .{ .params = &number_fold, .returns = .number },
        .description = "Sum all arguments; integer overflow saturates to the 64-bit bounds.",
    }));

    try group.register(SUBTRACT_ID, Operation.fromFn(subtractOp, .{
        .signature = .{ .params = &number_fold, .returns = .number },
        .description = "Subtract the remaining arguments from the first; integer overflow saturates.",
    }));

    try group.register(MULTIPLY_ID, Operation.fromFn(multiplyOp, .{
        .signature = .{ .params = &number_fold, .returns = .number },
        .description = "Multiply all arguments; integer overflow saturates to the 64-bit bounds.",
    }));

    try group.register(DIVIDE_ID, Operation.fromFn(divideOp, .{
        .signature = .{ .params = &number_fold, .returns = .number },
        .description = "Divide the first argument by the rest; integer division truncates and division by zero yields 0.",
    }));

    try group.register(MODULO_ID, Operation.fromFn(moduloOp, .{
        .signature = .{ .params = &number_fold, .returns = .number },
        .description = "Modulo of the first argument by the rest; modulo by zero yields 0.",
    }));

    try group.register(POWER_ID, Operation.fromFn(powerOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "base", .type = .number }, Param{ .name = "exponent", .type = .number, .arity = .variadic } }, .returns = .number },
        .description = "Raise the first argument to each subsequent power, left to right; integer overflow saturates.",
    }));

    // Overflow-explicit integer variants
    try group.register(ADD_WRAP_ID, Operation.fromFn(addWrapOp, .{
        .signature = .{ .params = &int_fold, .returns = .int },
        .description = "Add integers with wraparound (modular) on overflow.",
    }));

    try group.register(SUBTRACT_WRAP_ID, Operation.fromFn(subtractWrapOp, .{
        .signature = .{ .params = &int_fold, .returns = .int },
        .description = "Subtract integers with wraparound (modular) on overflow.",
    }));

    try group.register(MULTIPLY_WRAP_ID, Operation.fromFn(multiplyWrapOp, .{
        .signature = .{ .params = &int_fold, .returns = .int },
        .description = "Multiply integers with wraparound (modular) on overflow.",
    }));

    try group.register(POWER_WRAP_ID, Operation.fromFn(powerWrapOp, .{
        .signature = .{ .params = &int_fold, .returns = .int },
        .description = "Raise integers to each power with wraparound (modular) on overflow.",
    }));

    try group.register(ADD_CHECKED_ID, Operation.fromFn(addCheckedOp, .{
        .signature = .{ .params = &int_fold, .returns = .{ .one_of = .{ .members = &.{ .int, .none } } } },
        .description = "Add integers, yielding $none on overflow instead of a wrong result.",
    }));

    try group.register(SUBTRACT_CHECKED_ID, Operation.fromFn(subtractCheckedOp, .{
        .signature = .{ .params = &int_fold, .returns = .{ .one_of = .{ .members = &.{ .int, .none } } } },
        .description = "Subtract integers, yielding $none on overflow instead of a wrong result.",
    }));

    try group.register(MULTIPLY_CHECKED_ID, Operation.fromFn(multiplyCheckedOp, .{
        .signature = .{ .params = &int_fold, .returns = .{ .one_of = .{ .members = &.{ .int, .none } } } },
        .description = "Multiply integers, yielding $none on overflow instead of a wrong result.",
    }));

    try group.register(POWER_CHECKED_ID, Operation.fromFn(powerCheckedOp, .{
        .signature = .{ .params = &int_fold, .returns = .{ .one_of = .{ .members = &.{ .int, .none } } } },
        .description = "Raise integers to each power, yielding $none on overflow instead of a wrong result.",
    }));

    try group.register(BITWISE_AND_ID, Operation.fromFn(bitwiseAndOp, .{
        .signature = .{ .params = &int_fold, .returns = .int },
        .description = "Bitwise AND all integers.",
    }));

    try group.register(BITWISE_OR_ID, Operation.fromFn(bitwiseOrOp, .{
        .signature = .{ .params = &int_fold, .returns = .int },
        .description = "Bitwise OR all integers.",
    }));

    try group.register(BITWISE_XOR_ID, Operation.fromFn(bitwiseXorOp, .{
        .signature = .{ .params = &int_fold, .returns = .int },
        .description = "Bitwise XOR all integers.",
    }));

    try group.register(BITWISE_NOT_ID, Operation.fromFn(bitwiseNotOp, .{
        .signature = .{ .params = comptime &.{Param{ .name = "a", .type = .int }}, .returns = .int },
        .description = "Bitwise NOT an integer.",
    }));

    try group.register(SHIFT_LEFT_ID, Operation.fromFn(shiftLeftOp, .{
        .signature = .{ .params = &shift, .returns = .int },
        .description = "Shift an integer's bits left by any integral amount; each amount after the first further shifts the integer.",
    }));

    try group.register(SHIFT_RIGHT_ID, Operation.fromFn(shiftRightOp, .{
        .signature = .{ .params = &shift, .returns = .int },
        .description = "Shift an integer's bits right by any integral amount; each amount after the first further shifts the integer.",
    }));
}

fn addOp(args: Args) ExecutionError!?Value {
    return helpers.numericFold(args, ADD_ID, addInt, addFloat);
}

fn addInt(left: i64, right: i64) i64 {
    return left +| right;
}

fn addFloat(left: f64, right: f64) f64 {
    return left + right;
}

fn addWrapOp(args: Args) ExecutionError!?Value {
    return helpers.intFold(args, ADD_WRAP_ID, addWrapInt);
}

fn addWrapInt(left: i64, right: i64) i64 {
    return left +% right;
}

fn addCheckedOp(args: Args) ExecutionError!?Value {
    return helpers.checkedIntFold(args, ADD_CHECKED_ID, addCheckedInt);
}

fn addCheckedInt(left: i64, right: i64) ?i64 {
    return std.math.add(i64, left, right) catch null;
}

fn subtractOp(args: Args) ExecutionError!?Value {
    return helpers.numericFold(args, SUBTRACT_ID, subtractInt, subtractFloat);
}

fn subtractInt(left: i64, right: i64) i64 {
    return left -| right;
}

fn subtractFloat(left: f64, right: f64) f64 {
    return left - right;
}

fn subtractWrapOp(args: Args) ExecutionError!?Value {
    return helpers.intFold(args, SUBTRACT_WRAP_ID, subtractWrapInt);
}

fn subtractWrapInt(left: i64, right: i64) i64 {
    return left -% right;
}

fn subtractCheckedOp(args: Args) ExecutionError!?Value {
    return helpers.checkedIntFold(args, SUBTRACT_CHECKED_ID, subtractCheckedInt);
}

fn subtractCheckedInt(left: i64, right: i64) ?i64 {
    return std.math.sub(i64, left, right) catch null;
}

fn multiplyOp(args: Args) ExecutionError!?Value {
    return helpers.numericFold(args, MULTIPLY_ID, multiplyInt, multiplyFloat);
}

fn multiplyInt(left: i64, right: i64) i64 {
    return left *| right;
}

fn multiplyFloat(left: f64, right: f64) f64 {
    return left * right;
}

fn multiplyWrapOp(args: Args) ExecutionError!?Value {
    return helpers.intFold(args, MULTIPLY_WRAP_ID, multiplyWrapInt);
}

fn multiplyWrapInt(left: i64, right: i64) i64 {
    return left *% right;
}

fn multiplyCheckedOp(args: Args) ExecutionError!?Value {
    return helpers.checkedIntFold(args, MULTIPLY_CHECKED_ID, multiplyCheckedInt);
}

fn multiplyCheckedInt(left: i64, right: i64) ?i64 {
    return std.math.mul(i64, left, right) catch null;
}

fn divideOp(args: Args) ExecutionError!?Value {
    return helpers.numericFold(args, DIVIDE_ID, divideInt, divideFloat);
}

fn divideInt(left: i64, right: i64) i64 {
    if (right == 0) return 0;
    if (left == std.math.minInt(i64) and right == -1) return std.math.maxInt(i64);
    return @divTrunc(left, right);
}

fn divideFloat(left: f64, right: f64) f64 {
    return left / right;
}

fn moduloOp(args: Args) ExecutionError!?Value {
    return helpers.numericFold(args, MODULO_ID, moduloInt, moduloFloat);
}

fn moduloInt(left: i64, right: i64) i64 {
    if (right == 0) return 0;
    if (right == -1) return 0;
    return @mod(left, right);
}

fn moduloFloat(left: f64, right: f64) f64 {
    return @mod(left, right);
}

fn powerOp(args: Args) ExecutionError!?Value {
    return helpers.numericFold(args, POWER_ID, powerSaturatingInt, powerFloat);
}

fn powerFloat(base: f64, exponent: f64) f64 {
    return std.math.pow(f64, base, exponent);
}

fn powerWrapOp(args: Args) ExecutionError!?Value {
    return helpers.intFold(args, POWER_WRAP_ID, powerWrapInt);
}

fn powerCheckedOp(args: Args) ExecutionError!?Value {
    return helpers.checkedIntFold(args, POWER_CHECKED_ID, powerCheckedInt);
}

fn powerNegativeExponentInt(base: i64, exponent: i64) i64 {
    return switch (base) {
        1 => 1,
        -1 => if (@mod(exponent, 2) == 0) 1 else -1,
        else => 0,
    };
}

fn powerCheckedInt(base: i64, exponent: i64) ?i64 {
    if (exponent < 0) return powerNegativeExponentInt(base, exponent);

    var result: i64 = 1;
    var b = base;
    var e = exponent;

    while (e > 0) : (e >>= 1) {
        if (e & 1 == 1) result = std.math.mul(i64, result, b) catch return null;
        if (e > 1) b = std.math.mul(i64, b, b) catch return null;
    }

    return result;
}

fn powerSaturatingInt(base: i64, exponent: i64) i64 {
    return powerCheckedInt(base, exponent) orelse
        if (base < 0 and @mod(exponent, 2) != 0) std.math.minInt(i64) else std.math.maxInt(i64);
}

fn powerWrapInt(base: i64, exponent: i64) i64 {
    if (exponent < 0) return powerNegativeExponentInt(base, exponent);

    var result: i64 = 1;
    var b = base;
    var e = exponent;

    while (e > 0) : (e >>= 1) {
        if (e & 1 == 1) result *%= b;
        if (e > 1) b *%= b;
    }

    return result;
}

fn bitwiseAndOp(args: Args) ExecutionError!?Value {
    return helpers.intFold(args, BITWISE_AND_ID, andInt);
}

fn andInt(left: i64, right: i64) i64 {
    return left & right;
}

fn bitwiseOrOp(args: Args) ExecutionError!?Value {
    return helpers.intFold(args, BITWISE_OR_ID, orInt);
}

fn orInt(left: i64, right: i64) i64 {
    return left | right;
}

fn bitwiseXorOp(args: Args) ExecutionError!?Value {
    return helpers.intFold(args, BITWISE_XOR_ID, xorInt);
}

fn xorInt(left: i64, right: i64) i64 {
    return left ^ right;
}

fn bitwiseNotOp(args: Args) ExecutionError!?Value {
    try args.expectCount(BITWISE_NOT_ID, 1);
    const operand = try args.at(0).resolve(BITWISE_NOT_ID);
    const int = operand.asInt() orelse return args.env.failFmt(.type_mismatch, "'" ++ BITWISE_NOT_ID ++ "' expects an integer, got {s}", .{operand.typeName()});
    return Value{ .int = ~int };
}

fn shiftLeftOp(args: Args) ExecutionError!?Value {
    return helpers.intFold(args, SHIFT_LEFT_ID, shiftLeftInt);
}

fn shiftRightOp(args: Args) ExecutionError!?Value {
    return helpers.intFold(args, SHIFT_RIGHT_ID, shiftRightInt);
}

fn shiftLeftInt(base: i64, distance: i64) i64 {
    if (distance < 0) return std.math.shr(i64, base, shiftAmount(distance));
    return std.math.shl(i64, base, shiftAmount(distance));
}

fn shiftRightInt(base: i64, distance: i64) i64 {
    if (distance < 0) return std.math.shl(i64, base, shiftAmount(distance));
    return std.math.shr(i64, base, shiftAmount(distance));
}

fn shiftAmount(distance: i64) u64 {
    const bits: u64 = @bitCast(distance);
    return if (distance < 0) ~bits +% 1 else bits;
}

const testing = @import("testing.zig");

test "arithmetic: add" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "+ 1 2 3");
    try std.testing.expectEqual(@as(i64, 6), result.?.int);
}

test "arithmetic: subtract" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "- 10 3");
    try std.testing.expectEqual(@as(i64, 7), result.?.int);
}

test "arithmetic: multiply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "* 4 5");
    try std.testing.expectEqual(@as(i64, 20), result.?.int);
}

test "arithmetic: divide" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "/ 10 3");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "arithmetic: float promotion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "+ 1 2.5");
    try std.testing.expectEqual(@as(f64, 3.5), result.?.float);
}

test "arithmetic: power" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "** 2 10");
    try std.testing.expectEqual(@as(i64, 1024), result.?.int);
}

test "arithmetic: power computes exact large integers (no f64 precision loss)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "** 15 15");
    try std.testing.expectEqual(@as(i64, 437893890380859375), result.?.int);
}

test "arithmetic: power overflow saturates to i64 max instead of crashing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "** 16 16");
    try std.testing.expectEqual(std.math.maxInt(i64), result.?.int);
}

test "arithmetic: power saturates to i64 min for a negative overflowing result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "** -10 19");
    try std.testing.expectEqual(std.math.minInt(i64), result.?.int);
}

test "arithmetic: power negative exponent truncates toward zero (integer path)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const zero = try testing.evaluateWithBuiltins(arena.allocator(), "** 2 -1");
    try std.testing.expectEqual(@as(i64, 0), zero.?.int);
    const one = try testing.evaluateWithBuiltins(arena.allocator(), "** 1 -5");
    try std.testing.expectEqual(@as(i64, 1), one.?.int);
    const negate = try testing.evaluateWithBuiltins(arena.allocator(), "** -1 -3");
    try std.testing.expectEqual(@as(i64, -1), negate.?.int);
}

test "arithmetic: power of zero to a negative exponent is lenient zero, not a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "** 0 -1");
    try std.testing.expectEqual(@as(i64, 0), result.?.int);
}

test "arithmetic: float power still uses floating point" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "** 2.0 10");
    try std.testing.expectEqual(@as(f64, 1024.0), result.?.float);
}

test "arithmetic: an int raised to a float exponent uses floating point" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "** 4 0.5");
    try std.testing.expectEqual(@as(f64, 2.0), result.?.float);
}

test "arithmetic: default add/subtract saturate at the i64 bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const high = try testing.evaluateWithBuiltins(arena.allocator(), "+ 9223372036854775807 1");
    try std.testing.expectEqual(std.math.maxInt(i64), high.?.int);
    const low = try testing.evaluateWithBuiltins(arena.allocator(), "- -9223372036854775808 1");
    try std.testing.expectEqual(std.math.minInt(i64), low.?.int);
}

test "arithmetic: default multiply saturates toward the true result's sign" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "* 5000000000 -5000000000");
    try std.testing.expectEqual(std.math.minInt(i64), result.?.int);
}

test "arithmetic: wrapping ops wrap around instead of saturating" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "+% 9223372036854775807 1");
    try std.testing.expectEqual(std.math.minInt(i64), result.?.int);
}

test "arithmetic: wrapping ops fold variadically and stay int-only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const folded = try testing.evaluateWithBuiltins(arena.allocator(), "*% 2 3 4");
    try std.testing.expectEqual(@as(i64, 24), folded.?.int);
    try std.testing.expectError(error.RuntimeError, testing.evaluateWithBuiltins(arena.allocator(), "+% 1 1.5"));
}

test "arithmetic: checked ops return the value, or $none on overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ok = try testing.evaluateWithBuiltins(arena.allocator(), "+? 1 2");
    try std.testing.expectEqual(@as(i64, 3), ok.?.int);
    const overflow = try testing.evaluateWithBuiltins(arena.allocator(), "*? 5000000000 5000000000");
    try std.testing.expect(overflow == null);
}

test "arithmetic: checked overflow composes with or (panic derivable the same way)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "or (+? 9223372036854775807 1) -1");
    try std.testing.expectEqual(@as(i64, -1), result.?.int);
}

test "arithmetic: checked power returns the value, or $none on overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ok = try testing.evaluateWithBuiltins(arena.allocator(), "**? 2 10");
    try std.testing.expectEqual(@as(i64, 1024), ok.?.int);
    const overflow = try testing.evaluateWithBuiltins(arena.allocator(), "**? 16 16");
    try std.testing.expect(overflow == null);
}

test "arithmetic: wrapping power multiplies modulo 2^64" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const small = try testing.evaluateWithBuiltins(arena.allocator(), "**% 2 10");
    try std.testing.expectEqual(@as(i64, 1024), small.?.int);
    const wrapped = try testing.evaluateWithBuiltins(arena.allocator(), "**% 2 64");
    try std.testing.expectEqual(@as(i64, 0), wrapped.?.int);
}

test "arithmetic: minInt divided or modded by -1 does not trap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const divided = try testing.evaluateWithBuiltins(arena.allocator(), "/ -9223372036854775808 -1");
    try std.testing.expectEqual(std.math.maxInt(i64), divided.?.int);
    const modded = try testing.evaluateWithBuiltins(arena.allocator(), "% -9223372036854775808 -1");
    try std.testing.expectEqual(@as(i64, 0), modded.?.int);
}

test "bitwise: or (reachable as a body operator post Track O)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "| 12 10");
    try std.testing.expectEqual(@as(i64, 14), result.?.int);
}

test "bitwise: not (reachable as a body operator post Track O)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "~ 5");
    try std.testing.expectEqual(@as(i64, -6), result.?.int);
}

test "bitwise: and" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "& 12 10");
    try std.testing.expectEqual(@as(i64, 8), result.?.int);
}

test "bitwise: and folds variadically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "& 14 12 10");
    try std.testing.expectEqual(@as(i64, 8), result.?.int);
}

test "bitwise: xor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "^ 6 3");
    try std.testing.expectEqual(@as(i64, 5), result.?.int);
}

test "bitwise: xor folds variadically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "^ 6 3 5");
    try std.testing.expectEqual(@as(i64, 0), result.?.int);
}

test "bitwise: shift left" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "<< 1 4");
    try std.testing.expectEqual(@as(i64, 16), result.?.int);
}

test "bitwise: shift left chains each distance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "<< 1 2 3");
    try std.testing.expectEqual(@as(i64, 32), result.?.int);
}

test "bitwise: shift right" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), ">> 256 2");
    try std.testing.expectEqual(@as(i64, 64), result.?.int);
}

test "bitwise: shift right chains each distance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), ">> 1024 2 3");
    try std.testing.expectEqual(@as(i64, 32), result.?.int);
}

test "bitwise: negative shift reverses direction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "<< 64 -2");
    try std.testing.expectEqual(@as(i64, 16), result.?.int);
}

test "bitwise: type mismatch on non-integer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.RuntimeError, testing.evaluateWithBuiltins(arena.allocator(), "& 12 1.5"));
}

test "arithmetic: ** and the shifts label their second argument in full" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var registry = Registry.init(arena.allocator());
    try register(&registry, arena.allocator());

    try expectSignature(&registry, POWER_ID, "** base:number exponent:number ... -> number");
    try expectSignature(&registry, SHIFT_LEFT_ID, "<< base:int distance:int ... -> int");
    try expectSignature(&registry, SHIFT_RIGHT_ID, ">> base:int distance:int ... -> int");
}

fn expectSignature(registry: *const Registry, name: []const u8, expected: []const u8) !void {
    const operation = registry.getOperation(name) orelse return error.TestUnexpectedResult;
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try operation.signature.render(&writer, name, std.testing.allocator);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}
