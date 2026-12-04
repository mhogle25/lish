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

const x_variadic = [_]Param{.{ .name = "x", .arity = .variadic }};

const SAY_ID = "say";
const ERROR_ID = "error";

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const group = registry.group(allocator, "output");
    try group.register(SAY_ID, Operation.fromFn(sayOp, .{
        .signature = .{ .params = &x_variadic, .returns = .none },
        .description = "Write the arguments to stdout followed by a newline.",
    }));

    try group.register(ERROR_ID, Operation.fromFn(errorOp, .{
        .signature = .{ .params = &x_variadic, .returns = .none },
        .description = "Write the arguments to stderr followed by a newline.",
    }));
}

fn sayOp(args: Args) ExecutionError!?Value {
    return writeLine(args, SAY_ID, args.env.stdout, "stdout");
}

fn errorOp(args: Args) ExecutionError!?Value {
    return writeLine(args, ERROR_ID, args.env.stderr, "stderr");
}

fn writeLine(args: Args, comptime op: []const u8, stream: ?*std.Io.Writer, comptime stream_name: []const u8) ExecutionError!?Value {
    try args.expectMinCount(op, 1);
    const writer = stream orelse return null;
    for (0..args.count()) |i| {
        var number_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
        const text = try args.at(i).resolveText(op, &number_text);
        writer.writeAll(text) catch return args.env.fail(.internal, "Failed to write to " ++ stream_name);
    }
    writer.writeByte('\n') catch return args.env.fail(.internal, "Failed to write to " ++ stream_name);
    writer.flush() catch return args.env.fail(.internal, "Failed to write to " ++ stream_name);
    return null;
}

test "say and error take text longer than 256 bytes, lists included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var err: std.Io.Writer.Allocating = .init(arena.allocator());
    var session = try @import("../session.zig").Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&@import("../builtins.zig").registerAll} },
        .stdout = &out.writer,
        .stderr = &err.writer,
    });
    defer session.deinit();

    _ = try session.execute("say (fillby 200 7)");
    _ = try session.execute("error (fillby 200 8)");
    try std.testing.expectEqual(@as(usize, 200), std.mem.count(u8, out.written(), "7"));
    try std.testing.expectEqual(@as(usize, 200), std.mem.count(u8, err.written(), "8"));
}

test "say prints a float too long for a small buffer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    var session = try @import("../session.zig").Session.init(std.testing.allocator, .{
        .io = std.Io.failing,
        .registry = .{ .build = &.{&@import("../builtins.zig").registerAll} },
        .stdout = &out.writer,
    });
    defer session.deinit();

    const result = try session.execute("say (** 10.0 300)");
    try std.testing.expect(result == .ok);
    try std.testing.expect(out.written().len > 300);
}
