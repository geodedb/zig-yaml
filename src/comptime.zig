// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Comptime YAML Parser
//! Parses YAML at compile time for embedding configuration.
//!
//! Reads a subset of YAML like the runtime parser does with the core schema:
//! - block mappings and sequences, also `- a: 1` and `- - 1`
//! - flow mappings and sequences, also over several lines
//! - plain and quoted scalars on one line, with all escapes
//!
//! Everything else is a compile error: anchors, aliases, tags, directives,
//! block scalars, scalars over several lines, keys with `?` or that are
//! collections, `[a: b]`, and more than one document. The runtime scanner
//! cannot run at compile time, because it allocates; the character classes and
//! the types of plain scalars are shared with it.

const std = @import("std");
const chars = @import("chars.zig");
const integer = @import("integer.zig");
const resolver = @import("resolver.zig");

/// Comptime YAML value representation
pub const Value = union(enum) {
    null,
    bool: bool,
    int: i64,
    str: []const u8,
    seq: []const Value,
    map: []const KVPair,

    pub const KVPair = struct {
        key: []const u8,
        value: Value,
    };

    /// Get string value or null if not a string
    pub fn asString(self: Value) ?[]const u8 {
        return switch (self) {
            .str => |s| s,
            else => null,
        };
    }

    /// Get integer value or null if not an integer
    pub fn asInt(self: Value) ?i64 {
        return switch (self) {
            .int => |i| i,
            else => null,
        };
    }

    /// Get boolean value or null if not a boolean
    pub fn asBool(self: Value) ?bool {
        return switch (self) {
            .bool => |b| b,
            else => null,
        };
    }

    /// Get sequence or null if not a sequence
    pub fn asSeq(self: Value) ?[]const Value {
        return switch (self) {
            .seq => |s| s,
            else => null,
        };
    }

    /// Get map or null if not a map
    pub fn asMap(self: Value) ?[]const KVPair {
        return switch (self) {
            .map => |m| m,
            else => null,
        };
    }

    /// Get value at key in map
    pub fn get(self: Value, key: []const u8) ?Value {
        const m = self.asMap() orelse return null;
        for (m) |kv| {
            if (std.mem.eql(u8, kv.key, key)) {
                return kv.value;
            }
        }
        return null;
    }
};

/// Parse YAML string at compile time.
/// Returns the root value of the only document. What cannot be read is a
/// compile error.
pub fn parse(comptime input: []const u8) Value {
    comptime {
        return switch (tryParse(input)) {
            .value => |value| value,
            .failure => |failure| @compileError(std.fmt.comptimePrint(
                "YAML line {d}: {s} (the runtime parser may read this)",
                .{ failure.line, failure.message },
            )),
        };
    }
}

/// Parse YAML and return a specific field from the root map
pub fn parseField(comptime input: []const u8, comptime field: []const u8) ?Value {
    const root = parse(input);
    return root.get(field);
}

pub const Failure = struct { line: usize, message: []const u8 };
pub const Result = union(enum) { value: Value, failure: Failure };

/// Like `parse`, but returns what is wrong with the input.
pub fn tryParse(comptime input: []const u8) Result {
    comptime {
        @setEvalBranchQuota(10_000 + input.len * 200);
        var parser = Parser{ .input = input };
        const value = parser.parseDocument() catch return .{ .failure = .{ .line = parser.line, .message = parser.message } };
        return .{ .value = value };
    }
}

const Key = struct {
    text: []const u8,
    /// What it is if it is no string
    typed: ?resolver.Typed,

    /// Whether both keys have the same value. The runtime parser accepts `1`
    /// next to `"1"`, but here `get` could not tell them apart.
    fn isSame(self: Key, other: Key) bool {
        if (std.mem.eql(u8, self.text, other.text)) return true;
        const a = self.typed orelse return false;
        const b = other.typed orelse return false;
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .null, .inf_pos, .inf_neg, .nan => true,
            .bool => |v| v == b.bool,
            .int => |v| v == b.int,
            .big_int => |v| bigValue(v) == bigValue(b.big_int),
            // Like the runtime parser, -0.0 is another key than 0.0.
            .float => |v| @as(u64, @bitCast(v)) == @as(u64, @bitCast(b.float)),
        };
    }

    fn bigValue(literal: integer.Literal) comptime_int {
        var value = 0;
        for (literal.digits) |c| {
            const digit = std.fmt.charToDigit(c, literal.base) catch unreachable;
            value = value * @as(comptime_int, literal.base) + @as(comptime_int, digit);
        }
        return if (literal.negative) -value else value;
    }
};

/// Runs at compile time only: it builds slices with `++`.
const Parser = struct {
    input: []const u8,
    pos: usize = 0,
    line: usize = 1,
    line_start: usize = 0,
    message: []const u8 = "",
    depth: usize = 0,

    const Error = error{Unreadable};
    const max_depth = 64;

    fn fail(self: *Parser, message: []const u8) Error {
        self.message = message;
        return error.Unreadable;
    }

    fn atEnd(self: *const Parser) bool {
        return self.pos >= self.input.len;
    }

    fn column(self: *const Parser) usize {
        return self.pos - self.line_start;
    }

    fn atMarker(self: *const Parser) bool {
        return self.pos == self.line_start and chars.isDocumentMarkerAt(self.input, self.pos);
    }

    fn atLineEnd(self: *const Parser) bool {
        return self.atEnd() or chars.isBreak(self.input[self.pos]);
    }

    fn skipBlanks(self: *Parser) void {
        while (!self.atEnd() and chars.isBlank(self.input[self.pos])) self.pos += 1;
    }

    /// Move over white space and a comment to the end of the line.
    fn skipLineEnd(self: *Parser) void {
        const start = self.pos;
        self.skipBlanks();
        if (self.atEnd() or self.input[self.pos] != '#') return;
        if (self.pos == start and self.pos != self.line_start) return;
        while (!self.atLineEnd()) self.pos += 1;
    }

    fn skipBreak(self: *Parser) void {
        if (std.mem.startsWith(u8, self.input[self.pos..], "\r\n")) self.pos += 1;
        self.pos += 1;
        self.line += 1;
        self.line_start = self.pos;
    }

    /// Move to the next text, from the end of a node or its indicator. The text
    /// is either on the same line or indented by its column.
    fn skipToText(self: *Parser) Error!void {
        while (true) {
            self.skipLineEnd();
            if (self.atEnd() or !chars.isBreak(self.input[self.pos])) return;
            self.skipBreak();
            while (!self.atEnd() and self.input[self.pos] == ' ') self.pos += 1;
            if (self.atEnd() or self.input[self.pos] != '\t') continue;
            self.skipLineEnd();
            if (!self.atLineEnd()) return self.fail("a tab in the indentation");
        }
    }

    fn parseDocument(self: *Parser) Error!Value {
        if (std.mem.startsWith(u8, self.input, chars.byte_order_mark)) {
            self.pos = chars.byte_order_mark.len;
            self.line_start = self.pos;
        }
        while (!self.atEnd() and self.input[self.pos] == ' ') self.pos += 1;
        if (!self.atEnd() and self.input[self.pos] == '\t') return self.fail("a tab in the indentation");
        try self.skipToText();
        if (self.atEnd()) return .null;

        const value = value: {
            if (!self.atMarker() or self.input[self.pos] != '-') break :value try self.parseBlockNode(0);
            self.pos += 3;
            self.skipLineEnd();
            if (!self.atLineEnd()) break :value try self.parseInline(0);
            try self.skipToText();
            break :value try self.parseBlockNode(0);
        };

        try self.skipToText();
        if (self.atMarker() and self.input[self.pos] == '.') {
            self.pos += 3;
            try self.skipToText();
        }
        if (self.atMarker()) return self.fail("more than one document");
        if (!self.atEnd()) return self.fail("text after the end of the document");
        return value;
    }

    fn enter(self: *Parser) Error!void {
        if (self.depth == max_depth) return self.fail("too many levels of nesting");
        self.depth += 1;
    }

    /// Parse the node that starts at the current text, or null if the text is
    /// indented by less than `min` and belongs to a node around it.
    fn parseBlockNode(self: *Parser, min: usize) Error!Value {
        if (self.atEnd() or self.atMarker() or self.column() < min) return .null;
        if (self.atSequenceEntry()) return self.parseBlockSequence();
        if (try self.isAtKey()) return self.parseBlockMapping();
        return self.parseInline(min);
    }

    fn atSequenceEntry(self: *const Parser) bool {
        return !self.atEnd() and self.input[self.pos] == '-' and chars.endsWordAt(self.input, self.pos + 1);
    }

    /// Whether a mapping key is at the current position.
    fn isAtKey(self: *Parser) Error!bool {
        var ahead = self.*;
        const c = self.input[self.pos];
        if (c == '?' and chars.endsWordAt(self.input, self.pos + 1)) return self.fail("a key with '?'");
        if (c == '[' or c == '{') return false;
        _ = ahead.parseScalarText(false) catch return false;
        ahead.skipBlanks();
        return ahead.atValueIndicator();
    }

    fn atValueIndicator(self: *const Parser) bool {
        return !self.atEnd() and self.input[self.pos] == ':' and chars.endsWordAt(self.input, self.pos + 1);
    }

    fn parseBlockSequence(self: *Parser) Error!Value {
        try self.enter();
        const indent = self.column();
        var items: []const Value = &.{};
        while (self.atSequenceEntry() and self.column() == indent) {
            self.pos += 1;
            const after = self.pos;
            self.skipLineEnd();
            const value = value: {
                if (self.atLineEnd()) {
                    try self.skipToText();
                    break :value try self.parseBlockNode(indent + 1);
                }
                // Behind a tab, the column of a collection is not certain.
                const has_tab = std.mem.indexOfScalar(u8, self.input[after..self.pos], '\t') != null;
                break :value if (has_tab) try self.parseInline(indent + 1) else try self.parseBlockNode(indent + 1);
            };
            items = items ++ [1]Value{value};
            try self.finishEntry(indent);
        }
        self.depth -= 1;
        return .{ .seq = items };
    }

    fn parseBlockMapping(self: *Parser) Error!Value {
        try self.enter();
        const indent = self.column();
        var pairs: []const Value.KVPair = &.{};
        var keys: []const Key = &.{};
        while (!self.atEnd() and !self.atMarker() and self.column() == indent) {
            if (self.atSequenceEntry()) break;
            if (!try self.isAtKey()) return self.fail("expected a key with ':'");
            const key_start = self.pos;
            const key = try self.parseKey(keys, false);
            keys = keys ++ [1]Key{key};
            self.skipBlanks();
            try self.checkKeyLength(key_start);
            self.pos += 1; // the ':'
            self.skipLineEnd();
            const value = value: {
                if (!self.atLineEnd()) break :value try self.parseInline(indent + 1);
                try self.skipToText();
                // A sequence can have the indentation of its key.
                const min = if (self.atSequenceEntry()) indent else indent + 1;
                break :value try self.parseBlockNode(min);
            };
            pairs = pairs ++ [1]Value.KVPair{.{ .key = key.text, .value = value }};
            try self.finishEntry(indent);
        }
        self.depth -= 1;
        return .{ .map = pairs };
    }

    /// Move to the text after an entry of a block collection.
    fn finishEntry(self: *Parser, indent: usize) Error!void {
        try self.skipToText();
        if (self.atEnd() or self.atMarker()) return;
        if (self.column() > indent) return self.fail("text that is indented too far, or a scalar over several lines");
    }

    /// Parse a scalar or flow collection and the end of its line. A line of a
    /// flow collection can start with a tab after `min` spaces.
    fn parseInline(self: *Parser, min: usize) Error!Value {
        if (self.atSequenceEntry()) return self.fail("a sequence cannot start here");
        const value = try self.parseFlowNode(min, false);
        self.skipLineEnd();
        if (self.atLineEnd()) return value;
        return self.fail(if (self.input[self.pos] == ':') "a mapping cannot start here" else "text after the end of a value");
    }

    fn parseFlowNode(self: *Parser, min: usize, in_flow: bool) Error!Value {
        return switch (self.input[self.pos]) {
            '[' => self.parseFlowSequence(min),
            '{' => self.parseFlowMapping(min),
            '"', '\'' => .{ .str = try self.parseScalarText(in_flow) },
            else => plainValue(try self.parseScalarText(in_flow)),
        };
    }

    /// Move to the next text in a flow collection.
    fn skipInFlow(self: *Parser, min: usize) Error!u8 {
        while (true) {
            self.skipLineEnd();
            if (self.atEnd() or self.atMarker()) return self.fail("a flow collection without an end");
            if (!chars.isBreak(self.input[self.pos])) break;
            self.skipBreak();
        }
        const line = self.input[self.line_start..self.pos];
        const c = self.input[self.pos];
        const only_blanks = std.mem.indexOfNone(u8, line, " \t") == null;
        if (only_blanks and c != ']' and c != '}') {
            const spaces = std.mem.indexOfNone(u8, line, " ") orelse line.len;
            if (spaces < min and spaces < line.len) return self.fail("a tab in the indentation");
        }
        return c;
    }

    fn parseFlowSequence(self: *Parser, min: usize) Error!Value {
        try self.enter();
        self.pos += 1;
        var items: []const Value = &.{};
        while (try self.skipInFlow(min) != ']') {
            items = items ++ [1]Value{try self.parseFlowNode(min, true)};
            const c = try self.skipInFlow(min);
            if (c == ']') break;
            if (c != ',') return self.fail("expected ',' or ']'");
            self.pos += 1;
        }
        self.pos += 1;
        self.depth -= 1;
        return .{ .seq = items };
    }

    fn parseFlowMapping(self: *Parser, min: usize) Error!Value {
        try self.enter();
        self.pos += 1;
        var pairs: []const Value.KVPair = &.{};
        var keys: []const Key = &.{};
        while (try self.skipInFlow(min) != '}') {
            const key_line = self.line;
            const quoted = self.input[self.pos] == '"' or self.input[self.pos] == '\'';
            const key_start = self.pos;
            const key = try self.parseKey(keys, true);
            keys = keys ++ [1]Key{key};
            var value: Value = .null;
            var c = try self.skipInFlow(min);
            if (c == ':') {
                if (self.line != key_line) return self.fail("a ':' on another line than its key");
                try self.checkKeyLength(key_start);
                // `"a":1` needs no white space, but the plain `a:1` is a scalar.
                const after = self.pos + 1;
                const ends = chars.endsWordAt(self.input, after) or chars.isFlowIndicator(self.input[after]);
                if (!ends and !quoted) return self.fail("expected white space after ':'");
                self.pos = after;
                c = try self.skipInFlow(min);
                if (c != ',' and c != '}') {
                    value = try self.parseFlowNode(min, true);
                    c = try self.skipInFlow(min);
                }
            }
            pairs = pairs ++ [1]Value.KVPair{.{ .key = key.text, .value = value }};
            if (c == '}') break;
            if (c != ',') return self.fail("expected ',' or '}'");
            self.pos += 1;
        }
        self.pos += 1;
        self.depth -= 1;
        return .{ .map = pairs };
    }

    /// Parse a key that is not among `keys`.
    fn parseKey(self: *Parser, keys: []const Key, in_flow: bool) Error!Key {
        const quoted = self.input[self.pos] == '"' or self.input[self.pos] == '\'';
        const text = try self.parseScalarText(in_flow);
        const key = Key{ .text = text, .typed = if (quoted) null else resolver.resolvePlain(.core, text) };
        for (keys) |other| {
            if (key.isSame(other)) return self.fail("a key that occurs twice");
        }
        return key;
    }

    /// Check the key from `start` to the `:` at the current position.
    fn checkKeyLength(self: *Parser, start: usize) Error!void {
        if (self.pos - start <= chars.max_key_chars) return;
        const count = std.unicode.utf8CountCodepoints(self.input[start..self.pos]) catch return self.fail("text that is not UTF-8");
        if (count > chars.max_key_chars) return self.fail("a key of more than 1024 characters");
    }

    /// Parse a scalar on one line, without its type.
    fn parseScalarText(self: *Parser, in_flow: bool) Error![]const u8 {
        const start = self.pos;
        switch (self.input[start]) {
            '"' => return self.parseDoubleQuoted(),
            '\'' => return self.parseSingleQuoted(),
            '&', '*' => return self.fail("an anchor or alias"),
            '!' => return self.fail("a tag"),
            '|', '>' => return self.fail("a block scalar"),
            '%' => return self.fail("a directive"),
            else => {},
        }
        if (!chars.canStartPlain(self.input, start, in_flow)) return self.fail("a character that cannot start a value");
        self.pos = chars.plainTextEnd(self.input, start, in_flow);
        return self.input[start..self.pos];
    }

    fn parseSingleQuoted(self: *Parser) Error![]const u8 {
        var text: []const u8 = "";
        while (true) {
            self.pos += 1; // the opening quote, or the first of two
            const start = self.pos;
            while (!self.atLineEnd() and self.input[self.pos] != '\'') self.pos += 1;
            if (self.atLineEnd()) return self.fail("a quoted scalar without an end on its line");
            text = text ++ self.input[start..self.pos];
            self.pos += 1;
            if (self.atEnd() or self.input[self.pos] != '\'') return text;
            text = text ++ "'";
        }
    }

    fn parseDoubleQuoted(self: *Parser) Error![]const u8 {
        var text: []const u8 = "";
        self.pos += 1;
        while (true) {
            const start = self.pos;
            while (!self.atLineEnd() and self.input[self.pos] != '"' and self.input[self.pos] != '\\') self.pos += 1;
            if (self.atLineEnd()) return self.fail("a quoted scalar without an end on its line");
            text = text ++ self.input[start..self.pos];
            self.pos += 1;
            if (self.input[self.pos - 1] == '"') return text;
            if (self.atLineEnd()) return self.fail("a quoted scalar without an end on its line");
            text = text ++ (chars.simpleEscape(self.input[self.pos]) orelse escaped: {
                const digits = chars.escapeDigits(self.input[self.pos]) orelse return self.fail("an unknown escape");
                const code_point = chars.hexDigits(self.input, self.pos + 1, digits) orelse return self.fail("an unknown escape");
                if (!std.unicode.utf8ValidCodepoint(code_point)) return self.fail("an escape that is no character");
                self.pos += digits;
                break :escaped std.unicode.utf8EncodeComptime(code_point);
            });
            self.pos += 1;
        }
    }
};

/// The value of a plain scalar under the core schema. A float or an integer
/// that does not fit an i64 has no type here and keeps its text.
fn plainValue(text: []const u8) Value {
    if (resolver.isNull(text)) return .null;
    if (resolver.parseBool(text)) |b| return .{ .bool = b };
    if (integer.parse(.core, text)) |literal| {
        if (literal.toI64()) |v| return .{ .int = v };
    }
    return .{ .str = text };
}
