// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! YAML 1.2.2 Canonical Emitter
//! Emits YAML in canonical form: LF, 2-space indent, block style, deterministic escaping.

const std = @import("std");
const resolver = @import("resolver.zig");
const float_text = @import("float_text.zig");
const integer = @import("integer.zig");
const chars = @import("chars.zig");

/// Collection formatting style
pub const CollectionStyle = enum {
    /// Always use block style (default, most readable)
    block,
    /// Use flow style for simple leaf collections
    flow_simple,
    /// Always use flow style (compact)
    flow,
};

/// String quoting style
pub const QuoteStyle = enum {
    /// Quote only when necessary (default)
    minimal,
    /// Use single quotes, but double quotes for strings with control characters
    /// (such as line breaks), which only double quotes can represent
    single,
    /// Always use double quotes
    double,
};

/// Emitter options for customizing YAML output
pub const EmitOptions = struct {
    /// Number of spaces per indentation level, at least 1
    indent: u8 = 2,
    /// Include document start marker (---)
    doc_start: bool = true,
    /// Include document end marker (...)
    doc_end: bool = true,
    /// Collection formatting style
    collection_style: CollectionStyle = .block,
    /// String quoting style
    quote_style: QuoteStyle = .minimal,
    /// Maximum line width for flow collections (0 = no limit)
    max_line_width: u16 = 0,
    /// Add blank line between top-level keys
    blank_lines_between_keys: bool = false,
};

pub const EmitError = error{
    OutOfMemory,
    /// The text of a `big_int` is not `-?(0|[1-9][0-9]*)`. Values from
    /// `resolveToValue` always are.
    InvalidInteger,
    /// A string is not valid UTF-8. Values from `resolveToValue` always are.
    InvalidUtf8,
    /// `indent` is 0, which cannot show what is inside of a collection.
    InvalidIndent,
};

pub fn dumpAll(allocator: std.mem.Allocator, docs: []const resolver.Value, opts: EmitOptions) EmitError![]u8 {
    if (opts.indent == 0) return error.InvalidIndent;
    var emitter = Emitter.init(allocator, opts);
    defer emitter.deinit();

    for (docs) |doc| {
        try emitter.emitDocument(doc);
    }

    return emitter.toOwnedSlice();
}

const Emitter = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8),
    opts: EmitOptions,

    fn init(allocator: std.mem.Allocator, opts: EmitOptions) Emitter {
        return .{
            .allocator = allocator,
            .buffer = .empty,
            .opts = opts,
        };
    }

    fn deinit(self: *Emitter) void {
        self.buffer.deinit(self.allocator);
    }

    fn toOwnedSlice(self: *Emitter) EmitError![]u8 {
        return self.buffer.toOwnedSlice(self.allocator) catch return error.OutOfMemory;
    }

    fn emitDocument(self: *Emitter, value: resolver.Value) EmitError!void {
        // Emit document start marker if enabled
        if (self.opts.doc_start) {
            try self.write("---\n");
        }

        try self.emitValue(value, 0, false);

        // Ensure final newline if needed
        if (self.buffer.items.len > 0 and self.buffer.items[self.buffer.items.len - 1] != '\n') {
            try self.write("\n");
        }

        // Emit document end marker if enabled
        if (self.opts.doc_end) {
            try self.write("...\n");
        }
    }

    fn emitValue(self: *Emitter, value: resolver.Value, indent: usize, inline_first: bool) EmitError!void {
        switch (value) {
            .null => try self.write("null"),
            .bool => |b| try self.write(if (b) "true" else "false"),
            .int => |i| {
                var buf: [32]u8 = undefined;
                const str = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
                try self.write(str);
            },
            .big_int => |s| {
                // The text could otherwise bring nodes of its own.
                try self.write(integer.canonical(s) orelse return error.InvalidInteger);
            },
            .float => |f| try self.emitFloat(f),
            .inf_pos => try self.write(".inf"),
            .inf_neg => try self.write("-.inf"),
            .nan => try self.write(".nan"),
            .str => |s| try self.emitString(s),
            .seq => |items| try self.emitSeq(items, indent, inline_first),
            .map => |items| try self.emitMap(items, indent, inline_first),
        }
    }

    fn emitFloat(self: *Emitter, f: f64) EmitError!void {
        if (std.math.isNan(f)) return self.write(".nan");
        if (std.math.isInf(f)) return self.write(if (f > 0) ".inf" else "-.inf");
        var buf: [float_text.max_len]u8 = undefined;
        const text = float_text.format(&buf, f);
        try self.write(text);
        // Without a point or an exponent it would be read as an integer.
        if (std.mem.indexOfAny(u8, text, ".e") == null) try self.write(".0");
    }

    fn emitString(self: *Emitter, s: []const u8) EmitError!void {
        if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
        switch (self.opts.quote_style) {
            .minimal => {
                if (needsQuoting(s)) {
                    try self.emitDoubleQuoted(s);
                } else {
                    try self.write(s);
                }
            },
            // Single quotes have no escapes, and a line break in them is folded.
            .single => if (needsEscapes(s)) {
                try self.emitDoubleQuoted(s);
            } else {
                try self.emitSingleQuoted(s);
            },
            .double => try self.emitDoubleQuoted(s),
        }
    }

    fn emitSingleQuoted(self: *Emitter, s: []const u8) EmitError!void {
        try self.write("'");
        // Single quotes are escaped by doubling in YAML
        var rest = s;
        while (std.mem.indexOfScalar(u8, rest, '\'')) |quote| {
            try self.write(rest[0..quote]);
            try self.write("''");
            rest = rest[quote + 1 ..];
        }
        try self.write(rest);
        try self.write("'");
    }

    fn emitDoubleQuoted(self: *Emitter, s: []const u8) EmitError!void {
        try self.write("\"");
        var i: usize = 0;
        while (true) : (i += 1) {
            const end = chars.verbatimEnd(s, i);
            if (end > i) try self.write(s[i..end]);
            if (end == s.len) break;
            i = end;
            const c = s[i];
            switch (c) {
                '"' => try self.write("\\\""),
                '\\' => try self.write("\\\\"),
                '\n' => try self.write("\\n"),
                '\r' => try self.write("\\r"),
                '\t' => try self.write("\\t"),
                0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F => {
                    var buf: [4]u8 = undefined;
                    const hex = std.fmt.bufPrint(&buf, "\\x{X:0>2}", .{c}) catch unreachable;
                    try self.write(hex);
                },
                else => if (chars.escapeAt(s, i)) |escape| {
                    try self.write(&escape.text);
                    i += escape.len - 1;
                } else {
                    self.buffer.append(self.allocator, c) catch return error.OutOfMemory;
                },
            }
        }
        try self.write("\"");
    }

    fn emitSeq(self: *Emitter, items: []const resolver.Value, indent: usize, inline_first: bool) EmitError!void {
        if (items.len == 0) {
            try self.write("[]");
            return;
        }

        // Use flow style if requested and appropriate
        if (self.shouldUseFlowStyle(items)) {
            try self.emitFlowSeq(items, indent);
            return;
        }

        for (items, 0..) |item, i| {
            if (i > 0 or !inline_first) {
                try self.writeIndent(indent);
            }
            try self.write("- ");

            // For nested collections, start on new line
            if (self.isInline(item)) {
                try self.emitValue(item, indent, true);
                try self.write("\n");
            } else {
                try self.write("\n");
                try self.emitValue(item, indent + self.opts.indent, false);
            }
        }
    }

    fn shouldUseFlowStyle(self: *Emitter, items: []const resolver.Value) bool {
        return switch (self.opts.collection_style) {
            .block => false,
            .flow => true,
            .flow_simple => {
                // Use flow for simple leaf sequences (no nested collections)
                for (items) |item| {
                    switch (item) {
                        .seq, .map => return false,
                        else => {},
                    }
                }
                return items.len <= 10; // Keep flow short
            },
        };
    }

    /// Whether the current (last) output line already exceeds `limit`. Scans
    /// back from the buffer end but stops as soon as the limit is passed, so the
    /// cost is O(min(line_length, limit)) — bounded by max_line_width rather than
    /// the full (unwrapped) line length.
    fn lineExceeds(self: *const Emitter, limit: usize) bool {
        var col: usize = 0;
        var i = self.buffer.items.len;
        while (i > 0) {
            i -= 1;
            if (self.buffer.items[i] == '\n') return false;
            col += 1;
            if (col > limit) return true;
        }
        return col > limit;
    }

    /// After a flow-item separator, emit a wrapping newline + continuation
    /// indent when the line has exceeded max_line_width, else a single space.
    fn flowSeparatorBreak(self: *Emitter, cont_indent: usize) EmitError!void {
        if (self.opts.max_line_width > 0 and self.lineExceeds(self.opts.max_line_width)) {
            try self.write("\n");
            try self.writeIndent(cont_indent);
        } else {
            try self.write(" ");
        }
    }

    fn emitFlowSeq(self: *Emitter, items: []const resolver.Value, indent: usize) EmitError!void {
        // Block collections cannot stand inside of flow collections.
        const style = self.opts.collection_style;
        defer self.opts.collection_style = style;
        self.opts.collection_style = .flow;

        try self.write("[");
        const cont_indent = indent + self.opts.indent;
        for (items, 0..) |item, i| {
            if (i > 0) {
                try self.write(",");
                try self.flowSeparatorBreak(cont_indent);
            }
            try self.emitValue(item, indent, true);
        }
        try self.write("]");
    }

    fn emitMap(self: *Emitter, items: []const resolver.ValueKVPair, indent: usize, inline_first: bool) EmitError!void {
        if (items.len == 0) {
            try self.write("{}");
            return;
        }

        // Use flow style if requested and appropriate
        if (self.shouldUseFlowStyleMap(items)) {
            try self.emitFlowMap(items, indent);
            return;
        }

        for (items, 0..) |item, i| {
            if (i > 0 or !inline_first) {
                // Add blank lines between top-level keys if enabled
                if (self.opts.blank_lines_between_keys and indent == 0 and i > 0) {
                    try self.write("\n");
                }
                try self.writeIndent(indent);
            }

            if (try self.emitKey(item.k, indent)) {
                try self.write("\n");
                try self.writeIndent(indent);
            }
            try self.write(":");

            // Emit value
            if (self.isInline(item.v)) {
                try self.write(" ");
                try self.emitValue(item.v, indent, true);
                try self.write("\n");
            } else {
                try self.write("\n");
                try self.emitValue(item.v, indent + self.opts.indent, false);
            }
        }
    }

    /// Emit the key of a mapping on one line. Where the reader cannot find the
    /// `:` after it by itself, the key gets a `?` in front of it. Returns
    /// whether it did.
    fn emitKey(self: *Emitter, key: resolver.Value, indent: usize) EmitError!bool {
        const start = self.buffer.items.len;
        const opts = self.opts;
        defer self.opts = opts;
        self.opts.collection_style = .flow;
        self.opts.max_line_width = 0;
        try self.emitValue(key, indent, true);

        // Counts bytes, of which there are at least as many as characters.
        if (self.buffer.items.len - start <= chars.max_key_chars) return false;
        self.buffer.insertSlice(self.allocator, start, "? ") catch return error.OutOfMemory;
        return true;
    }

    /// Whether `value` is written on the line where it starts.
    fn isInline(self: *Emitter, value: resolver.Value) bool {
        return switch (value) {
            .seq => |items| items.len == 0 or self.shouldUseFlowStyle(items),
            .map => |items| items.len == 0 or self.shouldUseFlowStyleMap(items),
            else => true,
        };
    }

    fn shouldUseFlowStyleMap(self: *Emitter, items: []const resolver.ValueKVPair) bool {
        return switch (self.opts.collection_style) {
            .block => false,
            .flow => true,
            .flow_simple => {
                // Use flow for simple leaf mappings
                for (items) |item| {
                    switch (item.v) {
                        .seq, .map => return false,
                        else => {},
                    }
                }
                return items.len <= 5; // Keep flow short
            },
        };
    }

    fn emitFlowMap(self: *Emitter, items: []const resolver.ValueKVPair, indent: usize) EmitError!void {
        const style = self.opts.collection_style;
        defer self.opts.collection_style = style;
        self.opts.collection_style = .flow;

        try self.write("{");
        const cont_indent = indent + self.opts.indent;
        for (items, 0..) |item, i| {
            if (i > 0) {
                try self.write(",");
                try self.flowSeparatorBreak(cont_indent);
            }
            _ = try self.emitKey(item.k, indent);
            try self.write(": ");
            try self.emitValue(item.v, indent, true);
        }
        try self.write("}");
    }

    fn writeIndent(self: *Emitter, indent: usize) EmitError!void {
        var i: usize = 0;
        while (i < indent) : (i += 1) {
            self.buffer.append(self.allocator, ' ') catch return error.OutOfMemory;
        }
    }

    fn write(self: *Emitter, s: []const u8) EmitError!void {
        self.buffer.appendSlice(self.allocator, s) catch return error.OutOfMemory;
    }
};

/// Whether `s` has characters that only double quotes can represent.
fn needsEscapes(s: []const u8) bool {
    var i = chars.verbatimEnd(s, 0);
    while (i < s.len) : (i = chars.verbatimEnd(s, i + 1)) {
        if (std.ascii.isControl(s[i]) or chars.escapeAt(s, i) != null) return true;
    }
    return false;
}

/// What each byte means for a string without quotes. A table, because this is
/// looked up for every byte that is written.
const plain_class = blk: {
    const Class = enum { plain, quoted, maybe_escaped };
    var table: [256]Class = @splat(.plain);
    for (0..0x20) |c| table[c] = .quoted;
    for (":#[]{},&*!|>'\"%@`\x7F") |c| table[c] = .quoted;
    for ([_]u8{ 0xC2, 0xE2, 0xEF }) |c| table[c] = .maybe_escaped;
    break :blk table;
};

fn needsQuoting(s: []const u8) bool {
    if (s.len == 0) return true;

    // Reserved words
    if (std.mem.eql(u8, s, "true") or
        std.mem.eql(u8, s, "false") or
        std.mem.eql(u8, s, "True") or
        std.mem.eql(u8, s, "False") or
        std.mem.eql(u8, s, "TRUE") or
        std.mem.eql(u8, s, "FALSE") or
        std.mem.eql(u8, s, "null") or
        std.mem.eql(u8, s, "Null") or
        std.mem.eql(u8, s, "NULL") or
        std.mem.eql(u8, s, "~") or
        std.mem.eql(u8, s, ".inf") or
        std.mem.eql(u8, s, ".Inf") or
        std.mem.eql(u8, s, ".INF") or
        std.mem.eql(u8, s, "-.inf") or
        std.mem.eql(u8, s, "-.Inf") or
        std.mem.eql(u8, s, "-.INF") or
        std.mem.eql(u8, s, "+.inf") or
        std.mem.eql(u8, s, "+.Inf") or
        std.mem.eql(u8, s, "+.INF") or
        std.mem.eql(u8, s, ".nan") or
        std.mem.eql(u8, s, ".NaN") or
        std.mem.eql(u8, s, ".NAN"))
    {
        return true;
    }

    // `...` ends the document
    if (std.mem.startsWith(u8, s, "...")) return true;

    // Check if it looks like a number
    if (looksLikeNumber(s)) return true;

    // The reader's schema is unknown here, so quote whatever any schema would
    // read as something other than a string (e.g. YAML 1.1 `yes` or `0b1`).
    for (std.enums.values(resolver.Schema)) |schema| {
        if (resolver.resolvePlain(schema, s) != null) return true;
    }

    // Special characters that need quoting, or an escape
    for (s, 0..) |c, i| {
        switch (plain_class[c]) {
            .plain => {},
            .quoted => return true,
            .maybe_escaped => if (chars.escapeAt(s, i) != null) return true,
        }
    }

    // Leading/trailing spaces
    if (s[0] == ' ' or s[s.len - 1] == ' ') return true;

    // Leading indicators
    const first = s[0];
    if (first == '-' or first == '?' or first == ':' or first == '!' or first == '&' or first == '*' or first == '|' or first == '>') {
        return true;
    }

    return false;
}

fn looksLikeNumber(s: []const u8) bool {
    if (s.len == 0) return false;

    var i: usize = 0;
    if (s[0] == '+' or s[0] == '-') {
        i = 1;
        if (i >= s.len) return false;
    }

    // Check for leading digit or .
    if ((s[i] >= '0' and s[i] <= '9') or s[i] == '.') {
        // Could be a number
        var has_digit = false;
        while (i < s.len) {
            const c = s[i];
            if (c >= '0' and c <= '9') {
                has_digit = true;
            } else if (c == '.' or c == 'e' or c == 'E' or c == '+' or c == '-') {
                // Continue
            } else if (c == 'x' or c == 'X' or c == 'o' or c == 'O') {
                // Hex or octal prefix
                return true;
            } else {
                return false;
            }
            i += 1;
        }
        return has_digit;
    }

    return false;
}
