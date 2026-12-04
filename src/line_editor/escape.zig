const std = @import("std");

/// What a recognised escape sequence asks for; LineEditor maps each to a method.
pub const Action = enum {
    move_up,
    move_down,
    move_right,
    move_left,
    move_word_right,
    move_word_left,
    home,
    end,
    delete_forward,
    /// Alt+Enter: insert a newline at cursor (with current-line indent preserved).
    insert_newline,
    /// Shift+Tab (ESC[Z): remove up to `INDENT_WIDTH` leading spaces from the current line.
    dedent,
    /// ESC[200~: terminal begins bracketed paste; subsequent bytes are literal.
    paste_start,
    /// ESC[201~: terminal ends bracketed paste; resume normal input handling.
    paste_end,
};

/// What one byte did: `not_escape` (not part of a sequence; the caller handles it), `consumed` (mid-sequence) or `action` (it completed one).
pub const Step = union(enum) {
    not_escape,
    consumed,
    action: Action,
};

/// Every pattern starts with ESC (0x1b).
const Sequence = struct {
    pattern: []const u8,
    action: Action,
};

/// Order doesn't matter: the parser tracks every viable candidate as bytes arrive.
const SEQUENCES = [_]Sequence{
    // CSI cursor / function keys
    .{ .pattern = "\x1b[A", .action = .move_up },
    .{ .pattern = "\x1b[B", .action = .move_down },
    .{ .pattern = "\x1b[C", .action = .move_right },
    .{ .pattern = "\x1b[D", .action = .move_left },
    .{ .pattern = "\x1b[H", .action = .home },
    .{ .pattern = "\x1b[F", .action = .end },
    .{ .pattern = "\x1b[Z", .action = .dedent },
    .{ .pattern = "\x1b[3~", .action = .delete_forward },
    .{ .pattern = "\x1b[200~", .action = .paste_start },
    .{ .pattern = "\x1b[201~", .action = .paste_end },

    // xterm-style Alt+Arrow
    .{ .pattern = "\x1b[1;3C", .action = .move_word_right },
    .{ .pattern = "\x1b[1;3D", .action = .move_word_left },

    // ESC + single letter (readline/emacs Alt+X form)
    .{ .pattern = "\x1bb", .action = .move_word_left },
    .{ .pattern = "\x1bf", .action = .move_word_right },
    .{ .pattern = "\x1b\r", .action = .insert_newline },
    .{ .pattern = "\x1b\n", .action = .insert_newline },
};

/// `(sequence index << 16) | bytes matched so far`, so candidates need no heap.
const Candidate = u32;

fn packCandidate(index: usize, position: usize) Candidate {
    return @intCast((index << 16) | position);
}

fn candidateIndex(candidate: Candidate) usize {
    return candidate >> 16;
}

fn candidatePosition(candidate: Candidate) usize {
    return candidate & 0xFFFF;
}

pub const Mode = enum {
    /// Not in an escape sequence.
    ground,
    /// Saw ESC; awaiting next byte to decide single-letter form or CSI.
    escape,
    /// Saw ESC [; consuming parameter bytes and waiting for CSI final byte.
    csi,
};

/// Fed one byte at a time; an unknown CSI sequence is consumed up to its final byte (0x40..0x7E), per ECMA-48.
pub const Parser = struct {
    mode: Mode = .ground,
    candidates: [SEQUENCES.len]Candidate = undefined,
    candidate_count: usize = 0,

    pub fn process(self: *Parser, byte: u8) Step {
        switch (self.mode) {
            .ground => {
                if (byte != 0x1b) return .not_escape;
                self.mode = .escape;
                self.seedCandidates();
                return .consumed;
            },
            .escape => {
                if (self.advance(byte)) |action| {
                    self.reset();
                    return .{ .action = action };
                }
                if (byte == '[') {
                    self.mode = .csi;
                    return .consumed;
                }
                self.reset();
                return .consumed;
            },
            .csi => {
                if (self.advance(byte)) |action| {
                    self.reset();
                    return .{ .action = action };
                }
                if (byte >= 0x40 and byte <= 0x7E) {
                    self.reset();
                }
                return .consumed;
            },
        }
    }

    pub fn reset(self: *Parser) void {
        self.mode = .ground;
        self.candidate_count = 0;
    }

    fn seedCandidates(self: *Parser) void {
        self.candidate_count = 0;
        for (SEQUENCES, 0..) |sequence, index| {
            if (sequence.pattern.len > 1) {
                self.candidates[self.candidate_count] = packCandidate(index, 1);
                self.candidate_count += 1;
            }
        }
    }

    fn advance(self: *Parser, byte: u8) ?Action {
        var write_index: usize = 0;
        var i: usize = 0;
        while (i < self.candidate_count) : (i += 1) {
            const candidate = self.candidates[i];
            const index = candidateIndex(candidate);
            const position = candidatePosition(candidate);
            const sequence = SEQUENCES[index];
            if (position < sequence.pattern.len and sequence.pattern[position] == byte) {
                if (position + 1 == sequence.pattern.len) {
                    return sequence.action;
                }
                self.candidates[write_index] = packCandidate(index, position + 1);
                write_index += 1;
            }
        }
        self.candidate_count = write_index;
        return null;
    }
};

fn expectAction(expected: Action, step: Step) !void {
    try std.testing.expect(step == .action);
    try std.testing.expectEqual(expected, step.action);
}

test "parser: not_escape on ordinary byte" {
    var parser = Parser{};
    try std.testing.expectEqual(Step.not_escape, parser.process('a'));
    try std.testing.expectEqual(Mode.ground, parser.mode);
}

test "parser: arrow keys" {
    var parser = Parser{};
    try std.testing.expectEqual(Step.consumed, parser.process(0x1b));
    try std.testing.expectEqual(Mode.escape, parser.mode);
    try std.testing.expectEqual(Step.consumed, parser.process('['));
    try std.testing.expectEqual(Mode.csi, parser.mode);
    try expectAction(.move_up, parser.process('A'));
    try std.testing.expectEqual(Mode.ground, parser.mode);
}

test "parser: home / end" {
    var parser = Parser{};
    _ = parser.process(0x1b);
    _ = parser.process('[');
    try expectAction(.home, parser.process('H'));

    _ = parser.process(0x1b);
    _ = parser.process('[');
    try expectAction(.end, parser.process('F'));
}

test "parser: delete key (ESC [ 3 ~)" {
    var parser = Parser{};
    _ = parser.process(0x1b);
    _ = parser.process('[');
    _ = parser.process('3');
    try std.testing.expectEqual(Mode.csi, parser.mode);
    try expectAction(.delete_forward, parser.process('~'));
}

test "parser: bracketed paste markers" {
    var parser = Parser{};
    _ = parser.process(0x1b);
    _ = parser.process('[');
    _ = parser.process('2');
    _ = parser.process('0');
    _ = parser.process('0');
    try expectAction(.paste_start, parser.process('~'));

    _ = parser.process(0x1b);
    _ = parser.process('[');
    _ = parser.process('2');
    _ = parser.process('0');
    _ = parser.process('1');
    try expectAction(.paste_end, parser.process('~'));
}

test "parser: ESC b / ESC f (readline Alt+arrow)" {
    var parser = Parser{};
    _ = parser.process(0x1b);
    try expectAction(.move_word_left, parser.process('b'));

    _ = parser.process(0x1b);
    try expectAction(.move_word_right, parser.process('f'));
}

test "parser: ESC \\r / ESC \\n (Alt+Enter)" {
    var parser = Parser{};
    _ = parser.process(0x1b);
    try expectAction(.insert_newline, parser.process('\r'));

    _ = parser.process(0x1b);
    try expectAction(.insert_newline, parser.process('\n'));
}

test "parser: xterm Alt+arrow (ESC [ 1 ; 3 C/D)" {
    var parser = Parser{};
    for ("\x1b[1;3C") |byte| {
        const step = parser.process(byte);
        if (byte == 'C') try expectAction(.move_word_right, step);
    }

    for ("\x1b[1;3D") |byte| {
        const step = parser.process(byte);
        if (byte == 'D') try expectAction(.move_word_left, step);
    }
}

test "parser: Shift+Tab (ESC [ Z)" {
    var parser = Parser{};
    _ = parser.process(0x1b);
    _ = parser.process('[');
    try expectAction(.dedent, parser.process('Z'));
}

test "parser: unknown CSI sequence consumed up to final byte" {
    var parser = Parser{};
    _ = parser.process(0x1b);
    _ = parser.process('[');
    try std.testing.expectEqual(Step.consumed, parser.process('5'));
    try std.testing.expectEqual(Step.consumed, parser.process('~'));
    try std.testing.expectEqual(Mode.ground, parser.mode);
}

test "parser: incomplete escape resets on non-matching ESC X" {
    var parser = Parser{};
    try std.testing.expectEqual(Step.consumed, parser.process(0x1b));
    try std.testing.expectEqual(Mode.escape, parser.mode);
    try std.testing.expectEqual(Step.consumed, parser.process('x'));
    try std.testing.expectEqual(Mode.ground, parser.mode);
}
