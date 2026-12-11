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
const LishType = val.LishType;
const Allocator = std.mem.Allocator;

const JSON_OPTIONS: std.json.Stringify.Options = .{ .whitespace = .indent_2, .emit_null_optional_fields = false };
const UNION_NAME_FIELD = std.meta.fieldInfo(LishType.OneOf, .name).name;

/// One op of a `serializeOperations` dump; a hand-written vocabulary may leave out every field but `name`.
pub const OperationEntry = struct {
    name: []const u8,
    category: ?[]const u8 = null,
    signature: []const u8 = "",
    description: []const u8 = "",
    returns: TypeEntry = .{ .lish_type = .any },
    binding_pairs: ?bool = null,
    params: []const ParamEntry = &.{},
};

pub const ParamEntry = struct {
    name: []const u8,
    type: TypeEntry = .{ .lish_type = .any },
    role: Param.Role = .value,
    arity: Param.Arity = .single,
};

const MacroEntry = struct {
    name: []const u8,
    signature: []const u8,
    description: []const u8,
};

/// A plain type is written as its name; `literal` and `one_of` as objects, a named union with its `name` too.
/// A literal's value is std.json's form of `Value`, `{"int": 2}`, so a float stays a float.
pub const TypeEntry = struct {
    lish_type: LishType,

    pub fn jsonStringify(self: TypeEntry, writer: *std.json.Stringify) std.json.Stringify.Error!void {
        switch (self.lish_type) {
            .literal => |value| {
                try writer.beginObject();
                try writer.objectField(@tagName(self.lish_type));
                try writer.write(value);
                try writer.endObject();
            },
            .one_of => |union_type| {
                try writer.beginObject();
                if (union_type.name) |name| {
                    try writer.objectField(UNION_NAME_FIELD);
                    try writer.write(name);
                }
                try writer.objectField(@tagName(self.lish_type));
                try writer.beginArray();
                for (union_type.members) |member| try writer.write(TypeEntry{ .lish_type = member });
                try writer.endArray();
                try writer.endObject();
            },
            else => try writer.write(@tagName(self.lish_type)),
        }
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!TypeEntry {
        switch (try source.peekNextTokenType()) {
            .string => {
                const name = try std.json.innerParse([]const u8, allocator, source, options);
                return .{ .lish_type = plainType(name) orelse return error.InvalidEnumTag };
            },
            .object_begin => {
                _ = try source.next();
                return .{ .lish_type = try compoundType(allocator, source, options) };
            },
            else => return error.UnexpectedToken,
        }
    }
};

fn plainType(name: []const u8) ?LishType {
    const tag = std.meta.stringToEnum(std.meta.Tag(LishType), name) orelse return null;
    return switch (tag) {
        .literal, .one_of => null,
        inline else => |plain| plain,
    };
}

fn compoundType(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!LishType {
    var name: ?[]const u8 = null;
    var compound: ?LishType = null;
    while (try source.peekNextTokenType() != .object_end) {
        const field = try std.json.innerParse([]const u8, allocator, source, options);
        if (std.mem.eql(u8, field, UNION_NAME_FIELD)) {
            if (name != null) return error.UnexpectedToken;
            name = try std.json.innerParse([]const u8, allocator, source, options);
            continue;
        }

        if (compound != null) return error.UnexpectedToken;
        compound = try compoundKind(allocator, source, options, field);
    }
    _ = try source.next();

    const lish_type = compound orelse return error.UnexpectedToken;
    const union_name = name orelse return lish_type;
    return switch (lish_type) {
        .one_of => |union_type| .{ .one_of = .{ .name = union_name, .members = union_type.members } },
        else => error.UnexpectedToken,
    };
}

fn compoundKind(allocator: Allocator, source: anytype, options: std.json.ParseOptions, field: []const u8) std.json.ParseError(@TypeOf(source.*))!LishType {
    const tag = std.meta.stringToEnum(std.meta.Tag(LishType), field) orelse return error.UnknownField;
    return switch (tag) {
        .literal => .{ .literal = try std.json.innerParse(val.Value, allocator, source, options) },
        .one_of => .{ .one_of = .{ .members = try memberTypes(allocator, source, options) } },
        else => error.UnknownField,
    };
}

fn memberTypes(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))![]const LishType {
    const entries = try std.json.innerParse([]const TypeEntry, allocator, source, options);
    const members = try allocator.alloc(LishType, entries.len);
    for (entries, members) |entry, *member| member.* = entry.lish_type;
    return members;
}

pub fn serializeOperations(writer: *std.Io.Writer, registry: *const Registry, allocator: Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const entries = try memory.alloc(OperationEntry, registry.operationCount());
    var operations = registry.operationIterator();
    var index: usize = 0;
    while (operations.next()) |operation| : (index += 1) {
        entries[index] = try operationEntry(memory, operation.key_ptr.*, operation.value_ptr.*);
    }
    std.mem.sort(OperationEntry, entries, {}, operationLessThan);
    try writeJson(writer, entries);
}

pub fn serializeMacros(writer: *std.Io.Writer, registry: *const Registry, allocator: Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const entries = try memory.alloc(MacroEntry, registry.macroCount());
    var macros = registry.macroIterator();
    var index: usize = 0;
    while (macros.next()) |macro| : (index += 1) {
        var signature: std.Io.Writer.Allocating = .init(memory);
        try macro.value_ptr.*.writeSignature(&signature.writer);
        entries[index] = .{ .name = macro.key_ptr.*, .signature = signature.written(), .description = macro.value_ptr.*.description };
    }
    std.mem.sort(MacroEntry, entries, {}, macroLessThan);
    try writeJson(writer, entries);
}

fn operationEntry(memory: Allocator, name: []const u8, operation: Operation) !OperationEntry {
    var signature: std.Io.Writer.Allocating = .init(memory);
    try operation.signature.render(&signature.writer, name, memory);

    const params = try memory.alloc(ParamEntry, operation.signature.params.len);
    for (operation.signature.params, params) |param, *entry| {
        entry.* = .{ .name = param.name, .type = .{ .lish_type = param.type }, .role = param.role, .arity = param.arity };
    }

    return .{
        .name = name,
        .category = operation.category,
        .signature = signature.written(),
        .description = operation.description,
        .returns = .{ .lish_type = operation.signature.returns },
        .binding_pairs = if (operation.signature.binding_pairs) true else null,
        .params = params,
    };
}

fn writeJson(writer: *std.Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(value, JSON_OPTIONS, writer);
    try writer.writeByte('\n');
}

fn operationLessThan(_: void, left: OperationEntry, right: OperationEntry) bool {
    return std.mem.order(u8, left.name, right.name) == .lt;
}

fn macroLessThan(_: void, left: MacroEntry, right: MacroEntry) bool {
    return std.mem.order(u8, left.name, right.name) == .lt;
}

const process = @import("process.zig");

fn noopOp(args: exec.Args) exec.ExecutionError!?val.Value {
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
    try std.testing.expectEqualStrings("auto", returns[1].object.get("literal").?.object.get("string").?.string);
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
    const items_type = items.get("type").?.object;
    try std.testing.expectEqualStrings("number", items_type.get("name").?.string);
    const items_members = items_type.get("one_of").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), items_members.len);
    try std.testing.expectEqualStrings("int", items_members[0].string);
    try std.testing.expectEqualStrings("float", items_members[1].string);
    try std.testing.expectEqualStrings("value", items.get("role").?.string);
    try std.testing.expectEqualStrings("variadic", items.get("arity").?.string);
}

test "introspect: a child's dumps include every op and macro up the chain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var base = Registry.init(allocator);
    try base.registerOperation(allocator, "alpha", Operation.fromFn(noopOp, .{ .signature = .{ .params = comptime &.{}, .returns = .none }, .description = "In the base." }));
    _ = try process.loadMacroModule(&base, "double x | * :x 2 ;");
    base.freeze();
    var child = try Registry.initChild(allocator, &base);
    try child.registerOperation(allocator, "beta", Operation.fromFn(noopOp, .{ .signature = .{ .params = comptime &.{}, .returns = .none }, .description = "In the child." }));
    _ = try process.loadMacroModule(&child, "triple x | * :x 3 ;");

    var operations_output: std.Io.Writer.Allocating = .init(allocator);
    try serializeOperations(&operations_output.writer, &child, allocator);
    const ops = (try std.json.parseFromSliceLeaky(std.json.Value, allocator, operations_output.written(), .{})).array.items;
    try std.testing.expectEqual(@as(usize, 2), ops.len);
    try std.testing.expectEqualStrings("alpha", ops[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("beta", ops[1].object.get("name").?.string);

    var macros_output: std.Io.Writer.Allocating = .init(allocator);
    try serializeMacros(&macros_output.writer, &child, allocator);
    const macros = (try std.json.parseFromSliceLeaky(std.json.Value, allocator, macros_output.written(), .{})).array.items;
    try std.testing.expectEqual(@as(usize, 2), macros.len);
    try std.testing.expectEqualStrings("double", macros[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("triple", macros[1].object.get("name").?.string);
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

const LONG_PARAMETER_NAME = "a_parameter_name_long_enough_that_forty_of_them_pass_512_bytes";

fn manyLongParams() [40]Param {
    var params: [40]Param = undefined;
    for (&params) |*param| param.* = .{ .name = LONG_PARAMETER_NAME };
    return params;
}

const many_long_params = manyLongParams();

test "introspect: control characters in a description come back exactly, and a long signature is written in full" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var registry = Registry.init(allocator);
    try registry.registerOperation(allocator, "control-chars", Operation.fromFn(noopOp, .{
        .signature = .{ .params = comptime &.{}, .returns = .none },
        .description = "form feed \x0c backspace \x08 start of heading \x01 end",
    }));
    try registry.registerOperation(allocator, "long-signature", Operation.fromFn(noopOp, .{
        .signature = .{ .params = &many_long_params, .returns = .none },
        .description = "Forty long parameters.",
    }));

    var output: std.Io.Writer.Allocating = .init(allocator);
    try serializeOperations(&output.writer, &registry, allocator);
    const ops = (try std.json.parseFromSliceLeaky(std.json.Value, allocator, output.written(), .{})).array.items;

    try std.testing.expectEqualStrings("form feed \x0c backspace \x08 start of heading \x01 end", ops[0].object.get("description").?.string);
    const signature = ops[1].object.get("signature").?.string;
    try std.testing.expect(signature.len > 512);
    try std.testing.expectEqual(@as(usize, 40), std.mem.count(u8, signature, LONG_PARAMETER_NAME));
}

test "introspect: a dump reads back into the entry types and writes out the same bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var registry = Registry.init(allocator);
    try @import("builtins.zig").registerAll(&registry, allocator);
    try registry.group(allocator, "demo").register("zip-it", Operation.fromFn(noopOp, .{
        .signature = .{ .params = comptime &.{ Param{ .name = "name", .role = .binding }, Param{ .name = "items", .type = .number, .arity = .variadic } }, .returns = .none, .binding_pairs = true },
        .description = "Says \"hi\" \\ and\nmore.",
    }));
    try registry.registerOperation(allocator, "alpha", Operation.fromFn(noopOp, .{
        .signature = .{ .params = comptime &.{}, .returns = comptime LishType.oneOf(&.{.int}, &.{"auto"}) },
        .description = "First by name.",
    }));

    try registry.registerOperation(allocator, "beta", Operation.fromFn(noopOp, .{
        .signature = .{ .returns = .{ .one_of = .{ .members = &.{ .{ .literal = .{ .int = 2 } }, .{ .literal = .{ .float = 2.0 } }, .{ .literal = .{ .list = &.{ .{ .int = 1 }, null } } } } } } },
        .description = "Number and list literals.",
    }));

    var dump: std.Io.Writer.Allocating = .init(allocator);
    try serializeOperations(&dump.writer, &registry, allocator);
    const entries = try std.json.parseFromSliceLeaky([]const OperationEntry, allocator, dump.written(), .{});
    try std.testing.expectEqual(registry.operationCount(), entries.len);

    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.name, "beta")) continue;
        const literals = entry.returns.lish_type.one_of.members;
        try std.testing.expectEqual(@as(i64, 2), literals[0].literal.int);
        try std.testing.expectEqual(@as(f64, 2.0), literals[1].literal.float);
        try std.testing.expect(literals[2].literal.list[1] == null);
    }

    var rewritten: std.Io.Writer.Allocating = .init(allocator);
    try writeJson(&rewritten.writer, entries);
    try std.testing.expectEqualStrings(dump.written(), rewritten.written());
}

test "introspect: a hand-written entry may leave out every field but name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const entries = try std.json.parseFromSliceLeaky([]const OperationEntry, arena.allocator(), "[{\"name\":\"each\",\"params\":[{\"name\":\"item\"}]}]", .{});
    try std.testing.expectEqualStrings("each", entries[0].name);
    try std.testing.expect(try entries[0].returns.lish_type.sameAs(.any, std.testing.allocator));
    try std.testing.expectEqual(Param.Role.value, entries[0].params[0].role);
    try std.testing.expectEqual(Param.Arity.single, entries[0].params[0].arity);
}

test "introspect: a union's name is read wherever it stands among its fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const orders = [_][]const u8{
        "{\"name\":\"amount\",\"one_of\":[\"int\",\"float\"]}",
        "{\"one_of\":[\"int\",\"float\"],\"name\":\"amount\"}",
    };
    for (orders) |returns| {
        const json = try std.fmt.allocPrint(allocator, "[{{\"name\":\"op\",\"returns\":{s}}}]", .{returns});
        const entries = try std.json.parseFromSliceLeaky([]const OperationEntry, allocator, json, .{});
        const union_type = entries[0].returns.lish_type.one_of;
        try std.testing.expectEqualStrings("amount", union_type.name.?);
        try std.testing.expectEqualSlices(LishType, &.{ .int, .float }, union_type.members);
    }
}

test "introspect: an unknown type, an unknown or extra type field, and a literal that isn't a tagged value are refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const cases = [_]struct { returns: []const u8, expected: anyerror }{
        .{ .returns = "\"nonee\"", .expected = error.InvalidEnumTag },
        .{ .returns = "\"literal\"", .expected = error.InvalidEnumTag },
        .{ .returns = "{\"one_of\":[\"int\",\"strng\"]}", .expected = error.InvalidEnumTag },
        .{ .returns = "{\"lteral\":\"a\"}", .expected = error.UnknownField },
        .{ .returns = "{\"int\":\"a\"}", .expected = error.UnknownField },
        .{ .returns = "{\"literal\":5}", .expected = error.UnexpectedToken },
        .{ .returns = "{\"literal\":\"a\"}", .expected = error.UnexpectedToken },
        .{ .returns = "{\"literal\":{\"text\":\"a\"}}", .expected = error.UnknownField },
        .{ .returns = "{\"literal\":{\"string\":\"a\"},\"one_of\":[]}", .expected = error.UnexpectedToken },
        .{ .returns = "{\"literal\":{\"string\":\"a\"},\"literal\":{\"string\":\"b\"}}", .expected = error.UnexpectedToken },
        .{ .returns = "\"number\"", .expected = error.InvalidEnumTag },
        .{ .returns = "\"any\"", .expected = error.InvalidEnumTag },
        .{ .returns = "\"some\"", .expected = error.InvalidEnumTag },
        .{ .returns = "{\"name\":\"n\"}", .expected = error.UnexpectedToken },
        .{ .returns = "{\"name\":\"n\",\"literal\":{\"string\":\"a\"}}", .expected = error.UnexpectedToken },
        .{ .returns = "{\"name\":\"n\",\"name\":\"m\",\"one_of\":[]}", .expected = error.UnexpectedToken },
        .{ .returns = "{\"name\":5,\"one_of\":[]}", .expected = error.UnexpectedToken },
        .{ .returns = "{}", .expected = error.UnexpectedToken },
        .{ .returns = "5", .expected = error.UnexpectedToken },
    };
    for (cases) |case| {
        const json = try std.fmt.allocPrint(allocator, "[{{\"name\":\"op\",\"returns\":{s}}}]", .{case.returns});
        try std.testing.expectError(case.expected, std.json.parseFromSliceLeaky([]const OperationEntry, allocator, json, .{}));
    }
}
