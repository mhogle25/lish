const std = @import("std");
const exec = @import("../exec.zig");
const ast = @import("../ast.zig");
const val = @import("../value.zig");
const helpers = @import("helpers.zig");

const Value = val.Value;
const Args = exec.Args;
const ExecutionError = exec.ExecutionError;
const Thunk = exec.Thunk;
const Registry = exec.Registry;
const Operation = exec.Operation;
const Param = exec.Param;
const Allocator = std.mem.Allocator;

const x_variadic = [_]Param{.{ .name = "x", .type = .{ .one_of = .{ .members = &.{ .any, .none } } }, .arity = .variadic }};
const start_end_step = [_]Param{ .{ .name = "start", .type = .int }, .{ .name = "end", .type = .int }, .{ .name = "step", .type = .int, .arity = .optional } };
const list_param = [_]Param{.{ .name = "list", .type = .list }};
const collection_param = [_]Param{.{ .name = "collection", .type = .collection }};
const n_collection = [_]Param{ .{ .name = "n", .type = .int }, .{ .name = "collection", .type = .collection } };

const FLAT_ID = "flat";
const FLATTEN_ID = "flatten";
const RANGE_ID = "range";
const UNTIL_ID = "until";
const SORT_ID = "sort";
const SORTBY_ID = "sortby";
const SORTWITH_ID = "sortwith";
const FILLBY_ID = "fillby";
const LENGTH_ID = "length";
const FIRST_ID = "first";
const LAST_ID = "last";
const REST_ID = "rest";
const AT_ID = "at";
const REVERSE_ID = "reverse";
const TAKE_ID = "take";
const DROP_ID = "drop";
const SLICE_ID = "slice";
const ZIP_ID = "zip";

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const group = registry.group(allocator, "lists");

    // List construction / traversal
    try group.register(ast.LIST_ID, Operation.fromFn(listOp, .{
        .signature = .{ .params = &x_variadic, .returns = .list },
        .description = "Collect all arguments into a list.",
    }));

    try group.register(FLAT_ID, Operation.fromFn(flatOp, .{
        .signature = .{ .params = &x_variadic, .returns = .list },
        .description = "Concatenate arguments into one list, splicing in one level of nested lists.",
    }));

    try group.register(FLATTEN_ID, Operation.fromFn(flattenOp, .{
        .signature = .{ .params = &x_variadic, .returns = .list },
        .description = "Concatenate arguments into one list, splicing nested lists at any depth.",
    }));

    try group.register(RANGE_ID, Operation.fromFn(rangeOp, .{
        .signature = .{ .params = &start_end_step, .returns = .list },
        .description = "List of integers from start to end inclusive, with an optional step.",
    }));

    try group.register(UNTIL_ID, Operation.fromFn(untilOp, .{
        .signature = .{ .params = &start_end_step, .returns = .list },
        .description = "List of integers from start up to but excluding end, with an optional step.",
    }));

    try group.register(SORT_ID, Operation.fromFn(sortOp, .{
        .signature = .{ .params = &list_param, .returns = .list },
        .description = "Sort a list in ascending order.",
    }));

    try group.register(SORTBY_ID, Operation.fromFn(sortbyOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "name", .role = .binding }, Param{ .name = "list", .type = .list }, Param{ .name = "body", .role = .body } }, .returns = .list },
        .description = "Sort a list ascending by the key the body computes for each element bound to name.",
    }));

    try group.register(SORTWITH_ID, Operation.fromFn(sortwithOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "a", .role = .binding }, Param{ .name = "b", .role = .binding }, Param{ .name = "list", .type = .list }, Param{ .name = "body", .role = .body } }, .returns = .list },
        .description = "Sort a list using a comparator body that returns negative, zero, or positive for the pair bound to a and b.",
    }));

    try group.register(FILLBY_ID, Operation.fromFn(fillbyOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "name", .role = .binding, .arity = .optional }, Param{ .name = "n", .type = .int }, Param{ .name = "body", .role = .body } }, .returns = .list },
        .description = "Build a list of n elements from the body; the 3-arg form binds the slot index to name.",
    }));

    // Collection access
    try group.register(LENGTH_ID, Operation.fromFn(lengthOp, .{
        .signature = .{ .params = &collection_param, .returns = .int },
        .description = "Number of elements in a list or characters in a string.",
    }));

    try group.register(FIRST_ID, Operation.fromFn(firstOp, .{
        .signature = .{ .params = &collection_param, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "First element of a list, or first character of a string; else $none.",
    }));

    try group.register(LAST_ID, Operation.fromFn(lastOp, .{
        .signature = .{ .params = &collection_param, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Last element of a list, or last character of a string; else $none.",
    }));

    try group.register(REST_ID, Operation.fromFn(restOp, .{
        .signature = .{ .params = &collection_param, .returns = .collection },
        .description = "A list without its first element, or a string without its first character.",
    }));

    try group.register(AT_ID, Operation.fromFn(atOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "index", .type = .int }, Param{ .name = "collection", .type = .collection } }, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Element at the index in a list or string, else $none.",
    }));

    try group.register(REVERSE_ID, Operation.fromFn(reverseOp, .{
        .signature = .{ .params = &collection_param, .returns = .collection },
        .description = "Reverse a list or string.",
    }));

    try group.register(TAKE_ID, Operation.fromFn(takeOp, .{
        .signature = .{ .params = &n_collection, .returns = .collection },
        .description = "First n elements of a list or characters of a string.",
    }));

    try group.register(DROP_ID, Operation.fromFn(dropOp, .{
        .signature = .{ .params = &n_collection, .returns = .collection },
        .description = "Collection with the first n elements or characters removed.",
    }));

    try group.register(SLICE_ID, Operation.fromFn(sliceOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "start", .type = .int }, Param{ .name = "end", .type = .int }, Param{ .name = "collection", .type = .collection } }, .returns = .collection },
        .description = "Sub-range of a list or string from start up to but excluding end.",
    }));

    try group.register(ZIP_ID, Operation.fromFn(zipOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "a", .type = .list }, Param{ .name = "b", .type = .list } }, .returns = .list },
        .description = "Pair up two lists element-wise into a list of two-element lists, truncating to the shorter.",
    }));
}

fn listOp(args: Args) ExecutionError!?Value {
    try helpers.checkListLength(args.env, args.count());
    const items = try args.env.allocator.alloc(?Value, args.count());
    for (0..args.count()) |i| {
        items[i] = try args.at(i).get();
    }
    return .{ .list = items };
}

fn flatOp(args: Args) ExecutionError!?Value {
    var result = std.ArrayList(?Value).empty;
    for (0..args.count()) |i| {
        const maybe_value = try args.at(i).get();
        if (maybe_value) |value| {
            if (value.asList()) |items| {
                for (items) |item| {
                    try helpers.checkListLength(args.env, result.items.len + 1);
                    try result.append(args.env.allocator, item);
                }
            } else {
                try helpers.checkListLength(args.env, result.items.len + 1);
                try result.append(args.env.allocator, value);
            }
        } else {
            try helpers.checkListLength(args.env, result.items.len + 1);
            try result.append(args.env.allocator, null);
        }
    }
    return .{ .list = result.items };
}

fn lengthOp(args: Args) ExecutionError!?Value {
    try args.expectCount(LENGTH_ID, 1);
    const value = try args.at(0).resolve(LENGTH_ID);
    return switch (value) {
        .list => |items| .{ .int = @intCast(items.len) },
        .string => |text| .{ .int = @intCast(text.len) },
        else => args.env.failFmt(.type_mismatch, "'" ++ LENGTH_ID ++ "' expects a list or string, got {s}", .{value.typeName()}),
    };
}

fn firstOp(args: Args) ExecutionError!?Value {
    try args.expectCount(FIRST_ID, 1);
    const value = try args.at(0).resolve(FIRST_ID);
    return switch (value) {
        .list => |items| if (items.len == 0) null else items[0],
        .string => |text| if (text.len == 0) null else .{ .string = text[0..1] },
        else => args.env.failFmt(.type_mismatch, "'" ++ FIRST_ID ++ "' expects a list or string, got {s}", .{value.typeName()}),
    };
}

fn restOp(args: Args) ExecutionError!?Value {
    try args.expectCount(REST_ID, 1);
    const value = try args.at(0).resolve(REST_ID);
    return switch (value) {
        .list => |items| if (items.len <= 1) .{ .list = &.{} } else .{ .list = items[1..] },
        .string => |text| if (text.len <= 1) .{ .string = "" } else .{ .string = text[1..] },
        else => args.env.failFmt(.type_mismatch, "'" ++ REST_ID ++ "' expects a list or string, got {s}", .{value.typeName()}),
    };
}

fn atOp(args: Args) ExecutionError!?Value {
    try args.expectCount(AT_ID, 2);
    const index_value = try args.at(0).resolve(AT_ID);
    const index = index_value.getI() catch return args.env.failFmt(.type_mismatch, "'" ++ AT_ID ++ "' expects an integer index, got {s}", .{index_value.typeName()});
    if (index < 0) return null;
    const collection = try args.at(1).resolve(AT_ID);
    return switch (collection) {
        .list => |items| {
            if (index >= @as(i64, @intCast(items.len))) return null;
            return items[@intCast(index)];
        },
        .string => |text| {
            if (index >= @as(i64, @intCast(text.len))) return null;
            const position: usize = @intCast(index);
            return .{ .string = text[position .. position + 1] };
        },
        else => args.env.failFmt(.type_mismatch, "'" ++ AT_ID ++ "' expects a list or string, got {s}", .{collection.typeName()}),
    };
}

fn reverseOp(args: Args) ExecutionError!?Value {
    try args.expectCount(REVERSE_ID, 1);
    const value = try args.at(0).resolve(REVERSE_ID);
    const allocator = args.env.allocator;
    return switch (value) {
        .list => |items| {
            const reversed = try allocator.alloc(?Value, items.len);
            for (items, 0..) |item, i| {
                reversed[items.len - 1 - i] = item;
            }
            return .{ .list = reversed };
        },
        .string => |text| {
            const reversed = try allocator.alloc(u8, text.len);
            for (text, 0..) |character, i| {
                reversed[text.len - 1 - i] = character;
            }
            return .{ .string = reversed };
        },
        else => args.env.failFmt(.type_mismatch, "'" ++ REVERSE_ID ++ "' expects a list or string, got {s}", .{value.typeName()}),
    };
}

fn rangeOp(args: Args) ExecutionError!?Value {
    const count = args.count();
    if (count < 2 or count > 3) return args.env.failFmt(.arity_mismatch, "'" ++ RANGE_ID ++ "' expects 2 or 3 arguments, got {d}", .{count});

    const start_value = try args.at(0).resolve(RANGE_ID);
    const end_value = try args.at(1).resolve(RANGE_ID);
    const start = start_value.asInt() orelse return args.env.failFmt(.type_mismatch, "'" ++ RANGE_ID ++ "' expects integers, got {s}", .{start_value.typeName()});
    const end = end_value.asInt() orelse return args.env.failFmt(.type_mismatch, "'" ++ RANGE_ID ++ "' expects integers, got {s}", .{end_value.typeName()});

    var step: i64 = if (start <= end) 1 else -1;
    if (count == 3) {
        const step_value = try args.at(2).resolve(RANGE_ID);
        step = step_value.asInt() orelse return args.env.failFmt(.type_mismatch, "'" ++ RANGE_ID ++ "' expects an integer step, got {s}", .{step_value.typeName()});
        if (step == 0) return args.env.fail(.arithmetic, "'" ++ RANGE_ID ++ "' step cannot be zero");
    }

    const allocator = args.env.allocator;
    var items = std.ArrayList(?Value).empty;

    var current = start;
    while (true) {
        const done = if (step > 0) current > end else current < end;
        if (done) break;
        try helpers.checkListLength(args.env, items.items.len + 1);
        try items.append(allocator, .{ .int = current });

        current = std.math.add(i64, current, step) catch break;
    }

    return .{ .list = items.items };
}

fn untilOp(args: Args) ExecutionError!?Value {
    const count = args.count();
    if (count < 2 or count > 3) return args.env.failFmt(.arity_mismatch, "'" ++ UNTIL_ID ++ "' expects 2 or 3 arguments, got {d}", .{count});

    const start_value = try args.at(0).resolve(UNTIL_ID);
    const end_value = try args.at(1).resolve(UNTIL_ID);
    const start = start_value.asInt() orelse return args.env.failFmt(.type_mismatch, "'" ++ UNTIL_ID ++ "' expects integers, got {s}", .{start_value.typeName()});
    const end = end_value.asInt() orelse return args.env.failFmt(.type_mismatch, "'" ++ UNTIL_ID ++ "' expects integers, got {s}", .{end_value.typeName()});

    var step: i64 = if (start <= end) 1 else -1;
    if (count == 3) {
        const step_value = try args.at(2).resolve(UNTIL_ID);
        step = step_value.asInt() orelse return args.env.failFmt(.type_mismatch, "'" ++ UNTIL_ID ++ "' expects an integer step, got {s}", .{step_value.typeName()});
        if (step == 0) return args.env.fail(.arithmetic, "'" ++ UNTIL_ID ++ "' step cannot be zero");
    }

    const allocator = args.env.allocator;
    var items = std.ArrayList(?Value).empty;

    var current = start;
    while (true) {
        const done = if (step > 0) current >= end else current <= end;
        if (done) break;
        try helpers.checkListLength(args.env, items.items.len + 1);
        try items.append(allocator, .{ .int = current });

        current = std.math.add(i64, current, step) catch break;
    }

    return .{ .list = items.items };
}

fn lastOp(args: Args) ExecutionError!?Value {
    try args.expectCount(LAST_ID, 1);
    const value = try args.at(0).resolve(LAST_ID);
    return switch (value) {
        .list => |items| if (items.len == 0) null else items[items.len - 1],
        .string => |text| if (text.len == 0) null else .{ .string = text[text.len - 1 ..] },
        else => args.env.failFmt(.type_mismatch, "'" ++ LAST_ID ++ "' expects a list or string, got {s}", .{value.typeName()}),
    };
}

fn takeOp(args: Args) ExecutionError!?Value {
    try args.expectCount(TAKE_ID, 2);
    const count_value = try args.at(0).resolve(TAKE_ID);
    const take_n = count_value.getI() catch return args.env.failFmt(.type_mismatch, "'" ++ TAKE_ID ++ "' expects an integer count, got {s}", .{count_value.typeName()});
    if (take_n < 0) return args.env.fail(.invalid_argument, "'" ++ TAKE_ID ++ "' count cannot be negative");
    const value = try args.at(1).resolve(TAKE_ID);
    const take_count: usize = @intCast(take_n);
    return switch (value) {
        .list => |items| .{ .list = items[0..@min(take_count, items.len)] },
        .string => |text| .{ .string = text[0..@min(take_count, text.len)] },
        else => args.env.failFmt(.type_mismatch, "'" ++ TAKE_ID ++ "' expects a list or string, got {s}", .{value.typeName()}),
    };
}

fn dropOp(args: Args) ExecutionError!?Value {
    try args.expectCount(DROP_ID, 2);
    const count_value = try args.at(0).resolve(DROP_ID);
    const drop_n = count_value.getI() catch return args.env.failFmt(.type_mismatch, "'" ++ DROP_ID ++ "' expects an integer count, got {s}", .{count_value.typeName()});
    if (drop_n < 0) return args.env.fail(.invalid_argument, "'" ++ DROP_ID ++ "' count cannot be negative");
    const value = try args.at(1).resolve(DROP_ID);
    const drop_count: usize = @intCast(drop_n);
    return switch (value) {
        .list => |items| .{ .list = if (drop_count >= items.len) &.{} else items[drop_count..] },
        .string => |text| .{ .string = if (drop_count >= text.len) "" else text[drop_count..] },
        else => args.env.failFmt(.type_mismatch, "'" ++ DROP_ID ++ "' expects a list or string, got {s}", .{value.typeName()}),
    };
}

fn sliceOp(args: Args) ExecutionError!?Value {
    try args.expectCount(SLICE_ID, 3);
    const start_i = try args.at(0).resolveInt(SLICE_ID);
    const end_i = try args.at(1).resolveInt(SLICE_ID);
    if (start_i < 0) return args.env.fail(.invalid_argument, "'" ++ SLICE_ID ++ "' start cannot be negative");
    if (end_i < start_i) return args.env.fail(.invalid_argument, "'" ++ SLICE_ID ++ "' end cannot be before start");
    const collection = try args.at(2).resolve(SLICE_ID);
    const start: usize = @intCast(start_i);
    const end: usize = @intCast(end_i);
    return switch (collection) {
        .list => |items| .{ .list = items[@min(start, items.len)..@min(end, items.len)] },
        .string => |text| .{ .string = text[@min(start, text.len)..@min(end, text.len)] },
        else => args.env.failFmt(.type_mismatch, "'" ++ SLICE_ID ++ "' expects a list or string, got {s}", .{collection.typeName()}),
    };
}

fn zipOp(args: Args) ExecutionError!?Value {
    try args.expectCount(ZIP_ID, 2);
    const left = try args.at(0).resolveList(ZIP_ID);
    const right = try args.at(1).resolveList(ZIP_ID);

    const allocator = args.env.allocator;
    const length = @min(left.len, right.len);
    try helpers.checkListLength(args.env, length);
    const pairs = try allocator.alloc(?Value, length);
    for (0..length) |i| {
        const pair = try allocator.alloc(?Value, 2);
        pair[0] = left[i];
        pair[1] = right[i];
        pairs[i] = .{ .list = pair };
    }
    return .{ .list = pairs };
}

fn flattenInto(maybe_value: ?Value, result: *std.ArrayList(?Value), allocator: Allocator) Allocator.Error!void {
    const value = maybe_value orelse {
        try result.append(allocator, null);
        return;
    };
    const outer_items = value.asList() orelse {
        try result.append(allocator, value);
        return;
    };

    var stack = std.ArrayList(FlattenFrame).empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, .{ .items = outer_items });

    while (stack.items.len > 0) {
        const frame = &stack.items[stack.items.len - 1];
        if (frame.index >= frame.items.len) {
            _ = stack.pop();
            continue;
        }

        const item = frame.items[frame.index];
        frame.index += 1;

        const inner = item orelse {
            try result.append(allocator, null);
            continue;
        };

        switch (inner) {
            .list => |items| try stack.append(allocator, .{ .items = items }),
            else => try result.append(allocator, inner),
        }
    }
}

const FlattenFrame = struct {
    items: []const ?Value,
    index: usize = 0,
};

fn flattenOp(args: Args) ExecutionError!?Value {
    try args.expectMinCount(FLATTEN_ID, 1);
    var result = std.ArrayList(?Value).empty;
    for (0..args.count()) |i| {
        const maybe_value = try args.at(i).get();
        try flattenInto(maybe_value, &result, args.env.allocator);
        try helpers.checkListLength(args.env, result.items.len);
    }
    return .{ .list = result.items };
}

fn sortOp(args: Args) ExecutionError!?Value {
    try args.expectCount(SORT_ID, 1);
    const list = try args.at(0).resolveList(SORT_ID);
    try helpers.checkListLength(args.env, list.len);
    const allocator = args.env.allocator;
    const sorted = try allocator.dupe(?Value, list);
    std.sort.pdq(?Value, sorted, {}, helpers.naturalLessThan);
    return .{ .list = sorted };
}

fn sortbyOp(args: Args) ExecutionError!?Value {
    try args.expectCount(SORTBY_ID, 3);

    var sort_scope = exec.Scope{ .parent = args.scope };
    defer sort_scope.deinit(args.env.allocator);

    var name_buffer: [256]u8 = undefined;
    const raw_name = try args.at(0).resolveString(SORTBY_ID, &name_buffer);
    const name = try args.env.allocator.dupe(u8, raw_name);

    const list = try args.at(1).resolveList(SORTBY_ID);
    try helpers.checkListLength(args.env, list.len);
    const body = args.items[2];
    const allocator = args.env.allocator;

    const keys = try allocator.alloc(?Value, list.len);
    const item_entry = try sort_scope.getOrPut(allocator, name);
    for (list, 0..) |item, i| {
        try args.env.spendFuel();
        item_entry.* = .{ .value = item };
        keys[i] = try body.run(args.env, &sort_scope);
    }

    const indices = try allocator.alloc(usize, list.len);
    for (indices, 0..) |*index, i| index.* = i;
    const KeyContext = struct { keys: []const ?Value };
    std.sort.pdq(usize, indices, KeyContext{ .keys = keys }, struct {
        fn lessThan(context: KeyContext, left: usize, right: usize) bool {
            return helpers.naturalLessThan({}, context.keys[left], context.keys[right]);
        }
    }.lessThan);

    const sorted = try allocator.alloc(?Value, list.len);
    for (sorted, 0..) |*slot, i| slot.* = list[indices[i]];

    return .{ .list = sorted };
}

const SortWithContext = struct {
    env: *exec.Env,
    scope: *exec.Scope,
    a_entry: *exec.ScopeEntry,
    b_entry: *exec.ScopeEntry,
    body: *const Thunk,
    sticky_err: ?ExecutionError,
};

fn sortwithLessThan(context: *SortWithContext, left: ?Value, right: ?Value) bool {
    if (context.sticky_err != null) return false;
    context.env.spendFuel() catch |err| {
        context.sticky_err = err;
        return false;
    };

    context.a_entry.* = .{ .value = left };
    context.b_entry.* = .{ .value = right };

    const result = context.body.run(context.env, context.scope) catch |err| {
        context.sticky_err = err;
        return false;
    };

    if (result) |value| {
        if (value.asInt()) |int| return int < 0;
        if (value.asFloat()) |float| return float < 0;
    }
    return false;
}

fn sortwithOp(args: Args) ExecutionError!?Value {
    try args.expectCount(SORTWITH_ID, 4);

    var sort_scope = exec.Scope{ .parent = args.scope };
    defer sort_scope.deinit(args.env.allocator);

    var a_buffer: [256]u8 = undefined;
    var b_buffer: [256]u8 = undefined;
    const raw_a = try args.at(0).resolveString(SORTWITH_ID, &a_buffer);
    const raw_b = try args.at(1).resolveString(SORTWITH_ID, &b_buffer);
    const a_name = try args.env.allocator.dupe(u8, raw_a);
    const b_name = try args.env.allocator.dupe(u8, raw_b);

    const list = try args.at(2).resolveList(SORTWITH_ID);
    try helpers.checkListLength(args.env, list.len);

    try sort_scope.setValue(args.env.allocator, a_name, null);
    try sort_scope.setValue(args.env.allocator, b_name, null);
    const a_entry = try sort_scope.getOrPut(args.env.allocator, a_name);
    const b_entry = try sort_scope.getOrPut(args.env.allocator, b_name);

    const sorted = try args.env.allocator.dupe(?Value, list);
    var context = SortWithContext{
        .env = args.env,
        .scope = &sort_scope,
        .a_entry = a_entry,
        .b_entry = b_entry,
        .body = args.items[3],
        .sticky_err = null,
    };

    std.sort.pdq(?Value, sorted, &context, sortwithLessThan);

    if (context.sticky_err) |err| return err;
    return .{ .list = sorted };
}

fn fillbyOp(args: Args) ExecutionError!?Value {
    const argument_count = args.count();
    if (argument_count != 2 and argument_count != 3) return args.env.failFmt(.arity_mismatch, "'" ++ FILLBY_ID ++ "' expects 2 or 3 arguments, got {d}", .{argument_count});

    const allocator = args.env.allocator;

    if (argument_count == 2) {
        const n_value = try args.at(0).resolve(FILLBY_ID);
        const count = n_value.getI() catch return args.env.failFmt(.type_mismatch, "'" ++ FILLBY_ID ++ "' expects an integer count, got {s}", .{n_value.typeName()});
        if (count < 0) return args.env.fail(.invalid_argument, "'" ++ FILLBY_ID ++ "' count cannot be negative");

        try helpers.checkListLength(args.env, @intCast(count));
        const items = try allocator.alloc(?Value, @intCast(count));
        for (items) |*slot| {
            try args.env.spendFuel();
            slot.* = try args.at(1).get();
        }
        return .{ .list = items };
    }

    var iteration_scope = exec.Scope{ .parent = args.scope };
    defer iteration_scope.deinit(allocator);

    var name_buffer: [256]u8 = undefined;
    const raw_name = try args.at(0).resolveString(FILLBY_ID, &name_buffer);
    const name = try allocator.dupe(u8, raw_name);

    const n_value = try args.at(1).resolve(FILLBY_ID);
    const count = n_value.getI() catch return args.env.failFmt(.type_mismatch, "'" ++ FILLBY_ID ++ "' expects an integer count, got {s}", .{n_value.typeName()});
    if (count < 0) return args.env.fail(.invalid_argument, "'" ++ FILLBY_ID ++ "' count cannot be negative");

    try helpers.checkListLength(args.env, @intCast(count));
    const body = args.items[2];
    const items = try allocator.alloc(?Value, @intCast(count));
    const index_entry = try iteration_scope.getOrPut(allocator, name);
    for (items, 0..) |*slot, index| {
        try args.env.spendFuel();
        index_entry.* = .{ .value = .{ .int = @intCast(index) } };
        slot.* = try body.run(args.env, &iteration_scope);
    }
    return .{ .list = items };
}

const testing = @import("testing.zig");

test "list: construction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "list 1 2 3");
    const items = result.?.list;
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqual(@as(i64, 1), items[0].?.int);
    try std.testing.expectEqual(@as(i64, 2), items[1].?.int);
    try std.testing.expectEqual(@as(i64, 3), items[2].?.int);
}

test "list: length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length [1 2 3]");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "list: flat" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "flat 1 [2 3] 4");
    const items = result.?.list;
    try std.testing.expectEqual(@as(usize, 4), items.len);
}

test "list: first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "first [10 20 30]");
    try std.testing.expectEqual(@as(i64, 10), result.?.int);
}

test "list: first on empty list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "first []");
    try std.testing.expect(result == null);
}

test "list: rest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (rest [10 20 30])");
    try std.testing.expectEqual(@as(i64, 2), result.?.int);
}

test "list: rest on single element" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (rest [10])");
    try std.testing.expectEqual(@as(i64, 0), result.?.int);
}

test "list: rest on empty list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (rest [])");
    try std.testing.expectEqual(@as(i64, 0), result.?.int);
}

test "list: at" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "at 1 [10 20 30]");
    try std.testing.expectEqual(@as(i64, 20), result.?.int);
}

test "list: at out of bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "at 5 [10 20 30]");
    try std.testing.expect(result == null);
}

test "list: at negative index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "at (- 0 1) [10 20 30]");
    try std.testing.expect(result == null);
}

test "list: reverse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "first (reverse [10 20 30])");
    try std.testing.expectEqual(@as(i64, 30), result.?.int);
}

test "list: range inclusive" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (range 1 5)");
    try std.testing.expectEqual(@as(i64, 5), result.?.int);
}

test "list: range with step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "at 2 (range 0 10 3)");
    try std.testing.expectEqual(@as(i64, 6), result.?.int);
}

test "list: range descending" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "first (range 5 1)");
    try std.testing.expectEqual(@as(i64, 5), result.?.int);
}

test "list: range start > end returns empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (range 5 1 1)");
    try std.testing.expectEqual(@as(i64, 0), result.?.int);
}

test "list: until exclusive" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (until 1 5)");
    try std.testing.expectEqual(@as(i64, 4), result.?.int);
}

test "list: until same start and end" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (until 5 5)");
    try std.testing.expectEqual(@as(i64, 0), result.?.int);
}

test "collection: last list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "last [10 20 30]");
    try std.testing.expectEqual(@as(i64, 30), result.?.int);
}

test "collection: last empty list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "last []");
    try std.testing.expect(result == null);
}

test "collection: last string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "last \"hello\"");
    try std.testing.expectEqualStrings("o", result.?.string);
}

test "collection: take" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (take 2 [10 20 30])");
    try std.testing.expectEqual(@as(i64, 2), result.?.int);
}

test "collection: take more than length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (take 10 [1 2 3])");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "collection: drop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "first (drop 2 [10 20 30])");
    try std.testing.expectEqual(@as(i64, 30), result.?.int);
}

test "collection: drop more than length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (drop 10 [1 2 3])");
    try std.testing.expectEqual(@as(i64, 0), result.?.int);
}

test "collection: zip equal length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (zip [1 2 3] [4 5 6])");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "collection: zip truncates to shorter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (zip [1 2] [4 5 6 7])");
    try std.testing.expectEqual(@as(i64, 2), result.?.int);
}

test "collection: zip pair contents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "at 0 (at 0 (zip [10 20] [30 40]))");
    try std.testing.expectEqual(@as(i64, 10), result.?.int);
}

test "collection: flatten deep" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (flatten [[1 2] [3 [4 5]]])");
    try std.testing.expectEqual(@as(i64, 5), result.?.int);
}

test "collection: flatten variadic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (flatten [1 2] [3 4])");
    try std.testing.expectEqual(@as(i64, 4), result.?.int);
}

test "collection: flatten handles deep nesting without native recursion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (flatten (fold acc 0 x 100000 (list :acc)))");
    try std.testing.expectEqual(@as(i64, 1), result.?.int);
}

test "collection: flatten vs flat" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const flat_result = try testing.evaluateWithBuiltins(arena.allocator(), "length (flat [1 2] [3 [4 5]])");
    try std.testing.expectEqual(@as(i64, 4), flat_result.?.int);
    const flatten_result = try testing.evaluateWithBuiltins(arena.allocator(), "length (flatten [1 2] [3 [4 5]])");
    try std.testing.expectEqual(@as(i64, 5), flatten_result.?.int);
}

test "collection: sort integers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "first (sort [3 1 2])");
    try std.testing.expectEqual(@as(i64, 1), result.?.int);
}

test "collection: sort strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "first (sort [\"banana\" \"apple\" \"cherry\"])");
    try std.testing.expectEqualStrings("apple", result.?.string);
}

test "collection: sort mixes ints and floats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "sort [2 1.5 1]");
    const items = result.?.list;
    try std.testing.expectEqual(@as(i64, 1), items[0].?.int);
    try std.testing.expectEqual(@as(f64, 1.5), items[1].?.float);
    try std.testing.expectEqual(@as(i64, 2), items[2].?.int);
}

test "collection: sort puts none first, then numbers, then strings, then lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "sort [[1] \"b\" 2 $none \"a\" 1.5]");
    const items = result.?.list;
    try std.testing.expectEqual(@as(usize, 6), items.len);
    try std.testing.expect(items[0] == null);
    try std.testing.expectEqual(@as(f64, 1.5), items[1].?.float);
    try std.testing.expectEqual(@as(i64, 2), items[2].?.int);
    try std.testing.expectEqualStrings("a", items[3].?.string);
    try std.testing.expectEqualStrings("b", items[4].?.string);
    try std.testing.expectEqual(@as(i64, 1), items[5].?.list[0].?.int);
}

test "collection: sort puts NaN after every other number, wherever it starts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "sort [3 (** -1 0.5) 1 2]", "sort [(** -1 0.5) 3 1 2]", "sort [3 1 2 (** -1 0.5)]" }) |source| {
        const items = (try testing.evaluateWithBuiltins(arena.allocator(), source)).?.list;
        try std.testing.expectEqual(@as(i64, 1), items[0].?.int);
        try std.testing.expectEqual(@as(i64, 2), items[1].?.int);
        try std.testing.expectEqual(@as(i64, 3), items[2].?.int);
        try std.testing.expect(std.math.isNan(items[3].?.float));
    }

    const mixed = (try testing.evaluateWithBuiltins(arena.allocator(), "sort [\"a\" (** -1 0.5) 1]")).?.list;
    try std.testing.expectEqual(@as(i64, 1), mixed[0].?.int);
    try std.testing.expect(std.math.isNan(mixed[1].?.float));
    try std.testing.expectEqualStrings("a", mixed[2].?.string);
}

test "collection: sortby puts NaN keys after every other key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const items = (try testing.evaluateWithBuiltins(arena.allocator(), "sortby x [1 2 3 4 5 6] (if (is (% :x 3) 0) (** -1 0.5) (- 0 :x))")).?.list;
    try std.testing.expectEqual(@as(i64, 5), items[0].?.int);
    try std.testing.expectEqual(@as(i64, 4), items[1].?.int);
    try std.testing.expectEqual(@as(i64, 2), items[2].?.int);
    try std.testing.expectEqual(@as(i64, 1), items[3].?.int);
    try std.testing.expect(@rem(items[4].?.int, 3) == 0 and @rem(items[5].?.int, 3) == 0);
}

test "collection: sort orders ints past 2^53 exactly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "sort [9007199254740993 9007199254740992 9007199254740993]");
    const items = result.?.list;
    try std.testing.expectEqual(@as(i64, 9007199254740992), items[0].?.int);
    try std.testing.expectEqual(@as(i64, 9007199254740993), items[1].?.int);
    try std.testing.expectEqual(@as(i64, 9007199254740993), items[2].?.int);
}

test "sortby: key-based ascending" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "sortby x [3 1 2] :x");
    const items = result.?.list;
    try std.testing.expectEqual(@as(i64, 1), items[0].?.int);
    try std.testing.expectEqual(@as(i64, 2), items[1].?.int);
    try std.testing.expectEqual(@as(i64, 3), items[2].?.int);
}

test "sortby: by computed key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "sortby x [1 3 2] (- 0 :x)");
    const items = result.?.list;
    try std.testing.expectEqual(@as(i64, 3), items[0].?.int);
    try std.testing.expectEqual(@as(i64, 2), items[1].?.int);
    try std.testing.expectEqual(@as(i64, 1), items[2].?.int);
}

test "sortby: empty list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "sortby x [] :x");
    try std.testing.expectEqual(@as(usize, 0), result.?.list.len);
}

test "sortby: wrong arg count fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "sortby x [1 2 3]");
    try std.testing.expectError(error.RuntimeError, result);
}

test "sortwith: ascending via compare" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "sortwith a b [3 1 4 1 5 9 2 6] (compare :a :b)");
    const items = result.?.list;
    try std.testing.expectEqual(@as(usize, 8), items.len);
    try std.testing.expectEqual(@as(i64, 1), items[0].?.int);
    try std.testing.expectEqual(@as(i64, 1), items[1].?.int);
    try std.testing.expectEqual(@as(i64, 9), items[7].?.int);
}

test "sortwith: descending via reversed compare" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "sortwith a b [3 1 2] (compare :b :a)");
    const items = result.?.list;
    try std.testing.expectEqual(@as(i64, 3), items[0].?.int);
    try std.testing.expectEqual(@as(i64, 2), items[1].?.int);
    try std.testing.expectEqual(@as(i64, 1), items[2].?.int);
}

test "sortwith: multi-criteria via or-chain with isnt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(),
        \\sortwith a b [21 13 11 22]
        \\    (or (isnt (compare (/ :a 10) (/ :b 10)) 0)
        \\        (compare (% :a 10) (% :b 10)))
    );
    const items = result.?.list;
    try std.testing.expectEqual(@as(i64, 11), items[0].?.int);
    try std.testing.expectEqual(@as(i64, 13), items[1].?.int);
    try std.testing.expectEqual(@as(i64, 21), items[2].?.int);
    try std.testing.expectEqual(@as(i64, 22), items[3].?.int);
}

test "sortwith: empty list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "sortwith a b [] (compare :a :b)");
    try std.testing.expectEqual(@as(usize, 0), result.?.list.len);
}

test "sortwith: wrong arg count fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "sortwith a b [1 2 3]");
    try std.testing.expectError(error.RuntimeError, result);
}

test "list: fillby length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "fillby 5 42");
    try std.testing.expectEqual(@as(usize, 5), result.?.list.len);
}

test "fillby: with index binding produces squares" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "fillby i 5 (* :i :i)");
    const items = result.?.list;
    try std.testing.expectEqual(@as(i64, 0), items[0].?.int);
    try std.testing.expectEqual(@as(i64, 1), items[1].?.int);
    try std.testing.expectEqual(@as(i64, 4), items[2].?.int);
    try std.testing.expectEqual(@as(i64, 9), items[3].?.int);
    try std.testing.expectEqual(@as(i64, 16), items[4].?.int);
}

test "slice: list middle range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (slice 1 4 [10 20 30 40 50])");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "slice: string range" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "slice 0 5 \"hello world\"");
    try std.testing.expectEqualStrings("hello", result.?.string);
}

test "slice: clamps end past length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "slice 2 99 \"abcdef\"");
    try std.testing.expectEqualStrings("cdef", result.?.string);
}

test "slice: empty when start equals end" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (slice 2 2 [1 2 3])");
    try std.testing.expectEqual(@as(i64, 0), result.?.int);
}

test "slice: end before start errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.RuntimeError, testing.evaluateWithBuiltins(arena.allocator(), "slice 5 2 [1 2 3 4 5]"));
}

test "range and until say what they got" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "range 1", .message = "'range' expects 2 or 3 arguments, got 1" },
        .{ .source = "range \"a\" 3", .message = "'range' expects integers, got string" },
        .{ .source = "range 1 2.5", .message = "'range' expects integers, got float" },
        .{ .source = "range 1 5 [2]", .message = "'range' expects an integer step, got list" },
        .{ .source = "until 1 2 3 4", .message = "'until' expects 2 or 3 arguments, got 4" },
        .{ .source = "until 0 [3]", .message = "'until' expects integers, got list" },
        .{ .source = "until 0 9 1.5", .message = "'until' expects an integer step, got float" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.message, try testing.runtimeErrorMessage(memory, case.source));
}

test "fillby says how many arguments it got" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "fillby 1", .message = "'fillby' expects 2 or 3 arguments, got 1" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.message, try testing.runtimeErrorMessage(memory, case.source));
}
