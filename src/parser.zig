// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! YAML 1.2.2 Event-based Parser
//!
//! Converts tokens from scanner into a stream of parse events using a
//! push-down automaton (state machine with stack).
//!
//! # Parser State Machine
//!
//! The parser uses a stack-based state machine where each state represents
//! a parsing context. States are pushed when entering nested structures
//! and popped when exiting them.
//!
//! A state replaces itself with the one that follows it and pushes the node to
//! parse before that. See `Parser.State` for what each one expects.
//!
//! No state guesses: a token that cannot stand where it is read is an error, so
//! that nothing of the input is left out silently.
//!
//! ## Events Produced
//!
//! The parser produces these events (SAX-style):
//! - `stream_start` / `stream_end`: Stream boundaries
//! - `doc_start` / `doc_end`: Document boundaries
//! - `seq_start` / `seq_end`: Sequence (list) boundaries
//! - `map_start` / `map_end`: Mapping (dict) boundaries
//! - `scalar`: Scalar value with style and optional tag/anchor
//! - `alias`: Reference to an anchored node

const std = @import("std");
const scanner = @import("scanner.zig");
const limits = @import("limits.zig");
const error_mod = @import("error.zig");

// Re-export error types from consolidated module
pub const ErrorCode = error_mod.ErrorCode;
pub const ParseError = error_mod.ParseError;
pub const ParserError = error_mod.ParserError;

pub const ScalarStyle = enum {
    plain,
    single_quoted,
    double_quoted,
    literal,
    folded,
};

pub const NodeMeta = struct {
    tag: []const u8 = "?",
    anchor: ?[]const u8 = null,
};

pub const Event = union(enum) {
    stream_start,
    stream_end,
    doc_start,
    doc_end,
    seq_start: NodeMeta,
    seq_end,
    map_start: NodeMeta,
    map_end,
    scalar: struct {
        meta: NodeMeta,
        style: ScalarStyle,
        value: []const u8,
    },
    alias: []const u8,
};

pub const ParseOptions = struct {
    schema: Schema = .core,
    unique_keys: bool = true,
    max_bytes: usize = 8 * 1024 * 1024,
    max_depth: u16 = 200,
    max_nodes: u32 = 1_000_000,
    max_aliases: u32 = 5000,
    max_scalar_bytes: usize = 1024 * 1024,
};

/// Schema selection for tag resolution
/// See: https://yaml.org/spec/1.2.2/#recommended-schemas
pub const Schema = enum {
    /// Failsafe schema: all values remain as strings
    failsafe,
    /// JSON schema: null, true, false, integers, floats
    json,
    /// Core schema (YAML 1.2): case-insensitive null/bool/int/float
    core,
    /// YAML 1.1 compatibility: yes/no/on/off booleans, 0-prefix octal, sexagesimal
    yaml11,
};

pub const Parser = struct {
    allocator: std.mem.Allocator,
    scan: scanner.Scanner,
    options: ParseOptions,
    limit_checker: limits.LimitChecker,

    /// The next token, once it was read.
    current_token: ?scanner.Token,

    // Error info
    last_error: ?ParseError,

    /// What to parse next; the states below belong to the nodes around it.
    state_stack: std.ArrayList(State),

    /// Parser state machine states.
    ///
    /// The top of the stack says what comes next. A state replaces itself with
    /// the one that follows it, and pushes the node to parse before that.
    const State = enum {
        /// Initial state: expecting STREAM-START token
        stream_start,
        /// A document that needs no `---`: the first one, or after a `...`
        implicit_doc_start,
        /// A document after another one without `...`: needs its `---`
        doc_start,
        /// The root node after `---`, which can be missing
        doc_content,
        /// The document ends: a marker or the end of the stream has to follow
        doc_end,
        /// A node in block context (scalar, sequence, or mapping)
        block_node,
        /// The same as a key or value of a block mapping, where a sequence can
        /// stand at the indentation of the mapping
        block_node_or_indentless_seq,
        /// A node in a flow collection
        flow_node,
        /// Entry or end of a block sequence
        block_seq_entry,
        /// Entry or end of a sequence at the indentation of its mapping
        indentless_seq_entry,
        /// Key or end of a block mapping
        block_map_key,
        /// Value of a block mapping
        block_map_value,
        /// First entry or end of a flow sequence
        flow_seq_first_entry,
        /// Further entry or end of a flow sequence
        flow_seq_entry,
        /// Key of a single-pair mapping inside a flow sequence
        flow_seq_entry_map_key,
        /// Value of a single-pair mapping inside a flow sequence
        flow_seq_entry_map_value,
        /// End of a single-pair mapping inside a flow sequence
        flow_seq_entry_map_end,
        /// First key or end of a flow mapping
        flow_map_first_key,
        /// Further key or end of a flow mapping
        flow_map_key,
        /// Value of a flow mapping
        flow_map_value,
        /// Terminal state: stream has ended
        end,
    };

    const Self = @This();

    pub fn init(a: std.mem.Allocator, input: []const u8, opts: ParseOptions) ParserError!Self {
        var scan = scanner.Scanner.init(a, input, opts) catch |err| {
            return mapScanError(err);
        };
        errdefer scan.deinit();

        return Self{
            .allocator = a,
            .scan = scan,
            .options = opts,
            .limit_checker = limits.LimitChecker.initFromParseOptions(opts),
            .current_token = null,
            .last_error = null,
            .state_stack = .empty,
        };
    }

    pub fn deinit(self: *Self) void {
        self.scan.deinit();
        self.state_stack.deinit(self.allocator);
    }

    pub fn nextEvent(self: *Self) ParserError!Event {
        const event = try self.parseNextEvent();

        // Enforce nesting depth on the streaming path so direct consumers (not
        // just the composer) are protected against deeply nested input driving
        // unbounded native recursion / state-stack growth. Effective depth is
        // clamped to a stack-safe ceiling inside the limit checker.
        switch (event) {
            .seq_start, .map_start => self.limit_checker.pushDepth() catch {
                return self.setDepthError();
            },
            .seq_end, .map_end => self.limit_checker.popDepth(),
            else => {},
        }

        return event;
    }

    fn setDepthError(self: *Self) ParserError {
        const tok = self.current_token;
        self.last_error = ParseError{
            .code = .max_depth_exceeded,
            .line = if (tok) |t| @max(1, t.start_line) else 1,
            .col = if (tok) |t| @max(1, t.start_col) else 1,
            .offset = if (tok) |t| t.start_offset else 0,
        };
        return error.ParseFailed;
    }

    pub fn getLastError(self: *const Self) ?ParseError {
        return self.last_error;
    }

    fn parseNextEvent(self: *Self) ParserError!Event {
        return switch (self.curState()) {
            .stream_start => try self.parseStreamStart(),
            .implicit_doc_start => try self.parseDocStart(true),
            .doc_start => try self.parseDocStart(false),
            .doc_content => try self.parseDocContent(),
            .doc_end => try self.parseDocEnd(),
            .block_node => try self.parseNode(true, false),
            .block_node_or_indentless_seq => try self.parseNode(true, true),
            .flow_node => try self.parseNode(false, false),
            .block_seq_entry => try self.parseBlockSeqEntry(),
            .indentless_seq_entry => try self.parseIndentlessSeqEntry(),
            .block_map_key => try self.parseBlockMapKey(),
            .block_map_value => try self.parseBlockMapValue(),
            .flow_seq_first_entry => try self.parseFlowSeqEntry(true),
            .flow_seq_entry => try self.parseFlowSeqEntry(false),
            .flow_seq_entry_map_key => try self.parseFlowSeqEntryMapKey(),
            .flow_seq_entry_map_value => try self.parseFlowSeqEntryMapValue(),
            .flow_seq_entry_map_end => {
                self.popState();
                return Event.map_end;
            },
            .flow_map_first_key => try self.parseFlowMapKey(true),
            .flow_map_key => try self.parseFlowMapKey(false),
            .flow_map_value => try self.parseFlowMapValue(),
            .end => Event.stream_end,
        };
    }

    // ------------------------------------------------------------------
    // Stream and documents
    // ------------------------------------------------------------------

    fn parseStreamStart(self: *Self) ParserError!Event {
        const token = try self.peek();
        if (token.type != .stream_start) return self.setError(.unexpected_token, token);
        self.skip();
        try self.pushState(.implicit_doc_start);
        return Event.stream_start;
    }

    fn parseDocStart(self: *Self, implicit: bool) ParserError!Event {
        var can_be_implicit = implicit;
        // Skip markers of documents that are not there (`...`). A loop, not
        // recursion: their number is limited only by the input size.
        while ((try self.peek()).type == .doc_end) {
            self.skip();
            can_be_implicit = true;
        }
        // After directives, the scanner itself insists on a `---`.
        while ((try self.peek()).type == .directive) self.skip();

        const token = try self.peek();
        if (token.type == .stream_end) {
            self.replaceState(.end);
            return Event.stream_end;
        }
        if (token.type == .doc_start) {
            self.skip();
            self.replaceState(.doc_end);
            try self.pushState(.doc_content);
            return Event.doc_start;
        }
        if (!can_be_implicit) return self.setError(.unexpected_token, token);
        self.replaceState(.doc_end);
        try self.pushState(.block_node);
        return Event.doc_start;
    }

    fn parseDocContent(self: *Self) ParserError!Event {
        switch ((try self.peek()).type) {
            .doc_start, .doc_end, .directive, .stream_end => {
                self.popState();
                return emptyScalar();
            },
            else => return self.parseNode(true, false),
        }
    }

    fn parseDocEnd(self: *Self) ParserError!Event {
        const token = try self.peek();
        switch (token.type) {
            .doc_end => {
                self.skip();
                self.replaceState(.implicit_doc_start);
            },
            .doc_start, .stream_end => self.replaceState(.doc_start),
            // Any other token was not consumed by the root node.
            else => return self.setError(.unexpected_token, token),
        }
        return Event.doc_end;
    }

    // ------------------------------------------------------------------
    // Nodes
    // ------------------------------------------------------------------

    fn parseNode(self: *Self, block: bool, indentless_seq: bool) ParserError!Event {
        const meta = try self.parseNodeProperties();
        const has_properties = meta.anchor != null or !std.mem.eql(u8, meta.tag, "?");
        const token = try self.peek();

        switch (token.type) {
            .alias => {
                // An alias cannot have an anchor or tag - it just references
                // another node
                if (has_properties) return self.setError(.unexpected_token, token);
                self.limit_checker.addAlias() catch {
                    return self.setError(.max_aliases_exceeded, token);
                };
                self.skip();
                self.popState();
                return Event{ .alias = token.value };
            },
            .scalar => {
                self.skip();
                self.popState();
                return Event{ .scalar = .{
                    .meta = meta,
                    .style = convertScalarStyle(token.style),
                    .value = token.value,
                } };
            },
            .flow_seq_start => {
                self.skip();
                self.replaceState(.flow_seq_first_entry);
                return Event{ .seq_start = meta };
            },
            .flow_map_start => {
                self.skip();
                self.replaceState(.flow_map_first_key);
                return Event{ .map_start = meta };
            },
            .block_seq_start => if (block) {
                self.skip();
                self.replaceState(.block_seq_entry);
                return Event{ .seq_start = meta };
            },
            .block_map_start => if (block) {
                self.skip();
                self.replaceState(.block_map_key);
                return Event{ .map_start = meta };
            },
            .block_entry => if (indentless_seq) {
                self.replaceState(.indentless_seq_entry);
                return Event{ .seq_start = meta };
            },
            else => {},
        }

        // Properties alone make an empty node. Without them there is nothing:
        // the states below check for a missing node themselves.
        if (!has_properties) return self.setError(.unexpected_token, token);
        self.popState();
        return Event{ .scalar = .{ .meta = meta, .style = .plain, .value = "" } };
    }

    /// Read the anchor and the tag of a node: at most one each, in any order.
    fn parseNodeProperties(self: *Self) ParserError!NodeMeta {
        var anchor: ?[]const u8 = null;
        var tag: ?[]const u8 = null;
        while (true) {
            const token = try self.peek();
            const property = switch (token.type) {
                .anchor => &anchor,
                .tag => &tag,
                // Use "?" for implicit/unresolved tags, "!" only for explicit
                // non-specific
                else => return .{ .tag = tag orelse "?", .anchor = anchor },
            };
            if (property.* != null) return self.setError(.unexpected_token, token);
            property.* = token.value;
            self.skip();
        }
    }

    fn emptyScalar() Event {
        return Event{ .scalar = .{ .meta = .{}, .style = .plain, .value = "" } };
    }

    /// Continue with `state` after the node in `node_state`.
    fn parseNodeThen(self: *Self, node_state: State, state: State) ParserError!Event {
        self.replaceState(state);
        try self.pushState(node_state);
        return self.parseNextEvent();
    }

    /// Continue with `state` after a node that is missing.
    fn emptyNodeThen(self: *Self, state: State) Event {
        self.replaceState(state);
        return emptyScalar();
    }

    // ------------------------------------------------------------------
    // Block collections
    // ------------------------------------------------------------------

    fn parseBlockSeqEntry(self: *Self) ParserError!Event {
        const token = try self.peek();
        self.skip();
        switch (token.type) {
            .block_entry => return switch ((try self.peek()).type) {
                .block_entry, .block_end => emptyScalar(),
                else => self.parseNodeThen(.block_node, .block_seq_entry),
            },
            .block_end => {
                self.popState();
                return Event.seq_end;
            },
            else => return self.setError(.unexpected_token, token),
        }
    }

    fn parseIndentlessSeqEntry(self: *Self) ParserError!Event {
        if ((try self.peek()).type != .block_entry) {
            self.popState();
            return Event.seq_end;
        }
        self.skip();
        return switch ((try self.peek()).type) {
            .block_entry, .key, .value, .block_end => emptyScalar(),
            else => self.parseNodeThen(.block_node, .indentless_seq_entry),
        };
    }

    fn parseBlockMapKey(self: *Self) ParserError!Event {
        const token = try self.peek();
        switch (token.type) {
            .key => {
                self.skip();
                return switch ((try self.peek()).type) {
                    .key, .value, .block_end => self.emptyNodeThen(.block_map_value),
                    else => self.parseNodeThen(.block_node_or_indentless_seq, .block_map_value),
                };
            },
            // A value without a key has an empty one.
            .value => return self.emptyNodeThen(.block_map_value),
            .block_end => {
                self.skip();
                self.popState();
                return Event.map_end;
            },
            else => return self.setError(.unexpected_token, token),
        }
    }

    fn parseBlockMapValue(self: *Self) ParserError!Event {
        if ((try self.peek()).type != .value) return self.emptyNodeThen(.block_map_key);
        self.skip();
        return switch ((try self.peek()).type) {
            .key, .value, .block_end => self.emptyNodeThen(.block_map_key),
            else => self.parseNodeThen(.block_node_or_indentless_seq, .block_map_key),
        };
    }

    // ------------------------------------------------------------------
    // Flow collections
    // ------------------------------------------------------------------

    /// Move over the comma before an entry of a flow collection. The first
    /// entry has none, and there is no empty entry.
    fn skipFlowEntry(self: *Self, first: bool) ParserError!void {
        if (!first) {
            const comma = try self.peek();
            if (comma.type != .flow_entry) return self.setError(.unexpected_token, comma);
            self.skip();
        }
        const token = try self.peek();
        if (token.type == .flow_entry) return self.setError(.unexpected_token, token);
    }

    fn parseFlowSeqEntry(self: *Self, first: bool) ParserError!Event {
        if ((try self.peek()).type != .flow_seq_end) try self.skipFlowEntry(first);

        switch ((try self.peek()).type) {
            .flow_seq_end => {
                self.skip();
                self.popState();
                return Event.seq_end;
            },
            // A mapping of one pair without braces. The value token stays: the
            // key before it is empty.
            .key, .value => |token_type| {
                if (token_type == .key) self.skip();
                self.replaceState(.flow_seq_entry);
                try self.pushState(.flow_seq_entry_map_key);
                return Event{ .map_start = .{} };
            },
            else => return self.parseNodeThen(.flow_node, .flow_seq_entry),
        }
    }

    fn parseFlowSeqEntryMapKey(self: *Self) ParserError!Event {
        return switch ((try self.peek()).type) {
            .value, .flow_entry, .flow_seq_end => self.emptyNodeThen(.flow_seq_entry_map_value),
            else => self.parseNodeThen(.flow_node, .flow_seq_entry_map_value),
        };
    }

    fn parseFlowSeqEntryMapValue(self: *Self) ParserError!Event {
        if ((try self.peek()).type != .value) return self.emptyNodeThen(.flow_seq_entry_map_end);
        self.skip();
        return switch ((try self.peek()).type) {
            .flow_entry, .flow_seq_end => self.emptyNodeThen(.flow_seq_entry_map_end),
            else => self.parseNodeThen(.flow_node, .flow_seq_entry_map_end),
        };
    }

    fn parseFlowMapKey(self: *Self, first: bool) ParserError!Event {
        if ((try self.peek()).type != .flow_map_end) try self.skipFlowEntry(first);

        if ((try self.peek()).type == .flow_map_end) {
            self.skip();
            self.popState();
            return Event.map_end;
        }
        if ((try self.peek()).type == .key) self.skip();
        return switch ((try self.peek()).type) {
            .value, .flow_entry, .flow_map_end => self.emptyNodeThen(.flow_map_value),
            else => self.parseNodeThen(.flow_node, .flow_map_value),
        };
    }

    fn parseFlowMapValue(self: *Self) ParserError!Event {
        if ((try self.peek()).type != .value) return self.emptyNodeThen(.flow_map_key);
        self.skip();
        return switch ((try self.peek()).type) {
            .flow_entry, .flow_map_end => self.emptyNodeThen(.flow_map_key),
            else => self.parseNodeThen(.flow_node, .flow_map_key),
        };
    }

    // ------------------------------------------------------------------
    // States and tokens
    // ------------------------------------------------------------------

    fn pushState(self: *Self, state: State) ParserError!void {
        self.state_stack.append(self.allocator, state) catch return error.OutOfMemory;
    }

    fn popState(self: *Self) void {
        _ = self.state_stack.pop();
    }

    /// Only for states that are on the stack, which all but `stream_start` are.
    fn replaceState(self: *Self, state: State) void {
        self.state_stack.items[self.state_stack.items.len - 1] = state;
    }

    /// Returns the current state, which is stream_start if the stack is empty.
    fn curState(self: *const Self) State {
        return self.state_stack.getLastOrNull() orelse .stream_start;
    }

    /// The next token. It stays the next one until `skip`.
    fn peek(self: *Self) ParserError!scanner.Token {
        if (self.current_token == null) {
            // No state goes on after the token `stream_end`, the last one.
            self.current_token = self.scan.nextToken() catch |err| return self.setScanError(err);
        }
        return self.current_token orelse error.ParseFailed;
    }

    fn skip(self: *Self) void {
        self.current_token = null;
    }

    fn setError(self: *Self, code: ErrorCode, token: scanner.Token) ParserError {
        self.last_error = ParseError{
            .code = code,
            .line = token.start_line,
            .col = token.start_col,
            .offset = token.start_offset,
        };
        return error.ParseFailed;
    }

    /// Set error from scanner error, using scanner's error position tracking
    fn setScanError(self: *Self, err: anyerror) ParserError {
        if (err == error.OutOfMemory) return error.OutOfMemory;

        // Get error info from scanner
        const err_info = self.scan.getErrorInfo();

        // Convert scanner error to error code
        const code: ErrorCode = switch (err) {
            error.UnexpectedCharacter => .unexpected_token,
            error.InvalidEscapeSequence => .invalid_escape,
            error.UnterminatedString => .unterminated_string,
            error.InvalidAnchorName => .invalid_anchor_name,
            error.InvalidTagHandle => .invalid_tag,
            error.InvalidDirective => .invalid_directive,
            error.UnsupportedYamlVersion => .unsupported_yaml_version,
            error.TabInIndentation => .tab_in_indentation,
            error.InvalidBlockScalarHeader => .invalid_block_scalar,
            error.InvalidUtf8 => .invalid_utf8,
            error.InputTooLarge, error.MaxExpansionExceeded => .input_too_large,
            error.ScalarTooLarge => .scalar_too_large,
            error.MaxDepthExceeded => .max_depth_exceeded,
            error.MaxNodesExceeded => .max_nodes_exceeded,
            error.MaxAliasesExceeded => .max_aliases_exceeded,
            else => .internal_error,
        };

        self.last_error = ParseError{
            .code = code,
            .line = err_info.line,
            .col = err_info.col,
            .offset = err_info.offset,
            .context = err_info.context,
        };

        return error.ParseFailed;
    }

    fn mapScanError(err: anyerror) ParserError {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return error.ParseFailed;
    }
};

fn convertScalarStyle(style: scanner.ScalarStyle) ScalarStyle {
    return switch (style) {
        .plain => .plain,
        .single_quoted => .single_quoted,
        .double_quoted => .double_quoted,
        .literal => .literal,
        .folded => .folded,
    };
}
