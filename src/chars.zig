// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Character classes of YAML 1.2.2, shared by the scanner and the compile-time
//! parser.

const std = @import("std");

pub const byte_order_mark = "\xEF\xBB\xBF";

/// The most characters of a key without `?`.
pub const max_key_chars = 1024;

/// White space inside of a line (s-white).
pub fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

pub fn isBreak(c: u8) bool {
    return c == '\n' or c == '\r';
}

pub fn isBlankOrBreak(c: u8) bool {
    return isBlank(c) or isBreak(c);
}

/// Indicators that end a plain scalar, an anchor or a tag in a flow collection.
pub fn isFlowIndicator(c: u8) bool {
    return switch (c) {
        ',', '[', ']', '{', '}' => true,
        else => false,
    };
}

/// Characters of the name in a tag handle `!name!` (ns-word-char).
pub fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-';
}

/// Characters of a verbatim tag or a tag prefix (ns-uri-char), without the
/// escapes that start with `%`.
pub fn isUriChar(c: u8) bool {
    return isWordChar(c) or switch (c) {
        '#', ';', '/', '?', ':', '@', '&', '=', '+', '$', ',', '_', '.', '!', '~', '*', '\'', '(', ')', '[', ']' => true,
        else => false,
    };
}

/// Characters of a tag after its handle (ns-tag-char), without the escapes.
pub fn isTagChar(c: u8) bool {
    return isUriChar(c) and c != '!' and !isFlowIndicator(c);
}

/// The end of the characters in `class`, and escapes `%xx`, from `start` on.
pub fn uriEnd(input: []const u8, start: usize, class: *const fn (u8) bool) usize {
    var pos = start;
    while (pos < input.len) {
        if (input[pos] == '%') {
            if (hexDigits(input, pos + 1, 2) == null) break;
            pos += 3;
        } else {
            if (!class(input[pos])) break;
            pos += 1;
        }
    }
    return pos;
}

/// Whether white space, a line break or the end of the input is at `pos`.
pub fn endsWordAt(input: []const u8, pos: usize) bool {
    return pos >= input.len or isBlankOrBreak(input[pos]);
}

/// Whether the document marker `---` or `...` is at `pos`, which has to be the
/// start of a line.
pub fn isDocumentMarkerAt(input: []const u8, pos: usize) bool {
    if (input.len - pos < 3) return false;
    const c = input[pos];
    if (c != '-' and c != '.') return false;
    return input[pos + 1] == c and input[pos + 2] == c and endsWordAt(input, pos + 3);
}

/// Whether a plain scalar can start at `pos` (ns-plain-first).
pub fn canStartPlain(input: []const u8, pos: usize, in_flow: bool) bool {
    return switch (input[pos]) {
        ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`' => false,
        '-', '?', ':' => !endsWordAt(input, pos + 1) and !(in_flow and isFlowIndicator(input[pos + 1])),
        else => true,
    };
}

/// The end of the plain text that starts at `start`, on the same line and
/// without white space at its end.
pub fn plainTextEnd(input: []const u8, start: usize, in_flow: bool) usize {
    var end = start;
    var pos = start;
    while (pos < input.len) : (pos += 1) {
        const c = input[pos];
        if (isBlank(c)) continue;
        if (isBreak(c)) break;
        if (c == '#' and pos > 0 and isBlank(input[pos - 1])) break;
        if (c == ':' and (endsWordAt(input, pos + 1) or (in_flow and isFlowIndicator(input[pos + 1])))) break;
        if (in_flow and isFlowIndicator(c)) break;
        end = pos + 1;
    }
    return end;
}

/// What the escape `\` + `c` of a double-quoted scalar means, if this does not
/// depend on digits or lines after it.
pub fn simpleEscape(c: u8) ?[]const u8 {
    return switch (c) {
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
        else => null,
    };
}

/// The number of hexadecimal digits of the escape `\` + `c`.
pub fn escapeDigits(c: u8) ?usize {
    return switch (c) {
        'x' => 2,
        'u' => 4,
        'U' => 8,
        else => null,
    };
}

/// The value of exactly `digits` (at most 8) hexadecimal digits at `start`.
pub fn hexDigits(input: []const u8, start: usize, digits: usize) ?u21 {
    if (input.len - start < digits) return null;
    var value: u32 = 0;
    for (input[start..][0..digits]) |c| {
        value = value << 4 | (std.fmt.charToDigit(c, 16) catch return null);
    }
    return std.math.cast(u21, value);
}

pub const Escape = struct {
    /// The number of bytes that it stands for.
    len: usize,
    /// Valid in JSON and in double-quoted scalars.
    text: [6]u8,
};

/// The bytes that can stand for themselves in JSON strings and double-quoted
/// scalars. The others need an escape, or start a character that may need one.
const is_verbatim = blk: {
    var table: [256]bool = @splat(true);
    for (0..0x20) |c| table[c] = false;
    for ([_]u8{ '"', '\\', 0x7F, 0xC2, 0xE2, 0xEF }) |c| table[c] = false;
    break :blk table;
};

/// The end of the run of such bytes that starts at `start`.
pub fn verbatimEnd(text: []const u8, start: usize) usize {
    var pos = start;
    while (pos < text.len and is_verbatim[text[pos]]) pos += 1;
    return pos;
}

/// How to write the character at `pos` of valid UTF-8 if it is one of those
/// outside of ASCII that cannot stand for themselves: control characters, line
/// separators (line breaks in YAML 1.1 and JavaScript), byte order marks, and
/// U+FFFE and U+FFFF.
pub fn escapeAt(text: []const u8, pos: usize) ?Escape {
    const len: usize = switch (text[pos]) {
        0xC2 => 2,
        0xE2, 0xEF => 3,
        else => return null,
    };
    const code_point = std.unicode.utf8Decode(text[pos..][0..len]) catch unreachable;
    switch (code_point) {
        0x80...0x9F, 0x2028, 0x2029, 0xFEFF, 0xFFFE, 0xFFFF => {},
        else => return null,
    }
    var escape = Escape{ .len = len, .text = undefined };
    _ = std.fmt.bufPrint(&escape.text, "\\u{X:0>4}", .{code_point}) catch unreachable;
    return escape;
}
