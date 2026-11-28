//! Registry introspection: the canonical machine-readable description of a
//! registry's vocabulary.
//!
//! A lish registry is self-describing. Every operation carries its signature,
//! description, and (when registered through a named group) its category. This
//! module serializes that to the JSON shape editor tooling consumes. The output
//! is registry-derived and reproducible on demand, so nothing is committed to
//! disk; callers obtain it live:
//!
//!   Zig consumers     call these functions directly (lish-lsp, etc.)
//!   `lish --dump-ops` emits the registry of whatever host is running,
//!   `--dump-macros`   including a custom host with its own DSL ops/macros
//!
//! Operations and macros are serialized separately, since they are different
//! kinds: an op is opaque native code whose signature/description must be
//! supplied by its author, while a macro is lish source whose signature is
//! derived from its parameters (`serializeMacros`). Macros carry no required
//! metadata.

const std = @import("std");
const exec = @import("exec.zig");
const val = @import("value.zig");

const Registry = exec.Registry;
const Operation = exec.Operation;
const Param = exec.Param;
const Macro = exec.Macro;
const LishType = val.LishType;
const Allocator = std.mem.Allocator;

const Entry = struct {
    name: []const u8,
    op: Operation,
};

fn lessByName(_: void, a: Entry, b: Entry) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

const MacroEntry = struct {
    name: []const u8,
    macro: *const Macro,
};

fn macroLessByName(_: void, a: MacroEntry, b: MacroEntry) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn writeParams(writer: *std.Io.Writer, params: []const Param) !void {
    try writer.writeAll(", \"params\": [");
    for (params, 0..) |param, i| {
        try writer.writeAll(if (i == 0) " { \"name\": " else ", { \"name\": ");
        try writeJsonString(writer, param.name);
        try writer.writeAll(", \"type\": ");
        try writeType(writer, param.type);
        try writer.writeAll(", \"role\": ");
        try writeJsonString(writer, @tagName(param.role));
        try writer.writeAll(", \"arity\": ");
        try writeJsonString(writer, @tagName(param.arity));
        try writer.writeAll(" }");
    }
    try writer.writeAll(if (params.len == 0) "]" else " ]");
}

fn writeJsonString(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeByte('"');
    for (text) |c| switch (c) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\t' => try writer.writeAll("\\t"),
        '\r' => try writer.writeAll("\\r"),
        else => try writer.writeByte(c),
    };
    try writer.writeByte('"');
}

fn writeType(writer: *std.Io.Writer, lish_type: LishType) !void {
    switch (lish_type) {
        .literal => |text| {
            try writer.writeAll("{ \"literal\": ");
            try writeJsonString(writer, text);
            try writer.writeAll(" }");
        },
        .one_of => |members| {
            try writer.writeAll("{ \"one_of\": [");
            for (members, 0..) |member, i| {
                try writer.writeAll(if (i == 0) " " else ", ");
                try writeType(writer, member);
            }
            try writer.writeAll(" ] }");
        },
        else => try writeJsonString(writer, @tagName(lish_type)),
    }
}

pub fn serializeOperations(
    writer: *std.Io.Writer,
    registry: *const Registry,
    allocator: Allocator,
) !void {
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(allocator);

    var it = registry.operations.iterator();
    while (it.next()) |op| {
        try entries.append(allocator, .{ .name = op.key_ptr.*, .op = op.value_ptr.* });
    }
    std.mem.sort(Entry, entries.items, {}, lessByName);

    try writer.writeAll("[\n");
    for (entries.items, 0..) |entry, i| {
        try writer.writeAll("    { \"name\": ");
        try writeJsonString(writer, entry.name);
        if (entry.op.category) |category| {
            try writer.writeAll(", \"category\": ");
            try writeJsonString(writer, category);
        }
        try writer.writeAll(", \"signature\": ");
        var sig_buf: [512]u8 = undefined;
        var sig_writer = std.Io.Writer.fixed(&sig_buf);
        try entry.op.signature.render(&sig_writer, entry.name);
        try writeJsonString(writer, sig_writer.buffered());
        try writer.writeAll(", \"description\": ");
        try writeJsonString(writer, entry.op.description);
        try writer.writeAll(", \"returns\": ");
        try writeType(writer, entry.op.signature.returns);
        if (entry.op.signature.binding_pairs) try writer.writeAll(", \"binding_pairs\": true");
        try writeParams(writer, entry.op.signature.params);
        try writer.writeAll(if (i + 1 < entries.items.len) " },\n" else " }\n");
    }
    try writer.writeAll("]\n");
}

pub fn serializeMacros(
    writer: *std.Io.Writer,
    registry: *const Registry,
    allocator: Allocator,
) !void {
    var entries: std.ArrayList(MacroEntry) = .empty;
    defer entries.deinit(allocator);

    var it = registry.macros.iterator();
    while (it.next()) |entry| {
        try entries.append(allocator, .{ .name = entry.key_ptr.*, .macro = entry.value_ptr.* });
    }
    std.mem.sort(MacroEntry, entries.items, {}, macroLessByName);

    var signature: std.Io.Writer.Allocating = .init(allocator);
    defer signature.deinit();

    try writer.writeAll("[\n");
    for (entries.items, 0..) |entry, i| {
        signature.clearRetainingCapacity();
        try entry.macro.writeSignature(&signature.writer);

        try writer.writeAll("    { \"name\": ");
        try writeJsonString(writer, entry.name);
        try writer.writeAll(", \"signature\": ");
        try writeJsonString(writer, signature.written());
        try writer.writeAll(", \"description\": ");
        try writeJsonString(writer, entry.macro.description);
        try writer.writeAll(if (i + 1 < entries.items.len) " },\n" else " }\n");
    }
    try writer.writeAll("]\n");
}

const process = @import("process.zig");

fn noopOp(args: exec.Args) exec.ExecError!?val.Value {
    _ = args;
    return null;
}

test "introspect: serializeOperations writes every op as JSON, sorted by name, with all its fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var registry = Registry.init(allocator);
    try registry.group(allocator, "demo").register("zip-it", Operation.fromFn(noopOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "name", .role = .binding }, Param{ .name = "items", .type = .number, .arity = .variadic } }, .returns = .none, .binding_pairs = true },
        .description = "Says \"hi\" \\ and\nmore.",
    }));
    try registry.registerOperation(allocator, "alpha", Operation.fromFn(noopOp, .{
        .signature = .{ .params = comptime &.{}, .returns = comptime LishType.oneOf(&.{.int}, &.{"auto"}) },
        .description = "First by name.",
    }));

    var output: std.Io.Writer.Allocating = .init(allocator);
    try serializeOperations(&output.writer, &registry, allocator);
    const ops = (try std.json.parseFromSliceLeaky(std.json.Value, allocator, output.written(), .{})).array.items;
    try std.testing.expectEqual(@as(usize, 2), ops.len);

    const alpha = ops[0].object;
    try std.testing.expectEqualStrings("alpha", alpha.get("name").?.string);
    try std.testing.expect(alpha.get("category") == null);
    try std.testing.expect(alpha.get("binding_pairs") == null);
    try std.testing.expectEqualStrings("First by name.", alpha.get("description").?.string);
    const returns = alpha.get("returns").?.object.get("one_of").?.array.items;
    try std.testing.expectEqualStrings("int", returns[0].string);
    try std.testing.expectEqualStrings("auto", returns[1].object.get("literal").?.string);
    try std.testing.expectEqual(@as(usize, 0), alpha.get("params").?.array.items.len);

    const zip = ops[1].object;
    try std.testing.expectEqualStrings("zip-it", zip.get("name").?.string);
    try std.testing.expectEqualStrings("demo", zip.get("category").?.string);
    try std.testing.expectEqualStrings("Says \"hi\" \\ and\nmore.", zip.get("description").?.string);
    try std.testing.expect(zip.get("binding_pairs").?.bool);
    try std.testing.expectEqualStrings("none", zip.get("returns").?.string);
    try std.testing.expect(std.mem.startsWith(u8, zip.get("signature").?.string, "zip-it"));
    const items = zip.get("params").?.array.items[1].object;
    try std.testing.expectEqualStrings("items", items.get("name").?.string);
    try std.testing.expectEqualStrings("number", items.get("type").?.string);
    try std.testing.expectEqualStrings("value", items.get("role").?.string);
    try std.testing.expectEqualStrings("variadic", items.get("arity").?.string);
}

test "introspect: serializeMacros writes every macro's derived signature and docstring, sorted by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var registry = Registry.init(allocator);
    _ = try process.loadMacroModule(&registry, "run-it ~body | proc :body ;\n## Doubles a number.\ndouble x | * :x 2 ;");

    var output: std.Io.Writer.Allocating = .init(allocator);
    try serializeMacros(&output.writer, &registry, allocator);
    const macros = (try std.json.parseFromSliceLeaky(std.json.Value, allocator, output.written(), .{})).array.items;
    try std.testing.expectEqual(@as(usize, 2), macros.len);

    const double = macros[0].object;
    try std.testing.expectEqualStrings("double", double.get("name").?.string);
    try std.testing.expectEqualStrings("Doubles a number.", double.get("description").?.string);
    try std.testing.expectEqualStrings("double x", double.get("signature").?.string);
    const run_it = macros[1].object;
    try std.testing.expectEqualStrings("run-it", run_it.get("name").?.string);
    try std.testing.expectEqualStrings("", run_it.get("description").?.string);
    try std.testing.expectEqualStrings("run-it ~body", run_it.get("signature").?.string);
}
