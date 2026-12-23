// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Character classes of YAML 1.2.2, shared by the scanner and the compile-time
//! parser.

const std = @import("std");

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
