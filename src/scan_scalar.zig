// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Scalars of the scanner: plain, quoted and block scalars (YAML 1.2.2,
//! chapters 7.3 and 8.1). Each function reads one scalar at the current
//! position and returns its token.

const std = @import("std");
const chars = @import("chars.zig");
const scanner = @import("scanner.zig");

const Scanner = scanner.Scanner;
const ScanError = scanner.ScanError;
const Token = scanner.Token;
const Text = std.ArrayList(u8);

/// A token that starts at the current position; `finish` completes it.
fn startToken(s: *const Scanner, style: scanner.ScalarStyle) Token {
    return .{
        .type = .scalar,
        .style = style,
        .start_line = s.line,
        .start_col = s.column(),
        .start_offset = @intCast(s.pos),
        .end_offset = @intCast(s.pos),
    };
}

fn finish(s: *Scanner, token: Token, value: []const u8) ScanError!Token {
    s.limit_checker.checkScalarSize(value.len) catch |err| return s.fail(err, "scalar is too long");
    var result = token;
    result.value = value;
    result.end_offset = @intCast(s.pos);
    return result;
}

/// Append what line folding makes of `breaks` line breaks: a space for one, and
/// a line feed for each empty line otherwise.
fn appendFolded(s: *Scanner, text: *Text, breaks: usize) ScanError!void {
    if (breaks == 1) {
        try text.append(s.allocator, ' ');
    } else {
        try text.appendNTimes(s.allocator, '\n', breaks - 1);
    }
}

// ============================================================================
// Plain scalars
// ============================================================================

/// The scalar can refer to the input, which outlives the scanner.
pub fn scanPlain(s: *Scanner) ScanError!Token {
    const token = startToken(s, .plain);
    const in_flow = s.inFlow();

    const start = s.pos;
    s.pos = chars.plainTextEnd(s.input, start, in_flow);
    const first_line = s.input[start..s.pos];
    var breaks = skipToContinuation(s, in_flow);
    if (breaks == 0) return finish(s, token, first_line);

    var text: Text = .empty;
    errdefer text.deinit(s.allocator);
    try text.appendSlice(s.allocator, first_line);
    while (breaks > 0) : (breaks = skipToContinuation(s, in_flow)) {
        try appendFolded(s, &text, breaks);
        const line = s.pos;
        s.pos = chars.plainTextEnd(s.input, line, in_flow);
        try text.appendSlice(s.allocator, s.input[line..s.pos]);
    }
    return finish(s, token, try s.own(try text.toOwnedSlice(s.allocator)));
}

/// Move to the next line of a plain scalar. Returns the number of line breaks
/// before it, or 0 without moving if the scalar ends here.
fn skipToContinuation(s: *Scanner, in_flow: bool) usize {
    const pos = s.pos;
    const line = s.line;
    const line_start = s.line_start;

    var breaks: usize = 0;
    s.skipBlanks();
    while (!s.atEnd() and chars.isBreak(s.input[s.pos])) {
        s.skipBreak();
        breaks += 1;
        const spaces = s.skipSpaces();
        s.skipBlanks();
        if (s.atEnd() or chars.isBreak(s.input[s.pos])) continue;
        if (spaces >= s.minIndent() and continuesPlain(s, in_flow)) return breaks;
        break;
    }
    s.pos = pos;
    s.line = line;
    s.line_start = line_start;
    return 0;
}

/// Whether the text at the current position, the first on its line, belongs to
/// the plain scalar before it.
fn continuesPlain(s: *const Scanner, in_flow: bool) bool {
    const c = s.input[s.pos];
    if (c == '#') return false;
    if (s.pos == s.line_start and chars.isDocumentMarkerAt(s.input, s.pos)) return false;
    if (in_flow and chars.isFlowIndicator(c)) return false;
    // A value indicator ends the scalar.
    return chars.plainTextEnd(s.input, s.pos, in_flow) > s.pos;
}

// ============================================================================
// Quoted scalars
// ============================================================================

pub fn scanQuoted(s: *Scanner) ScanError!Token {
    const quote = s.input[s.pos];
    const double = quote == '"';
    const context = if (double) "in double-quoted string" else "in single-quoted string";
    const token = startToken(s, if (double) .double_quoted else .single_quoted);
    s.recordError(context);
    s.pos += 1;

    var text: Text = .empty;
    errdefer text.deinit(s.allocator);
    while (!s.atEnd()) {
        const start = s.pos;
        const c = s.input[start];
        if (c == quote) {
            s.pos += 1;
            if (double or s.atEnd() or s.input[s.pos] != quote) {
                return finish(s, token, try s.own(try text.toOwnedSlice(s.allocator)));
            }
            try text.append(s.allocator, quote);
            s.pos += 1;
        } else if (c == '\\' and double) {
            try scanEscape(s, &text, context);
        } else if (chars.isBlankOrBreak(c)) {
            s.skipBlanks();
            if (s.atEnd()) break;
            if (chars.isBreak(s.input[s.pos])) {
                // White space around a line break is not part of the scalar.
                try appendFolded(s, &text, try skipQuotedBreaks(s, quote, context));
            } else {
                try text.appendSlice(s.allocator, s.input[start..s.pos]);
            }
        } else {
            while (!s.atEnd() and !endsQuotedRun(s.input[s.pos], quote)) s.pos += 1;
            try text.appendSlice(s.allocator, s.input[start..s.pos]);
        }
    }
    return error.UnterminatedString;
}

fn endsQuotedRun(c: u8, quote: u8) bool {
    return c == quote or (c == '\\' and quote == '"') or chars.isBlankOrBreak(c);
}

/// Move over a line break, the empty lines after it and the white space before
/// the next text. Returns the number of line breaks.
fn skipQuotedBreaks(s: *Scanner, quote: u8, context: []const u8) ScanError!usize {
    var breaks: usize = 0;
    while (true) {
        s.skipBreak();
        breaks += 1;
        if (chars.isDocumentMarkerAt(s.input, s.pos)) return s.fail(error.UnexpectedCharacter, context);
        const spaces = s.skipSpaces();
        const blanks_start = s.pos;
        s.skipBlanks();
        if (s.atEnd()) return breaks;
        const c = s.input[s.pos];
        if (chars.isBreak(c)) continue;
        // The closing quote cannot be mistaken for block structure.
        if (spaces < s.minIndent() and c != quote) {
            return s.fail(if (s.pos > blanks_start) error.TabInIndentation else error.UnexpectedCharacter, context);
        }
        return breaks;
    }
}

fn scanEscape(s: *Scanner, text: *Text, context: []const u8) ScanError!void {
    const start = s.pos;
    s.pos += 1;
    if (s.atEnd()) return error.UnterminatedString;
    const plain: []const u8 = switch (s.input[s.pos]) {
        '0' => "\x00",
        'a' => "\x07",
        'b' => "\x08",
        't', '\t' => "\t",
        'n' => "\n",
        'v' => "\x0B",
        'f' => "\x0C",
        'r' => "\r",
        'e' => "\x1B",
        ' ' => " ",
        '"' => "\"",
        '/' => "/",
        '\\' => "\\",
        'N' => "\u{85}",
        '_' => "\u{A0}",
        'L' => "\u{2028}",
        'P' => "\u{2029}",
        'x' => return appendCodePoint(s, text, 2, start, context),
        'u' => return appendCodePoint(s, text, 4, start, context),
        'U' => return appendCodePoint(s, text, 8, start, context),
        '\n', '\r' => {
            // The break itself vanishes; the empty lines after it do not.
            const breaks = try skipQuotedBreaks(s, '"', context);
            return text.appendNTimes(s.allocator, '\n', breaks - 1);
        },
        else => {
            s.pos = start;
            return s.fail(error.InvalidEscapeSequence, context);
        },
    };
    try text.appendSlice(s.allocator, plain);
    s.pos += 1;
}

/// Append the character of the escape at `start`, whose `digits` hexadecimal
/// digits follow the current position.
fn appendCodePoint(s: *Scanner, text: *Text, digits: usize, start: usize, context: []const u8) ScanError!void {
    const code_point = hexDigits(s.input, s.pos + 1, digits) orelse {
        s.pos = start;
        return s.fail(error.InvalidEscapeSequence, context);
    };
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(code_point, &buf) catch {
        s.pos = start;
        return s.fail(error.InvalidEscapeSequence, context);
    };
    try text.appendSlice(s.allocator, buf[0..len]);
    s.pos += 1 + digits;
}

fn hexDigits(input: []const u8, start: usize, digits: usize) ?u21 {
    if (input.len - start < digits) return null;
    var value: u32 = 0;
    for (input[start..][0..digits]) |c| {
        value = value << 4 | (std.fmt.charToDigit(c, 16) catch return null);
    }
    return std.math.cast(u21, value);
}

// ============================================================================
// Block scalars
// ============================================================================

const BlockHeader = struct { chomping: scanner.Chomping = .clip, indent: ?usize = null };

pub fn scanBlock(s: *Scanner) ScanError!Token {
    const literal = s.input[s.pos] == '|';
    const context = if (literal) "in literal block scalar" else "in folded block scalar";
    var token = startToken(s, if (literal) .literal else .folded);
    s.recordError(context);

    const header = try scanBlockHeader(s, context);
    token.chomping = header.chomping;
    // An indicator counts from the indentation of the parent node (YAML 1.2.2,
    // 8.1.1.1), which is 0 for a root scalar. In `- a: |2` the parent is the
    // mapping, not the line.
    const parent: usize = @intCast(@max(0, s.indent));
    const indent = if (header.indent) |n| parent + n else try detectBlockIndent(s, context);

    var text: Text = .empty;
    errdefer text.deinit(s.allocator);
    // The line break after the last line of text, and the empty lines after it.
    var last_break = false;
    var breaks: usize = 0;
    var last_starts_blank = false;
    while (!s.atEnd()) {
        const pos = s.pos;
        while (s.pos - pos < indent and !s.atEnd() and s.input[s.pos] == ' ') s.pos += 1;
        if (s.atEnd()) {
            // A last line of white space is an empty line also without a break.
            breaks += 1;
            break;
        }
        const c = s.input[s.pos];
        if (chars.isBreak(c)) {
            s.skipBreak();
            breaks += 1;
            continue;
        }
        if (s.pos - pos < indent or (indent == 0 and chars.isDocumentMarkerAt(s.input, pos))) {
            s.pos = pos;
            break;
        }

        // Breaks next to a line that starts with white space are not folded.
        const starts_blank = chars.isBlank(c);
        if (last_break and (literal or last_starts_blank or starts_blank)) {
            try text.append(s.allocator, '\n');
        } else if (last_break and breaks == 0) {
            try text.append(s.allocator, ' ');
        }
        try text.appendNTimes(s.allocator, '\n', breaks);
        breaks = 0;
        last_starts_blank = starts_blank;

        const line = s.pos;
        s.skipBlanks();
        // A last line of white space ends like one with a break; the end of the
        // input after other text is no break.
        last_break = s.atEnd();
        while (!s.atEnd() and !chars.isBreak(s.input[s.pos])) s.pos += 1;
        try text.appendSlice(s.allocator, s.input[line..s.pos]);
        if (s.atEnd()) break;
        last_break = true;
        s.skipBreak();
    }
    if (last_break and header.chomping != .strip) try text.append(s.allocator, '\n');
    if (header.chomping == .keep) try text.appendNTimes(s.allocator, '\n', breaks);
    return finish(s, token, try s.own(try text.toOwnedSlice(s.allocator)));
}

/// Read `|` or `>`, its indicators and the rest of the line.
fn scanBlockHeader(s: *Scanner, context: []const u8) ScanError!BlockHeader {
    var header: BlockHeader = .{};
    s.pos += 1;
    while (!s.atEnd()) : (s.pos += 1) {
        const c = s.input[s.pos];
        if (c >= '1' and c <= '9' and header.indent == null) {
            header.indent = c - '0';
        } else if ((c == '-' or c == '+') and header.chomping == .clip) {
            header.chomping = if (c == '-') .strip else .keep;
        } else break;
    }
    const indicators_end = s.pos;
    s.skipBlanks();
    if (!s.atEnd() and s.input[s.pos] == '#' and s.pos > indicators_end) {
        while (!s.atEnd() and !chars.isBreak(s.input[s.pos])) s.pos += 1;
    }
    if (s.atEnd()) return header;
    if (!chars.isBreak(s.input[s.pos])) return s.fail(error.InvalidBlockScalarHeader, context);
    s.skipBreak();
    return header;
}

/// The indentation of a block scalar without an indentation indicator: that of
/// its first line that is not empty, if this line belongs to the scalar at all.
fn detectBlockIndent(s: *Scanner, context: []const u8) ScanError!usize {
    const min = s.minIndent();
    var pos = s.pos;
    var longest_empty: usize = 0;
    while (pos < s.input.len) {
        const start = pos;
        while (pos < s.input.len and s.input[pos] == ' ') pos += 1;
        const spaces = pos - start;
        if (pos == s.input.len or chars.isBreak(s.input[pos])) {
            longest_empty = @max(longest_empty, spaces);
            pos += 1;
            continue;
        }
        if (spaces < min) {
            if (s.input[pos] == '\t') return s.fail(error.TabInIndentation, context);
            break;
        }
        // Empty lines before the text cannot have more spaces than it.
        if (longest_empty > spaces) return s.fail(error.UnexpectedCharacter, context);
        return spaces;
    }
    return @max(min, longest_empty);
}
