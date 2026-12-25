// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! YAML 1.2.2 Schema Resolver
//! Resolves tags to values based on schema (failsafe, json, core).

const std = @import("std");
const composer = @import("composer.zig");
const parser = @import("parser.zig");
const limits = @import("limits.zig");
const integer = @import("integer.zig");
const float_text = @import("float_text.zig");

pub const Schema = parser.Schema;

pub const ValueKVPair = struct { k: Value, v: Value };

pub const Value = union(enum) {
    null,
    bool: bool,
    int: i64,
    /// An integer that does not fit an i64, as `-?[1-9][0-9]*`
    big_int: []const u8,
    float: f64,
    inf_pos,
    inf_neg,
    nan,
    str: []const u8,
    seq: []Value,
    map: []ValueKVPair,
};

pub const ResolveError = error{
    UndefinedAnchor,
    AliasCycle,
    MaxDepthExceeded,
    MaxNodesExceeded,
    MaxExpansionExceeded,
    /// The text of a scalar does not match its explicit tag (`!!int x`)
    InvalidTaggedScalar,
    /// An integer in another base than 10 with more than
    /// `integer.max_converted_digits` digits
    IntegerTooLong,
    OutOfMemory,
};

pub fn resolveToValue(allocator: std.mem.Allocator, doc: *const composer.Document, opts: parser.ParseOptions) ResolveError!Value {
    var resolver = Resolver.init(allocator, doc, opts);
    defer resolver.deinit();
    return try resolver.resolve(doc.root);
}

/// The value of a scalar that is not a string. Does not own memory.
pub const Typed = union(enum) {
    null,
    bool: bool,
    int: i64,
    /// Does not fit an i64
    big_int: integer.Literal,
    float: f64,
    inf_pos,
    inf_neg,
    nan,

    fn fromInteger(literal: integer.Literal) Typed {
        return if (literal.toI64()) |v| .{ .int = v } else .{ .big_int = literal };
    }

    fn toValue(self: Typed, allocator: std.mem.Allocator) error{ OutOfMemory, IntegerTooLong }!Value {
        return switch (self) {
            .big_int => |literal| .{ .big_int = try literal.toDecimal(allocator) },
            inline else => |payload, tag| @unionInit(Value, @tagName(tag), payload),
        };
    }

    /// A text that is the same for the same value only, whatever its notation.
    fn canonicalText(self: Typed, allocator: std.mem.Allocator) error{ OutOfMemory, IntegerTooLong }![]const u8 {
        var buf: [float_text.max_len]u8 = undefined;
        return switch (self) {
            .null => "null",
            .bool => |b| if (b) "true" else "false",
            .int => |i| std.fmt.allocPrint(allocator, "{d}", .{i}),
            .big_int => |literal| literal.toDecimal(allocator),
            // The prefix keeps 1.0 apart from 1.
            .float => |f| std.fmt.allocPrint(allocator, "f{s}", .{float_text.format(&buf, f)}),
            .inf_pos => ".inf",
            .inf_neg => "-.inf",
            .nan => ".nan",
        };
    }
};

/// Recursively free all allocations inside a Value
pub fn freeValue(allocator: std.mem.Allocator, value: *const Value) void {
    switch (value.*) {
        .str => |s| allocator.free(s),
        .big_int => |s| allocator.free(s),
        .seq => |items| {
            for (items) |*item| {
                freeValue(allocator, item);
            }
            allocator.free(items);
        },
        .map => |items| {
            for (items) |*pair| {
                freeValue(allocator, &pair.k);
                freeValue(allocator, &pair.v);
            }
            allocator.free(items);
        },
        else => {},
    }
}

const Resolver = struct {
    allocator: std.mem.Allocator,
    doc: *const composer.Document,
    schema: Schema,
    visiting: std.AutoHashMap(composer.NodeId, void),
    // Resource budgets. The resolved Value tree is materialized independently
    // of the document graph (aliases are expanded by re-resolving their target
    // subtree), so the budgets enforced by the composer on the *graph* do not
    // bound the *expanded tree*. These do.
    max_nodes: u32,
    nodes_produced: u32,
    max_depth: u16,
    depth: u16,
    limit_checker: limits.LimitChecker,
    /// Number of aliases being expanded around the current node.
    alias_depth: u32,

    fn init(allocator: std.mem.Allocator, doc: *const composer.Document, opts: parser.ParseOptions) Resolver {
        return .{
            .allocator = allocator,
            .doc = doc,
            .schema = opts.schema,
            .visiting = std.AutoHashMap(composer.NodeId, void).init(allocator),
            .max_nodes = opts.max_nodes,
            .nodes_produced = 0,
            .max_depth = limits.effectiveMaxDepth(opts.max_depth),
            .depth = 0,
            .limit_checker = limits.LimitChecker.initFromParseOptions(opts),
            .alias_depth = 0,
        };
    }

    fn deinit(self: *Resolver) void {
        self.visiting.deinit();
    }

    /// Account for one materialized Value node. Bounds alias-expansion
    /// amplification (billion-laughs): each expanded node is counted, so a
    /// tiny input that expands to millions of nodes trips this budget instead
    /// of exhausting memory.
    fn countNode(self: *Resolver) ResolveError!void {
        if (self.nodes_produced >= self.max_nodes) return error.MaxNodesExceeded;
        self.nodes_produced += 1;
    }

    /// Enter one level of nesting. Bounds native-stack recursion depth of the
    /// resolved tree, which can exceed the graph depth via chained aliases.
    fn enterDepth(self: *Resolver) ResolveError!void {
        if (self.depth >= self.max_depth) return error.MaxDepthExceeded;
        self.depth += 1;
    }

    fn resolve(self: *Resolver, node_id: composer.NodeId) ResolveError!Value {
        // Cycle detection: a node referenced while it is still being resolved
        // (e.g. an anchor that aliases an ancestor) is a true cycle.
        if (self.visiting.contains(node_id)) {
            return error.AliasCycle;
        }

        try self.visiting.put(node_id, {});
        defer _ = self.visiting.remove(node_id);

        const n = self.doc.node(node_id);
        switch (n.*) {
            .s => |s| {
                try self.countNode();
                // Text outside of aliases is bounded by the input already.
                if (self.alias_depth > 0) try self.limit_checker.addExpansion(s.v.len);
                return try self.resolveScalar(s.meta.tag, s.style, s.v);
            },
            .q => |q| return try self.resolveSeq(q),
            .m => |m| return try self.resolveMap(m),
            .a => {
                // An alias produces an independent copy of its target subtree
                // (no shared pointers), so the resulting Value tree is a true
                // tree that freeValue can own and release exactly once.
                const target_id = self.doc.aliasTarget(node_id) orelse return error.UndefinedAnchor;
                self.alias_depth += 1;
                defer self.alias_depth -= 1;
                return try self.resolve(target_id);
            },
        }
    }

    fn resolveScalar(self: *Resolver, tag: []const u8, style: composer.ScalarStyle, value: []const u8) ResolveError!Value {
        // Explicit tags override schema resolution
        if (!isNonSpecificTag(tag)) {
            return try self.resolveExplicitTag(tag, value);
        }

        if (!isStringByStyle(tag, style)) {
            if (resolvePlain(self.schema, value)) |typed| return typed.toValue(self.allocator);
        }
        return Value{ .str = try self.allocator.dupe(u8, value) };
    }

    fn resolveExplicitTag(self: *Resolver, tag: []const u8, value: []const u8) ResolveError!Value {
        if (isTypedTag(tag)) {
            const typed = resolveTagged(self.schema, tag, value) orelse return error.InvalidTaggedScalar;
            return typed.toValue(self.allocator);
        }
        // `!!str`, or an unknown tag, which is treated as a string
        return Value{ .str = try self.allocator.dupe(u8, value) };
    }

    fn resolveSeq(self: *Resolver, q: anytype) ResolveError!Value {
        try self.countNode();
        try self.enterDepth();
        defer self.depth -= 1;

        var items = try self.allocator.alloc(Value, q.items.len);
        var resolved_count: usize = 0;
        errdefer {
            // Clean up already resolved items on error
            for (items[0..resolved_count]) |*item| {
                freeValue(self.allocator, item);
            }
            self.allocator.free(items);
        }
        for (q.items, 0..) |item_id, i| {
            items[i] = try self.resolve(item_id);
            resolved_count = i + 1;
        }
        return Value{ .seq = items };
    }

    fn resolveMap(self: *Resolver, m: anytype) ResolveError!Value {
        try self.countNode();
        try self.enterDepth();
        defer self.depth -= 1;

        var items = try self.allocator.alloc(ValueKVPair, m.items.len);
        var resolved_count: usize = 0;
        var pending_key: ?Value = null;
        errdefer {
            // Clean up pending key if we failed while resolving value
            if (pending_key) |*k| {
                freeValue(self.allocator, k);
            }
            // Clean up already resolved pairs on error
            for (items[0..resolved_count]) |*pair| {
                freeValue(self.allocator, &pair.k);
                freeValue(self.allocator, &pair.v);
            }
            self.allocator.free(items);
        }
        for (m.items, 0..) |item, i| {
            const key = try self.resolve(item.k);
            pending_key = key;
            const val = try self.resolve(item.v);
            pending_key = null;
            items[i] = ValueKVPair{
                .k = key,
                .v = val,
            };
            resolved_count = i + 1;
        }
        return Value{ .map = items };
    }
};

/// Whether `tag` leaves the type of a node open ("!" or "?").
pub fn isNonSpecificTag(tag: []const u8) bool {
    return std.mem.eql(u8, tag, "!") or std.mem.eql(u8, tag, "?");
}

/// Whether a scalar without a specific tag is a string whatever its text.
///
/// YAML 1.2.2, 3.3.2: a non-plain scalar (quoted, literal, folded) has the
/// non-specific tag "!", and "!" resolves to a string. Only a plain scalar
/// without "!" is resolved by the schema.
pub fn isStringByStyle(tag: []const u8, style: composer.ScalarStyle) bool {
    return style != .plain or std.mem.eql(u8, tag, "!");
}

/// Resolve the text of a plain, untagged scalar under `schema`. Returns null
/// when it is a string. Does not allocate: a `.big_int` borrows `value`.
pub fn resolvePlain(schema: Schema, value: []const u8) ?Typed {
    return switch (schema) {
        .failsafe => null,
        .json => resolveJsonSchema(value),
        .core => resolveCoreSchema(value),
        .yaml11 => resolveYaml11Schema(value),
    };
}

const null_tag = "tag:yaml.org,2002:null";
const bool_tag = "tag:yaml.org,2002:bool";
const int_tag = "tag:yaml.org,2002:int";
const float_tag = "tag:yaml.org,2002:float";

/// Whether scalars with this tag have another type than string.
fn isTypedTag(tag: []const u8) bool {
    for ([_][]const u8{ null_tag, bool_tag, int_tag, float_tag }) |typed| {
        if (std.mem.eql(u8, tag, typed)) return true;
    }
    return false;
}

/// Resolve the text of a scalar with a typed tag, whatever its style. Returns
/// null when the text is no value of that type.
fn resolveTagged(schema: Schema, tag: []const u8, value: []const u8) ?Typed {
    if (std.mem.eql(u8, tag, null_tag)) {
        // An empty node has no text to compare.
        const is_null = value.len == 0 or switch (schema) {
            .json => std.mem.eql(u8, value, "null"),
            .failsafe, .core, .yaml11 => isNull(value),
        };
        return if (is_null) .null else null;
    }
    if (std.mem.eql(u8, tag, bool_tag)) {
        const b = switch (schema) {
            .json => parseBoolJson(value),
            .yaml11 => parseBool11(value),
            // The failsafe schema has no booleans of its own.
            .failsafe, .core => parseBool(value),
        };
        return .{ .bool = b orelse return null };
    }
    if (std.mem.eql(u8, tag, int_tag)) {
        if (schema == .yaml11) return parseInt11(value);
        return .fromInteger(integer.parse(.tagged, value) orelse return null);
    }
    const float = if (schema == .yaml11) parseFloat11(value) else parseFloat(value);
    return float orelse parseIntegralFloat(value);
}

/// What makes two scalar keys the same key: whether they are strings, and
/// their text without differences of notation (`0x1` and `1`).
pub const KeyIdentity = struct { is_string: bool, text: []const u8 };

/// The identity of a key with this tag, style and text. The text is `value`,
/// static or allocated with `arena`.
pub fn keyIdentity(arena: std.mem.Allocator, schema: Schema, tag: []const u8, style: composer.ScalarStyle, value: []const u8) error{OutOfMemory}!KeyIdentity {
    const typed = if (!isNonSpecificTag(tag)) tagged: {
        if (!isTypedTag(tag)) return .{ .is_string = true, .text = value };
        break :tagged resolveTagged(schema, tag, value);
    } else plain: {
        if (isStringByStyle(tag, style)) return .{ .is_string = true, .text = value };
        break :plain resolvePlain(schema, value) orelse return .{ .is_string = true, .text = value };
    };
    // Resolving the document reports what has no value here.
    const text = if (typed) |t| t.canonicalText(arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.IntegerTooLong => value,
    } else value;
    return .{ .is_string = false, .text = text };
}

pub fn isNull(value: []const u8) bool {
    for ([_][]const u8{ "", "~", "null", "Null", "NULL" }) |text| {
        if (std.mem.eql(u8, value, text)) return true;
    }
    return false;
}

fn resolveJsonSchema(value: []const u8) ?Typed {
    // JSON schema: only JSON-legal tokens resolve. null, true, false;
    // decimal integers (no 0x/0o, no leading zero); JSON-number floats.
    // Everything else (hex/octal ints, hex floats, inf/nan, yes/no) stays
    // a string.
    if (std.mem.eql(u8, value, "null")) {
        return .null;
    }
    if (parseBoolJson(value)) |b| return Typed{ .bool = b };
    if (integer.parse(.json, value)) |literal| return .fromInteger(literal);
    if (parseJsonFloat(value)) |v| {
        return Typed{ .float = v };
    }
    return null;
}

fn resolveCoreSchema(value: []const u8) ?Typed {
    if (isNull(value)) return .null;

    // Boolean variants
    if (parseBool(value)) |b| {
        return Typed{ .bool = b };
    }

    // Integer: core grammar is [-+]?[0-9]+ (no leading zero), 0o[0-7]+,
    // 0x[0-9a-fA-F]+. A leading-zero decimal like 0755 is NOT a core
    // integer and falls through to string. Values that match the grammar
    // but exceed i64 are preserved as big_int.
    if (integer.parse(.core, value)) |literal| return .fromInteger(literal);

    // Float (including .inf, .nan)
    if (parseFloat(value)) |v| return v;

    return null; // string
}

/// YAML 1.1 schema resolution
/// Supports additional boolean literals (yes/no, on/off), 0-prefix octal,
/// binary numbers, and sexagesimal notation.
fn resolveYaml11Schema(value: []const u8) ?Typed {
    if (isNull(value)) return .null;

    // YAML 1.1 boolean variants (case-insensitive)
    if (parseBool11(value)) |b| {
        return Typed{ .bool = b };
    }

    // Integer (decimal, octal with 0 prefix, hex, binary, sexagesimal)
    if (parseInt11(value)) |v| return v;

    // Float (including .inf, .nan, sexagesimal floats)
    if (parseFloat11(value)) |v| return v;

    return null; // string
}

fn parseSpecialFloat(value: []const u8) ?Typed {
    // Check for infinity
    if (std.mem.eql(u8, value, ".inf") or
        std.mem.eql(u8, value, ".Inf") or
        std.mem.eql(u8, value, ".INF") or
        std.mem.eql(u8, value, "+.inf") or
        std.mem.eql(u8, value, "+.Inf") or
        std.mem.eql(u8, value, "+.INF"))
    {
        return .inf_pos;
    }
    if (std.mem.eql(u8, value, "-.inf") or
        std.mem.eql(u8, value, "-.Inf") or
        std.mem.eql(u8, value, "-.INF"))
    {
        return .inf_neg;
    }
    // Check for NaN
    if (std.mem.eql(u8, value, ".nan") or
        std.mem.eql(u8, value, ".NaN") or
        std.mem.eql(u8, value, ".NAN"))
    {
        return .nan;
    }
    return null;
}

fn parseFloat11(value: []const u8) ?Typed {
    if (parseSpecialFloat(value)) |v| return v;
    // Sexagesimal float (e.g., 1:30:00.5)
    return .{ .float = parseStdFloat(value) orelse parseSexagesimalFloat(value) orelse return null };
}

/// The floats of the core schema.
fn parseFloat(value: []const u8) ?Typed {
    // Allowed in YAML 1.1 only, but std.fmt.parseFloat reads it.
    if (std.mem.indexOfScalar(u8, value, '_') != null) return null;
    if (parseSpecialFloat(value)) |v| return v;
    return .{ .float = parseStdFloat(value) orelse return null };
}

/// The booleans of the core schema.
pub fn parseBool(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "true") or
        std.mem.eql(u8, value, "True") or
        std.mem.eql(u8, value, "TRUE"))
    {
        return true;
    }
    if (std.mem.eql(u8, value, "false") or
        std.mem.eql(u8, value, "False") or
        std.mem.eql(u8, value, "FALSE"))
    {
        return false;
    }
    return null;
}

fn parseBoolJson(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return null;
}

const Signed = struct { negative: bool, digits: []const u8 };

/// Split off the optional sign of a number. Returns null when nothing or a
/// second sign follows: `--1` is not a number.
fn splitSign(value: []const u8) ?Signed {
    const has_sign = value.len > 0 and (value[0] == '+' or value[0] == '-');
    const digits = if (has_sign) value[1..] else value;
    if (digits.len == 0 or digits[0] == '+' or digits[0] == '-') return null;
    return .{ .negative = has_sign and value[0] == '-', .digits = digits };
}

/// Decimal digits with an optional sign, which `!!float` makes a float.
fn parseIntegralFloat(value: []const u8) ?Typed {
    const signed = splitSign(value) orelse return null;
    for (signed.digits) |c| if (!std.ascii.isDigit(c)) return null;
    return Typed{ .float = std.fmt.parseFloat(f64, value) catch return null };
}

fn parseStdFloat(value: []const u8) ?f64 {
    // Must contain . or e/E to be a float (not just an integer). Reject hex
    // floats (0x.../p-exponents): the core/json float grammar is decimal only,
    // and std.fmt.parseFloat would otherwise accept them.
    var has_dot = false;
    var has_exp = false;
    for (value) |c| {
        if (c == 'x' or c == 'X' or c == 'p' or c == 'P') return null;
        if (c == '.') has_dot = true;
        if (c == 'e' or c == 'E') has_exp = true;
    }
    if (!has_dot and !has_exp) return null;

    return std.fmt.parseFloat(f64, value) catch null;
}

/// Parse a JSON-number float: -?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?
/// requiring a fraction or exponent (otherwise it is an integer). Rejects hex
/// floats, leading `+`, and Infinity/NaN.
fn parseJsonFloat(value: []const u8) ?f64 {
    if (value.len == 0) return null;
    var i: usize = 0;
    if (value[i] == '-') i += 1;
    if (i >= value.len) return null;

    // Integer part: 0 alone, or [1-9][0-9]*
    if (value[i] == '0') {
        i += 1;
    } else if (value[i] >= '1' and value[i] <= '9') {
        while (i < value.len and std.ascii.isDigit(value[i])) i += 1;
    } else return null;

    var has_frac = false;
    var has_exp = false;
    if (i < value.len and value[i] == '.') {
        has_frac = true;
        i += 1;
        if (i >= value.len or !std.ascii.isDigit(value[i])) return null;
        while (i < value.len and std.ascii.isDigit(value[i])) i += 1;
    }
    if (i < value.len and (value[i] == 'e' or value[i] == 'E')) {
        has_exp = true;
        i += 1;
        if (i < value.len and (value[i] == '+' or value[i] == '-')) i += 1;
        if (i >= value.len or !std.ascii.isDigit(value[i])) return null;
        while (i < value.len and std.ascii.isDigit(value[i])) i += 1;
    }
    if (i != value.len) return null; // trailing junk
    if (!has_frac and !has_exp) return null; // it's an integer, not a float
    return std.fmt.parseFloat(f64, value) catch null;
}

// ============================================================================
// YAML 1.1 Compatibility Functions
// ============================================================================

/// Parse YAML 1.1 boolean literals (case-insensitive)
/// Accepts: true/false, yes/no, on/off, y/n
fn parseBool11(value: []const u8) ?bool {
    // True variants
    if (std.ascii.eqlIgnoreCase(value, "true") or
        std.ascii.eqlIgnoreCase(value, "yes") or
        std.ascii.eqlIgnoreCase(value, "on") or
        std.ascii.eqlIgnoreCase(value, "y"))
    {
        return true;
    }
    // False variants
    if (std.ascii.eqlIgnoreCase(value, "false") or
        std.ascii.eqlIgnoreCase(value, "no") or
        std.ascii.eqlIgnoreCase(value, "off") or
        std.ascii.eqlIgnoreCase(value, "n"))
    {
        return false;
    }
    return null;
}

/// Parse YAML 1.1 integers (decimal, 0-prefix octal, 0x hex, 0b binary, sexagesimal)
fn parseInt11(value: []const u8) ?Typed {
    // Check for sexagesimal (contains colons with digits, e.g., 1:30:00)
    if (std.mem.indexOfScalar(u8, value, ':') != null) {
        const signed = splitSign(value) orelse return null;
        const v = parseSexagesimal(signed.digits) orelse return null;
        return .{ .int = if (signed.negative) -v else v }; // digits only, so v >= 0
    }
    return .fromInteger(integer.parse(.yaml11, value) orelse return null);
}

/// Parse sexagesimal integer (base 60): 1:30:00 = 1*3600 + 30*60 + 0 = 5400.
/// Uses checked arithmetic; on overflow returns null so the caller falls
/// through to treating the scalar as a string (never panics or wraps).
fn parseSexagesimal(value: []const u8) ?i64 {
    var result: i64 = 0;
    var current: i64 = 0;
    var has_digit = false;

    for (value) |c| {
        if (c == ':') {
            if (!has_digit) return null; // Empty segment
            result = std.math.add(i64, std.math.mul(i64, result, 60) catch return null, current) catch return null;
            current = 0;
            has_digit = false;
        } else if (std.ascii.isDigit(c)) {
            current = std.math.add(i64, std.math.mul(i64, current, 10) catch return null, @as(i64, c - '0')) catch return null;
            has_digit = true;
        } else {
            return null; // Invalid character
        }
    }

    if (!has_digit) return null; // Trailing colon or empty
    return std.math.add(i64, std.math.mul(i64, result, 60) catch return null, current) catch return null;
}

/// Parse sexagesimal float (base 60 with decimal part): 1:30:00.5
fn parseSexagesimalFloat(value: []const u8) ?f64 {
    // Must contain a colon to be sexagesimal
    const colon_pos = std.mem.indexOfScalar(u8, value, ':') orelse return null;
    _ = colon_pos;

    // Find the decimal point if present
    const dot_pos = std.mem.indexOfScalar(u8, value, '.');

    var int_part: []const u8 = undefined;
    var frac_part: ?[]const u8 = null;

    if (dot_pos) |dp| {
        int_part = value[0..dp];
        frac_part = value[dp + 1 ..];
    } else {
        int_part = value;
    }

    // Parse the integer part as sexagesimal
    const int_val = parseSexagesimal(int_part) orelse return null;
    var result = @as(f64, @floatFromInt(int_val));

    // Add fractional part if present
    if (frac_part) |fp| {
        for (fp) |c| if (!std.ascii.isDigit(c)) return null; // no sign, exponent or `inf`
        const frac = std.fmt.parseFloat(f64, fp) catch return null;
        var divisor: f64 = 1.0;
        for (0..fp.len) |_| {
            divisor *= 10.0;
        }
        result += frac / divisor;
    }

    return result;
}

/// Get canonical tag for a resolved value (for debug output)
pub fn getCanonicalTag(value: Typed) []const u8 {
    return switch (value) {
        .null => "!!null",
        .bool => "!!bool",
        .int, .big_int => "!!int",
        .float, .inf_pos, .inf_neg, .nan => "!!float",
    };
}

// ============================================================================
// Tests
// ============================================================================

test "resolver: YAML 1.1 boolean yes/no" {
    try std.testing.expect(parseBool11("yes").? == true);
    try std.testing.expect(parseBool11("Yes").? == true);
    try std.testing.expect(parseBool11("YES").? == true);
    try std.testing.expect(parseBool11("no").? == false);
    try std.testing.expect(parseBool11("No").? == false);
    try std.testing.expect(parseBool11("NO").? == false);
}

test "resolver: YAML 1.1 boolean on/off" {
    try std.testing.expect(parseBool11("on").? == true);
    try std.testing.expect(parseBool11("On").? == true);
    try std.testing.expect(parseBool11("ON").? == true);
    try std.testing.expect(parseBool11("off").? == false);
    try std.testing.expect(parseBool11("Off").? == false);
    try std.testing.expect(parseBool11("OFF").? == false);
}

test "resolver: YAML 1.1 boolean y/n" {
    try std.testing.expect(parseBool11("y").? == true);
    try std.testing.expect(parseBool11("Y").? == true);
    try std.testing.expect(parseBool11("n").? == false);
    try std.testing.expect(parseBool11("N").? == false);
}

test "resolver: YAML 1.1 boolean true/false" {
    try std.testing.expect(parseBool11("true").? == true);
    try std.testing.expect(parseBool11("True").? == true);
    try std.testing.expect(parseBool11("TRUE").? == true);
    try std.testing.expect(parseBool11("false").? == false);
    try std.testing.expect(parseBool11("False").? == false);
    try std.testing.expect(parseBool11("FALSE").? == false);
}

test "resolver: YAML 1.1 octal with leading zero" {
    // 0755 = 493 in decimal
    try std.testing.expectEqual(Typed{ .int = 493 }, parseInt11("0755").?);
    // 010 = 8 in decimal
    try std.testing.expectEqual(Typed{ .int = 8 }, parseInt11("010").?);
    // Negative
    try std.testing.expectEqual(Typed{ .int = -493 }, parseInt11("-0755").?);
}

test "resolver: YAML 1.1 binary integers" {
    try std.testing.expectEqual(Typed{ .int = 5 }, parseInt11("0b101").?);
    try std.testing.expectEqual(Typed{ .int = 255 }, parseInt11("0b11111111").?);
    try std.testing.expectEqual(Typed{ .int = 15 }, parseInt11("0B1111").?);
    try std.testing.expectEqual(Typed{ .int = -5 }, parseInt11("-0b101").?);
}

test "resolver: YAML 1.1 sexagesimal integers" {
    // 1:30:00 = 1*3600 + 30*60 + 0 = 5400
    try std.testing.expectEqual(Typed{ .int = 5400 }, parseInt11("1:30:00").?);
    // 1:30 = 1*60 + 30 = 90
    try std.testing.expectEqual(Typed{ .int = 90 }, parseInt11("1:30").?);
    // 10:20:30 = 10*3600 + 20*60 + 30 = 37230
    try std.testing.expectEqual(Typed{ .int = 37230 }, parseInt11("10:20:30").?);
    // Negative
    try std.testing.expectEqual(Typed{ .int = -90 }, parseInt11("-1:30").?);
}

test "resolver: YAML 1.1 underscores in integers" {
    try std.testing.expectEqual(Typed{ .int = 1000000 }, parseInt11("1_000_000").?);
    try std.testing.expectEqual(Typed{ .int = -1000 }, parseInt11("-1_000").?);
}

test "resolver: YAML 1.1 sexagesimal floats" {
    // 1:30 as float = 90.0
    try std.testing.expectApproxEqAbs(@as(f64, 90.0), parseSexagesimalFloat("1:30").?, 0.001);
    // 1:30.5 = 90.5
    try std.testing.expectApproxEqAbs(@as(f64, 90.5), parseSexagesimalFloat("1:30.5").?, 0.001);
}

test "resolver: YAML 1.2 core integers still work" {
    // YAML 1.2 octal with 0o prefix
    try std.testing.expectEqual(Typed{ .int = 493 }, resolveCoreSchema("0o755").?);
    try std.testing.expectEqual(Typed{ .int = 255 }, resolveCoreSchema("0xff").?);
    try std.testing.expectEqual(Typed{ .int = 42 }, resolveCoreSchema("42").?);
}

test "resolver: parseInt11 handles hex" {
    try std.testing.expectEqual(Typed{ .int = 255 }, parseInt11("0xff").?);
    try std.testing.expectEqual(Typed{ .int = 16 }, parseInt11("0x10").?);
    try std.testing.expectEqual(Typed{ .int = -255 }, parseInt11("-0xFF").?);
}
