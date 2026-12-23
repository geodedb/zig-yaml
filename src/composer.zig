// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! YAML 1.2.2 Composer
//! Builds the document graph from parser events.

const std = @import("std");
const parser = @import("parser.zig");
const limits = @import("limits.zig");
const resolver = @import("resolver.zig");

pub const NodeId = u32;

pub const NodeMeta = struct {
    tag: []const u8 = "?",
    anchor: ?[]const u8 = null,
};

pub const ScalarStyle = parser.ScalarStyle;

pub const KVPair = struct { k: NodeId, v: NodeId };

/// Keys already seen in a mapping: their text, and whether that text occurred
/// as a string, as another type, or both (`"1"` and `1` are different keys).
const SeenKeys = std.StringHashMap(struct { string: bool = false, typed: bool = false });

pub const Node = union(enum) {
    s: struct {
        meta: NodeMeta,
        style: ScalarStyle,
        v: []const u8,
    },
    q: struct {
        meta: NodeMeta,
        items: []NodeId,
    },
    m: struct {
        meta: NodeMeta,
        items: []KVPair,
    },
    a: []const u8, // alias target name
};

pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    root: NodeId,
    nodes: std.ArrayList(Node),
    /// The last node with each anchor name
    anchors: std.StringHashMap(NodeId),
    /// The node that each alias node means: names can be used again. Null when
    /// no node before the alias had the name.
    aliases: std.AutoHashMapUnmanaged(NodeId, ?NodeId),
    /// The schema of the options with which the document was read
    schema: resolver.Schema,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Document {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .root = 0,
            .nodes = .empty,
            .anchors = std.StringHashMap(NodeId).init(allocator),
            .aliases = .empty,
            .schema = .core,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Document) void {
        self.nodes.deinit(self.allocator);
        self.anchors.deinit();
        self.aliases.deinit(self.allocator);
        self.arena.deinit();
    }

    pub fn node(self: *const Document, id: NodeId) *const Node {
        return &self.nodes.items[id];
    }

    pub fn addNode(self: *Document, n: Node) !NodeId {
        const id: NodeId = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, n);
        return id;
    }

    pub fn registerAnchor(self: *Document, name: []const u8, id: NodeId) !void {
        try self.anchors.put(name, id);
    }

    pub fn resolveAnchor(self: *const Document, name: []const u8) ?NodeId {
        return self.anchors.get(name);
    }

    /// The node that the alias node `id` means. An alias that was added by hand
    /// means the last node with its name.
    pub fn aliasTarget(self: *const Document, id: NodeId) ?NodeId {
        return self.aliases.get(id) orelse self.resolveAnchor(self.node(id).a);
    }
};

pub const ComposerError = error{
    UndefinedAnchor,
    DuplicateKey,
    MaxDepthExceeded,
    MaxNodesExceeded,
    OutOfMemory,
    ParseFailed,
    AliasCycle,
};

pub const Composer = struct {
    allocator: std.mem.Allocator,
    parse: parser.Parser,
    options: parser.ParseOptions,
    limit_checker: limits.LimitChecker,
    documents: std.ArrayList(Document),
    // Index (not pointer) into `documents`: the ArrayList reallocates as more
    // documents are appended in a multi-document stream, which would dangle a
    // stored pointer. An index stays valid across growth.
    current_doc: ?usize,

    // Reusable duplicate-key sets, one per nesting depth, for unique_keys
    // enforcement. Indexed by structural depth so sibling mappings reuse (and
    // clear) a set while a nested mapping uses its own — avoiding one heap
    // allocation per mapping. Sets are heap-boxed so the pointer handed to a
    // mapping stays valid while deeper mappings grow this pool.
    key_set_pool: std.ArrayList(*SeenKeys),

    /// The identities of the scalars that aliases as keys mean, for the current
    /// document. Many aliases to a long number would copy it many times.
    alias_key_identities: std.AutoHashMapUnmanaged(NodeId, resolver.KeyIdentity),

    // Error tracking
    last_error_line: u32,
    last_error_col: u32,
    last_error_name: []const u8,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, input: []const u8, opts: parser.ParseOptions) !Self {
        return Self{
            .allocator = allocator,
            .parse = try parser.Parser.init(allocator, input, opts),
            .options = opts,
            .limit_checker = limits.LimitChecker.initFromParseOptions(opts),
            .documents = .empty,
            .current_doc = null,
            .key_set_pool = .empty,
            .alias_key_identities = .empty,
            .last_error_line = 0,
            .last_error_col = 0,
            .last_error_name = "",
        };
    }

    pub fn deinit(self: *Self) void {
        self.parse.deinit();
        for (self.key_set_pool.items) |set| {
            set.deinit();
            self.allocator.destroy(set);
        }
        self.key_set_pool.deinit(self.allocator);
        self.alias_key_identities.deinit(self.allocator);
        for (self.documents.items) |*doc| {
            doc.deinit();
        }
        self.documents.deinit(self.allocator);
    }

    fn mapParserError(self: *Self, err: parser.ParserError) ComposerError {
        if (self.parse.getLastError()) |pe| {
            self.last_error_line = pe.line;
            self.last_error_col = pe.col;
        }
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ParseFailed => error.ParseFailed,
        };
    }

    pub fn composeAll(self: *Self) ComposerError![]Document {
        while (true) {
            const event = self.parse.nextEvent() catch |err| {
                return self.mapParserError(err);
            };

            switch (event) {
                .stream_start => {},
                .stream_end => break,
                .doc_start => {
                    var doc = Document.init(self.allocator);
                    doc.schema = self.options.schema;
                    self.alias_key_identities.clearRetainingCapacity();
                    try self.documents.append(self.allocator, doc);
                    self.current_doc = self.documents.items.len - 1;
                },
                .doc_end => {
                    self.current_doc = null;
                },
                else => {
                    if (self.current_doc) |idx| {
                        const doc = &self.documents.items[idx];
                        const root_id = try self.composeNode(event, doc);
                        doc.root = root_id;
                    }
                },
            }
        }

        return self.documents.items;
    }

    fn composeNode(self: *Self, event: parser.Event, doc: *Document) ComposerError!NodeId {
        self.limit_checker.addNode() catch return error.MaxNodesExceeded;

        switch (event) {
            .scalar => |s| {
                const meta = try self.dupeMeta(doc, s.meta);
                const node_id = try doc.addNode(.{ .s = .{
                    .meta = meta,
                    .style = s.style,
                    .v = try self.dupeInArena(doc, s.value),
                } });
                if (meta.anchor) |anchor| try doc.registerAnchor(anchor, node_id);
                return node_id;
            },
            .alias => |name| {
                // Store alias as special node type for graph preservation
                const node_id = try doc.addNode(.{ .a = try self.dupeInArena(doc, name) });
                try doc.aliases.put(self.allocator, node_id, doc.resolveAnchor(name));
                return node_id;
            },
            .seq_start => |event_meta| {
                self.limit_checker.pushDepth() catch return error.MaxDepthExceeded;
                defer self.limit_checker.popDepth();

                const meta = try self.dupeMeta(doc, event_meta);
                const node_id = try doc.addNode(.{ .q = .{ .meta = meta, .items = &.{} } });
                // The content can already use the anchor.
                if (meta.anchor) |anchor| try doc.registerAnchor(anchor, node_id);

                var items: std.ArrayList(NodeId) = .empty;
                defer items.deinit(self.allocator);

                while (true) {
                    const next = self.parse.nextEvent() catch |err| {
                        return self.mapParserError(err);
                    };

                    if (next == .seq_end) break;

                    const item_id = try self.composeNode(next, doc);
                    try items.append(self.allocator, item_id);
                }

                doc.nodes.items[node_id].q.items = try doc.arena.allocator().dupe(NodeId, items.items);
                return node_id;
            },
            .map_start => |event_meta| {
                self.limit_checker.pushDepth() catch return error.MaxDepthExceeded;
                defer self.limit_checker.popDepth();

                const meta = try self.dupeMeta(doc, event_meta);
                const node_id = try doc.addNode(.{ .m = .{ .meta = meta, .items = &.{} } });
                // The content can already use the anchor.
                if (meta.anchor) |anchor| try doc.registerAnchor(anchor, node_id);

                var items: std.ArrayList(KVPair) = .empty;
                defer items.deinit(self.allocator);

                // Tracks scalar key contents within this mapping to enforce
                // ParseOptions.unique_keys. The set is drawn from a per-depth
                // pool (cleared, not reallocated, between sibling mappings) so a
                // nested mapping gets its own set while this one stays valid.
                const seen_keys: ?*SeenKeys = if (self.options.unique_keys)
                    try self.keySetForDepth(self.limit_checker.current_depth)
                else
                    null;

                while (true) {
                    const key_event = self.parse.nextEvent() catch |err| {
                        return self.mapParserError(err);
                    };

                    if (key_event == .map_end) break;

                    const key_id = try self.composeNode(key_event, doc);

                    if (seen_keys) |set| {
                        try self.checkDuplicateKey(doc, key_id, set);
                    }

                    const val_event = self.parse.nextEvent() catch |err| {
                        return self.mapParserError(err);
                    };

                    const val_id = try self.composeNode(val_event, doc);

                    try items.append(self.allocator, KVPair{ .k = key_id, .v = val_id });
                }

                doc.nodes.items[node_id].m.items = try doc.arena.allocator().dupe(KVPair, items.items);
                return node_id;
            },
            // Not a node: the events are not nested properly. Taking it for an
            // empty scalar would never end after `.stream_end`.
            else => return error.ParseFailed,
        }
    }

    fn dupeMeta(self: *Self, doc: *Document, meta: parser.NodeMeta) ComposerError!NodeMeta {
        return .{
            .tag = try self.dupeInArena(doc, meta.tag),
            .anchor = if (meta.anchor) |a| try self.dupeInArena(doc, a) else null,
        };
    }

    fn dupeInArena(self: *Self, doc: *Document, s: []const u8) ![]const u8 {
        _ = self;
        return doc.arena.allocator().dupe(u8, s);
    }

    /// Return a cleared duplicate-key set for the given structural depth,
    /// growing the per-depth pool as needed. Sets are heap-boxed, so the
    /// returned pointer stays valid even when a deeper mapping grows the pool.
    /// Reusing one set per depth turns "one allocation per mapping" into "one
    /// allocation per distinct nesting depth" (bounded by max_depth).
    fn keySetForDepth(self: *Self, depth: u16) ComposerError!*SeenKeys {
        while (self.key_set_pool.items.len <= depth) {
            const set = try self.allocator.create(SeenKeys);
            errdefer self.allocator.destroy(set);
            set.* = SeenKeys.init(self.allocator);
            try self.key_set_pool.append(self.allocator, set);
        }
        const set = self.key_set_pool.items[depth];
        set.clearRetainingCapacity();
        return set;
    }

    /// Enforce ParseOptions.unique_keys for scalar mapping keys. Two keys are
    /// duplicates when they are both strings or both not strings, and have the
    /// same value: `a` and "a", or `1` and `0x1` are the same key, but `1` and
    /// "1" are not. An alias counts as the scalar that it means. Collections as
    /// keys are not compared. Returns error.DuplicateKey on a repeated key.
    fn checkDuplicateKey(self: *Self, doc: *Document, key_id: NodeId, seen: *SeenKeys) ComposerError!void {
        const id = switch (doc.node(key_id).*) {
            .a => doc.aliasTarget(key_id) orelse return,
            else => key_id,
        };
        const key = switch (doc.node(id).*) {
            .s => |s| s,
            else => return, // only scalar keys are deduplicated
        };
        const known = if (id != key_id) self.alias_key_identities.get(id) else null;
        const identity = known orelse
            try resolver.keyIdentity(doc.arena.allocator(), doc.schema, key.meta.tag, key.style, key.v);
        if (id != key_id and known == null) try self.alias_key_identities.put(self.allocator, id, identity);
        const gop = try seen.getOrPut(identity.text);
        if (!gop.found_existing) gop.value_ptr.* = .{};

        const already_seen = if (identity.is_string) &gop.value_ptr.string else &gop.value_ptr.typed;
        if (already_seen.*) {
            self.last_error_name = "duplicate key";
            return error.DuplicateKey;
        }
        already_seen.* = true;
    }

    pub fn getErrorLine(self: *const Self) u32 {
        return self.last_error_line;
    }

    pub fn getErrorCol(self: *const Self) u32 {
        return self.last_error_col;
    }

    pub fn getErrorName(self: *const Self) []const u8 {
        return self.last_error_name;
    }

    /// Get the parser's last error for more detailed error information
    pub fn getParserError(self: *const Self) ?parser.ParseError {
        return self.parse.getLastError();
    }
};

pub fn loadAll(allocator: std.mem.Allocator, input: []const u8, opts: parser.ParseOptions) ![]Document {
    var comp = try Composer.init(allocator, input, opts);
    defer comp.deinit();

    const docs = try comp.composeAll();

    // Move documents out
    var result = try allocator.alloc(Document, docs.len);
    for (docs, 0..) |doc, i| {
        result[i] = doc;
    }

    // Clear the ArrayList without freeing documents (they're now in result)
    comp.documents.items.len = 0;

    return result;
}
