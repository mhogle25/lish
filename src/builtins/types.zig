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

const x_param = [_]Param{.{ .name = "x", .type = .{ .one_of = .{ .members = &.{ .any, .none } } } }};

const TYPE_ID = "type";
const INT_ID = "int";
const FLOAT_ID = "float";
const STRING_ID = "string";
const INSPECT_ID = "inspect";

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const group = registry.group(allocator, "types");

    try group.register(TYPE_ID, Operation.fromFn(typeOp, .{
        .signature = .{ .params = &x_param, .returns = .{ .one_of = .{ .members = &.{ .string, .none } } } },
        .description = "Name of a value's type: int, float, string, list, or none.",
    }));

    try group.register(INT_ID, Operation.fromFn(intOp, .{
        .signature = .{ .params = &x_param, .returns = .{ .one_of = .{ .members = &.{ .int, .none } } } },
        .description = "Convert a number or string to an integer.",
    }));

    try group.register(FLOAT_ID, Operation.fromFn(floatOp, .{
        .signature = .{ .params = &x_param, .returns = .{ .one_of = .{ .members = &.{ .float, .none } } } },
        .description = "Convert a number or string to a float.",
    }));

    try group.register(STRING_ID, Operation.fromFn(stringOp, .{
        .signature = .{ .params = &x_param, .returns = .{ .one_of = .{ .members = &.{ .string, .none } } } },
        .description = "Render a value as its plain text form.",
    }));

    try group.register(INSPECT_ID, Operation.fromFn(inspectOp, .{
        .signature = .{ .params = &x_param, .returns = .string },
        .description = "Debug representation of a value with quoted strings and list sugar; for logs and the REPL, not round-trip.",
    }));
}

fn intOp(args: Args) ExecutionError!?Value {
    try args.expectCount(INT_ID, 1);
    const maybe_value = try args.at(0).get();
    const value = maybe_value orelse return null;
    return switch (value) {
        .int => value,
        .float => |float_value| .{ .int = val.floatToInt(float_value) },
        .string => |text| {
            const parsed = std.fmt.parseInt(i64, text, 10) catch return null;
            return .{ .int = parsed };
        },
        .list => null,
    };
}

fn floatOp(args: Args) ExecutionError!?Value {
    try args.expectCount(FLOAT_ID, 1);
    const maybe_value = try args.at(0).get();
    const value = maybe_value orelse return null;
    return switch (value) {
        .float => value,
        .int => |int_value| .{ .float = @floatFromInt(int_value) },
        .string => |text| {
            const parsed = std.fmt.parseFloat(f64, text) catch return null;
            return .{ .float = parsed };
        },
        .list => null,
    };
}

fn stringOp(args: Args) ExecutionError!?Value {
    try args.expectCount(STRING_ID, 1);
    const maybe_value = try args.at(0).get();
    const value = maybe_value orelse return null;
    return switch (value) {
        .string => value,
        .int, .float, .list => {
            var number_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
            const text = try exec.textOf(args.env, STRING_ID, value, &number_text);
            return .{ .string = try args.env.allocator.dupe(u8, text) };
        },
    };
}

fn inspectOp(args: Args) ExecutionError!?Value {
    try args.expectCount(INSPECT_ID, 1);
    const maybe_value = try args.at(0).get();
    const value = maybe_value orelse return .{ .string = val.NONE_SOURCE };

    const text = value.sourceText(args.env.allocator, args.env.bounds.max_string_length) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StringTooLarge => return args.env.failFmt(.string_too_large, "'inspect': output longer than max_string_length ({?d})", .{args.env.bounds.max_string_length}),
    };
    return .{ .string = text };
}

fn typeOp(args: Args) ExecutionError!?Value {
    try args.expectCount(TYPE_ID, 1);
    const maybe_value = try args.at(0).get();
    const value = maybe_value orelse return null;
    return .{ .string = switch (value) {
        .int => "int",
        .float => "float",
        .string => "string",
        .list => "list",
    } };
}

const testing = @import("testing.zig");

test "type conversion: int from float" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "int 3.14");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "type conversion: int saturates a non-finite float instead of crashing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "int (/ 1.0 0.0)");
    try std.testing.expectEqual(std.math.maxInt(i64), result.?.int);
}

test "type conversion: int from string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "int \"42\"");
    try std.testing.expectEqual(@as(i64, 42), result.?.int);
}

test "type conversion: int from invalid string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "int \"hello\"");
    try std.testing.expect(result == null);
}

test "type conversion: int from none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "int $none");
    try std.testing.expect(result == null);
}

test "type conversion: float from int" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "float 5");
    try std.testing.expectEqual(@as(f64, 5.0), result.?.float);
}

test "type conversion: float from string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "float \"3.14\"");
    try std.testing.expectApproxEqAbs(@as(f64, 3.14), result.?.float, 0.001);
}

test "type conversion: string from int" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "string 42");
    try std.testing.expectEqualStrings("42", result.?.string);
}

test "type conversion: string from none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "string $none");
    try std.testing.expect(result == null);
}

test "type conversion: a whole float shown as source reads back as the same float" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const float_value = (try testing.evaluateWithBuiltins(allocator, "float 2")).?;
    const source = try float_value.sourceText(allocator, null);
    try std.testing.expectEqualStrings("2.0", source);

    const as_list = try std.fmt.allocPrint(allocator, "list {s}", .{source});
    const read_back = (try testing.evaluateWithBuiltins(allocator, as_list)).?.list[0].?;
    try std.testing.expectEqual(@as(f64, 2.0), read_back.float);
}

test "type conversion: a whole float keeps its .0 as text too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectEqualStrings("2.0", (try testing.evaluateWithBuiltins(allocator, "string 2.0")).?.string);
    try std.testing.expectEqualStrings("hp 2.0", (try testing.evaluateWithBuiltins(allocator, "concat \"hp \" 2.0")).?.string);
    try std.testing.expectEqualStrings("2", (try testing.evaluateWithBuiltins(allocator, "string 2")).?.string);
}

test "type conversion: string renders a list as source text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "string [1 \"a\" $none]");
    try std.testing.expectEqualStrings("[1 \"a\" $none]", result.?.string);
}

test "type conversion: string of a big list is not capped by the scratch buffer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "length (string (range 0 200))");
    try std.testing.expect(result.?.int > 256);
}

test "type inspection: int" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "type 42");
    try std.testing.expectEqualStrings("int", result.?.string);
}

test "type inspection: float" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "type 3.14");
    try std.testing.expectEqualStrings("float", result.?.string);
}

test "type inspection: string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "type \"hello\"");
    try std.testing.expectEqualStrings("string", result.?.string);
}

test "type inspection: list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "type [1 2]");
    try std.testing.expectEqualStrings("list", result.?.string);
}

test "type inspection: none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "type $none");
    try std.testing.expect(result == null);
}

test "inspect: int" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "inspect 42");
    try std.testing.expectEqualStrings("42", result.?.string);
}

test "inspect: string gets quoted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "inspect \"hello\"");
    try std.testing.expectEqualStrings("\"hello\"", result.?.string);
}

test "inspect: string with newline escapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "inspect \"a\\nb\"");
    try std.testing.expectEqualStrings("\"a\\nb\"", result.?.string);
}

test "inspect: string with embedded quote escapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "inspect \"a\\\"b\"");
    try std.testing.expectEqualStrings("\"a\\\"b\"", result.?.string);
}

test "inspect: list uses lish syntax" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "inspect [1 2 3]");
    try std.testing.expectEqualStrings("[1 2 3]", result.?.string);
}

test "inspect: nested list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "inspect [\"a\" 1 [2 3]]");
    try std.testing.expectEqualStrings("[\"a\" 1 [2 3]]", result.?.string);
}

test "inspect: none renders as $none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "inspect $none");
    try std.testing.expectEqualStrings("$none", result.?.string);
}

test "inspect: empty list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "inspect []");
    try std.testing.expectEqualStrings("[]", result.?.string);
}

test "inspect: wrong arity fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = testing.evaluateWithBuiltins(arena.allocator(), "inspect 1 2");
    try std.testing.expectError(error.RuntimeError, result);
}
