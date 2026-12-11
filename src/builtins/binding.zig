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

const LET_ID = "let";
const UNPACK_ID = "unpack";
const PIPE_ID = "pipe";
const GIVEN_ID = "given";

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const group = registry.group(allocator, "binding");
    try group.register(LET_ID, Operation.fromFn(letOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "name", .role = .binding }, Param{ .name = "value", .type = .{ .one_of = .{ .members = &.{ .any, .none } } }, .arity = .variadic }, Param{ .name = "body", .role = .body } }, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } }, .binding_pairs = true },
        .description = "Bind name/value pairs in a new scope, then evaluate the trailing body in it.",
    }));

    try group.register(UNPACK_ID, Operation.fromFn(unpackOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "name", .role = .binding, .arity = .variadic }, Param{ .name = "source", .type = .collection }, Param{ .name = "body", .role = .body } }, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Bind each name to the source's positional element (a list or string; $none past the end, extras ignored) in a new scope, then evaluate the body. Panics if source is not a list or string.",
    }));

    try group.register(PIPE_ID, Operation.fromFn(pipeOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "name", .role = .binding }, Param{ .name = "initial", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, Param{ .name = "step", .role = .body, .arity = .variadic } }, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Thread an initial value through each step, rebinding name to the running result.",
    }));

    try group.register(GIVEN_ID, Operation.fromFn(givenOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "name", .role = .binding }, Param{ .name = "source", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }, Param{ .name = "ok", .role = .body }, Param{ .name = "else", .role = .body, .arity = .optional } }, .returns = .{ .one_of = .{ .members = &.{ .any, .none } } } },
        .description = "Evaluate source; if non-$none bind it to name and run the ok body, else run the optional else body (or $none).",
    }));
}

fn givenOp(args: Args) ExecutionError!?Value {
    const count = args.count();
    if (count != 3 and count != 4) {
        return args.env.failFmt(.arity_mismatch, "'" ++ GIVEN_ID ++ "' expects 3 or 4 arguments (name, source, ok-body, [else-body]), got {d}", .{count});
    }

    var name_buffer: [256]u8 = undefined;
    const raw_name = try args.at(0).resolveString(GIVEN_ID, &name_buffer);

    const source = try args.items[1].run(args.env, args.scope);
    if (source) |value| {
        var bound_scope = exec.Scope{ .parent = args.scope };
        defer bound_scope.deinit(args.env.allocator);
        const name = try args.env.allocator.dupe(u8, raw_name);
        try bound_scope.setValue(args.env.allocator, name, value);
        return args.items[2].run(args.env, &bound_scope);
    }

    if (count == 4) return args.items[3].run(args.env, args.scope);
    return null;
}

fn letOp(args: Args) ExecutionError!?Value {
    const count = args.count();
    if (count < 3 or count % 2 == 0) {
        return args.env.failFmt(.arity_mismatch, "'" ++ LET_ID ++ "' expects name/value pairs and a body (an odd number of arguments, at least 3), got {d}", .{count});
    }

    var extended_scope = exec.Scope{ .parent = args.scope };
    defer extended_scope.deinit(args.env.allocator);

    const body_index = count - 1;
    var name_buffer: [256]u8 = undefined;
    var i: usize = 0;
    while (i < body_index) : (i += 2) {
        const raw_name = try args.at(i).resolveString(LET_ID, &name_buffer);
        const name = try args.env.allocator.dupe(u8, raw_name);
        const value = try args.items[i + 1].run(args.env, &extended_scope);
        try extended_scope.setValue(args.env.allocator, name, value);
    }

    return args.items[body_index].run(args.env, &extended_scope);
}

fn unpackOp(args: Args) ExecutionError!?Value {
    const count = args.count();
    if (count < 3) {
        return args.env.failFmt(.arity_mismatch, "'" ++ UNPACK_ID ++ "' expects names, a source list and a body (at least 3 arguments), got {d}", .{count});
    }

    const source_index = count - 2;
    const body_index = count - 1;
    const name_count = source_index;

    var extended_scope = exec.Scope{ .parent = args.scope };
    defer extended_scope.deinit(args.env.allocator);

    const source = (try args.items[source_index].run(args.env, &extended_scope)) orelse
        return args.env.fail(.type_mismatch, "'" ++ UNPACK_ID ++ "' expects a list or string, got none");
    const items: []const ?Value = switch (source) {
        .list => |list| list,
        .string => |text| try helpers.lettersOf(args.env.allocator, text[0..@min(text.len, name_count)]),
        else => return args.env.failFmt(.type_mismatch, "'" ++ UNPACK_ID ++ "' expects a list or string, got {s}", .{source.typeName()}),
    };

    var name_buffer: [256]u8 = undefined;
    var i: usize = 0;
    while (i < name_count) : (i += 1) {
        const raw_name = try args.at(i).resolveString(UNPACK_ID, &name_buffer);
        const name = try args.env.allocator.dupe(u8, raw_name);
        try extended_scope.setValue(args.env.allocator, name, if (i < items.len) items[i] else null);
    }

    return args.items[body_index].run(args.env, &extended_scope);
}

fn pipeOp(args: Args) ExecutionError!?Value {
    const count = args.count();
    if (count < 3) {
        return args.env.failFmt(.arity_mismatch, "'" ++ PIPE_ID ++ "' expects at least 3 arguments (name, initial value, step+), got {d}", .{count});
    }

    var pipe_scope = exec.Scope{ .parent = args.scope };
    defer pipe_scope.deinit(args.env.allocator);

    var name_buffer: [256]u8 = undefined;
    const raw_name = try args.at(0).resolveString(PIPE_ID, &name_buffer);
    const name = try args.env.allocator.dupe(u8, raw_name);

    var current = try args.items[1].run(args.env, &pipe_scope);
    const current_entry = try pipe_scope.getOrPut(args.env.allocator, name);

    var i: usize = 2;
    while (i < count) : (i += 1) {
        current_entry.* = .{ .value = current };
        current = try args.items[i].run(args.env, &pipe_scope);
    }

    return current;
}

const testing = @import("testing.zig");

test "let: basic binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let x 5 :x");
    try std.testing.expectEqual(@as(i64, 5), result.?.int);
}

test "let: value is computed once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let x (+ 1 2) :x");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "let: body uses binding multiple times" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let x 5 (+ :x :x)");
    try std.testing.expectEqual(@as(i64, 10), result.?.int);
}

test "let: string binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let greeting \"hello\" :greeting");
    try std.testing.expectEqualStrings("hello", result.?.string);
}

test "let: outer visible in inner body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let x 5 (let y :x :y)");
    try std.testing.expectEqual(@as(i64, 5), result.?.int);
}

test "let: nested bindings compose" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let x 5 (let y 10 (+ :x :y))");
    try std.testing.expectEqual(@as(i64, 15), result.?.int);
}

test "let: inner shadows outer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let x 5 (let x 10 :x)");
    try std.testing.expectEqual(@as(i64, 10), result.?.int);
}

test "let: shadow does not leak past inner body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let x 5 (+ (let x 10 :x) :x)");
    try std.testing.expectEqual(@as(i64, 15), result.?.int);
}

test "dispatch: computed head via sub-expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "(concat \"co\" \"ncat\") \"f\" \"oo\"");
    try std.testing.expectEqualStrings("foo", result.?.string);
}

test "dispatch: scope thunk as head resolves a bound op name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let op \"concat\" (:op \"f\" \"oo\")");
    try std.testing.expectEqualStrings("foo", result.?.string);
}

test "dispatch: computed scope key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let hp 42 :(concat \"h\" \"p\")");
    try std.testing.expectEqual(@as(i64, 42), result.?.int);
}

test "dispatch: indirect scope key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let hp 42 (let k \"hp\" ::k)");
    try std.testing.expectEqual(@as(i64, 42), result.?.int);
}

test "let: sibling proc expressions do not see binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "proc (let x 5 :x) :x");
    try std.testing.expectError(error.RuntimeError, result);
}

test "let: wrong arg count fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "let x 5");
    try std.testing.expectError(error.RuntimeError, result);
}

test "let: unknown reference in body fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "let x 5 :y");
    try std.testing.expectError(error.RuntimeError, result);
}

test "let: hyphenated name binds correctly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let my-val 7 (* :my-val 3)");
    try std.testing.expectEqual(@as(i64, 21), result.?.int);
}

test "let: multi-binding pairs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let a 1 b 2 (+ :a :b)");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "let: three bindings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let a 1 b 2 c 3 (+ :a (+ :b :c))");
    try std.testing.expectEqual(@as(i64, 6), result.?.int);
}

test "let: later binding sees earlier (sequential)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let a 1 b :a :b");
    try std.testing.expectEqual(@as(i64, 1), result.?.int);
}

test "let: later binding can compute from earlier" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let a 5 b (* :a 2) :b");
    try std.testing.expectEqual(@as(i64, 10), result.?.int);
}

test "let: a repeated name takes the later value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let x 1 x 2 :x");
    try std.testing.expectEqual(@as(i64, 2), result.?.int);
}

test "let: a repeated name can compute from its earlier value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let x 1 x (+ :x 10) :x");
    try std.testing.expectEqual(@as(i64, 11), result.?.int);
}

test "let: a repeated name leaves other names alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let x 1 y 5 x 2 (list :x :y)");
    const items = result.?.list;
    try std.testing.expectEqual(@as(i64, 2), items[0].?.int);
    try std.testing.expectEqual(@as(i64, 5), items[1].?.int);
}

test "let: repeated names past nine bindings take the later value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let a 1 b 2 c 3 d 4 e 5 f 6 g 7 h 8 i 9 j 10 a 100 j 200 (+ :a :j :e)");
    try std.testing.expectEqual(@as(i64, 305), result.?.int);
}

test "let: a repeated name rebinds to none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let x 1 x $none :x");
    try std.testing.expect(result == null);
}

test "let: even arg count fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "let a 1 b 2");
    try std.testing.expectError(error.RuntimeError, result);
}

test "pipe: single step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "pipe x 5 (* :x 2)");
    try std.testing.expectEqual(@as(i64, 10), result.?.int);
}

test "pipe: multi-step rebinds between steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "pipe x 5 (+ :x 3) (* :x 2)");
    try std.testing.expectEqual(@as(i64, 16), result.?.int);
}

test "pipe: chain of same-op rebinds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "pipe v 1 (+ :v 1) (+ :v 1) (+ :v 1)");
    try std.testing.expectEqual(@as(i64, 4), result.?.int);
}

test "pipe: nested pipes with different names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "pipe x 10 (pipe y (* :x 2) (+ :y 5))");
    try std.testing.expectEqual(@as(i64, 25), result.?.int);
}

test "pipe: inner pipe sees outer binding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "pipe a 7 (pipe b 3 (+ :a :b))");
    try std.testing.expectEqual(@as(i64, 10), result.?.int);
}

test "pipe: the initial value sees an outer binding of the same name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let x 5 (pipe x :x (+ :x 1))");
    try std.testing.expectEqual(@as(i64, 6), result.?.int);
}

test "pipe: too few args fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "pipe x 5");
    try std.testing.expectError(error.RuntimeError, result);
}

test "given: binds the source and runs the ok body when non-none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "given x 5 (* :x 2) 0");
    try std.testing.expectEqual(@as(i64, 10), result.?.int);
}

test "given: runs the else body when the source is none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "given x $none (* :x 2) 99");
    try std.testing.expectEqual(@as(i64, 99), result.?.int);
}

test "given: a missing else yields none on a none source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "given x $none (* :x 2)");
    try std.testing.expect(result == null);
}

test "given: the binding is not visible to the else body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "let x 7 (given x $none :x :x)");
    try std.testing.expectEqual(@as(i64, 7), result.?.int);
}

test "given: the binding does not leak past the body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "proc (given x 5 :x) :x");
    try std.testing.expectError(error.RuntimeError, result);
}

test "given: the ok body is not evaluated on a none source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "given x $none :x 1");
    try std.testing.expectEqual(@as(i64, 1), result.?.int);
}

test "given: wrong arg count fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "given x 5");
    try std.testing.expectError(error.RuntimeError, result);
}

test "unpack: binds names to positional elements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "unpack a b (list 7 8) (+ :a :b)");
    try std.testing.expectEqual(@as(i64, 15), result.?.int);
}

test "unpack: a name past the source length is none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "unpack a b c (list 1 2) :c");
    try std.testing.expect(result == null);
}

test "unpack: a name past a string's length is none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "unpack a b c \"hi\" :c");
    try std.testing.expect(result == null);
}

test "unpack: extra source elements are ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "unpack a (list 9 8 7) :a");
    try std.testing.expectEqual(@as(i64, 9), result.?.int);
}

test "unpack: destructures a string into chars" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "unpack a b \"hi\" (concat :a :b)");
    try std.testing.expectEqualStrings("hi", result.?.string);
}

test "unpack: a repeated name takes the later element" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "unpack a a (list 1 2) :a");
    try std.testing.expectEqual(@as(i64, 2), result.?.int);
}

test "unpack: a non-collection source panics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "unpack a 42 :a");
    try std.testing.expectError(error.RuntimeError, result);
}

test "unpack: a none source panics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "unpack a $none :a");
    try std.testing.expectError(error.RuntimeError, result);
}

test "given, let, unpack and pipe say how many arguments they got" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "given x 1", .message = "'given' expects 3 or 4 arguments (name, source, ok-body, [else-body]), got 2" },
        .{ .source = "let x 1", .message = "'let' expects name/value pairs and a body (an odd number of arguments, at least 3), got 2" },
        .{ .source = "let x", .message = "'let' expects name/value pairs and a body (an odd number of arguments, at least 3), got 1" },
        .{ .source = "unpack a [1]", .message = "'unpack' expects names, a source list and a body (at least 3 arguments), got 2" },
        .{ .source = "pipe x 1", .message = "'pipe' expects at least 3 arguments (name, initial value, step+), got 2" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.message, try testing.runtimeErrorMessage(memory, case.source));
}
