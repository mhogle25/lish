const std = @import("std");
const exec = @import("../exec.zig");
const val = @import("../value.zig");

const Value = val.Value;
const Args = exec.Args;
const ExecutionError = exec.ExecutionError;
const Registry = exec.Registry;
const Operation = exec.Operation;
const Param = exec.Param;
const Allocator = std.mem.Allocator;

const IF_ID = "if";
const WHEN_ID = "when";
const MATCH_ID = "match";
const PANIC_ID = "panic";

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const group = registry.group(allocator, "control");
    try group.register(IF_ID, Operation.fromFn(ifElseOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "cond", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, Param{ .name = "then", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, Param{ .name = "else", .type = .{ .one_of = .{ .members = &.{ .any, .none } } }, .arity = .optional } }, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "If the condition is truthy yield the then-branch, else the optional else-branch (or $none).",
    }));

    try group.register(WHEN_ID, Operation.fromFn(whenOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "cond", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, Param{ .name = "result", .type = .{ .one_of = .{ .members = &.{ .any, .none } } }, .arity = .variadic } }, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Returns the result of the first truthy condition in condition/result pairs, else $none.",
    }));

    try group.register(MATCH_ID, Operation.fromFn(matchOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "target", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, Param{ .name = "pattern", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, Param{ .name = "result", .type = .{ .one_of = .{ .members = &.{ .any, .none } } }, .arity = .variadic }, Param{ .name = "default", .type = .{ .one_of = .{ .members = &.{ .any, .none } } }, .arity = .optional } }, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Returns the result whose pattern equals the target in pattern/result pairs, else the optional trailing default (or $none).",
    }));

    try group.register(PANIC_ID, Operation.fromFn(panicOp, .{
        .signature = .{ .params = comptime &.{Param{ .name = "message", .type = .string }}, .returns = .none },
        .description = "Raise a runtime error with the message; never returns.",
    }));
}

fn ifElseOp(args: Args) ExecutionError!?Value {
    const count = args.count();
    if (count != 2 and count != 3) return args.env.failFmt(.arity_mismatch, "'" ++ IF_ID ++ "' expects 2 or 3 arguments, got {d}", .{count});

    const condition = try args.at(0).get();

    if (count == 2) {
        return if (condition != null) try args.at(1).get() else null;
    }

    return if (condition != null) try args.at(1).get() else try args.at(2).get();
}

fn whenOp(args: Args) ExecutionError!?Value {
    const count = args.count();
    if (count < 2 or count % 2 != 0) {
        return args.env.failFmt(.arity_mismatch, "'" ++ WHEN_ID ++ "' expects at least one condition/result pair (an even number of arguments), got {d}", .{count});
    }

    var i: usize = 0;
    while (i < count) : (i += 2) {
        const condition = try args.at(i).get();
        if (condition != null) {
            return args.at(i + 1).get();
        }
    }

    return null;
}

fn matchOp(args: Args) ExecutionError!?Value {
    const count = args.count();
    if (count < 3) {
        return args.env.failFmt(.arity_mismatch, "'" ++ MATCH_ID ++ "' expects a target plus at least one pattern/result pair (3 or more arguments), got {d}", .{count});
    }

    const has_default = (count - 1) % 2 == 1;
    const pairs_end = if (has_default) count - 1 else count;

    const target = try args.at(0).get();

    var i: usize = 1;
    while (i < pairs_end) : (i += 2) {
        const pattern = try args.at(i).get();

        if (try val.optionalEql(target, pattern, args.env.allocator)) {
            return args.at(i + 1).get();
        }
    }

    return if (has_default) args.at(count - 1).get() else null;
}

fn panicOp(args: Args) ExecutionError!?Value {
    const count = args.count();
    if (count != 1) return args.env.failFmt(.arity_mismatch, "'" ++ PANIC_ID ++ "' expects 1 argument, got {d}", .{count});
    var number_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
    const message = try args.at(0).resolveText(PANIC_ID, &number_text);
    return args.env.failFmt(.user, "{s}", .{message});
}

const testing = @import("testing.zig");

test "control flow: if-then" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const truthy = try testing.evaluateWithBuiltins(arena.allocator(), "if $some 42");
    try std.testing.expectEqual(@as(i64, 42), truthy.?.int);
    const falsy = try testing.evaluateWithBuiltins(arena.allocator(), "if $none 42");
    try std.testing.expect(falsy == null);
}

test "control flow: if-then-else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const truthy = try testing.evaluateWithBuiltins(arena.allocator(), "if $some 1 2");
    try std.testing.expectEqual(@as(i64, 1), truthy.?.int);
    const falsy = try testing.evaluateWithBuiltins(arena.allocator(), "if $none 1 2");
    try std.testing.expectEqual(@as(i64, 2), falsy.?.int);
}

test "control flow: when" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "when $none 1 $some 2");
    try std.testing.expectEqual(@as(i64, 2), result.?.int);
}

test "control flow: match" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "match 2 1 10 2 20 3 30");
    try std.testing.expectEqual(@as(i64, 20), result.?.int);
}

test "control flow: match returns a matched arm's result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "match 2 1 10 2 20 99");
    try std.testing.expectEqual(@as(i64, 20), result.?.int);
}

test "control flow: match preserves a matched arm whose result is $none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "match 2 1 10 2 $none 99");
    try std.testing.expect(result == null);
}

test "control flow: match returns the trailing default on a miss" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "match 7 1 10 2 20 99");
    try std.testing.expectEqual(@as(i64, 99), result.?.int);
}

test "control flow: match without a default yields $none on a miss" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "match 7 1 10 2 20");
    try std.testing.expect(result == null);
}

test "control flow: panic raises a runtime error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "panic \"boom\"");
    try std.testing.expectError(error.RuntimeError, result);
}

test "control flow: panic stringifies a non-string argument" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "panic 42");
    try std.testing.expectError(error.RuntimeError, result);
}

test "if, when, match and panic say how many arguments they got" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "if 1", .message = "'if' expects 2 or 3 arguments, got 1" },
        .{ .source = "when 1 2 3", .message = "'when' expects at least one condition/result pair (an even number of arguments), got 3" },
        .{ .source = "match 1 2", .message = "'match' expects a target plus at least one pattern/result pair (3 or more arguments), got 2" },
        .{ .source = "panic 1 2", .message = "'panic' expects 1 argument, got 2" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.message, try testing.runtimeErrorMessage(memory, case.source));
}
