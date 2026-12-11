const std = @import("std");
const ast_mod = @import("ast.zig");
const macro_parser_mod = @import("macro_parser.zig");
const val_mod = @import("value.zig");
const tok = @import("token.zig");

const AstNode = ast_mod.AstNode;
const AstExpression = ast_mod.AstExpression;
const AstMacro = macro_parser_mod.AstMacro;
const Value = val_mod.Value;

pub const SerializeError = error{InvalidNode};

pub const Error = SerializeError || std.Io.Writer.Error;

pub fn serializeExpression(node: *const AstNode, writer: *std.Io.Writer) Error!void {
    try serializeNode(node, writer, false);
}

pub fn serializeMacro(macro: AstMacro, writer: *std.Io.Writer) Error!void {
    switch (macro.id) {
        .valid => |id_data| try writer.writeAll(id_data.name),
        .err => return SerializeError.InvalidNode,
    }
    for (macro.parameters) |param| {
        switch (param) {
            .valid => |param_data| {
                try writer.writeByte(' ');
                if (param_data.param_type == .deferred) try writer.writeByte(tok.DEFERRED);
                try writer.writeAll(param_data.id);
            },
            .err => return SerializeError.InvalidNode,
        }
    }
    try writer.writeByte(' ');
    try writer.writeByte(tok.MACRO_SEPARATOR);
    try writer.writeByte(' ');
    try serializeNode(macro.body, writer, false);
    try writer.writeByte(' ');
    try writer.writeByte(tok.MACRO_BREAK);
}

pub fn serializeMacroModule(macros: []const AstMacro, writer: *std.Io.Writer) Error!void {
    for (macros, 0..) |macro, index| {
        if (index > 0) try writer.writeByte(tok.NEWLINE);
        try serializeMacro(macro, writer);
    }
}

fn serializeNode(node: *const AstNode, writer: *std.Io.Writer, nested: bool) Error!void {
    switch (node.body) {
        .value_literal => |value| try serializeValue(value, writer, nested),
        .scope_thunk => |id_node| {
            try writer.writeByte(tok.SCOPE_THUNK);
            switch (id_node.body) {
                .value_literal => |value| switch (value) {
                    .string => |name| try writer.writeAll(name),
                    else => try serializeValue(value, writer, false),
                },
                else => try serializeNode(id_node, writer, true),
            }
        },
        .expression => |expression| try serializeExpressionNode(expression, writer, nested),
        .err => return SerializeError.InvalidNode,
    }
}

fn serializeExpressionNode(expression: AstExpression, writer: *std.Io.Writer, nested: bool) Error!void {
    if (expression.meta.meta_type == .single_term) {
        try writer.writeByte(tok.EXPRESSION_SINGLE);
        try serializeNode(expression.id, writer, false);
        return;
    }

    if (nested) try writer.writeByte(tok.EXPRESSION_OPEN);
    try serializeNode(expression.id, writer, true);
    for (expression.args) |arg| {
        try writer.writeByte(' ');
        try serializeNode(arg, writer, true);
    }
    if (nested) try writer.writeByte(tok.EXPRESSION_CLOSE);
}

fn serializeValue(value: Value, writer: *std.Io.Writer, nested: bool) Error!void {
    switch (value) {
        .string => |text| try serializeString(text, writer),
        .int => |int_value| try writer.print("{d}", .{int_value}),
        .float => |float_value| try writer.print("{f}", .{val_mod.FloatText{ .number = float_value }}),
        .list => |items| {
            if (nested) try writer.writeByte(tok.EXPRESSION_OPEN);
            try writer.writeAll(ast_mod.LIST_ID);
            for (items) |maybe_item| {
                try writer.writeByte(' ');
                if (maybe_item) |item| {
                    try serializeValue(item, writer, true);
                } else {
                    try writer.writeByte(tok.EXPRESSION_SINGLE);
                    try writer.writeAll(val_mod.NONE_ID);
                }
            }
            if (nested) try writer.writeByte(tok.EXPRESSION_CLOSE);
        },
    }
}

/// Writes `text` so lish reads it back as the same string or name: bare when it can be, otherwise quoted with escapes.
pub fn serializeString(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (!needsQuoting(text)) {
        try writer.writeAll(text);
        return;
    }
    try writer.writeByte(tok.QUOTE_DOUBLE);
    for (text) |character| {
        switch (character) {
            tok.QUOTE_DOUBLE => try writer.writeAll("\\\""),
            tok.BACKSLASH => try writer.writeAll("\\\\"),
            tok.NEWLINE => try writer.writeAll("\\n"),
            tok.CARRIAGE_RETURN => try writer.writeAll("\\r"),
            tok.TAB => try writer.writeAll("\\t"),
            tok.BACKSPACE => try writer.writeAll("\\b"),
            tok.FORM_FEED => try writer.writeAll("\\f"),
            tok.VERTICAL_TAB => try writer.writeAll("\\v"),
            tok.NULL_CHARACTER => try writer.writeAll("\\0"),
            tok.BELL => try writer.writeAll("\\a"),
            tok.ESCAPE_CHARACTER => try writer.writeAll("\\e"),
            else => try writer.writeByte(character),
        }
    }
    try writer.writeByte(tok.QUOTE_DOUBLE);
}

fn needsQuoting(text: []const u8) bool {
    if (text.len == 0) return true;
    for (text) |character| {
        if (std.ascii.isWhitespace(character)) return true;
        if (tok.isReservedCharacter(character)) return true;
        // A bare word reads a backslash as the start of an escape.
        if (character == tok.BACKSLASH) return true;
    }
    return looksLikeNumber(text);
}

fn looksLikeNumber(text: []const u8) bool {
    if (text.len == 0) return false;

    var index: usize = 0;
    if (text[index] == tok.NEGATIVE_SIGN) {
        index += 1;
        if (index >= text.len) return false;
    }

    var has_dot = false;
    var digit_count: usize = 0;
    while (index < text.len) : (index += 1) {
        const character = text[index];
        if (std.ascii.isDigit(character)) {
            digit_count += 1;
        } else if (character == tok.DECIMAL_POINT and !has_dot) {
            has_dot = true;
        } else {
            return false;
        }
    }

    if (digit_count == 0) return false;
    if (text[text.len - 1] == tok.DECIMAL_POINT) return false;
    return true;
}

const parser_mod = @import("parser.zig");
const Allocator = std.mem.Allocator;

fn expectSerialized(node: *const AstNode, expected: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try serializeExpression(node, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

fn expectSerializedMacro(macro: AstMacro, expected: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try serializeMacro(macro, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "quoting: bare words don't need quotes" {
    try std.testing.expect(!needsQuoting("hello"));
    try std.testing.expect(!needsQuoting("+"));
    try std.testing.expect(!needsQuoting("*"));
    try std.testing.expect(!needsQuoting("my-op"));
    try std.testing.expect(!needsQuoting("snake_case"));
    try std.testing.expect(!needsQuoting("-"));
    try std.testing.expect(!needsQuoting("5."));
}

test "quoting: reserved chars require quotes" {
    try std.testing.expect(needsQuoting("hello world"));
    try std.testing.expect(needsQuoting("a(b"));
    try std.testing.expect(needsQuoting("a:b"));
    try std.testing.expect(needsQuoting("a;b"));
    try std.testing.expect(needsQuoting(""));

    try std.testing.expect(!needsQuoting("|"));
    try std.testing.expect(!needsQuoting("~"));
    try std.testing.expect(!needsQuoting("a|b"));
}

test "quoting: a backslash requires quotes, since a bare word reads it as an escape" {
    try std.testing.expect(needsQuoting("a\\b"));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = try ast_mod.makeValueLiteral(arena.allocator(), ast_mod.Position.synthetic, .{ .string = "a\\b" });
    try expectSerialized(node, "\"a\\\\b\"");
}

test "quoting: numbers require quotes" {
    try std.testing.expect(needsQuoting("42"));
    try std.testing.expect(needsQuoting("3.14"));
    try std.testing.expect(needsQuoting("-7"));
    try std.testing.expect(needsQuoting("-2.5"));
    try std.testing.expect(!needsQuoting("1abc"));
}

test "serialize: int literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = try ast_mod.makeValueLiteral(arena.allocator(), ast_mod.Position.synthetic, .{ .int = 42 });
    try expectSerialized(node, "42");
}

test "serialize: negative int literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = try ast_mod.makeValueLiteral(arena.allocator(), ast_mod.Position.synthetic, .{ .int = -7 });
    try expectSerialized(node, "-7");
}

test "serialize: float literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = try ast_mod.makeValueLiteral(arena.allocator(), ast_mod.Position.synthetic, .{ .float = 3.14 });
    try expectSerialized(node, "3.14");
}

test "serialize: a whole float literal keeps its .0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = try ast_mod.makeValueLiteral(arena.allocator(), ast_mod.Position.synthetic, .{ .float = 2.0 });
    try expectSerialized(node, "2.0");
}

test "serialize: string bare word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = try ast_mod.makeValueLiteral(arena.allocator(), ast_mod.Position.synthetic, .{ .string = "hello" });
    try expectSerialized(node, "hello");
}

test "serialize: string with spaces is quoted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = try ast_mod.makeValueLiteral(arena.allocator(), ast_mod.Position.synthetic, .{ .string = "hello world" });
    try expectSerialized(node, "\"hello world\"");
}

test "serialize: number-like string is quoted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = try ast_mod.makeValueLiteral(arena.allocator(), ast_mod.Position.synthetic, .{ .string = "42" });
    try expectSerialized(node, "\"42\"");
}

test "serialize: empty string is quoted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = try ast_mod.makeValueLiteral(arena.allocator(), ast_mod.Position.synthetic, .{ .string = "" });
    try expectSerialized(node, "\"\"");
}

test "serialize: string with escape chars" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = try ast_mod.makeValueLiteral(arena.allocator(), ast_mod.Position.synthetic, .{ .string = "line1\nline2" });
    try expectSerialized(node, "\"line1\\nline2\"");
}

test "serialize: string with backslash and quote" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = try ast_mod.makeValueLiteral(arena.allocator(), ast_mod.Position.synthetic, .{ .string = "say \"hi\"" });
    try expectSerialized(node, "\"say \\\"hi\\\"\"");
}

test "serialize: simple expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const id = try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .string = "+" });
    const arg1 = try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .int = 1 });
    const arg2 = try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .int = 2 });
    const args = try allocator.dupe(*const AstNode, &.{ arg1, arg2 });
    const node = try ast_mod.makeExpression(allocator, ast_mod.Position.synthetic, id, args, null, null, .{ .meta_type = .top_level });
    try expectSerialized(node, "+ 1 2");
}

test "serialize: nested expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const inner_id = try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .string = "+" });
    const inner_args = try allocator.dupe(*const AstNode, &.{
        try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .int = 1 }),
        try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .int = 2 }),
    });
    const inner = try ast_mod.makeExpression(allocator, ast_mod.Position.synthetic, inner_id, inner_args, null, null, .{ .meta_type = .standard });

    const outer_id = try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .string = "+" });
    const outer_args = try allocator.dupe(*const AstNode, &.{
        inner,
        try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .int = 3 }),
    });
    const outer = try ast_mod.makeExpression(allocator, ast_mod.Position.synthetic, outer_id, outer_args, null, null, .{ .meta_type = .top_level });
    try expectSerialized(outer, "+ (+ 1 2) 3");
}

test "serialize: scope thunk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const id_node = try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .string = "x" });
    const node = try ast_mod.makeScopeThunk(allocator, ast_mod.Position.synthetic, id_node);
    try expectSerialized(node, ":x");
}

test "serialize: single term" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const id = try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .string = val_mod.NONE_ID });
    const node = try ast_mod.makeExpression(allocator, ast_mod.Position.synthetic, id, &.{}, null, null, .{ .meta_type = .single_term });
    try expectSerialized(node, "$none");
}

test "serialize: expression with scope thunk arg" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const id = try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .string = "*" });
    const scope_id = try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .string = "x" });
    const scope = try ast_mod.makeScopeThunk(allocator, ast_mod.Position.synthetic, scope_id);
    const args = try allocator.dupe(*const AstNode, &.{ scope, try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .int = 2 }) });
    const node = try ast_mod.makeExpression(allocator, ast_mod.Position.synthetic, id, args, null, null, .{ .meta_type = .top_level });
    try expectSerialized(node, "* :x 2");
}

test "serialize: list value literal at top level" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const items = [_]?Value{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 } };
    const node = try ast_mod.makeValueLiteral(arena.allocator(), ast_mod.Position.synthetic, .{ .list = &items });
    try expectSerialized(node, "list 1 2 3");
}

test "serialize: list value literal nested" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const items = [_]?Value{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 } };
    const list_node = try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .list = &items });
    const id = try ast_mod.makeValueLiteral(allocator, ast_mod.Position.synthetic, .{ .string = "length" });
    const args = try allocator.dupe(*const AstNode, &.{list_node});
    const node = try ast_mod.makeExpression(allocator, ast_mod.Position.synthetic, id, args, null, null, .{ .meta_type = .top_level });
    try expectSerialized(node, "length (list 1 2 3)");
}

fn expectRoundTrip(allocator: Allocator, source: []const u8, expected: []const u8) !void {
    const node = try parser_mod.parse(allocator, source);
    try expectSerialized(node, expected);

    const reparsed = try parser_mod.parse(allocator, expected);
    try expectSerialized(reparsed, expected);
}

test "round-trip: bitwise operator terms serialize bare and re-lex to themselves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try expectRoundTrip(allocator, "~ 5", "~ 5");
    try expectRoundTrip(allocator, "| :a :b", "| :a :b");
    try expectRoundTrip(allocator, "& 12 (~ 3)", "& 12 (~ 3)");
    try expectRoundTrip(allocator, "<< 1 4", "<< 1 4");
}

test "serialize: simple macro" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const module = try macro_parser_mod.parseMacroModule(allocator, "double x | * :x 2 ;");
    const macro = switch (module.macros[0]) {
        .macro => |parsed| parsed,
        .err => return error.TestUnexpectedResult,
    };
    try expectSerializedMacro(macro, "double x | * :x 2 ;");
}

test "serialize: macro with deferred param" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const module = try macro_parser_mod.parseMacroModule(allocator, "do-twice ~action | proc :action :action ;");
    const macro = switch (module.macros[0]) {
        .macro => |parsed| parsed,
        .err => return error.TestUnexpectedResult,
    };
    try expectSerializedMacro(macro, "do-twice ~action | proc :action :action ;");
}

test "serialize: macro with no params" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const module = try macro_parser_mod.parseMacroModule(allocator, "greet | say hello ;");
    const macro = switch (module.macros[0]) {
        .macro => |parsed| parsed,
        .err => return error.TestUnexpectedResult,
    };
    try expectSerializedMacro(macro, "greet | say hello ;");
}

test "serialize: macro module" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const source = "double x | * :x 2 ;\ntriple x | * :x 3 ;";
    const module = try macro_parser_mod.parseMacroModule(allocator, source);

    var macros_buffer: [8]AstMacro = undefined;
    var macro_count: usize = 0;
    for (module.macros) |node| {
        switch (node) {
            .macro => |parsed| {
                macros_buffer[macro_count] = parsed;
                macro_count += 1;
            },
            .err => return error.TestUnexpectedResult,
        }
    }

    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try serializeMacroModule(macros_buffer[0..macro_count], &writer);
    try std.testing.expectEqualStrings(
        "double x | * :x 2 ;\ntriple x | * :x 3 ;",
        writer.buffered(),
    );
}

test "round-trip: expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const node = try parser_mod.parse(allocator, "+ 1 2");
    try expectSerialized(node, "+ 1 2");
}

test "round-trip: nested expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const node = try parser_mod.parse(allocator, "+ (+ 1 2) 3");
    try expectSerialized(node, "+ (+ 1 2) 3");
}

test "round-trip: expression with string and scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const node = try parser_mod.parse(allocator, "concat \"hello \" :name");
    try expectSerialized(node, "concat \"hello \" :name");
}

test "round-trip: macro" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const module = try macro_parser_mod.parseMacroModule(allocator, "greet name | say (concat \"hello \" :name) ;");
    const macro = switch (module.macros[0]) {
        .macro => |parsed| parsed,
        .err => return error.TestUnexpectedResult,
    };
    try expectSerializedMacro(macro, "greet name | say (concat \"hello \" :name) ;");
}
