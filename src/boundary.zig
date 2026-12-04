//! Finds where an embedded lish expression ends.
//!
//! Hosts that splice lish into their own syntax need the same answer: given the
//! text right after an opening delimiter, where is the terminator that closes
//! it, skipping any terminator that sits inside a string, a comment, or a
//! nested bracket pair? folio's `{...}` regions and the macro grammar's
//! `| body ;` bodies both ask this. This is the single place that answers it.
//!
//! It mirrors `lexer.zig`'s string and comment rules exactly; the corpus in
//! `src/scanner_corpus/` pins the two together so they can't drift.
//!
//! Streaming embedders (tree-sitter external scanners) can't call this; they
//! receive input one codepoint at a time and have no buffer to pass. They keep
//! their own scan, held to the same corpus.

const std = @import("std");
const tok = @import("token.zig");

/// Offset of `terminator` past the opener, or null if unterminated, skipping strings and `##` comments; a non-null `open` tracks nesting (folio's `{`/`}`), a null one takes the first `terminator` (macro `;`).
pub fn findExpressionBoundary(source: []const u8, open: ?u8, terminator: u8) ?usize {
    var index: usize = 0;
    var depth: usize = 0;
    while (index < source.len) {
        const character = source[index];

        if (character == tok.QUOTE_DOUBLE or character == tok.QUOTE_SINGLE) {
            index = skipString(source, index);
            continue;
        }
        if (character == tok.COMMENT and index + 1 < source.len and source[index + 1] == tok.COMMENT) {
            index = skipComment(source, index);
            continue;
        }
        if (character == terminator) {
            if (depth == 0) return index;
            depth -= 1;
        } else if (character == open) {
            depth += 1;
        }
        index += 1;
    }
    return null;
}

fn skipString(source: []const u8, quote_index: usize) usize {
    const quote = source[quote_index];
    var index = quote_index + 1;
    while (index < source.len) {
        const character = source[index];
        if (character == tok.BACKSLASH) {
            index += if (index + 1 < source.len) 2 else 1;
            continue;
        }
        if (character == quote) return index + 1;
        index += 1;
    }
    return index;
}

fn skipComment(source: []const u8, open_index: usize) usize {
    var index = open_index + 2;
    while (index < source.len) {
        const character = source[index];
        if (character == tok.NEWLINE or character == tok.CARRIAGE_RETURN) return index;
        if (character == tok.COMMENT and index + 1 < source.len and source[index + 1] == tok.COMMENT) {
            return index + 2;
        }
        index += 1;
    }
    return index;
}
