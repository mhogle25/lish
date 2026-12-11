const std = @import("std");
const exec = @import("../exec.zig");
const ast = @import("../ast.zig");
const val = @import("../value.zig");

const Value = val.Value;
const Args = exec.Args;
const ExecutionError = exec.ExecutionError;
const Registry = exec.Registry;
const Operation = exec.Operation;
const Param = exec.Param;
const Allocator = std.mem.Allocator;

const LOOP_ID = "loop";
const WHILE_ID = "while";

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const group = registry.group(allocator, "sequencing");
    try group.register(ast.BLOCK_ID, Operation.fromFn(procOp, .{
        .signature = .{ .params = comptime &.{Param{ .name = "expr", .type = .{ .one_of = .{ .members = &.{ .any, .none } } }, .arity = .variadic }}, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Evaluate each argument in order and return the last result.",
    }));

    try group.register(LOOP_ID, Operation.fromFn(loopOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "name", .role = .binding, .arity = .optional }, Param{ .name = "n", .type = .int }, Param{ .name = "body", .role = .body } }, .returns = .none },
        .description = "Evaluate the body n times; the 3-arg form binds the iteration index to a name.",
    }));

    try group.register(WHILE_ID, Operation.fromFn(whileOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "cond", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, Param{ .name = "body", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } } }, .returns = .none },
        .description = "Evaluate the body repeatedly while the condition stays truthy.",
    }));
}

fn procOp(args: Args) ExecutionError!?Value {
    try args.expectMinCount(ast.BLOCK_ID, 1);
    var result: ?Value = null;
    for (0..args.count()) |i| {
        result = try args.at(i).get();
    }
    return result;
}

fn loopOp(args: Args) ExecutionError!?Value {
    const argument_count = args.count();
    if (argument_count != 2 and argument_count != 3) return args.env.failFmt(.arity_mismatch, "'" ++ LOOP_ID ++ "' expects 2 or 3 arguments, got {d}", .{argument_count});

    if (argument_count == 2) {
        const count = try args.at(0).resolveInt(LOOP_ID);
        if (count < 0) return args.env.fail(.invalid_argument, "'" ++ LOOP_ID ++ "' count cannot be negative");
        var i: i64 = 0;
        while (i < count) : (i += 1) {
            try args.env.spendFuel();
            _ = try args.at(1).get();
        }
        return null;
    }

    var iteration_scope = exec.Scope{ .parent = args.scope };
    defer iteration_scope.deinit(args.env.allocator);

    var name_buffer: [256]u8 = undefined;
    const raw_name = try args.at(0).resolveString(LOOP_ID, &name_buffer);
    const name = try args.env.allocator.dupe(u8, raw_name);

    const count = try args.at(1).resolveInt(LOOP_ID);
    if (count < 0) return args.env.fail(.invalid_argument, "'" ++ LOOP_ID ++ "' count cannot be negative");

    const body = args.items[2];
    const index_entry = try iteration_scope.getOrPut(args.env.allocator, name);
    var i: i64 = 0;
    while (i < count) : (i += 1) {
        try args.env.spendFuel();
        index_entry.* = .{ .value = .{ .int = i } };
        _ = try body.run(args.env, &iteration_scope);
    }
    return null;
}

fn whileOp(args: Args) ExecutionError!?Value {
    try args.expectCount(WHILE_ID, 2);
    while ((try args.at(0).get()) != null) {
        try args.env.spendFuel();
        _ = try args.at(1).get();
    }
    return null;
}

const testing = @import("testing.zig");

test "sequencing: proc" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "proc 1 2 3");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "block literal as proc" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "proc {1 2 3}");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "loop: returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "loop 3 1");
    try std.testing.expect(result == null);
}

test "loop: zero count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "loop 0 1");
    try std.testing.expect(result == null);
}

test "loop: re-evaluates body via fillby parity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (fillby 4 (proc (loop 2 1) 9))");
    try std.testing.expectEqual(@as(i64, 4), result.?.int);
}

test "loop: negative count errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.RuntimeError, testing.evaluateWithBuiltins(arena.allocator(), "loop -1 1"));
}

test "loop: with index binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "loop i 3 :i");
    try std.testing.expect(result == null);
}

test "loop: binding accumulates via outer let" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "fillby i 4 :i");
    const items = result.?.list;
    try std.testing.expectEqual(@as(usize, 4), items.len);
    try std.testing.expectEqual(@as(i64, 0), items[0].?.int);
    try std.testing.expectEqual(@as(i64, 1), items[1].?.int);
    try std.testing.expectEqual(@as(i64, 2), items[2].?.int);
    try std.testing.expectEqual(@as(i64, 3), items[3].?.int);
}

test "loop: wrong arg count fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.RuntimeError, testing.evaluateWithBuiltins(arena.allocator(), "loop"));
    try std.testing.expectError(error.RuntimeError, testing.evaluateWithBuiltins(arena.allocator(), "loop x y z body"));
}

test "while: terminates when condition is none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "while $none 1");
    try std.testing.expect(result == null);
}

test "while: re-evaluates condition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (fillby 3 (proc (while $none 1) 7))");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "loop says how many arguments it got" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "loop 1", .message = "'loop' expects 2 or 3 arguments, got 1" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.message, try testing.runtimeErrorMessage(memory, case.source));
}
