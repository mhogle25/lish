//! Source token categorization for syntax highlighting.
//!
//! The `Highlighter` walks a source string and emits non-overlapping `Span`s,
//! each tagged with a `Category`. Whitespace is silently skipped; only
//! semantically meaningful regions produce spans.
//!
//! This is independent of the parser's `Lexer` because highlighting has
//! different needs: comments produce spans (the lexer skips them), and the
//! highlighter is forgiving about malformed input (no errors, just best-effort
//! categorization) since it runs on every keystroke.

const std = @import("std");
const tok = @import("token.zig");

pub const Category = enum {
    comment,
    string,
    number,
    identifier,
    scope_ref,
    sigil,
    bracket,
    macro_bar,
};

pub const Span = struct {
    category: Category,
    start: u32,
    end: u32,
};

/// Mirrors `lexer.Mode`: a `.lishmacro` file starts in `.header`; a `.lish` file and the REPL are always `.body`.
pub const Mode = enum { header, body };

pub const Highlighter = struct {
    source: []const u8,
    position: usize = 0,
    /// Flips to `.body` at the header's `|` and back to `.header` at `;`.
    mode: Mode = .body,
    /// The last span was a `:` sigil, so the next identifier is a `scope_ref`.
    after_scope_thunk: bool = false,

    pub fn init(source: []const u8) Highlighter {
        return .{ .source = source };
    }

    pub fn initMode(source: []const u8, mode: Mode) Highlighter {
        return .{ .source = source, .mode = mode };
    }

    pub fn next(self: *Highlighter) ?Span {
        while (self.position < self.source.len) {
            const character = self.source[self.position];

            if (isWhitespace(character)) {
                self.position += 1;
                continue;
            }

            const start: u32 = @intCast(self.position);

            if (character == tok.COMMENT and self.position + 1 < self.source.len and self.source[self.position + 1] == tok.COMMENT) {
                self.scanComment();
                self.after_scope_thunk = false;
                return .{ .category = .comment, .start = start, .end = @intCast(self.position) };
            }

            if (character == tok.QUOTE_DOUBLE or character == tok.QUOTE_SINGLE) {
                self.scanString(character);
                self.after_scope_thunk = false;
                return .{ .category = .string, .start = start, .end = @intCast(self.position) };
            }

            if (isDigit(character) or (character == tok.NEGATIVE_SIGN and self.position + 1 < self.source.len and isDigit(self.source[self.position + 1]))) {
                self.scanNumber();
                self.after_scope_thunk = false;
                return .{ .category = .number, .start = start, .end = @intCast(self.position) };
            }

            if (isBracket(character)) {
                self.position += 1;
                self.after_scope_thunk = false;
                return .{ .category = .bracket, .start = start, .end = @intCast(self.position) };
            }

            if (character == tok.MACRO_BREAK) {
                self.position += 1;
                self.mode = .header;
                self.after_scope_thunk = false;
                return .{ .category = .macro_bar, .start = start, .end = @intCast(self.position) };
            }

            if (character == tok.MACRO_SEPARATOR and self.mode == .header) {
                self.position += 1;
                self.mode = .body;
                self.after_scope_thunk = false;
                return .{ .category = .macro_bar, .start = start, .end = @intCast(self.position) };
            }

            if (character == tok.DEFERRED and self.mode == .header) {
                self.position += 1;
                self.after_scope_thunk = false;
                return .{ .category = .sigil, .start = start, .end = @intCast(self.position) };
            }

            if (character == tok.EXPRESSION_SINGLE or character == tok.SCOPE_THUNK) {
                self.position += 1;
                self.after_scope_thunk = (character == tok.SCOPE_THUNK);
                return .{ .category = .sigil, .start = start, .end = @intCast(self.position) };
            }

            const was_scope_reference = self.after_scope_thunk;
            self.scanIdentifier();
            self.after_scope_thunk = false;

            return .{
                .category = if (was_scope_reference) .scope_ref else .identifier,
                .start = start,
                .end = @intCast(self.position),
            };
        }
        return null;
    }

    fn scanComment(self: *Highlighter) void {
        self.position += 2;
        while (self.position < self.source.len) {
            const character = self.source[self.position];

            if (character == tok.NEWLINE or character == tok.CARRIAGE_RETURN) break;

            if (character == tok.COMMENT and self.position + 1 < self.source.len and self.source[self.position + 1] == tok.COMMENT) {
                self.position += 2;
                return;
            }

            self.position += 1;
        }
    }

    fn scanString(self: *Highlighter, quote: u8) void {
        self.position += 1;
        while (self.position < self.source.len) {
            const character = self.source[self.position];

            if (character == tok.BACKSLASH and self.position + 1 < self.source.len) {
                self.position += 2;
                continue;
            }

            if (character == quote) {
                self.position += 1;
                return;
            }

            if (character == tok.NEWLINE) return;
            self.position += 1;
        }
    }

    fn scanNumber(self: *Highlighter) void {
        if (self.source[self.position] == tok.NEGATIVE_SIGN) self.position += 1;
        while (self.position < self.source.len) {
            const character = self.source[self.position];

            if (!isDigit(character) and character != tok.DECIMAL_POINT) break;

            self.position += 1;
        }
    }

    fn scanIdentifier(self: *Highlighter) void {
        while (self.position < self.source.len) {
            const character = self.source[self.position];

            if (isWhitespace(character) or isBracket(character) or character == tok.EXPRESSION_SINGLE or character == tok.SCOPE_THUNK or character == tok.MACRO_BREAK or character == tok.QUOTE_DOUBLE or character == tok.QUOTE_SINGLE or (self.mode == .header and (character == tok.MACRO_SEPARATOR or character == tok.DEFERRED))) break;

            self.position += 1;
        }
    }
};

fn isWhitespace(character: u8) bool {
    return character == ' ' or character == '\t' or character == '\r' or character == '\n';
}

fn isDigit(character: u8) bool {
    return character >= '0' and character <= '9';
}

fn isBracket(character: u8) bool {
    return character == tok.EXPRESSION_OPEN or character == tok.EXPRESSION_CLOSE or character == tok.LIST_OPEN or character == tok.LIST_CLOSE or character == tok.BLOCK_OPEN or character == tok.BLOCK_CLOSE;
}

const testing = std.testing;

fn expectSpans(source: []const u8, expected: []const Span) !void {
    var highlighter = Highlighter.init(source);

    for (expected) |expected_span| {
        const got = highlighter.next() orelse return error.TestExpectedSpan;
        try testing.expectEqual(expected_span.category, got.category);
        try testing.expectEqual(expected_span.start, got.start);
        try testing.expectEqual(expected_span.end, got.end);
    }

    try testing.expect(highlighter.next() == null);
}

test "highlight: number" {
    try expectSpans("42", &.{
        .{ .category = .number, .start = 0, .end = 2 },
    });
}

test "highlight: negative number" {
    try expectSpans("-17", &.{
        .{ .category = .number, .start = 0, .end = 3 },
    });
}

test "highlight: float" {
    try expectSpans("3.14", &.{
        .{ .category = .number, .start = 0, .end = 4 },
    });
}

test "highlight: string" {
    try expectSpans("\"hello\"", &.{
        .{ .category = .string, .start = 0, .end = 7 },
    });
}

test "highlight: string with escape" {
    try expectSpans("\"a\\nb\"", &.{
        .{ .category = .string, .start = 0, .end = 6 },
    });
}

test "highlight: identifier" {
    try expectSpans("hello", &.{
        .{ .category = .identifier, .start = 0, .end = 5 },
    });
}

test "highlight: scope ref" {
    try expectSpans(":hp", &.{
        .{ .category = .sigil, .start = 0, .end = 1 },
        .{ .category = .scope_ref, .start = 1, .end = 3 },
    });
}

test "highlight: brackets" {
    try expectSpans("()[]{}", &.{
        .{ .category = .bracket, .start = 0, .end = 1 },
        .{ .category = .bracket, .start = 1, .end = 2 },
        .{ .category = .bracket, .start = 2, .end = 3 },
        .{ .category = .bracket, .start = 3, .end = 4 },
        .{ .category = .bracket, .start = 4, .end = 5 },
        .{ .category = .bracket, .start = 5, .end = 6 },
    });
}

test "highlight: comment to newline" {
    try expectSpans("## hi\n42", &.{
        .{ .category = .comment, .start = 0, .end = 5 },
        .{ .category = .number, .start = 6, .end = 8 },
    });
}

test "highlight: block comment" {
    try expectSpans("## inline ## 42", &.{
        .{ .category = .comment, .start = 0, .end = 12 },
        .{ .category = .number, .start = 13, .end = 15 },
    });
}

fn expectSpansMode(source: []const u8, mode: Mode, expected: []const Span) !void {
    var highlighter = Highlighter.initMode(source, mode);
    for (expected) |expected_span| {
        const got = highlighter.next() orelse return error.TestExpectedSpan;
        try testing.expectEqual(expected_span.category, got.category);
        try testing.expectEqual(expected_span.start, got.start);
        try testing.expectEqual(expected_span.end, got.end);
    }
    try testing.expect(highlighter.next() == null);
}

test "highlight: macro header then body then terminator" {
    try expectSpansMode("double x | :x ;", .header, &.{
        .{ .category = .identifier, .start = 0, .end = 6 }, // double
        .{ .category = .identifier, .start = 7, .end = 8 }, // x
        .{ .category = .macro_bar, .start = 9, .end = 10 }, // |
        .{ .category = .sigil, .start = 11, .end = 12 }, // :
        .{ .category = .scope_ref, .start = 12, .end = 13 }, // x
        .{ .category = .macro_bar, .start = 14, .end = 15 }, // ;
    });
}

test "highlight: deferred marker is a sigil in a header" {
    try expectSpansMode("run ~body |", .header, &.{
        .{ .category = .identifier, .start = 0, .end = 3 }, // run
        .{ .category = .sigil, .start = 4, .end = 5 }, // ~
        .{ .category = .identifier, .start = 5, .end = 9 }, // body
        .{ .category = .macro_bar, .start = 10, .end = 11 }, // |
    });
}

test "highlight: body-mode | and ~ are operator identifiers" {
    try expectSpans("| :a", &.{
        .{ .category = .identifier, .start = 0, .end = 1 }, // | operator
        .{ .category = .sigil, .start = 2, .end = 3 }, // :
        .{ .category = .scope_ref, .start = 3, .end = 4 }, // a
    });

    try expectSpans("~5", &.{
        .{ .category = .identifier, .start = 0, .end = 2 }, // ~5 is one term
    });
}

test "highlight: simple expression" {
    try expectSpans("(when (< :hp 10) [flee])", &.{
        .{ .category = .bracket, .start = 0, .end = 1 },
        .{ .category = .identifier, .start = 1, .end = 5 },
        .{ .category = .bracket, .start = 6, .end = 7 },
        .{ .category = .identifier, .start = 7, .end = 8 },
        .{ .category = .sigil, .start = 9, .end = 10 },
        .{ .category = .scope_ref, .start = 10, .end = 12 },
        .{ .category = .number, .start = 13, .end = 15 },
        .{ .category = .bracket, .start = 15, .end = 16 },
        .{ .category = .bracket, .start = 17, .end = 18 },
        .{ .category = .identifier, .start = 18, .end = 22 },
        .{ .category = .bracket, .start = 22, .end = 23 },
        .{ .category = .bracket, .start = 23, .end = 24 },
    });
}

test "highlight: empty string" {
    var highlighter = Highlighter.init("");
    try testing.expect(highlighter.next() == null);
}

test "highlight: whitespace only" {
    var highlighter = Highlighter.init("   \n\t  ");
    try testing.expect(highlighter.next() == null);
}
