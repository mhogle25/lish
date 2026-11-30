const std = @import("std");
const exec = @import("../exec.zig");
const val = @import("../value.zig");

const Value = val.Value;
const Args = exec.Args;
const ExecError = exec.ExecError;
const Registry = exec.Registry;
const Operation = exec.Operation;
const Param = exec.Param;
const Allocator = std.mem.Allocator;

const x_variadic = [_]Param{.{ .name = "x", .arity = .variadic }};

const SAY_ID = "say";
const ERROR_ID = "error";

pub fn register(registry: *Registry, allocator: Allocator) exec.RegisterOperationError!void {
    const g = registry.group(allocator, "output");
    try g.register(SAY_ID, Operation.fromFn(sayOp, .{
        .signature = .{ .params = &x_variadic, .returns = .none },
        .description = "Write the arguments to stdout followed by a newline.",
    }));

    try g.register(ERROR_ID, Operation.fromFn(errorOp, .{
        .signature = .{ .params = &x_variadic, .returns = .none },
        .description = "Write the arguments to stderr followed by a newline.",
    }));
}

fn sayOp(args: Args) ExecError!?Value {
    try args.expectMinCount(SAY_ID, 1);
    const writer = args.env.stdout orelse return null;
    for (0..args.count()) |i| {
        var number_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
        const str = try args.at(i).resolveText(SAY_ID, &number_text);
        writer.writeAll(str) catch return args.env.fail(.internal, "Failed to write to stdout");
    }
    writer.writeByte('\n') catch return args.env.fail(.internal, "Failed to write to stdout");
    writer.flush() catch return args.env.fail(.internal, "Failed to write to stdout");
    return null;
}

fn errorOp(args: Args) ExecError!?Value {
    try args.expectMinCount(ERROR_ID, 1);
    const writer = args.env.stderr orelse return null;
    for (0..args.count()) |i| {
        var number_text: [exec.NUMBER_TEXT_BYTES]u8 = undefined;
        const str = try args.at(i).resolveText(ERROR_ID, &number_text);
        writer.writeAll(str) catch return args.env.fail(.internal, "Failed to write to stderr");
    }
    writer.writeByte('\n') catch return args.env.fail(.internal, "Failed to write to stderr");
    writer.flush() catch return args.env.fail(.internal, "Failed to write to stderr");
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
