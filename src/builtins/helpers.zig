const std = @import("std");
const exec = @import("../exec.zig");
const val = @import("../value.zig");

const Value = val.Value;
const Number = val.Number;
const Args = exec.Args;
const Env = exec.Env;
const ExecError = exec.ExecError;

pub fn getString(env: *Env, op_name: []const u8, value: Value, buf: []u8) ExecError![]const u8 {
    if (value == .list) {
        return value.sourceText(env.allocator, env.bounds.max_string_length) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StringTooLarge => env.failFmt(.string_too_large, "'{s}': list text longer than max_string_length ({?d})", .{ op_name, env.bounds.max_string_length }),
        };
    }
    return value.getS(buf) catch env.failFmt(.out_of_space, "'{s}': a {s} does not fit in the {d}-byte string buffer", .{ op_name, value.typeName(), buf.len });
}

pub fn checkListLength(env: *Env, n: usize) ExecError!void {
    if (env.bounds.max_list_length) |limit| {
        if (n > limit) {
            return env.failFmt(.invalid_argument, "List length {d} exceeds limit {d}", .{ n, limit });
        }
    }
}

pub fn lettersOf(allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]?Value {
    const letters = try allocator.alloc(?Value, text.len);
    for (letters, 0..) |*letter, i| {
        letter.* = .{ .string = try allocator.dupe(u8, text[i .. i + 1]) };
    }
    return letters;
}

pub fn checkStringLength(env: *Env, n: usize) ExecError!void {
    if (env.bounds.max_string_length) |limit| {
        if (n > limit) {
            return env.failFmt(.invalid_argument, "String length {d} exceeds limit {d}", .{ n, limit });
        }
    }
}

pub fn numericFold(
    args: Args,
    name: []const u8,
    int_op: *const fn (i64, i64) i64,
    float_op: *const fn (f64, f64) f64,
) ExecError!?Value {
    try args.expectMinCount(name, 2);
    const first = try args.at(0).resolve(name);
    var accumulator = first.asNumber() orelse return args.env.failFmt(.type_mismatch, "'{s}' expects numbers, got {s}", .{ name, first.typeName() });

    for (1..args.count()) |i| {
        const value = try args.at(i).resolve(name);
        const operand = value.asNumber() orelse return args.env.failFmt(.type_mismatch, "'{s}' expects numbers, got {s}", .{ name, value.typeName() });

        accumulator = switch (Number.pair(accumulator, operand)) {
            .ints => |both| .{ .int = int_op(both.left, both.right) },
            .floats => |both| .{ .float = float_op(both.left, both.right) },
        };
    }
    return accumulator.toValue();
}

pub fn intFold(
    args: Args,
    name: []const u8,
    int_op: *const fn (i64, i64) i64,
) ExecError!?Value {
    try args.expectMinCount(name, 2);
    const first = try args.at(0).resolve(name);
    var accumulator = first.asInt() orelse return args.env.failFmt(.type_mismatch, "'{s}' expects integers, got {s}", .{ name, first.typeName() });

    for (1..args.count()) |i| {
        const operand = try args.at(i).resolve(name);
        const operand_int = operand.asInt() orelse return args.env.failFmt(.type_mismatch, "'{s}' expects integers, got {s}", .{ name, operand.typeName() });
        accumulator = int_op(accumulator, operand_int);
    }
    return .{ .int = accumulator };
}

pub fn checkedIntFold(
    args: Args,
    name: []const u8,
    int_op: *const fn (i64, i64) ?i64,
) ExecError!?Value {
    try args.expectMinCount(name, 2);
    const first = try args.at(0).resolve(name);
    var accumulator = first.asInt() orelse return args.env.failFmt(.type_mismatch, "'{s}' expects integers, got {s}", .{ name, first.typeName() });

    for (1..args.count()) |i| {
        const operand = try args.at(i).resolve(name);
        const operand_int = operand.asInt() orelse return args.env.failFmt(.type_mismatch, "'{s}' expects integers, got {s}", .{ name, operand.typeName() });
        accumulator = int_op(accumulator, operand_int) orelse return null;
    }
    return .{ .int = accumulator };
}

pub fn numericComparison(
    args: Args,
    name: []const u8,
    int_cmp: *const fn (i64, i64) bool,
    float_cmp: *const fn (f64, f64) bool,
) ExecError!?Value {
    try args.expectMinCount(name, 2);
    const first = try args.at(0).resolve(name);
    var previous = first.asNumber() orelse return args.env.failFmt(.type_mismatch, "'{s}' expects numbers, got {s}", .{ name, first.typeName() });

    for (1..args.count()) |i| {
        const value = try args.at(i).resolve(name);
        const current = value.asNumber() orelse return args.env.failFmt(.type_mismatch, "'{s}' expects numbers, got {s}", .{ name, value.typeName() });

        const passes = switch (Number.pair(previous, current)) {
            .ints => |both| int_cmp(both.left, both.right),
            .floats => |both| float_cmp(both.left, both.right),
        };

        if (!passes) return null;
        previous = current;
    }
    return val.some();
}

pub fn naturalLessThan(_: void, left: ?Value, right: ?Value) bool {
    const left_value = left orelse return right != null;
    const right_value = right orelse return false;

    if (Number.pairValues(left_value, right_value)) |both| return both.lessThan();

    if (left_value.asString()) |left_string| {
        if (right_value.asString()) |right_string| return std.mem.order(u8, left_string, right_string) == .lt;
    }

    return typeRank(left_value) < typeRank(right_value);
}

fn typeRank(value: Value) u8 {
    return switch (value) {
        .int, .float => 0,
        .string => 1,
        .list => 2,
    };
}

const testing = @import("testing.zig");

test "helpers: every op on a shared loop names itself when an argument is the wrong kind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "+ 1 \"a\"", .message = "'+' expects numbers, got string" },
        .{ .source = "- \"a\" 1", .message = "'-' expects numbers, got string" },
        .{ .source = "* 1 [2]", .message = "'*' expects numbers, got list" },
        .{ .source = "/ 1 \"a\"", .message = "'/' expects numbers, got string" },
        .{ .source = "% 1 \"a\"", .message = "'%' expects numbers, got string" },
        .{ .source = "** 2 \"a\"", .message = "'**' expects numbers, got string" },
        .{ .source = "min 1 \"a\"", .message = "'min' expects numbers, got string" },
        .{ .source = "max \"a\" 1", .message = "'max' expects numbers, got string" },
        .{ .source = "+% 1 2.5", .message = "'+%' expects integers, got float" },
        .{ .source = "-% 1 2.5", .message = "'-%' expects integers, got float" },
        .{ .source = "*% 1 2.5", .message = "'*%' expects integers, got float" },
        .{ .source = "**% 2 2.5", .message = "'**%' expects integers, got float" },
        .{ .source = "+? 1 \"a\"", .message = "'+?' expects integers, got string" },
        .{ .source = "-? 1 \"a\"", .message = "'-?' expects integers, got string" },
        .{ .source = "*? 1 \"a\"", .message = "'*?' expects integers, got string" },
        .{ .source = "**? 2 \"a\"", .message = "'**?' expects integers, got string" },
        .{ .source = "& 1 \"a\"", .message = "'&' expects integers, got string" },
        .{ .source = "| 1 \"a\"", .message = "'|' expects integers, got string" },
        .{ .source = "^ 1 \"a\"", .message = "'^' expects integers, got string" },
        .{ .source = "<< 1 \"a\"", .message = "'<<' expects integers, got string" },
        .{ .source = ">> 1 \"a\"", .message = "'>>' expects integers, got string" },
        .{ .source = "< 1 \"a\"", .message = "'<' expects numbers, got string" },
        .{ .source = "<= 1 \"a\"", .message = "'<=' expects numbers, got string" },
        .{ .source = "> 1 \"a\"", .message = "'>' expects numbers, got string" },
        .{ .source = ">= 1 \"a\"", .message = "'>=' expects numbers, got string" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.message, try testing.runtimeErrorMessage(arena.allocator(), case.source));
    }
}
