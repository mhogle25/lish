const std = @import("std");
const tok = @import("token.zig");

const Allocator = std.mem.Allocator;
const Token = tok.Token;
const TokenType = tok.TokenType;
const CommentSpan = tok.CommentSpan;

/// `nextToken` can't return an error, so a span that can't be stored sets `out_of_memory`, and the owning parse returns `OutOfMemory`.
pub const CommentSink = struct {
    spans: std.ArrayList(CommentSpan),
    allocator: Allocator,
    out_of_memory: bool,

    pub fn init(allocator: Allocator) CommentSink {
        return .{ .spans = .empty, .allocator = allocator, .out_of_memory = false };
    }

    fn record(self: *CommentSink, start: u32, end: u32) void {
        self.spans.append(self.allocator, .{ .start = start, .end = end }) catch |err| switch (err) {
            error.OutOfMemory => self.out_of_memory = true,
        };
    }
};

// This file is the canonical source of truth for lish's lexical rules:
// what counts as a string, a comment, an escape sequence, a token boundary.
//
// `boundary.zig` distills the subset of these rules an embedder needs to find
// where an embedded lish expression ends, as a plain Zig function. Zig embedders
// (folio) call it directly. Streaming embedders that can't call it (tree-sitter
// scanners: no buffer, ship as portable C/WASM) keep their own copy, held to the
// shared lexical contract in src/scanner_corpus/ so they can't drift.
//
// If you change tokenization here in a way that affects boundary detection
// (new sigil, new string form, new comment shape), update boundary.zig and add
// cases to src/scanner_corpus/; embedder CI will fail until they're updated.

/// What ends a token. A macro module flips between the two at its structural glyphs; a `.lish` file and the REPL are always `.body`.
pub const Mode = enum {
    /// A macro header, up to the first `|`: `~` and `|` are walls too, so `~cond` splits and `|` ends the header.
    header,
    /// A macro body, a `.lish` file or the REPL: `~` and `|` are ordinary operator characters (`~5` is one term).
    body,
};

pub const Lexer = struct {
    source: []const u8,
    index: usize = 0,
    line: usize = 1,
    column: usize = 1,

    /// The macro-module parser sets `.header` at each macro's start and `.body` after its `|`.
    mode: Mode = .body,

    /// When set, `## comment` spans are recorded here; attach it before the first `nextToken` to catch leading comments.
    comment_sink: ?*CommentSink = null,

    pub const State = struct {
        index: usize,
        line: usize,
        column: usize,
    };

    pub fn getState(self: Lexer) State {
        return .{ .index = self.index, .line = self.line, .column = self.column };
    }

    pub fn setState(self: *Lexer, state: State) void {
        self.index = state.index;
        self.line = state.line;
        self.column = state.column;
    }

    pub fn nextToken(self: *Lexer) Token {
        if (self.index >= self.source.len) {
            return .{
                .type = .eof,
                .lexeme = "",
                .start = @intCast(self.index),
                .end = @intCast(self.index),
                .line = @intCast(self.line),
                .column = @intCast(self.column),
            };
        }

        while (true) {
            while (self.index < self.source.len and isWhitespace(self.source[self.index])) {
                switch (self.source[self.index]) {
                    tok.CARRIAGE_RETURN => self.handleCarriageReturn(),
                    tok.NEWLINE => self.handleNewline(),
                    else => self.column += 1,
                }

                self.index += 1;
            }

            if (self.index + 1 < self.source.len and
                self.source[self.index] == tok.COMMENT and
                self.source[self.index + 1] == tok.COMMENT)
            {
                const comment_start = self.index;
                self.index += 2;
                self.column += 2;

                while (self.index < self.source.len) {
                    if (self.source[self.index] == tok.NEWLINE) break;
                    if (self.source[self.index] == tok.CARRIAGE_RETURN) break;
                    if (self.index + 1 < self.source.len and
                        self.source[self.index] == tok.COMMENT and
                        self.source[self.index + 1] == tok.COMMENT)
                    {
                        self.index += 2;
                        self.column += 2;
                        break;
                    }
                    self.index += 1;
                    self.column += 1;
                }
                if (self.comment_sink) |sink| sink.record(@intCast(comment_start), @intCast(self.index));
                continue;
            }

            break;
        }

        if (self.index >= self.source.len) {
            return .{
                .type = .eof,
                .lexeme = "",
                .start = @intCast(self.index),
                .end = @intCast(self.index),
                .line = @intCast(self.line),
                .column = @intCast(self.column),
            };
        }

        const first = self.source[self.index];
        const start = self.index;

        return switch (first) {
            tok.EXPRESSION_SINGLE => self.singleCharacterToken(.call_expression_symbol, start),
            tok.SCOPE_THUNK => self.singleCharacterToken(.call_scope_thunk_symbol, start),
            tok.MACRO_BREAK => self.singleCharacterToken(.macro_break, start),

            tok.EXPRESSION_OPEN => self.singleCharacterToken(.expression_opening_bracket, start),
            tok.EXPRESSION_CLOSE => self.singleCharacterToken(.expression_closing_bracket, start),
            tok.LIST_OPEN => self.singleCharacterToken(.list_opening_bracket, start),
            tok.LIST_CLOSE => self.singleCharacterToken(.list_closing_bracket, start),
            tok.BLOCK_OPEN => self.singleCharacterToken(.block_opening_bracket, start),
            tok.BLOCK_CLOSE => self.singleCharacterToken(.block_closing_bracket, start),

            tok.QUOTE_DOUBLE => self.makeStringLiteralToken(tok.QUOTE_DOUBLE),
            tok.QUOTE_SINGLE => self.makeStringLiteralToken(tok.QUOTE_SINGLE),

            tok.MACRO_SEPARATOR => if (self.mode == .header)
                self.singleCharacterToken(.macro_separator, start)
            else
                self.makeTermToken(),
            tok.DEFERRED => if (self.mode == .header)
                self.singleCharacterToken(.deferred_macro_param_symbol, start)
            else
                self.makeTermToken(),

            else => self.makeTermToken(),
        };
    }

    fn singleCharacterToken(self: *Lexer, token_type: TokenType, start: usize) Token {
        self.index += 1;
        const column = self.column;
        self.column += 1;
        return .{
            .type = token_type,
            .lexeme = self.source[start..self.index],
            .start = @intCast(start),
            .end = @intCast(self.index),
            .line = @intCast(self.line),
            .column = @intCast(column),
        };
    }

    fn makeTermToken(self: *Lexer) Token {
        const start = self.index;
        const starting_line = self.line;
        const starting_column = self.column;
        var invalid_escape_count: usize = 0;

        var is_number = true;
        var is_last_character_decimal = false;
        var is_last_character_negative = false;
        var decimal_point_count: usize = 0;

        while (self.index < self.source.len) {
            const current = self.source[self.index];

            const is_wall = if (self.mode == .header)
                tok.isHeaderWall(current)
            else
                tok.isReservedCharacter(current);
            if (isWhitespace(current) or is_wall)
                break;

            is_last_character_decimal = false;
            is_last_character_negative = false;

            if (!std.ascii.isDigit(current)) {
                const is_valid_decimal = current == tok.DECIMAL_POINT and decimal_point_count == 0;
                const is_valid_negative = current == tok.NEGATIVE_SIGN and self.index == start;

                if (is_valid_decimal) {
                    decimal_point_count += 1;
                    is_last_character_decimal = true;
                }
                if (is_valid_negative)
                    is_last_character_negative = true;

                if (!is_valid_decimal and !is_valid_negative)
                    is_number = false;
            }

            if (current == tok.BACKSLASH) {
                if (self.index + 1 < self.source.len) {
                    if (tok.identifierEscapeSymbolToCharacter(self.source[self.index + 1]) == null) {
                        invalid_escape_count += 1;
                    }
                    self.index += 1;
                    self.column += 1;
                } else {
                    invalid_escape_count += 1;
                }
            }

            self.column += 1;
            self.index += 1;
        }

        if (is_last_character_decimal or is_last_character_negative)
            is_number = false;

        var token_type: TokenType = .identifier;

        if (is_number) {
            if (decimal_point_count == 0)
                token_type = .int;
            if (decimal_point_count == 1)
                token_type = .float;
        }

        if (self.index - start > tok.TERM_MAX_LENGTH)
            token_type = .too_long_term;

        return .{
            .type = token_type,
            .lexeme = self.source[start..self.index],
            .start = @intCast(start),
            .end = @intCast(self.index),
            .line = @intCast(starting_line),
            .column = @intCast(starting_column),
            .invalid_escape_count = invalid_escape_count,
        };
    }

    fn makeStringLiteralToken(self: *Lexer, quote: u8) Token {
        self.index += 1;
        const start = self.index;
        const starting_line = self.line;
        const starting_column = self.column;
        var invalid_escape_count: usize = 0;

        while (self.index < self.source.len) {
            const current = self.source[self.index];

            if (current == quote) {
                const end = self.index;
                self.index += 1;

                var token_type: TokenType = .string_literal;
                if (end - start > tok.STRING_LITERAL_MAX_LENGTH)
                    token_type = .too_long_string_literal;

                return .{
                    .type = token_type,
                    .lexeme = self.source[start..end],
                    .start = @intCast(start),
                    .end = @intCast(end),
                    .line = @intCast(starting_line),
                    .column = @intCast(starting_column),
                    .invalid_escape_count = invalid_escape_count,
                    .quote = quote,
                };
            }

            switch (current) {
                tok.CARRIAGE_RETURN => self.handleCarriageReturn(),
                tok.NEWLINE => self.handleNewline(),
                tok.BACKSLASH => {
                    if (self.index + 1 < self.source.len) {
                        if (tok.escapeSymbolToCharacter(self.source[self.index + 1]) == null) {
                            invalid_escape_count += 1;
                        }
                        self.index += 1;
                        self.column += 2;
                    } else {
                        invalid_escape_count += 1;
                        self.column += 1;
                    }
                },
                else => self.column += 1,
            }

            self.index += 1;
        }

        return .{
            .type = .unterminated_string,
            .lexeme = self.source[start..],
            .start = @intCast(start),
            .end = @intCast(self.source.len),
            .line = @intCast(starting_line),
            .column = @intCast(starting_column),
            .invalid_escape_count = invalid_escape_count,
            .quote = quote,
        };
    }

    fn handleCarriageReturn(self: *Lexer) void {
        if (self.index + 1 < self.source.len and self.source[self.index + 1] == tok.NEWLINE) {
            self.index += 1;
        }
        self.line += 1;
        self.column = 1;
    }

    fn handleNewline(self: *Lexer) void {
        self.line += 1;
        self.column = 1;
    }
};

fn isWhitespace(character: u8) bool {
    return std.ascii.isWhitespace(character);
}

test "lex simple expression" {
    var lexer = Lexer{ .source = "say \"hello\" 42" };

    const first = lexer.nextToken();
    try std.testing.expectEqual(TokenType.identifier, first.type);
    try std.testing.expectEqualStrings("say", first.lexeme);

    const second = lexer.nextToken();
    try std.testing.expectEqual(TokenType.string_literal, second.type);
    try std.testing.expectEqualStrings("hello", second.lexeme);

    const third = lexer.nextToken();
    try std.testing.expectEqual(TokenType.int, third.type);
    try std.testing.expectEqualStrings("42", third.lexeme);

    const fourth = lexer.nextToken();
    try std.testing.expectEqual(TokenType.eof, fourth.type);
}

test "lex brackets" {
    var lexer = Lexer{ .source = "(+ [1 2] {3})" };

    try std.testing.expectEqual(TokenType.expression_opening_bracket, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.identifier, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.list_opening_bracket, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.int, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.int, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.list_closing_bracket, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.block_opening_bracket, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.int, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.block_closing_bracket, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.expression_closing_bracket, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.eof, lexer.nextToken().type);
}

test "lex symbols" {
    var lexer = Lexer{ .source = "$foo :bar" };

    try std.testing.expectEqual(TokenType.call_expression_symbol, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.identifier, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.call_scope_thunk_symbol, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.identifier, lexer.nextToken().type);
}

test "lex header mode: ~ and | are walls" {
    var lexer = Lexer{ .source = "double x ~body |", .mode = .header };

    const id = lexer.nextToken();
    try std.testing.expectEqual(TokenType.identifier, id.type);
    try std.testing.expectEqualStrings("double", id.lexeme);
    try std.testing.expectEqual(TokenType.identifier, lexer.nextToken().type);

    const tilde = lexer.nextToken();
    try std.testing.expectEqual(TokenType.deferred_macro_param_symbol, tilde.type);
    const body = lexer.nextToken();
    try std.testing.expectEqual(TokenType.identifier, body.type);
    try std.testing.expectEqualStrings("body", body.lexeme);

    try std.testing.expectEqual(TokenType.macro_separator, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.eof, lexer.nextToken().type);
}

test "lex body mode: ~5 globs into one term" {
    var lexer = Lexer{ .source = "~5", .mode = .body };
    const token = lexer.nextToken();
    try std.testing.expectEqual(TokenType.identifier, token.type);
    try std.testing.expectEqualStrings("~5", token.lexeme);
    try std.testing.expectEqual(TokenType.eof, lexer.nextToken().type);
}

test "lex body mode: ~ space 5 is two tokens (NOT op)" {
    var lexer = Lexer{ .source = "~ 5", .mode = .body };
    const op = lexer.nextToken();
    try std.testing.expectEqual(TokenType.identifier, op.type);
    try std.testing.expectEqualStrings("~", op.lexeme);
    const five = lexer.nextToken();
    try std.testing.expectEqual(TokenType.int, five.type);
    try std.testing.expectEqualStrings("5", five.lexeme);
}

test "lex body mode: | is an operator term, split by base walls" {
    var lexer = Lexer{ .source = "| :a :b", .mode = .body };
    const bitwise_or = lexer.nextToken();
    try std.testing.expectEqual(TokenType.identifier, bitwise_or.type);
    try std.testing.expectEqualStrings("|", bitwise_or.lexeme);
    try std.testing.expectEqual(TokenType.call_scope_thunk_symbol, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.identifier, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.call_scope_thunk_symbol, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.identifier, lexer.nextToken().type);
}

test "lex body mode: a|b is a single bare term" {
    var lexer = Lexer{ .source = "a|b", .mode = .body };
    const token = lexer.nextToken();
    try std.testing.expectEqual(TokenType.identifier, token.type);
    try std.testing.expectEqualStrings("a|b", token.lexeme);
}

test "lex semicolon is a macro_break in every mode" {
    var body = Lexer{ .source = ";", .mode = .body };
    try std.testing.expectEqual(TokenType.macro_break, body.nextToken().type);

    var header = Lexer{ .source = ";", .mode = .header };
    try std.testing.expectEqual(TokenType.macro_break, header.nextToken().type);
}

test "lex numbers" {
    var lexer = Lexer{ .source = "42 3.14 -7 -2.5 5. -" };

    const first = lexer.nextToken();
    try std.testing.expectEqual(TokenType.int, first.type);
    try std.testing.expectEqualStrings("42", first.lexeme);

    const second = lexer.nextToken();
    try std.testing.expectEqual(TokenType.float, second.type);
    try std.testing.expectEqualStrings("3.14", second.lexeme);

    const third = lexer.nextToken();
    try std.testing.expectEqual(TokenType.int, third.type);
    try std.testing.expectEqualStrings("-7", third.lexeme);

    const fourth = lexer.nextToken();
    try std.testing.expectEqual(TokenType.float, fourth.type);
    try std.testing.expectEqualStrings("-2.5", fourth.lexeme);

    const fifth = lexer.nextToken();
    try std.testing.expectEqual(TokenType.identifier, fifth.type);
    try std.testing.expectEqualStrings("5.", fifth.lexeme);

    const sixth = lexer.nextToken();
    try std.testing.expectEqual(TokenType.identifier, sixth.type);
    try std.testing.expectEqualStrings("-", sixth.lexeme);
}

test "lex unterminated string" {
    var lexer = Lexer{ .source = "\"hello" };
    const token = lexer.nextToken();
    try std.testing.expectEqual(TokenType.unterminated_string, token.type);
    try std.testing.expectEqualStrings("hello", token.lexeme);
    try std.testing.expectEqual(@as(u32, 1), token.start);
    try std.testing.expectEqual(@as(?u8, '"'), token.quote);
}

test "lex a quote at the very end, then end of input" {
    var lexer = Lexer{ .source = "abc \"" };
    try std.testing.expectEqual(TokenType.identifier, lexer.nextToken().type);

    const quote = lexer.nextToken();
    try std.testing.expectEqual(TokenType.unterminated_string, quote.type);
    try std.testing.expectEqualStrings("", quote.lexeme);
    try std.testing.expectEqual(@as(u32, 5), quote.start);
    try std.testing.expectEqual(@as(?u8, '"'), quote.quote);

    try std.testing.expectEqual(TokenType.eof, lexer.nextToken().type);
    try std.testing.expectEqual(TokenType.eof, lexer.nextToken().type);
}

test "lex string with escapes" {
    var lexer = Lexer{ .source = "\"hello\\nworld\"" };
    const token = lexer.nextToken();
    try std.testing.expectEqual(TokenType.string_literal, token.type);
    try std.testing.expectEqualStrings("hello\\nworld", token.lexeme);
    try std.testing.expectEqual(@as(usize, 0), token.invalid_escape_count);
}

test "lex string with escaped quotes" {
    var lexer = Lexer{ .source = "\"say \\\"hi\\\"\"" };
    const token = lexer.nextToken();
    try std.testing.expectEqual(TokenType.string_literal, token.type);
    try std.testing.expectEqualStrings("say \\\"hi\\\"", token.lexeme);
    try std.testing.expectEqual(@as(usize, 0), token.invalid_escape_count);
}

test "lex single-quoted string with escaped single quote" {
    var lexer = Lexer{ .source = "'it\\'s alive'" };
    const token = lexer.nextToken();
    try std.testing.expectEqual(TokenType.string_literal, token.type);
    try std.testing.expectEqualStrings("it\\'s alive", token.lexeme);
    try std.testing.expectEqual(@as(usize, 0), token.invalid_escape_count);
}

test "lex string with invalid escape" {
    var lexer = Lexer{ .source = "\"hello\\xworld\"" };
    const token = lexer.nextToken();
    try std.testing.expectEqual(TokenType.string_literal, token.type);
    try std.testing.expectEqual(@as(usize, 1), token.invalid_escape_count);
}

test "lex tracks line and column" {
    var lexer = Lexer{ .source = "a\nb c" };

    const first = lexer.nextToken();
    try std.testing.expectEqual(@as(usize, 1), first.line);
    try std.testing.expectEqual(@as(usize, 1), first.column);

    const second = lexer.nextToken();
    try std.testing.expectEqual(@as(usize, 2), second.line);
    try std.testing.expectEqual(@as(usize, 1), second.column);

    const third = lexer.nextToken();
    try std.testing.expectEqual(@as(usize, 2), third.line);
    try std.testing.expectEqual(@as(usize, 3), third.column);
}

test "lex empty input" {
    var lexer = Lexer{ .source = "" };
    try std.testing.expectEqual(TokenType.eof, lexer.nextToken().type);
}

test "lex whitespace only" {
    var lexer = Lexer{ .source = "   \t\n  " };
    try std.testing.expectEqual(TokenType.eof, lexer.nextToken().type);
}

test "lex comment: line comment produces no tokens" {
    var lexer = Lexer{ .source = "## line comment" };
    try std.testing.expectEqual(TokenType.eof, lexer.nextToken().type);
}

test "lex comment: inline comment" {
    var lexer = Lexer{ .source = "+ 1 ## inline ## 2" };

    const first = lexer.nextToken();
    try std.testing.expectEqual(TokenType.identifier, first.type);
    try std.testing.expectEqualStrings("+", first.lexeme);

    const second = lexer.nextToken();
    try std.testing.expectEqual(TokenType.int, second.type);
    try std.testing.expectEqualStrings("1", second.lexeme);

    const third = lexer.nextToken();
    try std.testing.expectEqual(TokenType.int, third.type);
    try std.testing.expectEqualStrings("2", third.lexeme);

    try std.testing.expectEqual(TokenType.eof, lexer.nextToken().type);
}

test "lex comment: ## inside string literal is not a comment" {
    var lexer = Lexer{ .source = "\"string with ## in it\"" };
    const token = lexer.nextToken();
    try std.testing.expectEqual(TokenType.string_literal, token.type);
    try std.testing.expectEqualStrings("string with ## in it", token.lexeme);
}

test "lex comment: single # in term is valid identifier" {
    var lexer = Lexer{ .source = "#hello" };
    const token = lexer.nextToken();
    try std.testing.expectEqual(TokenType.identifier, token.type);
    try std.testing.expectEqualStrings("#hello", token.lexeme);
}

fn collectComments(source: []const u8, allocator: Allocator) ![]CommentSpan {
    var sink = CommentSink.init(allocator);
    var lexer = Lexer{ .source = source, .comment_sink = &sink };
    while (lexer.nextToken().type != .eof) {}
    return sink.spans.items;
}

test "comment sink records inline and to-EOL spans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const source = "## lead ##\nfoo ## trail";
    const comments = try collectComments(source, memory);

    try std.testing.expectEqual(@as(usize, 2), comments.len);
    try std.testing.expectEqualStrings("## lead ##", source[comments[0].start..comments[0].end]);
    try std.testing.expectEqualStrings("## trail", source[comments[1].start..comments[1].end]);
}

test "comment sink ignores ## inside a string literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const comments = try collectComments("\"a ## b\"", memory);
    try std.testing.expectEqual(@as(usize, 0), comments.len);
}

test "string token carries its quote delimiter; identifier has none" {
    var double_quoted = Lexer{ .source = "\"hi\"" };
    try std.testing.expectEqual(@as(?u8, '"'), double_quoted.nextToken().quote);

    var single_quoted = Lexer{ .source = "'hi'" };
    try std.testing.expectEqual(@as(?u8, '\''), single_quoted.nextToken().quote);

    var id = Lexer{ .source = "hi" };
    try std.testing.expectEqual(@as(?u8, null), id.nextToken().quote);
}
