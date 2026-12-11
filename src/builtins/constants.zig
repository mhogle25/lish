const std = @import("std");
const exec = @import("../exec.zig");
const val = @import("../value.zig");

const Value = val.Value;
const Args = exec.Args;
const ExecutionError = exec.ExecutionError;
const Registry = exec.Registry;
const Operation = exec.Operation;
const Allocator = std.mem.Allocator;

const SOME_ID = "some";
const NONE_ID = "none";

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const group = registry.group(allocator, "constants");
    try group.register(SOME_ID, Operation.fromFn(someOp, .{
        .signature = .{ .returns = .some },
        .description = "Returns the string \"some\".",
    }));

    try group.register(NONE_ID, Operation.fromFn(noneOp, .{
        .signature = .{ .returns = .none },
        .description = "The absent sentinel value $none.",
    }));
}

fn someOp(args: Args) ExecutionError!?Value {
    try args.expectCount(SOME_ID, 0);
    return val.some();
}

fn noneOp(args: Args) ExecutionError!?Value {
    try args.expectCount(NONE_ID, 0);
    return null;
}

const testing = @import("testing.zig");

test "constants: some's signature says it returns the string some" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var registry = Registry.init(allocator);
    try register(&registry, allocator);
    const operation = registry.getOperation(SOME_ID) orelse return error.TestUnexpectedResult;

    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try operation.signature.render(&writer, SOME_ID, allocator);
    try std.testing.expectEqualStrings("some -> \"some\"", writer.buffered());
}

test "constants: some and none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const some_result = try testing.evaluateWithBuiltins(arena.allocator(), "some");
    try std.testing.expect(some_result != null);
    const none_result = try testing.evaluateWithBuiltins(arena.allocator(), "none");
    try std.testing.expect(none_result == null);
}

test "comment: inline comment in expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testing.evaluateWithBuiltins(arena.allocator(), "+ 1 ## comment ## 2");
    try std.testing.expectEqual(@as(i64, 3), result.?.int);
}

test "constants: some and none take no arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("'none' expects 0 arguments, got 2", try testing.runtimeErrorMessage(arena.allocator(), "none 1 2"));
    try std.testing.expectEqualStrings("'some' expects 0 arguments, got 1", try testing.runtimeErrorMessage(arena.allocator(), "some 1"));
}
