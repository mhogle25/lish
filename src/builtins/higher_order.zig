const std = @import("std");
const exec = @import("../exec.zig");
const val = @import("../value.zig");
const helpers = @import("helpers.zig");

const Value = val.Value;
const Args = exec.Args;
const ExecutionError = exec.ExecutionError;
const Registry = exec.Registry;
const Operation = exec.Operation;
const Param = exec.Param;
const Allocator = std.mem.Allocator;

const name_list_body = [_]Param{ .{ .name = "name", .role = .binding }, .{ .name = "list", .type = .list }, .{ .name = "body", .role = .body } };

const MAP_ID = "map";
const FOR_ID = "for";
const FILTER_ID = "filter";
const REDUCE_ID = "reduce";
const FOLD_ID = "fold";
const ANY_ID = "any";
const ALL_ID = "all";
const COUNT_ID = "count";
const FINDBY_ID = "findby";

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const group = registry.group(allocator, "higher_order");
    try group.register(MAP_ID, Operation.fromFn(mapOp, .{
        .signature = .{ .params = &name_list_body, .returns = .list },
        .description = "Apply the body to each element bound to name, collecting the results into a list.",
    }));

    try group.register(FOR_ID, Operation.fromFn(forOp, .{
        .signature = .{ .params = &name_list_body, .returns = .none },
        .description = "Evaluate the body for each element bound to name, discarding the results.",
    }));

    try group.register(FILTER_ID, Operation.fromFn(filterOp, .{
        .signature = .{ .params = &name_list_body, .returns = .list },
        .description = "Keep the elements for which the body bound to name is truthy.",
    }));

    try group.register(REDUCE_ID, Operation.fromFn(reduceOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "acc", .role = .binding }, Param{ .name = "init", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, Param{ .name = "item", .role = .binding }, Param{ .name = "list", .type = .list }, Param{ .name = "body", .role = .body } }, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Fold the list into a single value, binding the accumulator and each item by name.",
    }));

    try group.register(FOLD_ID, Operation.fromFn(foldOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "acc", .role = .binding }, Param{ .name = "init", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, Param{ .name = "item", .role = .binding }, Param{ .name = "n", .type = .int }, Param{ .name = "body", .role = .body } }, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Fold over the counter 0..n-1 into a single value, binding the accumulator and each item by name. Like reduce, but counts instead of materializing a list.",
    }));

    try group.register(ANY_ID, Operation.fromFn(anyOp, .{
        .signature = .{ .params = &name_list_body, .returns = .{ .one_of = .{ .members = &.{ .some, .none } } } },
        .description = "Returns $some when the body bound to name is truthy for at least one element, else $none.",
    }));

    try group.register(ALL_ID, Operation.fromFn(allOp, .{
        .signature = .{ .params = &name_list_body, .returns = .{ .one_of = .{ .members = &.{ .some, .none } } } },
        .description = "Returns $some when the body bound to name is truthy for every element, else $none.",
    }));

    try group.register(COUNT_ID, Operation.fromFn(countOp, .{
        .signature = .{ .params = &name_list_body, .returns = .int },
        .description = "Number of elements for which the body bound to name is truthy.",
    }));

    try group.register(FINDBY_ID, Operation.fromFn(findbyOp, .{
        .signature = .{ .params = &name_list_body, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "First element for which the body bound to name is truthy, else $none.",
    }));
}

fn mapOp(args: Args) ExecutionError!?Value {
    try args.expectCount(MAP_ID, 3);

    var iteration_scope = exec.Scope{ .parent = args.scope };
    defer iteration_scope.deinit(args.env.allocator);

    var name_buffer: [256]u8 = undefined;
    const raw_name = try args.at(0).resolveString(MAP_ID, &name_buffer);
    const name = try args.env.allocator.dupe(u8, raw_name);

    const list = try args.at(1).resolveList(MAP_ID);
    try helpers.checkListLength(args.env, list.len);
    const body = args.items[2];

    const results = try args.env.allocator.alloc(?Value, list.len);
    const item_entry = try iteration_scope.getOrPut(args.env.allocator, name);
    for (list, 0..) |item, i| {
        try args.env.spendFuel();
        item_entry.* = .{ .value = item };
        results[i] = try body.run(args.env, &iteration_scope);
    }
    return .{ .list = results };
}

fn forOp(args: Args) ExecutionError!?Value {
    try args.expectCount(FOR_ID, 3);

    var iteration_scope = exec.Scope{ .parent = args.scope };
    defer iteration_scope.deinit(args.env.allocator);

    var name_buffer: [256]u8 = undefined;
    const raw_name = try args.at(0).resolveString(FOR_ID, &name_buffer);
    const name = try args.env.allocator.dupe(u8, raw_name);

    const list = try args.at(1).resolveList(FOR_ID);
    const body = args.items[2];

    const item_entry = try iteration_scope.getOrPut(args.env.allocator, name);
    for (list) |item| {
        try args.env.spendFuel();
        item_entry.* = .{ .value = item };
        _ = try body.run(args.env, &iteration_scope);
    }
    return null;
}

fn filterOp(args: Args) ExecutionError!?Value {
    try args.expectCount(FILTER_ID, 3);

    var iteration_scope = exec.Scope{ .parent = args.scope };
    defer iteration_scope.deinit(args.env.allocator);

    var name_buffer: [256]u8 = undefined;
    const raw_name = try args.at(0).resolveString(FILTER_ID, &name_buffer);
    const name = try args.env.allocator.dupe(u8, raw_name);

    const list = try args.at(1).resolveList(FILTER_ID);
    const predicate = args.items[2];

    var results = std.ArrayList(?Value).empty;
    const item_entry = try iteration_scope.getOrPut(args.env.allocator, name);
    for (list) |item| {
        try args.env.spendFuel();
        item_entry.* = .{ .value = item };
        const result = try predicate.run(args.env, &iteration_scope);
        if (result != null) {
            try helpers.checkListLength(args.env, results.items.len + 1);
            try results.append(args.env.allocator, item);
        }
    }
    return .{ .list = results.items };
}

fn reduceOp(args: Args) ExecutionError!?Value {
    try args.expectCount(REDUCE_ID, 5);

    var iteration_scope = exec.Scope{ .parent = args.scope };
    defer iteration_scope.deinit(args.env.allocator);

    var accumulator_buffer: [256]u8 = undefined;
    var item_buffer: [256]u8 = undefined;
    const raw_accumulator = try args.at(0).resolveString(REDUCE_ID, &accumulator_buffer);
    const raw_item = try args.at(2).resolveString(REDUCE_ID, &item_buffer);
    const accumulator_name = try args.env.allocator.dupe(u8, raw_accumulator);
    const item_name = try args.env.allocator.dupe(u8, raw_item);

    var accumulator = try args.items[1].run(args.env, &iteration_scope);
    const list = try args.at(3).resolveList(REDUCE_ID);
    const body = args.items[4];

    try iteration_scope.setValue(args.env.allocator, accumulator_name, null);
    try iteration_scope.setValue(args.env.allocator, item_name, null);
    const accumulator_entry = try iteration_scope.getOrPut(args.env.allocator, accumulator_name);
    const item_entry = try iteration_scope.getOrPut(args.env.allocator, item_name);

    for (list) |item| {
        try args.env.spendFuel();
        accumulator_entry.* = .{ .value = accumulator };
        item_entry.* = .{ .value = item };
        accumulator = try body.run(args.env, &iteration_scope);
    }
    return accumulator;
}

fn foldOp(args: Args) ExecutionError!?Value {
    try args.expectCount(FOLD_ID, 5);

    var iteration_scope = exec.Scope{ .parent = args.scope };
    defer iteration_scope.deinit(args.env.allocator);

    var accumulator_buffer: [256]u8 = undefined;
    var item_buffer: [256]u8 = undefined;
    const raw_accumulator = try args.at(0).resolveString(FOLD_ID, &accumulator_buffer);
    const raw_item = try args.at(2).resolveString(FOLD_ID, &item_buffer);
    const accumulator_name = try args.env.allocator.dupe(u8, raw_accumulator);
    const item_name = try args.env.allocator.dupe(u8, raw_item);

    var accumulator = try args.items[1].run(args.env, &iteration_scope);
    const count = try args.at(3).resolveInt(FOLD_ID);
    const body = args.items[4];

    try iteration_scope.setValue(args.env.allocator, accumulator_name, null);
    try iteration_scope.setValue(args.env.allocator, item_name, null);
    const accumulator_entry = try iteration_scope.getOrPut(args.env.allocator, accumulator_name);
    const item_entry = try iteration_scope.getOrPut(args.env.allocator, item_name);

    var i: i64 = 0;
    while (i < count) : (i += 1) {
        try args.env.spendFuel();
        accumulator_entry.* = .{ .value = accumulator };
        item_entry.* = .{ .value = .{ .int = i } };
        accumulator = try body.run(args.env, &iteration_scope);
    }
    return accumulator;
}

fn anyOp(args: Args) ExecutionError!?Value {
    try args.expectCount(ANY_ID, 3);

    var iteration_scope = exec.Scope{ .parent = args.scope };
    defer iteration_scope.deinit(args.env.allocator);

    var name_buffer: [256]u8 = undefined;
    const raw_name = try args.at(0).resolveString(ANY_ID, &name_buffer);
    const name = try args.env.allocator.dupe(u8, raw_name);

    const list = try args.at(1).resolveList(ANY_ID);
    const predicate = args.items[2];

    const item_entry = try iteration_scope.getOrPut(args.env.allocator, name);
    for (list) |item| {
        try args.env.spendFuel();
        item_entry.* = .{ .value = item };
        const result = try predicate.run(args.env, &iteration_scope);
        if (result != null) return val.some();
    }
    return null;
}

fn allOp(args: Args) ExecutionError!?Value {
    try args.expectCount(ALL_ID, 3);

    var iteration_scope = exec.Scope{ .parent = args.scope };
    defer iteration_scope.deinit(args.env.allocator);

    var name_buffer: [256]u8 = undefined;
    const raw_name = try args.at(0).resolveString(ALL_ID, &name_buffer);
    const name = try args.env.allocator.dupe(u8, raw_name);

    const list = try args.at(1).resolveList(ALL_ID);
    const predicate = args.items[2];

    const item_entry = try iteration_scope.getOrPut(args.env.allocator, name);
    for (list) |item| {
        try args.env.spendFuel();
        item_entry.* = .{ .value = item };
        const result = try predicate.run(args.env, &iteration_scope);
        if (result == null) return null;
    }
    return val.some();
}

fn countOp(args: Args) ExecutionError!?Value {
    try args.expectCount(COUNT_ID, 3);

    var iteration_scope = exec.Scope{ .parent = args.scope };
    defer iteration_scope.deinit(args.env.allocator);

    var name_buffer: [256]u8 = undefined;
    const raw_name = try args.at(0).resolveString(COUNT_ID, &name_buffer);
    const name = try args.env.allocator.dupe(u8, raw_name);

    const list = try args.at(1).resolveList(COUNT_ID);
    const predicate = args.items[2];

    var tally: i64 = 0;
    const item_entry = try iteration_scope.getOrPut(args.env.allocator, name);
    for (list) |item| {
        try args.env.spendFuel();
        item_entry.* = .{ .value = item };
        const result = try predicate.run(args.env, &iteration_scope);
        if (result != null) tally += 1;
    }
    return .{ .int = tally };
}

fn findbyOp(args: Args) ExecutionError!?Value {
    try args.expectCount(FINDBY_ID, 3);

    var find_scope = exec.Scope{ .parent = args.scope };
    defer find_scope.deinit(args.env.allocator);

    var name_buffer: [256]u8 = undefined;
    const raw_name = try args.at(0).resolveString(FINDBY_ID, &name_buffer);
    const name = try args.env.allocator.dupe(u8, raw_name);

    const list = try args.at(1).resolveList(FINDBY_ID);

    const item_entry = try find_scope.getOrPut(args.env.allocator, name);
    for (list) |item| {
        try args.env.spendFuel();
        item_entry.* = .{ .value = item };
        const matched = try args.items[2].run(args.env, &find_scope);
        if (matched != null) return item;
    }

    return null;
}

const testing = @import("testing.zig");

test "higher-order: map" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (map s [\"ab\" \"cde\"] (length :s))");
    try std.testing.expectEqual(@as(i64, 2), result.?.int);
}

test "higher-order: map applies body per element" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "map x [1 2 3] (* :x 2)");
    const items = result.?.list;
    try std.testing.expectEqual(@as(i64, 2), items[0].?.int);
    try std.testing.expectEqual(@as(i64, 4), items[1].?.int);
    try std.testing.expectEqual(@as(i64, 6), items[2].?.int);
}

test "higher-order: apply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "apply \"+\" [1 2 3]");
    try std.testing.expectEqual(@as(i64, 6), result.?.int);
}

test "higher-order: filter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (filter x [$some $none $some] (not :x))");
    try std.testing.expectEqual(@as(i64, 1), result.?.int);
}

test "higher-order: reduce sum" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "reduce acc 0 x [1 2 3 4 5] (+ :acc :x)");
    try std.testing.expectEqual(@as(i64, 15), result.?.int);
}

test "higher-order: reduce with multiply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "reduce acc 1 x [2 3 4] (* :acc :x)");
    try std.testing.expectEqual(@as(i64, 24), result.?.int);
}

test "higher-order: reduce with the same name for both binds the item" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "reduce x 0 x [1 2 3] :x");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "higher-order: fold with the same name for both binds the index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "fold x 100 x 3 :x");
    try std.testing.expectEqual(@as(i64, 2), result.?.int);
}

test "higher-order: reduce's initial value sees an outer binding of the accumulator name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let acc 10 (reduce acc :acc x [1 2] (+ :acc :x))");
    try std.testing.expectEqual(@as(i64, 13), result.?.int);
}

test "higher-order: fold's initial value sees an outer binding of the accumulator name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let acc 10 (fold acc :acc x 3 (+ :acc :x))");
    try std.testing.expectEqual(@as(i64, 13), result.?.int);
}

test "higher-order: fold counts without a list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "fold acc 0 x 5 (+ :acc (* :x :x))");
    try std.testing.expectEqual(@as(i64, 30), result.?.int);
}

test "higher-order: fold with n<=0 returns init" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "fold acc 99 x 0 (+ :acc :x)");
    try std.testing.expectEqual(@as(i64, 99), result.?.int);
}

test "higher-order: any truthy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "any x [1 3 4] (even :x)");
    try std.testing.expect(result != null);
}

test "higher-order: any falsy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "any x [1 3 5] (even :x)");
    try std.testing.expect(result == null);
}

test "higher-order: all truthy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "all x [2 4 6] (even :x)");
    try std.testing.expect(result != null);
}

test "higher-order: all falsy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "all x [2 3 6] (even :x)");
    try std.testing.expect(result == null);
}

test "higher-order: count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "count x [1 2 3 4 5 6] (even :x)");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "findby: first match" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "findby x [1 2 3 4 5] (> :x 2)");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "findby: no match returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "findby x [1 2 3] (> :x 100)");
    try std.testing.expect(result == null);
}

test "findby: empty list returns null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "findby x [] (> :x 0)");
    try std.testing.expect(result == null);
}

test "findby: predicate sees outer binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let threshold 3 (findby x [1 2 3 4 5] (> :x :threshold))");
    try std.testing.expectEqual(@as(i64, 4), result.?.int);
}

test "findby: returns first non-zero in compare chain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "findby x [0 0 -1 1 0] (isnt :x 0)");
    try std.testing.expectEqual(@as(i64, -1), result.?.int);
}

test "findby: wrong arg count fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "findby x [1 2 3]");
    try std.testing.expectError(error.RuntimeError, result);
}
