// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! YAML 1.2.2 Scanner (Tokenizer)
//! Converts input bytes into tokens for the parser.
//!
//! # Simple keys
//!
//! A mapping key without `?` is known as such only when the `:` after it is
//! read. The scanner therefore remembers, for the block context and for each
//! open flow sequence, the node that may turn out to be a key: one that starts
//! where a key can stand (`key_allowed`). It holds the token of that node back
//! until the `:` follows, or until the node can no longer be a key because the
//! line ended or 1024 characters passed (YAML 1.2.2, 7.4.3 and 8.2.2). The `:`
//! then marks the token that is held back, and `nextToken` puts `key` and, where
//! a block mapping begins, `block_map_start` in front of it.
//!
//! Nothing looks ahead for a `:`, so every byte is read a bounded number of
//! times, and at most the tokens of 1024 characters are held back. In a flow
//! mapping the parser knows by itself where a key stands.

const std = @import("std");
const chars = @import("chars.zig");
const limits = @import("limits.zig");
const scan_scalar = @import("scan_scalar.zig");

pub const TokenType = enum {
    stream_start,
    stream_end,
    directive,
    doc_start,
    doc_end,
    block_seq_start,
    block_map_start,
    block_end,
    flow_seq_start,
    flow_seq_end,
    flow_map_start,
    flow_map_end,
    block_entry,
    flow_entry,
    /// Before the key of a block mapping, or of a pair in a flow sequence. In a
    /// flow mapping only for an explicit `?`.
    key,
    value,
    anchor,
    alias,
    tag,
    scalar,
};

pub const ScalarStyle = enum { plain, single_quoted, double_quoted, literal, folded };

pub const Token = struct {
    type: TokenType,
    start_line: u32,
    start_col: u32,
    start_offset: u32,
    end_offset: u32,
    style: ScalarStyle = .plain,
    /// The text of a scalar, the name of an anchor, alias or directive, or the
    /// resolved form of a tag.
    value: []const u8 = "",
    chomping: Chomping = .clip,
    tag_handle: []const u8 = "",
    tag_suffix: []const u8 = "",
};

pub const Chomping = enum { strip, clip, keep };

pub const ScanError = error{
    UnexpectedCharacter,
    InvalidEscapeSequence,
    UnterminatedString,
    InvalidAnchorName,
    InvalidTagHandle,
    InvalidDirective,
    UnsupportedYamlVersion,
    TabInIndentation,
    InvalidBlockScalarHeader,
    InvalidUtf8,
    OutOfMemory,
} || limits.LimitError;

const core_tag_prefix = "tag:yaml.org,2002:";
const byte_order_mark = chars.byte_order_mark;

/// The most characters between the start of a key without `?` and its `:`.
const max_key_chars = chars.max_key_chars;

/// A node that may turn out to be a key.
const Key = struct {
    possible: bool = false,
    /// A node at the indentation of its block collection has to be a key.
    required: bool = false,
    /// Number of the first token of the node, counted from the stream start.
    token: usize = 0,
    line: u32 = 0,
    col: i32 = 0,
    /// Characters counted from the start of the node up to `counted_to`.
    char_count: usize = 0,
    counted_to: usize = 0,
};

/// The block context or an open flow collection.
const Level = struct {
    kind: enum { block, sequence, mapping },
    key: Key = .{},
};

const QueuedToken = struct {
    token: Token,
    /// The level on which the token may start a key.
    key_level: ?u16 = null,
    /// What to put in front of the token.
    opens: enum { nothing, key, mapping } = .nothing,
};

pub const Scanner = struct {
    allocator: std.mem.Allocator,
    input: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    /// Offset of the first byte of the current line.
    line_start: usize = 0,
    limit_checker: limits.LimitChecker,

    /// Column (from 0) of the innermost block collection, -1 outside of any.
    indent: i32 = -1,
    outer_indents: std.ArrayList(i32) = .empty,
    block: Level = .{ .kind = .block },
    flow_levels: std.ArrayList(Level) = .empty,

    /// Whether a key, or in block context a `-` or `?`, can stand here.
    key_allowed: bool = true,
    /// Whether the last token ended a JSON-like node, after which a `:` is a
    /// value indicator also without white space behind it.
    after_json_node: bool = false,

    queue: std.ArrayList(QueuedToken) = .empty,
    /// Index in `queue` of the next token to return.
    queue_head: usize = 0,
    /// Number of the token `queue.items[0]`, counted from the stream start.
    queue_base: usize = 0,

    stream_started: bool = false,
    stream_ended: bool = false,
    /// Whether something of a document was read, so that no directive can follow.
    document_open: bool = false,
    /// Whether directives were read whose `---` is still missing.
    directives_open: bool = false,
    seen_yaml_directive: bool = false,

    tag_directives: std.StringHashMap([]const u8),
    allocated_strings: std.ArrayList([]const u8) = .empty,

    // Error recovery: track where errors occur for better diagnostics
    error_line: u32 = 1,
    error_col: u32 = 1,
    error_offset: u32 = 0,
    error_context: []const u8 = "",

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, input: []const u8, opts: anytype) ScanError!Self {
        var checker = limits.LimitChecker.init(opts);
        try checker.checkInputSize(input.len);
        try limits.validateUtf8(input);

        var tag_dirs = std.StringHashMap([]const u8).init(allocator);
        errdefer tag_dirs.deinit();
        try putDefaultTagHandles(&tag_dirs);

        return .{
            .allocator = allocator,
            .input = input,
            .limit_checker = checker,
            .tag_directives = tag_dirs,
        };
    }

    pub fn deinit(self: *Self) void {
        self.outer_indents.deinit(self.allocator);
        self.flow_levels.deinit(self.allocator);
        self.queue.deinit(self.allocator);
        self.tag_directives.deinit();
        for (self.allocated_strings.items) |s| {
            self.allocator.free(s);
        }
        self.allocated_strings.deinit(self.allocator);
    }

    /// Hand `string` over to the scanner, which frees it in `deinit`.
    pub fn own(self: *Self, string: []const u8) error{OutOfMemory}![]const u8 {
        errdefer self.allocator.free(string);
        try self.allocated_strings.append(self.allocator, string);
        return string;
    }

    // ------------------------------------------------------------------
    // Errors
    // ------------------------------------------------------------------

    /// Record the current position as the error location with optional context
    pub fn recordError(self: *Self, context: []const u8) void {
        self.error_line = self.line;
        self.error_col = self.column();
        self.error_offset = @intCast(self.pos);
        self.error_context = context;
    }

    /// Record the current position and return `err`.
    pub fn fail(self: *Self, err: ScanError, context: []const u8) ScanError {
        self.recordError(context);
        return err;
    }

    /// Get the error position information
    pub fn getErrorInfo(self: *const Self) struct { line: u32, col: u32, offset: u32, context: []const u8 } {
        return .{
            .line = self.error_line,
            .col = self.error_col,
            .offset = self.error_offset,
            .context = self.error_context,
        };
    }

    // ------------------------------------------------------------------
    // Token queue
    // ------------------------------------------------------------------

    pub fn nextToken(self: *Self) ScanError!?Token {
        while (self.queue_head == self.queue.items.len or self.headMayBeKey()) {
            if (self.stream_ended) return null;
            try self.fetchToken();
        }
        const entry = &self.queue.items[self.queue_head];
        switch (entry.opens) {
            .mapping => {
                entry.opens = .key;
                return atStartOf(entry.token, .block_map_start);
            },
            .key => {
                entry.opens = .nothing;
                return atStartOf(entry.token, .key);
            },
            .nothing => {},
        }
        const token = entry.token;
        self.queue_head += 1;
        if (self.queue_head == self.queue.items.len) {
            self.queue_base += self.queue_head;
            self.queue_head = 0;
            self.queue.clearRetainingCapacity();
        }
        return token;
    }

    fn headMayBeKey(self: *Self) bool {
        const level_index = self.queue.items[self.queue_head].key_level orelse return false;
        if (level_index > self.flow_levels.items.len) return false;
        const key = &self.levelAt(level_index).key;
        return key.possible and key.token == self.queue_base + self.queue_head and !self.isTooLong(key);
    }

    fn atStartOf(token: Token, token_type: TokenType) Token {
        return .{
            .type = token_type,
            .start_line = token.start_line,
            .start_col = token.start_col,
            .start_offset = token.start_offset,
            .end_offset = token.start_offset,
        };
    }

    /// A token without text at the current position, `len` bytes long.
    fn indicator(self: *const Self, token_type: TokenType, len: usize) Token {
        return .{
            .type = token_type,
            .start_line = self.line,
            .start_col = self.column(),
            .start_offset = @intCast(self.pos),
            .end_offset = @intCast(self.pos + len),
        };
    }

    fn push(self: *Self, token: Token) ScanError!void {
        self.after_json_node = false;
        try self.queue.append(self.allocator, .{ .token = token });
    }

    // ------------------------------------------------------------------
    // Simple keys
    // ------------------------------------------------------------------

    pub fn inFlow(self: *const Self) bool {
        return self.flow_levels.items.len > 0;
    }

    fn currentLevelIndex(self: *const Self) u16 {
        // At most limits.hard_max_depth.
        return @intCast(self.flow_levels.items.len);
    }

    fn levelAt(self: *Self, index: u16) *Level {
        return if (index == 0) &self.block else &self.flow_levels.items[index - 1];
    }

    fn currentLevel(self: *Self) *Level {
        return self.levelAt(self.currentLevelIndex());
    }

    /// Whether the line of `key` ended or more than `max_key_chars` characters
    /// passed since its start. Reads each byte once for each key.
    fn isTooLong(self: *Self, key: *Key) bool {
        if (key.line != self.line) return true;
        // The byte order of UTF-8: 10xxxxxx continues a character.
        for (self.input[key.counted_to..self.pos]) |c| {
            if (c & 0xC0 != 0x80) key.char_count += 1;
        }
        key.counted_to = self.pos;
        return key.char_count > max_key_chars;
    }

    /// Give up the possible key of `level`.
    fn dropKey(self: *Self, level: *Level) ScanError!void {
        if (!level.key.possible) return;
        if (level.key.required) return self.fail(error.UnexpectedCharacter, "expected ':' after a key");
        level.key.possible = false;
    }

    /// Append the first token of a node, which can be a key if one is allowed.
    fn pushNode(self: *Self, token: Token) ScanError!void {
        const level = self.currentLevel();
        if (!self.key_allowed or level.kind == .mapping) return self.push(token);

        try self.dropKey(level);
        const col: i32 = @intCast(token.start_col - 1);
        level.key = .{
            .possible = true,
            .required = level.kind == .block and col == self.indent,
            .token = self.queue_base + self.queue.items.len,
            .line = token.start_line,
            .col = col,
            .counted_to = token.start_offset,
        };
        self.after_json_node = false;
        try self.queue.append(self.allocator, .{ .token = token, .key_level = self.currentLevelIndex() });
    }

    // ------------------------------------------------------------------
    // Indentation
    // ------------------------------------------------------------------

    pub fn column(self: *const Self) u32 {
        return @intCast(self.pos - self.line_start + 1);
    }

    /// The fewest spaces before a line that continues a node, because the node
    /// belongs to a block collection at `indent`. Quoted scalars and flow
    /// collections can have fewer, but no tab instead of them.
    pub fn minIndent(self: *const Self) usize {
        return @intCast(self.indent + 1);
    }

    /// Open a block collection at `col` unless the current one is there.
    fn rollIndent(self: *Self, col: i32) ScanError!bool {
        if (self.indent >= col) return false;
        try self.outer_indents.append(self.allocator, self.indent);
        self.indent = col;
        return true;
    }

    /// Close the block collections that are further right than `col`.
    fn unwindIndent(self: *Self, col: i32) ScanError!void {
        while (self.indent > col) {
            try self.push(self.indicator(.block_end, 0));
            self.indent = self.outer_indents.pop() orelse -1;
        }
    }

    // ------------------------------------------------------------------
    // Movement
    // ------------------------------------------------------------------

    pub fn atEnd(self: *const Self) bool {
        return self.pos >= self.input.len;
    }

    /// Move over the line break at the current position (LF, CR LF or CR).
    pub fn skipBreak(self: *Self) void {
        const crlf = self.input[self.pos] == '\r' and self.pos + 1 < self.input.len and self.input[self.pos + 1] == '\n';
        self.pos += if (crlf) 2 else 1;
        self.line += 1;
        self.line_start = self.pos;
    }

    /// Move over spaces and return their number.
    pub fn skipSpaces(self: *Self) usize {
        const start = self.pos;
        while (!self.atEnd() and self.input[self.pos] == ' ') self.pos += 1;
        return self.pos - start;
    }

    /// Move over spaces and tabs.
    pub fn skipBlanks(self: *Self) void {
        while (!self.atEnd() and chars.isBlank(self.input[self.pos])) self.pos += 1;
    }

    /// Move over a comment, if there is one, to the end of the line.
    fn skipComment(self: *Self) ScanError!void {
        if (self.atEnd() or self.input[self.pos] != '#') return;
        if (self.pos > self.line_start and !chars.isBlank(self.input[self.pos - 1])) {
            return self.fail(error.UnexpectedCharacter, "a comment needs white space before it");
        }
        while (!self.atEnd() and !chars.isBreak(self.input[self.pos])) self.pos += 1;
    }

    /// Move to the next token. Returns whether it is the first one on its line.
    fn skipToToken(self: *Self) ScanError!bool {
        while (true) {
            const at_line_start = self.pos == self.line_start;
            const spaces = self.skipSpaces();
            const blanks_start = self.pos;
            self.skipBlanks();
            const has_tab = self.pos > blanks_start;
            try self.skipComment();
            if (self.atEnd()) return at_line_start;

            const c = self.input[self.pos];
            if (chars.isBreak(c)) {
                self.skipBreak();
                if (!self.inFlow()) self.key_allowed = true;
                continue;
            }
            if (has_tab) {
                // Tabs separate tokens but do not indent.
                const closes = c == ']' or c == '}';
                if (at_line_start and spaces < self.minIndent() and !(self.inFlow() and closes)) {
                    return self.fail(error.TabInIndentation, "indentation needs spaces");
                }
                if (!self.inFlow()) self.key_allowed = false;
            }
            return at_line_start;
        }
    }

    // ------------------------------------------------------------------
    // Tokens
    // ------------------------------------------------------------------

    /// Read the next token of the input and append it to the queue, after the
    /// ends of the block collections before it.
    fn fetchToken(self: *Self) ScanError!void {
        if (!self.stream_started) {
            self.stream_started = true;
            try self.push(self.indicator(.stream_start, 0));
            self.skipByteOrderMark();
            return;
        }

        const at_line_start = try self.skipToToken();
        if (self.block.key.possible and self.isTooLong(&self.block.key)) try self.dropKey(&self.block);
        if (self.atEnd()) return self.fetchStreamEnd();

        if (self.pos == self.line_start) {
            if (self.input[self.pos] == '%' and !self.inFlow()) return self.fetchDirective();
            if (chars.isDocumentMarkerAt(self.input, self.pos)) return self.fetchDocumentMarker();
        }
        if (self.directives_open) return self.fail(error.InvalidDirective, "expected '---' after directives");
        self.document_open = true;

        const c = self.input[self.pos];
        // The specification wants the lines of a flow collection to be indented
        // further than the block collection around it. Like libyaml, accept
        // them anywhere: files do so, and the brackets leave no doubt.
        if (at_line_start and !self.inFlow()) try self.unwindIndent(@intCast(self.pos - self.line_start));

        switch (c) {
            '[' => return self.fetchFlowStart(.flow_seq_start, .sequence),
            '{' => return self.fetchFlowStart(.flow_map_start, .mapping),
            ']' => return self.fetchFlowEnd(.flow_seq_end, .sequence),
            '}' => return self.fetchFlowEnd(.flow_map_end, .mapping),
            ',' => return self.fetchFlowEntry(),
            '&' => return self.fetchAnchor(.anchor),
            '*' => return self.fetchAnchor(.alias),
            '!' => return self.fetchTag(),
            '\'', '"' => {
                try self.pushNode(try scan_scalar.scanQuoted(self));
                self.after_json_node = true;
                self.key_allowed = false;
                return;
            },
            '|', '>' => if (!self.inFlow()) return self.fetchBlockScalar(),
            '-' => if (chars.endsWordAt(self.input, self.pos + 1)) return self.fetchBlockEntry(),
            '?' => if (chars.endsWordAt(self.input, self.pos + 1)) return self.fetchKey(),
            ':' => if (self.isValueIndicator()) return self.fetchValue(),
            else => {},
        }
        if (!chars.canStartPlain(self.input, self.pos, self.inFlow())) {
            return self.fail(error.UnexpectedCharacter, "character cannot start a token");
        }
        try self.pushNode(try scan_scalar.scanPlain(self));
        self.key_allowed = false;
    }

    fn skipByteOrderMark(self: *Self) void {
        if (!std.mem.startsWith(u8, self.input[self.pos..], byte_order_mark)) return;
        self.pos += byte_order_mark.len;
        self.line_start = self.pos;
    }

    fn fetchStreamEnd(self: *Self) ScanError!void {
        if (self.inFlow()) return self.fail(error.UnexpectedCharacter, "flow collection is not closed");
        if (self.directives_open) return self.fail(error.InvalidDirective, "expected '---' after directives");
        try self.dropKey(&self.block);
        try self.unwindIndent(-1);
        try self.push(self.indicator(.stream_end, 0));
        self.stream_ended = true;
    }

    fn fetchDocumentMarker(self: *Self) ScanError!void {
        if (self.inFlow()) return self.fail(error.UnexpectedCharacter, "flow collection is not closed");
        try self.dropKey(&self.block);
        try self.unwindIndent(-1);
        self.key_allowed = false;

        const starts = self.input[self.pos] == '-';
        if (!starts and self.directives_open) return self.fail(error.InvalidDirective, "expected '---' after directives");
        try self.push(self.indicator(if (starts) .doc_start else .doc_end, 3));
        self.pos += 3;
        // Tag handles are valid for the document after their directives.
        if (!self.directives_open) try putDefaultTagHandles(&self.tag_directives);
        self.document_open = starts;
        self.directives_open = false;
        self.seen_yaml_directive = false;
        if (starts) return;

        self.skipBlanks();
        try self.skipComment();
        if (!chars.endsWordAt(self.input, self.pos)) return self.fail(error.UnexpectedCharacter, "content after '...'");
        if (self.atEnd()) return;
        self.skipBreak();
        self.key_allowed = true;
        self.skipByteOrderMark();
    }

    fn fetchFlowStart(self: *Self, token_type: TokenType, kind: @FieldType(Level, "kind")) ScanError!void {
        if (self.flow_levels.items.len >= limits.effectiveMaxDepth(self.limit_checker.max_depth)) {
            return self.fail(error.MaxDepthExceeded, "flow collections are nested too deeply");
        }
        try self.pushNode(self.indicator(token_type, 1));
        try self.flow_levels.append(self.allocator, .{ .kind = kind });
        self.key_allowed = true;
        self.pos += 1;
    }

    fn fetchFlowEnd(self: *Self, token_type: TokenType, kind: @FieldType(Level, "kind")) ScanError!void {
        if (!self.inFlow() or self.currentLevel().kind != kind) {
            return self.fail(error.UnexpectedCharacter, "closing bracket without an opening one");
        }
        _ = self.flow_levels.pop();
        try self.push(self.indicator(token_type, 1));
        self.after_json_node = true;
        self.key_allowed = false;
        self.pos += 1;
    }

    fn fetchFlowEntry(self: *Self) ScanError!void {
        if (!self.inFlow()) return self.fail(error.UnexpectedCharacter, "',' outside of a flow collection");
        try self.dropKey(self.currentLevel());
        try self.push(self.indicator(.flow_entry, 1));
        self.key_allowed = true;
        self.pos += 1;
    }

    fn fetchBlockEntry(self: *Self) ScanError!void {
        if (self.inFlow() or !self.key_allowed) {
            return self.fail(error.UnexpectedCharacter, "a block sequence cannot start here");
        }
        try self.dropKey(&self.block);
        if (try self.rollIndent(@intCast(self.pos - self.line_start))) try self.push(self.indicator(.block_seq_start, 0));
        try self.push(self.indicator(.block_entry, 1));
        self.pos += 1;
    }

    /// The indicator `?` of an explicit key.
    fn fetchKey(self: *Self) ScanError!void {
        if (self.inFlow()) {
            // Its `:` belongs to it, not to a pair that starts after it.
            self.key_allowed = false;
        } else {
            if (!self.key_allowed) return self.fail(error.UnexpectedCharacter, "a mapping key cannot stand here");
            if (try self.rollIndent(@intCast(self.pos - self.line_start))) try self.push(self.indicator(.block_map_start, 0));
        }
        try self.dropKey(self.currentLevel());
        try self.push(self.indicator(.key, 1));
        self.pos += 1;
    }

    fn isValueIndicator(self: *const Self) bool {
        if (chars.endsWordAt(self.input, self.pos + 1)) return true;
        return self.inFlow() and (self.after_json_node or chars.isFlowIndicator(self.input[self.pos + 1]));
    }

    /// The indicator `:`. It makes the possible key before it one.
    fn fetchValue(self: *Self) ScanError!void {
        const level = self.currentLevel();
        if (level.key.possible and !self.isTooLong(&level.key)) {
            const entry = &self.queue.items[level.key.token - self.queue_base];
            const opens_mapping = level.kind == .block and try self.rollIndent(level.key.col);
            entry.opens = if (opens_mapping) .mapping else .key;
            level.key.possible = false;
            self.key_allowed = false;
        } else if (level.kind == .block) {
            // The value of an explicit key, or of an empty one.
            if (!self.key_allowed) return self.fail(error.UnexpectedCharacter, "a mapping value cannot stand here");
            if (try self.rollIndent(@intCast(self.pos - self.line_start))) try self.push(self.indicator(.block_map_start, 0));
        } else {
            self.key_allowed = false;
        }
        try self.push(self.indicator(.value, 1));
        self.pos += 1;
    }

    fn fetchBlockScalar(self: *Self) ScanError!void {
        const token = try scan_scalar.scanBlock(self);
        try self.dropKey(&self.block);
        try self.push(token);
        self.key_allowed = true;
    }

    fn fetchAnchor(self: *Self, token_type: TokenType) ScanError!void {
        const start = self.pos + 1;
        var end = start;
        while (end < self.input.len and isAnchorChar(self.input[end])) end += 1;
        if (end == start) return self.fail(error.InvalidAnchorName, "anchor without a name");

        var token = self.indicator(token_type, end - self.pos);
        token.value = self.input[start..end];
        try self.pushNode(token);
        self.key_allowed = false;
        self.pos = end;
    }

    // ------------------------------------------------------------------
    // Tags and directives
    // ------------------------------------------------------------------

    fn fetchTag(self: *Self) ScanError!void {
        const input = self.input;
        const start = self.pos;
        var end = start + 1;
        var handle: []const u8 = "!";
        var suffix: []const u8 = "";
        if (end < input.len and input[end] == '<') {
            const close = chars.uriEnd(input, end + 1, chars.isUriChar);
            if (close == input.len or input[close] != '>' or close == end + 1) {
                return self.fail(error.InvalidTagHandle, "in verbatim tag");
            }
            handle = "";
            suffix = input[end + 1 .. close];
            end = close + 1;
        } else {
            end = chars.uriEnd(input, end, chars.isTagChar);
            if (end < input.len and input[end] == '!') {
                end += 1;
                handle = input[start..end];
                if (!isTagHandle(handle)) return self.fail(error.InvalidTagHandle, "in the handle of a tag");
                end = chars.uriEnd(input, end, chars.isTagChar);
                if (end == start + handle.len) return self.fail(error.InvalidTagHandle, "tag without a suffix");
            }
            suffix = input[start + handle.len .. end];
        }
        const ends_word = chars.endsWordAt(input, end) or (self.inFlow() and chars.isFlowIndicator(input[end]));
        if (!ends_word) return self.fail(error.InvalidTagHandle, "in tag");

        var token = self.indicator(.tag, end - start);
        token.tag_handle = handle;
        token.tag_suffix = suffix;
        // Now, because the handles can change before the parser sees the token.
        token.value = try self.resolveTag(handle, suffix);
        try self.pushNode(token);
        self.key_allowed = false;
        self.pos = end;
    }

    fn resolveTag(self: *Self, handle: []const u8, suffix: []const u8) ScanError![]const u8 {
        if (handle.len == 0) return suffix;
        const prefix = self.tag_directives.get(handle) orelse
            return self.fail(error.InvalidTagHandle, "tag handle without a %TAG directive");
        // Short prefixes, among them the predefined ones, add only a small
        // multiple of the input.
        if (prefix.len > core_tag_prefix.len) {
            self.limit_checker.addExpansion(prefix.len) catch |err| return self.fail(err, "expanding %TAG prefixes");
        }
        const tag = try self.allocator.alloc(u8, prefix.len + suffix.len);
        var len = prefix.len;
        {
            errdefer self.allocator.free(tag);
            @memcpy(tag[0..len], prefix);
            var i: usize = 0;
            while (i < suffix.len) : (len += 1) {
                if (suffix[i] != '%') {
                    tag[len] = suffix[i];
                    i += 1;
                    continue;
                }
                tag[len] = @intCast(chars.hexDigits(suffix, i + 1, 2).?);
                i += 3;
            }
            if (!std.unicode.utf8ValidateSlice(tag[prefix.len..len])) {
                return self.fail(error.InvalidTagHandle, "in the escape of a tag");
            }
        }
        const owned = try self.own(tag);
        return owned[0..len];
    }

    fn putDefaultTagHandles(handles: *std.StringHashMap([]const u8)) error{OutOfMemory}!void {
        handles.clearRetainingCapacity();
        try handles.put("!", "!");
        try handles.put("!!", core_tag_prefix);
    }

    fn fetchDirective(self: *Self) ScanError!void {
        // Directives stand before the `---` of their document; after another
        // document they need its `...`.
        if (self.document_open) return self.fail(error.InvalidDirective, "directive inside of a document");
        if (!self.directives_open) try putDefaultTagHandles(&self.tag_directives);
        self.directives_open = true;

        var token = self.indicator(.directive, 0);
        self.pos += 1;
        const name = self.directiveWord();
        if (name.len == 0) return self.fail(error.InvalidDirective, "directive without a name");
        self.skipBlanks();
        const params_start = self.pos;
        if (std.mem.eql(u8, name, "YAML")) {
            try self.scanYamlVersion();
        } else if (std.mem.eql(u8, name, "TAG")) {
            try self.scanTagDirective();
        } else {
            // A reserved directive: its parameters are ignored.
            while (self.directiveWord().len > 0) self.skipBlanks();
        }
        token.value = name;
        token.tag_suffix = std.mem.trim(u8, self.input[params_start..self.pos], " \t");
        token.end_offset = @intCast(self.pos);

        self.skipBlanks();
        try self.skipComment();
        if (!self.atEnd() and !chars.isBreak(self.input[self.pos])) {
            return self.fail(error.InvalidDirective, "in directive");
        }
        try self.push(token);
    }

    /// Read characters up to white space, unless a comment starts here.
    fn directiveWord(self: *Self) []const u8 {
        const start = self.pos;
        if (!self.atEnd() and self.input[start] == '#') return "";
        while (!chars.endsWordAt(self.input, self.pos)) self.pos += 1;
        return self.input[start..self.pos];
    }

    fn scanYamlVersion(self: *Self) ScanError!void {
        if (self.seen_yaml_directive) return self.fail(error.InvalidDirective, "second %YAML directive");
        self.seen_yaml_directive = true;

        const version = self.directiveWord();
        const dot = std.mem.indexOfScalar(u8, version, '.') orelse
            return self.fail(error.InvalidDirective, "in the version of a %YAML directive");
        for ([_][]const u8{ version[0..dot], version[dot + 1 ..] }) |number| {
            if (number.len == 0) return self.fail(error.InvalidDirective, "in the version of a %YAML directive");
            for (number) |c| {
                if (!std.ascii.isDigit(c)) return self.fail(error.InvalidDirective, "in the version of a %YAML directive");
            }
        }
        // This processor implements YAML 1.x; a higher major version is not
        // processable (YAML 1.2.2, 6.8.1).
        const major = std.fmt.parseInt(u32, version[0..dot], 10) catch 0;
        if (major != 1) return self.fail(error.UnsupportedYamlVersion, "in the version of a %YAML directive");

        // Further numbers are ignored, as the YAML test suite wants it.
        self.skipBlanks();
        while (!self.atEnd() and (std.ascii.isDigit(self.input[self.pos]) or self.input[self.pos] == '.')) self.pos += 1;
    }

    fn scanTagDirective(self: *Self) ScanError!void {
        const handle = self.directiveWord();
        self.skipBlanks();
        const prefix = self.directiveWord();
        if (!isTagHandle(handle) or !isTagPrefix(prefix)) return self.fail(error.InvalidDirective, "in %TAG directive");
        try self.tag_directives.put(handle, prefix);
    }
};

/// Anchor names can contain every character except white space and flow
/// indicators (YAML 1.2.2, 6.9.2).
fn isAnchorChar(c: u8) bool {
    return !chars.isBlankOrBreak(c) and !chars.isFlowIndicator(c);
}

/// `!`, `!!` or `!name!`
fn isTagHandle(text: []const u8) bool {
    if (text.len == 0 or text[0] != '!' or text[text.len - 1] != '!') return false;
    if (text.len == 1) return true;
    for (text[1 .. text.len - 1]) |c| {
        if (!chars.isWordChar(c)) return false;
    }
    return true;
}

fn isTagPrefix(text: []const u8) bool {
    if (text.len == 0 or chars.isFlowIndicator(text[0])) return false;
    return chars.uriEnd(text, 0, chars.isUriChar) == text.len;
}
