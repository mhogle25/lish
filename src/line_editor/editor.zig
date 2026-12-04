const std = @import("std");
const posix = std.posix;
const tok = @import("../token.zig");
const highlight = @import("../highlight.zig");
const lexer_mod = @import("../lexer.zig");
const buffer_mod = @import("buffer.zig");
const renderer_mod = @import("renderer.zig");
const escape_mod = @import("escape.zig");
const history_mod = @import("history.zig");

const Allocator = std.mem.Allocator;
const Lexer = lexer_mod.Lexer;
const LineBuffer = buffer_mod.LineBuffer;
const Renderer = renderer_mod.Renderer;
const EditError = buffer_mod.EditError;
const KeyError = EditError || std.Io.Writer.Error;
const RawModeError = posix.TermiosSetError || std.Io.Writer.Error;

pub const ReadLineError = Allocator.Error || std.Io.Writer.Error || posix.TermiosSetError || posix.ReadError;
const rowOf = buffer_mod.rowOf;
const columnOf = buffer_mod.columnOf;
const offsetAt = buffer_mod.offsetAt;
const EscapeParser = escape_mod.Parser;
const EscapeAction = escape_mod.Action;
const EscapeStep = escape_mod.Step;
const EscapeMode = escape_mod.Mode;
const History = history_mod.History;

const INDENT_WIDTH = 4;

const TERMINAL_BELL = [_]u8{tok.BELL};

/// Kept equal to `process.LISH_FILE_MAX_SIZE` by a test in `repl.zig`.
pub const PIPED_COMMAND_MAX_LENGTH = 1024 * 1024;

pub const Line = struct {
    text: []const u8,
    /// null for a line typed at the terminal.
    first_line: ?usize = null,
};

pub const ReadLineResult = union(enum) {
    line: Line,
    /// Holds the input line the skipped command started on.
    too_long: usize,
    eof,
};

const OpenTracker = struct {
    depth: usize,
    resume_at: usize,

    fn init() OpenTracker {
        return .{ .depth = 0, .resume_at = 0 };
    }

    fn isOpen(self: *OpenTracker, command: []const u8) bool {
        var lexer = Lexer{ .source = command[self.resume_at..] };
        while (true) {
            const before = lexer.index;
            const piece = lexer.nextToken();
            switch (piece.type) {
                .eof => {
                    self.resume_at = command.len;
                    return self.depth > 0;
                },
                .unterminated_string => {
                    self.resume_at += before;
                    return true;
                },
                .expression_opening_bracket, .list_opening_bracket, .block_opening_bracket => self.depth += 1,
                .expression_closing_bracket, .list_closing_bracket, .block_closing_bracket => {
                    if (self.depth == 0) return false;
                    self.depth -= 1;
                },
                else => {},
            }
        }
    }
};

/// One byte per read, so nothing past the current command is taken from stdin, as bash does.
const StdinBytes = struct {
    fn init() StdinBytes {
        return .{};
    }

    fn readByte(_: *StdinBytes) posix.ReadError!?u8 {
        var byte: [1]u8 = undefined;
        const count = try posix.read(posix.STDIN_FILENO, &byte);
        if (count == 0) return null;
        return byte[0];
    }
};

const PipedLineEnd = enum { newline, end_of_input, too_long };

const PasteState = enum { not_pasting, pasting, pasting_but_full };

fn structuralIndentLevel(content: []const u8) usize {
    var depth: usize = 0;
    var head: ?highlight.Category = null;
    var highlighter = highlight.Highlighter.init(content);
    while (highlighter.next()) |span| {
        if (head == null) head = span.category;
        if (span.category != .bracket) continue;
        switch (content[span.start]) {
            tok.EXPRESSION_OPEN, tok.LIST_OPEN, tok.BLOCK_OPEN => depth += 1,
            tok.EXPRESSION_CLOSE, tok.LIST_CLOSE, tok.BLOCK_CLOSE => depth -|= 1,
            else => {},
        }
    }
    if (head == .identifier) depth += 1;
    return depth;
}

/// Module-level storage so the SIGINT handler can restore the terminal.
var global_original_termios: ?posix.termios = null;
var signal_handler_installed: bool = false;

fn sigintHandler(_: posix.SIG) callconv(.c) void {
    if (global_original_termios) |original| {
        // A signal handler has nowhere to report a failed restore, and lish exits right after.
        posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, original) catch {};
    }
    // Exit with 128 + SIGINT (2) = 130
    std.process.exit(130);
}

pub const LineEditor = struct {
    buffer: LineBuffer,

    /// The terminal's own settings while raw mode is on, to restore when it ends; null otherwise.
    restore_termios: ?posix.termios = null,
    is_terminal: bool = true,

    history: History,

    escape: EscapeParser = .{},

    /// Typing `(`, `[` or `{` also inserts its closing bracket, with the cursor between.
    autopair_insert: bool = true,
    /// Backspace between a matched pair deletes both.
    autopair_delete: bool = true,
    /// Alt+Enter between a matched pair spreads it over two lines, with the cursor on an indented middle line.
    bracket_expand: bool = true,
    /// Spaces inserted per Tab and per indent level.
    indent_width: usize = INDENT_WIDTH,
    /// Between ESC[200~ and ESC[201~ bytes are inserted literally, with no autopair.
    paste: PasteState = .not_pasting,

    piped_command: std.ArrayList(u8) = .empty,
    piped_lines_read: usize = 0,

    renderer: Renderer,
    allocator: Allocator,

    pub fn init(allocator: Allocator, stdout: *std.Io.Writer) LineEditor {
        return .{
            .allocator = allocator,
            .buffer = LineBuffer.init(allocator),
            .renderer = Renderer.init(stdout),
            .history = History.init(allocator),
        };
    }

    pub fn deinit(self: *LineEditor) void {
        self.buffer.deinit();
        self.history.deinit();
        self.piped_command.deinit(self.allocator);
    }

    fn enableRawMode(self: *LineEditor) RawModeError!void {
        if (self.restore_termios != null or !self.is_terminal) return;

        const original = posix.tcgetattr(posix.STDIN_FILENO) catch |err| switch (err) {
            error.NotATerminal => {
                self.is_terminal = false;
                return;
            },
            else => return err,
        };
        global_original_termios = original;

        if (!signal_handler_installed) {
            const action = posix.Sigaction{
                .handler = .{ .handler = &sigintHandler },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(posix.SIG.INT, &action, null);
            signal_handler_installed = true;
        }

        var raw = original;

        raw.iflag.ICRNL = false;
        raw.iflag.IXON = false;

        raw.oflag.OPOST = false;

        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;

        raw.cc[@backingInt(posix.V.MIN)] = 1;
        raw.cc[@backingInt(posix.V.TIME)] = 0;

        try posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, raw);
        self.restore_termios = original;

        try self.renderer.writeRaw("\x1b[?2004h");
    }

    fn disableRawMode(self: *LineEditor) RawModeError!void {
        const original = self.restore_termios orelse return;
        self.restore_termios = null;
        try posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, original);
        try self.renderer.writeRaw("\x1b[?2004l");
    }

    pub fn readLine(self: *LineEditor) ReadLineError!ReadLineResult {
        self.buffer.reset();
        self.escape.reset();
        self.history.endBrowse();
        self.renderer.reset();

        self.enableRawMode() catch |err| return self.restoreAfter(err);
        const result = self.readInput() catch |err| return self.restoreAfter(err);
        try self.disableRawMode();
        return result;
    }

    fn restoreAfter(self: *LineEditor, failure: ReadLineError) ReadLineError {
        // The failure that ended reading is the one reported, so a restore failing on top of it is dropped.
        self.disableRawMode() catch {};
        return failure;
    }

    fn readInput(self: *LineEditor) ReadLineError!ReadLineResult {
        if (!self.is_terminal) {
            var stdin_bytes = StdinBytes.init();
            return self.readPipedCommand(&stdin_bytes);
        }

        try self.renderer.render(self.buffer.slice(), self.buffer.cursor);

        while (true) {
            var byte_buffer: [1]u8 = undefined;
            const bytes_read = try posix.read(posix.STDIN_FILENO, &byte_buffer);
            if (bytes_read == 0) return .eof;

            switch (try self.processInput(byte_buffer[0])) {
                .continue_reading => continue,
                .submit_line => {
                    try self.renderer.render(self.buffer.slice(), self.buffer.length);
                    try self.renderer.writeRaw("\r\n");
                    self.renderer.reset();
                    const line = self.buffer.data[0..self.buffer.length];
                    try self.recordInHistory(line);
                    return .{ .line = .{ .text = line } };
                },
                .cancel_line => {
                    try self.renderer.render(self.buffer.slice(), self.buffer.length);
                    try self.renderer.writeRaw("^C\r\n");
                    self.renderer.reset();
                    self.buffer.reset();
                    self.history.endBrowse();
                    self.paste = .not_pasting;
                    try self.renderer.render(self.buffer.slice(), self.buffer.cursor);
                },
                .eof_signal => {
                    if (self.buffer.length == 0) {
                        try self.renderer.writeRaw("\r\n");
                        self.renderer.reset();
                        return .eof;
                    }
                    self.buffer.deleteCharacterAt();
                    try self.renderer.render(self.buffer.slice(), self.buffer.cursor);
                },
            }
        }
    }

    fn recordInHistory(self: *LineEditor, line: []const u8) std.Io.Writer.Error!void {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) return;
        self.history.add(trimmed) catch try self.ringBell();
    }

    fn readPipedCommand(self: *LineEditor, source: anytype) !ReadLineResult {
        // `source` is anything with `readByte() ?u8`: stdin, or a string in tests.
        self.piped_command.clearRetainingCapacity();
        var tracker = OpenTracker.init();
        const first_line = self.piped_lines_read + 1;

        while (true) {
            switch (try self.appendPipedLine(source)) {
                .newline => {
                    if (!tracker.isOpen(self.piped_command.items)) return .{ .line = .{ .text = self.piped_command.items, .first_line = first_line } };
                    try self.piped_command.append(self.allocator, '\n');
                },
                .end_of_input => {
                    if (self.piped_command.items.len == 0) return .eof;
                    return .{ .line = .{ .text = self.piped_command.items, .first_line = first_line } };
                },
                .too_long => {
                    try self.skipPipedLine(source);
                    return .{ .too_long = first_line };
                },
            }
        }
    }

    fn appendPipedLine(self: *LineEditor, source: anytype) !PipedLineEnd {
        while (try source.readByte()) |byte| {
            if (byte == '\n') {
                self.piped_lines_read += 1;
                return .newline;
            }
            if (self.piped_command.items.len >= PIPED_COMMAND_MAX_LENGTH) return .too_long;
            try self.piped_command.append(self.allocator, byte);
        }
        return .end_of_input;
    }

    fn skipPipedLine(self: *LineEditor, source: anytype) !void {
        while (try source.readByte()) |byte| {
            if (byte != '\n') continue;
            self.piped_lines_read += 1;
            return;
        }
    }

    const InputResult = enum {
        continue_reading,
        submit_line,
        cancel_line,
        eof_signal,
    };

    fn processInput(self: *LineEditor, byte: u8) std.Io.Writer.Error!InputResult {
        const initial_length = self.buffer.length;
        const initial_cursor = self.buffer.cursor;

        const result = self.dispatchByte(byte) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            error.LineFull, error.OutOfMemory => try self.rejectKey(),
        };

        if (result == .continue_reading and
            (self.buffer.length != initial_length or self.buffer.cursor != initial_cursor))
        {
            try self.renderer.render(self.buffer.slice(), self.buffer.cursor);
        }
        return result;
    }

    fn rejectKey(self: *LineEditor) std.Io.Writer.Error!InputResult {
        switch (self.paste) {
            .not_pasting => try self.ringBell(),
            .pasting => {
                try self.ringBell();
                self.paste = .pasting_but_full;
            },
            .pasting_but_full => {},
        }
        return .continue_reading;
    }

    fn ringBell(self: *LineEditor) std.Io.Writer.Error!void {
        try self.renderer.writeRaw(&TERMINAL_BELL);
    }

    fn dispatchByte(self: *LineEditor, byte: u8) KeyError!InputResult {
        switch (self.escape.process(byte)) {
            .not_escape => {},
            .consumed => return .continue_reading,
            .action => |action| {
                try self.handleEscapeAction(action);
                return .continue_reading;
            },
        }

        switch (self.paste) {
            .not_pasting => {},
            .pasting => {
                try self.buffer.insertCharacter(byte);
                return .continue_reading;
            },
            .pasting_but_full => return .continue_reading,
        }

        switch (byte) {
            '\r', '\n' => return .submit_line,
            0x03 => return .cancel_line, // Ctrl+C
            0x04 => return .eof_signal, // Ctrl+D
            0x01 => self.buffer.cursorToBeginning(), // Ctrl+A
            0x05 => self.buffer.cursorToEnd(), // Ctrl+E
            0x0b => self.buffer.killToEnd(), // Ctrl+K
            0x15 => self.buffer.killAll(), // Ctrl+U
            0x17 => self.buffer.deleteWordBefore(), // Ctrl+W
            0x0c => try self.handleClearScreen(), // Ctrl+L
            0x7f, 0x08 => self.handleDeleteBackward(),
            0x09 => try self.insertTab(), // Tab
            0x10 => try self.history.up(&self.buffer), // Ctrl+P
            0x0e => try self.history.down(&self.buffer), // Ctrl+N

            tok.EXPRESSION_OPEN => try self.handleOpenBracket(tok.EXPRESSION_OPEN, tok.EXPRESSION_CLOSE),
            tok.EXPRESSION_CLOSE => try self.handleCloseBracket(tok.EXPRESSION_CLOSE),
            tok.LIST_OPEN => try self.handleOpenBracket(tok.LIST_OPEN, tok.LIST_CLOSE),
            tok.LIST_CLOSE => try self.handleCloseBracket(tok.LIST_CLOSE),
            tok.BLOCK_OPEN => try self.handleOpenBracket(tok.BLOCK_OPEN, tok.BLOCK_CLOSE),
            tok.BLOCK_CLOSE => try self.handleCloseBracket(tok.BLOCK_CLOSE),
            tok.QUOTE_DOUBLE => try self.handleQuote(tok.QUOTE_DOUBLE),
            tok.QUOTE_SINGLE => try self.handleQuote(tok.QUOTE_SINGLE),

            else => {
                if (byte >= 0x20 and byte < 0x7f) {
                    try self.buffer.insertCharacter(byte);
                }
            },
        }
        return .continue_reading;
    }

    fn handleEscapeAction(self: *LineEditor, action: EscapeAction) EditError!void {
        switch (action) {
            .move_up => try self.handleUpKey(),
            .move_down => try self.handleDownKey(),
            .move_right => self.buffer.cursorRight(),
            .move_left => self.buffer.cursorLeft(),
            .move_word_right => self.buffer.cursorWordRight(),
            .move_word_left => self.buffer.cursorWordLeft(),
            .home => self.buffer.cursorToBeginning(),
            .end => self.buffer.cursorToEnd(),
            .delete_forward => self.buffer.deleteCharacterAt(),
            .insert_newline => try self.insertNewlineWithIndent(),
            .dedent => self.dedentCurrentLine(),
            .paste_start => self.paste = .pasting,
            .paste_end => self.paste = .not_pasting,
        }
    }

    // Policy helpers

    fn handleOpenBracket(self: *LineEditor, open: u8, close: u8) EditError!void {
        if (self.autopair_insert) return self.buffer.insertPair(open, close);
        try self.buffer.insertCharacter(open);
    }

    fn handleCloseBracket(self: *LineEditor, close: u8) EditError!void {
        if (self.autopair_insert) {
            if (self.buffer.peek(self.buffer.cursor)) |character| {
                if (character == close) {
                    self.buffer.cursorRight();
                    return;
                }
            }
        }
        try self.buffer.insertCharacter(close);
    }

    fn handleQuote(self: *LineEditor, quote: u8) EditError!void {
        if (!self.autopair_insert) return self.buffer.insertCharacter(quote);
        if (self.buffer.peek(self.buffer.cursor)) |character| {
            if (character == quote) {
                self.buffer.cursorRight();
                return;
            }
        }
        try self.buffer.insertPair(quote, quote);
    }

    fn handleDeleteBackward(self: *LineEditor) void {
        if (self.buffer.cursor == 0) return;
        if (self.bracket_expand and self.collapseExpandedPairIfApplicable()) return;
        if (self.autopair_delete and self.buffer.deleteMatchedPair()) return;
        self.buffer.deleteCharacterBefore();
    }

    fn collapseExpandedPairIfApplicable(self: *LineEditor) bool {
        var line_start = self.buffer.cursor;
        while (line_start > 0 and self.buffer.data[line_start - 1] != '\n') : (line_start -= 1) {}

        var line_end = self.buffer.cursor;
        while (line_end < self.buffer.length and self.buffer.data[line_end] != '\n') : (line_end += 1) {}

        var i = line_start;
        while (i < line_end) : (i += 1) {
            const character = self.buffer.data[i];
            if (character != ' ' and character != '\t') return false;
        }

        if (line_start < 2) return false;
        if (line_end >= self.buffer.length) return false;

        const open = self.buffer.data[line_start - 2];

        var close_position = line_end + 1;
        while (close_position < self.buffer.length and
            (self.buffer.data[close_position] == ' ' or self.buffer.data[close_position] == '\t')) : (close_position += 1)
        {}
        if (close_position >= self.buffer.length) return false;

        const close = self.buffer.data[close_position];
        const matches = switch (open) {
            tok.EXPRESSION_OPEN => close == tok.EXPRESSION_CLOSE,
            tok.LIST_OPEN => close == tok.LIST_CLOSE,
            tok.BLOCK_OPEN => close == tok.BLOCK_CLOSE,
            else => false,
        };
        if (!matches) return false;

        const delete_from = line_start - 1;
        const delete_to = close_position;
        const delete_length = delete_to - delete_from;

        var j = delete_to;
        while (j < self.buffer.length) : (j += 1) {
            self.buffer.data[j - delete_length] = self.buffer.data[j];
        }
        self.buffer.length -= delete_length;
        self.buffer.cursor = delete_from;
        return true;
    }

    fn handleClearScreen(self: *LineEditor) std.Io.Writer.Error!void {
        try self.renderer.writeRaw("\x1b[2J\x1b[H");
        self.renderer.reset();
        try self.renderer.render(self.buffer.slice(), self.buffer.cursor);
    }

    fn handleUpKey(self: *LineEditor) EditError!void {
        const content = self.buffer.slice();
        const current_row = rowOf(content, self.buffer.cursor);
        if (current_row == 0) return self.history.up(&self.buffer);
        const current_column = columnOf(content, self.buffer.cursor);
        self.buffer.cursor = offsetAt(content, current_row - 1, current_column);
    }

    fn handleDownKey(self: *LineEditor) EditError!void {
        const content = self.buffer.slice();
        const current_row = rowOf(content, self.buffer.cursor);
        const last_row = rowOf(content, content.len);
        if (current_row >= last_row) return self.history.down(&self.buffer);
        const current_column = columnOf(content, self.buffer.cursor);
        self.buffer.cursor = offsetAt(content, current_row + 1, current_column);
    }

    fn insertTab(self: *LineEditor) EditError!void {
        return self.buffer.insertRepeated(' ', self.indent_width);
    }

    fn dedentCurrentLine(self: *LineEditor) void {
        var line_start = self.buffer.cursor;
        while (line_start > 0 and self.buffer.data[line_start - 1] != '\n') : (line_start -= 1) {}

        var leading_spaces: usize = 0;
        while (leading_spaces < self.indent_width and line_start + leading_spaces < self.buffer.length and self.buffer.data[line_start + leading_spaces] == ' ') : (leading_spaces += 1) {}

        if (leading_spaces == 0) return;
        self.buffer.removeRange(line_start, line_start + leading_spaces);
    }

    fn insertNewlineWithIndent(self: *LineEditor) EditError!void {
        const level = structuralIndentLevel(self.buffer.data[0..self.buffer.cursor]);

        if (self.bracket_expand and self.cursorInsideMatchedPair()) return self.expandPairAcrossLines(level);

        try self.buffer.reserve(1 + self.indentLength(level));
        try self.buffer.insertCharacter('\n');
        try self.insertIndent(level);
    }

    fn indentLength(self: *const LineEditor, level: usize) usize {
        return level * self.indent_width;
    }

    fn insertIndent(self: *LineEditor, level: usize) EditError!void {
        return self.buffer.insertRepeated(' ', self.indentLength(level));
    }

    fn cursorInsideMatchedPair(self: *LineEditor) bool {
        if (self.buffer.cursor == 0) return false;
        if (self.buffer.cursor >= self.buffer.length) return false;
        const before = self.buffer.data[self.buffer.cursor - 1];
        const at = self.buffer.data[self.buffer.cursor];
        return switch (before) {
            tok.EXPRESSION_OPEN => at == tok.EXPRESSION_CLOSE,
            tok.LIST_OPEN => at == tok.LIST_CLOSE,
            tok.BLOCK_OPEN => at == tok.BLOCK_CLOSE,
            else => false,
        };
    }

    fn expandPairAcrossLines(self: *LineEditor, level: usize) EditError!void {
        try self.buffer.reserve(2 + self.indentLength(level) + self.indentLength(level -| 1));

        try self.buffer.insertCharacter('\n');
        try self.insertIndent(level);

        const cursor_after_middle = self.buffer.cursor;

        try self.buffer.insertCharacter('\n');
        try self.insertIndent(level -| 1);

        self.buffer.cursor = cursor_after_middle;
    }

    // Helpers for testing: expose internal state without needing a terminal

    var test_discard_buffer: [256]u8 = undefined;
    var test_discarding: std.Io.Writer.Discarding = .init(&test_discard_buffer);

    fn testInit() LineEditor {
        return .{
            .allocator = std.testing.allocator,
            .buffer = LineBuffer.init(std.testing.allocator),
            .renderer = Renderer.init(&test_discarding.writer),
            .history = History.init(std.testing.allocator),
            .is_terminal = false,
        };
    }

    fn testInsertString(self: *LineEditor, string: []const u8) EditError!void {
        for (string) |byte| try self.buffer.insertCharacter(byte);
    }

    fn getLineSlice(self: *const LineEditor) []const u8 {
        return self.buffer.data[0..self.buffer.length];
    }
};

fn expectAction(expected: EscapeAction, step: EscapeStep) !void {
    try std.testing.expect(step == .action);
    try std.testing.expectEqual(expected, step.action);
}

test "escape parser: arrow keys" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(EscapeMode.escape, editor.escape.mode);
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('['));
    try std.testing.expectEqual(EscapeMode.csi, editor.escape.mode);
    try expectAction(.move_up, editor.escape.process('A'));
    try std.testing.expectEqual(EscapeMode.ground, editor.escape.mode);

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('['));
    try expectAction(.move_down, editor.escape.process('B'));

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('['));
    try expectAction(.move_right, editor.escape.process('C'));

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('['));
    try expectAction(.move_left, editor.escape.process('D'));
}

test "escape parser: home and end" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('['));
    try expectAction(.home, editor.escape.process('H'));

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('['));
    try expectAction(.end, editor.escape.process('F'));
}

test "escape parser: delete key" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('['));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('3'));
    try std.testing.expectEqual(EscapeMode.csi, editor.escape.mode);
    try expectAction(.delete_forward, editor.escape.process('~'));
    try std.testing.expectEqual(EscapeMode.ground, editor.escape.mode);
}

test "escape parser: unknown CSI param sequence" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('['));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('5'));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('~'));
    try std.testing.expectEqual(EscapeMode.ground, editor.escape.mode);
}

test "escape parser: Alt+Left and Alt+Right (ESC b / ESC f)" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try expectAction(.move_word_left, editor.escape.process('b'));
    try std.testing.expectEqual(EscapeMode.ground, editor.escape.mode);

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try expectAction(.move_word_right, editor.escape.process('f'));
    try std.testing.expectEqual(EscapeMode.ground, editor.escape.mode);
}

test "escape parser: Alt+Enter (ESC \\r / ESC \\n)" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try expectAction(.insert_newline, editor.escape.process('\r'));
    try std.testing.expectEqual(EscapeMode.ground, editor.escape.mode);

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try expectAction(.insert_newline, editor.escape.process('\n'));
    try std.testing.expectEqual(EscapeMode.ground, editor.escape.mode);
}

test "Alt+Enter indents a bare top-level call one level" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("foo");
    try editor.insertNewlineWithIndent();
    try std.testing.expectEqualStrings("foo\n    ", editor.buffer.slice());
    try std.testing.expectEqual(@as(usize, 8), editor.buffer.cursor);
}

test "Alt+Enter on a bare proc keeps body steps at one level" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("proc (step1)");
    try editor.insertNewlineWithIndent();
    try std.testing.expectEqualStrings("proc (step1)\n    ", editor.buffer.slice());
}

test "Alt+Enter adds a level for each unclosed bracket" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("proc (let");
    try editor.insertNewlineWithIndent();
    try std.testing.expectEqualStrings("proc (let\n        ", editor.buffer.slice());
}

test "Alt+Enter at line start inserts just newline (no indent)" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("    foo");
    editor.buffer.cursor = 0;
    try editor.insertNewlineWithIndent();
    try std.testing.expectEqualStrings("\n    foo", editor.buffer.slice());
    try std.testing.expectEqual(@as(usize, 1), editor.buffer.cursor);
}

test "Alt+Enter with only whitespace before the cursor adds no indent" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("    foo");
    editor.buffer.cursor = 2;
    try editor.insertNewlineWithIndent();
    try std.testing.expectEqualStrings("  \n  foo", editor.buffer.slice());
}

test "escape parser: Shift+Tab (ESC [ Z)" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('['));
    try expectAction(.dedent, editor.escape.process('Z'));
    try std.testing.expectEqual(EscapeMode.ground, editor.escape.mode);
}

test "Tab inserts INDENT_WIDTH spaces at cursor" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("foo");
    try editor.insertTab();
    var expected_buffer: [16]u8 = undefined;
    var length: usize = 3;
    @memcpy(expected_buffer[0..3], "foo");
    var i: usize = 0;
    while (i < INDENT_WIDTH) : (i += 1) {
        expected_buffer[length] = ' ';
        length += 1;
    }
    try std.testing.expectEqualStrings(expected_buffer[0..length], editor.buffer.slice());
    try std.testing.expectEqual(@as(usize, 3 + INDENT_WIDTH), editor.buffer.cursor);
}

test "Shift+Tab removes leading spaces from current line" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    var leading_buffer: [32]u8 = undefined;
    var total: usize = 0;
    while (total < INDENT_WIDTH * 2) : (total += 1) {
        leading_buffer[total] = ' ';
    }
    @memcpy(leading_buffer[total..][0..3], "foo");
    try editor.testInsertString(leading_buffer[0 .. total + 3]);
    editor.dedentCurrentLine();

    var expected: [32]u8 = undefined;
    var expected_length: usize = 0;
    while (expected_length < INDENT_WIDTH) : (expected_length += 1) {
        expected[expected_length] = ' ';
    }
    @memcpy(expected[expected_length..][0..3], "foo");
    try std.testing.expectEqualStrings(expected[0 .. expected_length + 3], editor.buffer.slice());
}

test "Shift+Tab on line with no leading spaces is a no-op" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("foo");
    editor.dedentCurrentLine();
    try std.testing.expectEqualStrings("foo", editor.buffer.slice());
}

test "Shift+Tab dedents the current line in a multi-line buffer" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    var head: [64]u8 = undefined;
    @memcpy(head[0..4], "foo\n");
    var position: usize = 4;
    var i: usize = 0;
    while (i < INDENT_WIDTH * 2) : (i += 1) {
        head[position] = ' ';
        position += 1;
    }
    @memcpy(head[position..][0..3], "bar");
    try editor.testInsertString(head[0 .. position + 3]);

    editor.dedentCurrentLine();

    var expected: [64]u8 = undefined;
    @memcpy(expected[0..4], "foo\n");
    var expected_position: usize = 4;
    var j: usize = 0;
    while (j < INDENT_WIDTH) : (j += 1) {
        expected[expected_position] = ' ';
        expected_position += 1;
    }
    @memcpy(expected[expected_position..][0..3], "bar");
    try std.testing.expectEqualStrings(expected[0 .. expected_position + 3], editor.buffer.slice());
}

test "Alt+Enter inside `(|)` expands the pair across two lines" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("()");
    editor.buffer.cursor = 1;
    try editor.insertNewlineWithIndent();

    var expected: [16]u8 = undefined;
    var length: usize = 0;
    expected[length] = '(';
    length += 1;
    expected[length] = '\n';
    length += 1;
    var i: usize = 0;
    while (i < INDENT_WIDTH) : (i += 1) {
        expected[length] = ' ';
        length += 1;
    }
    const middle_cursor = length;
    expected[length] = '\n';
    length += 1;
    expected[length] = ')';
    length += 1;

    try std.testing.expectEqualStrings(expected[0..length], editor.buffer.slice());
    try std.testing.expectEqual(middle_cursor, editor.buffer.cursor);
}

test "Alt+Enter inside `[|]` also expands" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("[]");
    editor.buffer.cursor = 1;
    try editor.insertNewlineWithIndent();

    try std.testing.expect(std.mem.findScalar(u8, editor.buffer.slice(), tok.LIST_OPEN) == 0);
    try std.testing.expect(std.mem.findScalar(u8, editor.buffer.slice(), tok.LIST_CLOSE) != null);
    try std.testing.expect(editor.buffer.cursor > 1);
    try std.testing.expect(editor.buffer.cursor < editor.buffer.length);
}

test "Alt+Enter outside paired brackets indents structurally, not by copying" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("  foo");
    try editor.insertNewlineWithIndent();
    try std.testing.expectEqualStrings("  foo\n    ", editor.buffer.slice());
}

test "Alt+Enter inside `\"|\"` does NOT expand (strings are single-line)" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("\"\"");
    editor.buffer.cursor = 1;
    try editor.insertNewlineWithIndent();
    try std.testing.expectEqualStrings("\"\n\"", editor.buffer.slice());
}

test "Backspace on indented middle line of expanded pair collapses it" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("()");
    editor.buffer.cursor = 1;
    try editor.insertNewlineWithIndent();
    editor.handleDeleteBackward();
    try std.testing.expectEqualStrings("()", editor.buffer.slice());
    try std.testing.expectEqual(@as(usize, 1), editor.buffer.cursor);
}

test "Backspace collapses expanded pair in the middle of larger content" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("say (");
    try editor.testInsertString(")");
    editor.buffer.cursor = 5;
    try editor.insertNewlineWithIndent();
    editor.handleDeleteBackward();
    try std.testing.expectEqualStrings("say ()", editor.buffer.slice());
    try std.testing.expectEqual(@as(usize, 5), editor.buffer.cursor);
}

test "Backspace collapses a nested (indented) expanded pair" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("()");
    editor.buffer.cursor = 1;
    try editor.insertNewlineWithIndent();
    try editor.testInsertString("()");
    editor.buffer.cursor -= 1;
    try editor.insertNewlineWithIndent();

    editor.handleDeleteBackward();

    var expected: [32]u8 = undefined;
    var length: usize = 0;
    expected[length] = '(';
    length += 1;
    expected[length] = '\n';
    length += 1;
    var i: usize = 0;
    while (i < INDENT_WIDTH) : (i += 1) {
        expected[length] = ' ';
        length += 1;
    }
    const inner_cursor = length + 1;
    expected[length] = '(';
    length += 1;
    expected[length] = ')';
    length += 1;
    expected[length] = '\n';
    length += 1;
    expected[length] = ')';
    length += 1;

    try std.testing.expectEqualStrings(expected[0..length], editor.buffer.slice());
    try std.testing.expectEqual(inner_cursor, editor.buffer.cursor);
}

test "Backspace does NOT collapse if the indented line has content" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("()");
    editor.buffer.cursor = 1;
    try editor.insertNewlineWithIndent();
    try editor.testInsertString("x");
    editor.handleDeleteBackward();
    var expected: [16]u8 = undefined;
    var length: usize = 0;
    expected[length] = '(';
    length += 1;
    expected[length] = '\n';
    length += 1;
    var i: usize = 0;
    while (i < INDENT_WIDTH) : (i += 1) {
        expected[length] = ' ';
        length += 1;
    }
    expected[length] = '\n';
    length += 1;
    expected[length] = ')';
    length += 1;
    try std.testing.expectEqualStrings(expected[0..length], editor.buffer.slice());
}

test "Backspace collapse disabled when bracket_expand is off" {
    var editor = LineEditor.testInit();
    defer editor.deinit();
    editor.bracket_expand = true;

    try editor.testInsertString("()");
    editor.buffer.cursor = 1;
    try editor.insertNewlineWithIndent();
    editor.bracket_expand = false;
    editor.handleDeleteBackward();
    var expected: [16]u8 = undefined;
    var length: usize = 0;
    expected[length] = '(';
    length += 1;
    expected[length] = '\n';
    length += 1;
    var i: usize = 0;
    while (i < INDENT_WIDTH - 1) : (i += 1) {
        expected[length] = ' ';
        length += 1;
    }
    expected[length] = '\n';
    length += 1;
    expected[length] = ')';
    length += 1;
    try std.testing.expectEqualStrings(expected[0..length], editor.buffer.slice());
}

test "Alt+Enter inside `(|)` with bracket_expand disabled still indents" {
    var editor = LineEditor.testInit();
    defer editor.deinit();
    editor.bracket_expand = false;

    try editor.testInsertString("()");
    editor.buffer.cursor = 1;
    try editor.insertNewlineWithIndent();
    try std.testing.expectEqualStrings("(\n    )", editor.buffer.slice());
}

test "Up arrow on row 0 falls through to history" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.history.add("prev cmd");
    try editor.testInsertString("current");
    try editor.handleUpKey();
    try std.testing.expectEqualStrings("prev cmd", editor.buffer.slice());
}

test "Up arrow on row > 0 moves cursor up within buffer" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("abc\ndefgh");
    try editor.handleUpKey();
    try std.testing.expectEqual(@as(usize, 3), editor.buffer.cursor);
}

test "Down arrow on last row falls through to history" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.history.add("first");
    try editor.history.add("second");
    try editor.testInsertString("current");
    try editor.handleUpKey();
    try editor.handleDownKey();
    try std.testing.expectEqualStrings("current", editor.buffer.slice());
}

test "Down arrow on row < last_row moves cursor down within buffer" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("abcde\nfg");
    editor.buffer.cursor = 3;
    try editor.handleDownKey();
    try std.testing.expectEqual(@as(usize, 8), editor.buffer.cursor);
}

test "escape parser: bracketed paste start (ESC [ 200 ~) and end (ESC [ 201 ~)" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('['));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('2'));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('0'));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('0'));
    try expectAction(.paste_start, editor.escape.process('~'));

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('['));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('2'));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('0'));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('1'));
    try expectAction(.paste_end, editor.escape.process('~'));
}

test "bracketed paste: literal newlines, no autopair, no submit" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    _ = try editor.processInput(0x1b);
    _ = try editor.processInput('[');
    _ = try editor.processInput('2');
    _ = try editor.processInput('0');
    _ = try editor.processInput('0');
    _ = try editor.processInput('~');
    try std.testing.expectEqual(PasteState.pasting, editor.paste);

    for ("(foo\nbar)") |byte| {
        const result = editor.processInput(byte);
        try std.testing.expectEqual(LineEditor.InputResult.continue_reading, result);
    }
    try std.testing.expectEqualStrings("(foo\nbar)", editor.buffer.slice());

    _ = try editor.processInput(0x1b);
    _ = try editor.processInput('[');
    _ = try editor.processInput('2');
    _ = try editor.processInput('0');
    _ = try editor.processInput('1');
    _ = try editor.processInput('~');
    try std.testing.expectEqual(PasteState.not_pasting, editor.paste);
}

test "Ctrl+P always navigates history regardless of cursor position" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.history.add("prev");
    try editor.testInsertString("abc\ndef");
    _ = try editor.processInput(0x10);
    try std.testing.expectEqualStrings("prev", editor.buffer.slice());
}

test "escape parser: Alt+Left and Alt+Right (xterm ESC [ 1 ; 3 D/C)" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('['));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('1'));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(';'));
    try std.testing.expectEqual(EscapeMode.csi, editor.escape.mode);
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('3'));
    try expectAction(.move_word_left, editor.escape.process('D'));
    try std.testing.expectEqual(EscapeMode.ground, editor.escape.mode);

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('['));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('1'));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(';'));
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('3'));
    try expectAction(.move_word_right, editor.escape.process('C'));
    try std.testing.expectEqual(EscapeMode.ground, editor.escape.mode);
}

test "escape parser: incomplete escape resets on non-bracket" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process(0x1b));
    try std.testing.expectEqual(EscapeMode.escape, editor.escape.mode);
    try std.testing.expectEqual(escape_mod.Step.consumed, editor.escape.process('x'));
    try std.testing.expectEqual(EscapeMode.ground, editor.escape.mode);
}

test "escape parser: ground state passes ordinary bytes through" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try std.testing.expectEqual(EscapeStep.not_escape, editor.escape.process('a'));
    try std.testing.expectEqual(EscapeMode.ground, editor.escape.mode);
}

test "processInput: unknown CSI terminator does not leak into the line" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    _ = try editor.processInput(0x1b);
    _ = try editor.processInput('[');
    _ = try editor.processInput('Z');

    try std.testing.expectEqualStrings("", editor.getLineSlice());
    try std.testing.expectEqual(EscapeMode.ground, editor.escape.mode);
}

test "processInput: printable characters" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try std.testing.expectEqual(LineEditor.InputResult.continue_reading, editor.processInput('a'));
    try std.testing.expectEqualStrings("a", editor.getLineSlice());

    try std.testing.expectEqual(LineEditor.InputResult.continue_reading, editor.processInput('b'));
    try std.testing.expectEqualStrings("ab", editor.getLineSlice());
}

test "processInput: submit on enter" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("hello");
    try std.testing.expectEqual(LineEditor.InputResult.submit_line, editor.processInput('\r'));
}

test "processInput: ctrl+c cancels line" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("hello");
    try std.testing.expectEqual(LineEditor.InputResult.cancel_line, editor.processInput(0x03));
}

test "processInput: ctrl+d on empty sends eof" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try std.testing.expectEqual(LineEditor.InputResult.eof_signal, editor.processInput(0x04));
}

test "processInput: backspace deletes backward" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    try editor.testInsertString("abc");
    try std.testing.expectEqual(LineEditor.InputResult.continue_reading, editor.processInput(0x7f));
    try std.testing.expectEqualStrings("ab", editor.getLineSlice());
}

test "OpenTracker: an open bracket or string keeps the command open" {
    const cases = [_]struct { command: []const u8, open: bool }{
        .{ .command = "+ 1 2", .open = false },
        .{ .command = "+ 1 (* 2", .open = true },
        .{ .command = "length [1 [2", .open = true },
        .{ .command = "proc {say 1}", .open = false },
        .{ .command = "length \"two", .open = true },
        .{ .command = "length \"a(\"", .open = false },
        .{ .command = "say 1 ## (", .open = false },
        .{ .command = ")", .open = false },
        .{ .command = ") (", .open = false },
    };

    for (cases) |case| {
        var tracker = OpenTracker.init();
        try std.testing.expectEqual(case.open, tracker.isOpen(case.command));
    }
}

test "OpenTracker: resumes where it stopped, or at the quote of an open string" {
    var tracker = OpenTracker.init();
    try std.testing.expect(tracker.isOpen("+ 1 (* 2"));
    try std.testing.expectEqual(@as(usize, 8), tracker.resume_at);
    try std.testing.expect(!tracker.isOpen("+ 1 (* 2\n 3)"));

    var string_tracker = OpenTracker.init();
    try std.testing.expect(string_tracker.isOpen("(length \"two"));
    try std.testing.expectEqual(@as(usize, 7), string_tracker.resume_at);
    try std.testing.expect(!string_tracker.isOpen("(length \"two\nlines\")"));
}

const TestBytes = struct {
    remaining: []const u8,

    fn init(text: []const u8) TestBytes {
        return .{ .remaining = text };
    }

    fn readByte(self: *TestBytes) error{}!?u8 {
        if (self.remaining.len == 0) return null;
        const byte = self.remaining[0];
        self.remaining = self.remaining[1..];
        return byte;
    }
};

fn expectPipedLine(editor: *LineEditor, bytes: *TestBytes, expected: []const u8) !void {
    switch (try editor.readPipedCommand(bytes)) {
        .line => |line| try std.testing.expectEqualStrings(expected, line.text),
        .too_long, .eof => return error.TestUnexpectedResult,
    }
}

test "piped input: lines are joined until every bracket and string closes" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    var bytes = TestBytes.init("+ 1 (* 2\n 3)\nlength [1\n  [2\n   3]]\nlength \"two\nlines\"\n)\nsay 4\n");
    try expectPipedLine(&editor, &bytes, "+ 1 (* 2\n 3)");
    try expectPipedLine(&editor, &bytes, "length [1\n  [2\n   3]]");
    try expectPipedLine(&editor, &bytes, "length \"two\nlines\"");
    try expectPipedLine(&editor, &bytes, ")");
    try expectPipedLine(&editor, &bytes, "say 4");
    try std.testing.expect(try editor.readPipedCommand(&bytes) == .eof);
}

test "piped input: a line past the old 4096-byte cut stays one command" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    const line = try std.testing.allocator.alloc(u8, 5000);
    defer std.testing.allocator.free(line);
    @memset(line, 'x');

    const text = try std.mem.concat(std.testing.allocator, u8, &.{ line, "\n" });
    defer std.testing.allocator.free(text);

    var bytes = TestBytes.init(text);
    try expectPipedLine(&editor, &bytes, line);
}

test "piped input: input that ends with something still open is returned for the parser to report" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    var bytes = TestBytes.init("+ 1 (* 2\n");
    try expectPipedLine(&editor, &bytes, "+ 1 (* 2\n");
    try std.testing.expect(try editor.readPipedCommand(&bytes) == .eof);
}

test "piped input: a command over the limit is skipped and named by its first line" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    const too_long = try std.testing.allocator.alloc(u8, PIPED_COMMAND_MAX_LENGTH + 5);
    defer std.testing.allocator.free(too_long);
    @memset(too_long, 'x');

    const text = try std.mem.concat(std.testing.allocator, u8, &.{ "say 1\n", too_long, "\nsay 2\n" });
    defer std.testing.allocator.free(text);

    var bytes = TestBytes.init(text);
    try expectPipedLine(&editor, &bytes, "say 1");
    switch (try editor.readPipedCommand(&bytes)) {
        .too_long => |first_line| try std.testing.expectEqual(@as(usize, 2), first_line),
        .line, .eof => return error.TestUnexpectedResult,
    }
    try expectPipedLine(&editor, &bytes, "say 2");
}

test "recordInHistory: a line history can't copy rings the bell, once" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    const before_success = LineEditor.test_discarding.fullCount();
    try editor.recordInHistory("say 1");
    try std.testing.expectEqual(before_success, LineEditor.test_discarding.fullCount());
    try std.testing.expectEqual(@as(usize, 1), editor.history.count);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    editor.history.allocator = failing.allocator();

    const before_failure = LineEditor.test_discarding.fullCount();
    try editor.recordInHistory("say 2");
    try std.testing.expectEqual(before_failure + 1, LineEditor.test_discarding.fullCount());
    try std.testing.expectEqual(@as(usize, 1), editor.history.count);

    editor.history.allocator = std.testing.allocator;
}

fn bellsIn(output: []const u8) usize {
    return std.mem.count(u8, output, &TERMINAL_BELL);
}

test "a key whose edit can't be made rings the bell once and changes nothing" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var editor = LineEditor.testInit();
    defer editor.deinit();
    editor.renderer = Renderer.init(&output.writer);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    editor.buffer.allocator = failing.allocator();

    _ = try editor.processInput('a');
    try std.testing.expectEqual(@as(usize, 1), bellsIn(output.written()));
    _ = try editor.processInput(0x09);
    try std.testing.expectEqual(@as(usize, 2), bellsIn(output.written()));
    try std.testing.expectEqualStrings("", editor.buffer.slice());

    editor.buffer.allocator = std.testing.allocator;
}

test "a paste that runs out of room rings once, drops the rest, and typing rings again" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var editor = LineEditor.testInit();
    defer editor.deinit();
    editor.renderer = Renderer.init(&output.writer);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    editor.buffer.allocator = failing.allocator();

    for ("\x1b[200~") |byte| _ = try editor.processInput(byte);
    for (0..300) |_| _ = try editor.processInput('p');
    try std.testing.expectEqual(PasteState.pasting_but_full, editor.paste);
    for ("\x1b[201~") |byte| _ = try editor.processInput(byte);

    try std.testing.expectEqual(PasteState.not_pasting, editor.paste);
    try std.testing.expectEqual(@as(usize, 256), editor.buffer.length);
    try std.testing.expectEqual(@as(usize, 1), bellsIn(output.written()));

    _ = try editor.processInput('t');
    try std.testing.expectEqual(@as(usize, 2), bellsIn(output.written()));

    editor.buffer.allocator = std.testing.allocator;
}

test "Up keeps the typed line and rings the bell when history can't save it" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var editor = LineEditor.testInit();
    defer editor.deinit();
    editor.renderer = Renderer.init(&output.writer);

    try editor.history.add("old command");
    try editor.testInsertString("typed");

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    editor.history.allocator = failing.allocator();

    for ("\x1b[A") |byte| _ = try editor.processInput(byte);
    try std.testing.expectEqualStrings("typed", editor.buffer.slice());
    try std.testing.expect(editor.history.browse_index == null);
    try std.testing.expectEqual(@as(usize, 1), bellsIn(output.written()));

    editor.history.allocator = std.testing.allocator;
}

test "piped input: each command says which input line it starts on" {
    var editor = LineEditor.testInit();
    defer editor.deinit();

    var bytes = TestBytes.init("say 1\n+ 1 (* 2\n 3)\nsay 4\n");
    const expected = [_]usize{ 1, 2, 4 };
    for (expected) |first_line| {
        switch (try editor.readPipedCommand(&bytes)) {
            .line => |line| try std.testing.expectEqual(@as(?usize, first_line), line.first_line),
            .too_long, .eof => return error.TestUnexpectedResult,
        }
    }
}

const FailingBytes = struct {
    fn init() FailingBytes {
        return .{};
    }

    fn readByte(_: *FailingBytes) error{InputOutput}!?u8 {
        return error.InputOutput;
    }
};

test "a failed read of piped input is returned, not taken for the end of input" {
    var output = std.Io.Writer.Discarding.init(&.{});
    var editor = LineEditor.init(std.testing.allocator, &output.writer);
    defer editor.deinit();

    var bytes = FailingBytes.init();
    try std.testing.expectError(error.InputOutput, editor.readPipedCommand(&bytes));
}

test "a key whose redraw can't be written returns WriteFailed instead of ringing the bell" {
    var dead_output = std.Io.Writer.fixed(&.{});
    var editor = LineEditor.init(std.testing.allocator, &dead_output);
    defer editor.deinit();

    try std.testing.expectError(error.WriteFailed, editor.processInput('a'));
}

test "a key whose own redraw fails inside its handling (Ctrl+L) returns WriteFailed" {
    var dead_output = std.Io.Writer.fixed(&.{});
    var editor = LineEditor.init(std.testing.allocator, &dead_output);
    defer editor.deinit();

    try std.testing.expectError(error.WriteFailed, editor.processInput(0x0c));
}
