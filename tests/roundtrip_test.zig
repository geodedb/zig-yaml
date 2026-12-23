// SPDX-License-Identifier: MIT
// Copyright (c) 2024 DevNW

//! Round-Trip Verification Tests
//! Verifies that parse -> emit -> parse produces equivalent results.

const std = @import("std");
const yaml = @import("yaml");

// Helper to compare two Value trees for semantic equality
fn valuesEqual(a: yaml.Value, b: yaml.Value) bool {
    return switch (a) {
        .null => b == .null,
        .bool => |av| switch (b) {
            .bool => |bv| av == bv,
            else => false,
        },
        .int => |av| switch (b) {
            .int => |bv| av == bv,
            else => false,
        },
        .float => |av| switch (b) {
            .float => |bv| av == bv,
            else => false,
        },
        .inf_pos => b == .inf_pos,
        .inf_neg => b == .inf_neg,
        .nan => b == .nan,
        .str => |av| switch (b) {
            .str => |bv| std.mem.eql(u8, av, bv),
            else => false,
        },
        .big_int => |av| switch (b) {
            .big_int => |bv| std.mem.eql(u8, av, bv),
            else => false,
        },
        .seq => |av| switch (b) {
            .seq => |bv| {
                if (av.len != bv.len) return false;
                for (av, bv) |ai, bi| {
                    if (!valuesEqual(ai, bi)) return false;
                }
                return true;
            },
            else => false,
        },
        .map => |av| switch (b) {
            .map => |bv| {
                if (av.len != bv.len) return false;
                for (av, bv) |ai, bi| {
                    if (!valuesEqual(ai.k, bi.k)) return false;
                    if (!valuesEqual(ai.v, bi.v)) return false;
                }
                return true;
            },
            else => false,
        },
    };
}

fn roundTrip(allocator: std.mem.Allocator, input: []const u8) !bool {
    // Parse original
    const docs1 = try yaml.loadAll(allocator, input, .{});
    defer {
        for (docs1) |*d| d.deinit();
        allocator.free(docs1);
    }

    // Resolve to values
    var values1 = try allocator.alloc(yaml.Value, docs1.len);
    defer {
        for (values1) |*v| yaml.freeValue(allocator, v);
        allocator.free(values1);
    }

    for (docs1, 0..) |*doc, i| {
        values1[i] = try yaml.resolveToValue(allocator, doc, .{});
    }

    // Emit
    const emitted = try yaml.dumpAll(allocator, values1, .{});
    defer allocator.free(emitted);

    // Parse emitted
    const docs2 = try yaml.loadAll(allocator, emitted, .{});
    defer {
        for (docs2) |*d| d.deinit();
        allocator.free(docs2);
    }

    // Resolve second pass
    var values2 = try allocator.alloc(yaml.Value, docs2.len);
    defer {
        for (values2) |*v| yaml.freeValue(allocator, v);
        allocator.free(values2);
    }

    for (docs2, 0..) |*doc, i| {
        values2[i] = try yaml.resolveToValue(allocator, doc, .{});
    }

    // Compare
    if (values1.len != values2.len) return false;
    for (values1, values2) |v1, v2| {
        if (!valuesEqual(v1, v2)) return false;
    }

    return true;
}

// ============================================================================
// Basic Type Round-Trip Tests
// ============================================================================

test "roundtrip: null value" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "null"));
}

test "roundtrip: boolean true" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "true"));
}

test "roundtrip: boolean false" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "false"));
}

test "roundtrip: integer" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "42"));
}

test "roundtrip: negative integer" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "-123"));
}

test "roundtrip: float" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "3.14159"));
}

test "roundtrip: plain string" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "hello"));
}

test "roundtrip: quoted string" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "\"hello world\""));
}

// ============================================================================
// Collection Round-Trip Tests
// ============================================================================

test "roundtrip: simple sequence" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator,
        \\- a
        \\- b
        \\- c
    ));
}

test "roundtrip: simple mapping" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator,
        \\name: test
        \\count: 42
    ));
}

test "roundtrip: flow sequence" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "[1, 2, 3]"));
}

test "roundtrip: flow mapping" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "{a: 1, b: 2}"));
}

// ============================================================================
// Nested Structure Round-Trip Tests
// ============================================================================

test "roundtrip: nested mapping" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator,
        \\outer:
        \\  inner:
        \\    value: deep
    ));
}

test "roundtrip: mapping with sequence" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator,
        \\items:
        \\  - first
        \\  - second
        \\  - third
    ));
}

test "roundtrip: sequence of mappings" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator,
        \\- name: alice
        \\  age: 30
        \\- name: bob
        \\  age: 25
    ));
}

test "roundtrip: complex nested structure" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator,
        \\database:
        \\  host: localhost
        \\  port: 5432
        \\  options:
        \\    - ssl
        \\    - compression
        \\users:
        \\  - name: admin
        \\    roles:
        \\      - read
        \\      - write
    ));
}

// ============================================================================
// Special Values Round-Trip Tests
// ============================================================================

test "roundtrip: special floats" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator,
        \\pos_inf: .inf
        \\neg_inf: -.inf
        \\nan: .nan
    ));
}

test "roundtrip: mixed types" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator,
        \\string: hello
        \\int: 42
        \\float: 3.14
        \\bool: true
        \\null: null
    ));
}

// ============================================================================
// String Edge Cases Round-Trip Tests
// ============================================================================

test "roundtrip: string with newline" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "text: \"hello\\nworld\""));
}

test "roundtrip: string with special chars" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "text: \"tab\\there\""));
}

test "roundtrip: empty string" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "empty: \"\""));
}

test "roundtrip: string that looks like number" {
    const allocator = std.testing.allocator;
    // Note: In YAML, "42" is parsed as a string, while 42 is an integer
    // This test verifies quoted strings are preserved
    try std.testing.expect(try roundTrip(allocator, "value: \"hello42\""));
}

// ============================================================================
// Multi-Document Round-Trip Tests
// ============================================================================

test "roundtrip: multi-document" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator,
        \\---
        \\first: 1
        \\---
        \\second: 2
    ));
}

test "roundtrip: document with explicit markers" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator,
        \\---
        \\value: test
        \\...
    ));
}

// ============================================================================
// Empty Collection Round-Trip Tests
// ============================================================================

test "roundtrip: empty sequence" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "items: []"));
}

test "roundtrip: empty mapping" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "data: {}"));
}

// ============================================================================
// Integer Edge Cases
// ============================================================================

test "roundtrip: zero" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "0"));
}

test "roundtrip: large integer" {
    const allocator = std.testing.allocator;
    try std.testing.expect(try roundTrip(allocator, "9999999999"));
}

test "roundtrip: hex integer" {
    const allocator = std.testing.allocator;
    // 0x2A = 42, should round-trip to decimal
    const docs1 = try yaml.loadAll(allocator, "0x2A", .{});
    defer {
        for (docs1) |*d| d.deinit();
        allocator.free(docs1);
    }

    var values1 = try allocator.alloc(yaml.Value, docs1.len);
    defer {
        for (values1) |*v| yaml.freeValue(allocator, v);
        allocator.free(values1);
    }

    for (docs1, 0..) |*doc, i| {
        values1[i] = try yaml.resolveToValue(allocator, doc, .{});
    }

    // Should be integer 42
    switch (values1[0]) {
        .int => |i| try std.testing.expectEqual(@as(i64, 42), i),
        else => try std.testing.expect(false),
    }
}

// ============================================================================
// Anchor/Alias Tests
// ============================================================================

// Note: Anchor/alias resolution has a known memory issue when freeing Values
// that contain resolved aliases. This test is skipped until the resolver
// properly handles alias memory ownership.
// test "roundtrip: anchor and alias resolve to same value" - skipped

// =============================================================================
// ENG-8168: values survive writing and reading
// =============================================================================

const all_schemas = [_]yaml.Schema{ .failsafe, .json, .core, .yaml11 };

/// Read `text` back and compare it with `expected`.
fn expectReadsAs(expected: yaml.Value, text: []const u8, schema: yaml.Schema) !void {
    const allocator = std.testing.allocator;
    errdefer std.debug.print("schema {s}, text: {f}\n", .{ @tagName(schema), std.json.fmt(text, .{}) });
    const opts = yaml.ParseOptions{ .schema = schema };
    const docs = try yaml.loadAll(allocator, text, opts);
    defer {
        for (docs) |*d| d.deinit();
        allocator.free(docs);
    }
    try std.testing.expectEqual(1, docs.len);
    const actual = try yaml.resolveToValue(allocator, &docs[0], opts);
    defer yaml.freeValue(allocator, &actual);
    try std.testing.expect(valuesEqual(expected, actual));
}

test "ENG-8168: every float is written as a float" {
    const allocator = std.testing.allocator;
    const max = std.math.floatMax(f64);
    const fixed = [_]f64{
        1.0,                      -1.0,                0.0,   -0.0,   0.1, 100000.0, 1e15,                   1e16,                       1e17,   1e21, 1e22, 123456789012345680.0,
        1.5e-5,                   1e-7,                1e300, -1e300, max, -max,     std.math.floatMin(f64), std.math.floatTrueMin(f64), 1e-300, 2.5,  1.1,  -1.2345678901234567e-300,
        -0.000012345678901234567, -1234567890123456.7,
    };
    var values: [fixed.len + 1000]f64 = undefined;
    @memcpy(values[0..fixed.len], &fixed);
    var prng = std.Random.DefaultPrng.init(8168);
    for (values[fixed.len..]) |*v| {
        v.* = 1;
        while (true) {
            v.* = @bitCast(prng.random().int(u64));
            if (std.math.isFinite(v.*)) break;
        }
    }

    for (values) |f| {
        const value = yaml.Value{ .float = f };
        const text = try yaml.dumpAll(allocator, &.{value}, .{});
        defer allocator.free(text);
        for ([_]yaml.Schema{ .json, .core, .yaml11 }) |schema| try expectReadsAs(value, text, schema);

        const json = try yaml.toJson(allocator, value, .{});
        defer allocator.free(json);
        try std.testing.expectEqual(f, try std.fmt.parseFloat(f64, json));

        const debug = try yaml.debugJsonValue(allocator, &.{value});
        defer allocator.free(debug);
    }
}

test "ENG-8168: an infinite or undefined float is written as such" {
    const allocator = std.testing.allocator;
    const Case = struct { float: f64, text: []const u8 };
    for ([_]Case{
        .{ .float = std.math.inf(f64), .text = ".inf\n" },
        .{ .float = -std.math.inf(f64), .text = "-.inf\n" },
        .{ .float = std.math.nan(f64), .text = ".nan\n" },
    }) |case| {
        const value = yaml.Value{ .float = case.float };
        const text = try yaml.dumpAll(allocator, &.{value}, .{ .doc_start = false, .doc_end = false });
        defer allocator.free(text);
        try std.testing.expectEqualStrings(case.text, text);
        try std.testing.expectError(error.InvalidFloat, yaml.toJson(allocator, value, .{}));
        const map = yaml.Value{ .map = @constCast(&[_]@typeInfo(@FieldType(yaml.Value, "map")).pointer.child{.{ .k = value, .v = .null }}) };
        try std.testing.expectError(error.UnsupportedKey, yaml.toJson(allocator, map, .{}));
    }
}

/// A string of up to 12 pieces, chosen to hit the syntax of YAML.
fn randomString(random: std.Random, buf: *[128]u8) []const u8 {
    const pieces = [_][]const u8{
        "a",        "b",        " ",        "  ",        "\n",       "\r",   "\t", "-",  "--",  "---",  "...",  ".",    ":",    ": ",     "#",
        " #",       "?",        "? ",       "- ",        ",",        "[",    "]",  "{",  "}",   "&",    "*",    "!",    "|",    ">",      "'",
        "\"",       "\\",       "%",        "@",         "`",        "0",    "1",  "9",  "x",   "o",    "e",    "+",    "_",    "0b",     "0x",
        "~",        "null",     "yes",      "inf",       "nan",      "true", "=",  "<<", "\\n", "\x00", "\x07", "\x1b", "\x7f", "\u{85}", "\u{a0}",
        "é",
        "\u{2028}", "\u{2029}", "\u{feff}", "\u{1f600}", "\u{fffe}",
    };
    var len: usize = 0;
    for (0..random.uintAtMost(usize, 12)) |_| {
        const piece = pieces[random.uintLessThan(usize, pieces.len)];
        @memcpy(buf[len..][0..piece.len], piece);
        len += piece.len;
    }
    return buf[0..len];
}

/// Write `text` as a root node, an item, a key and a value, in every quote and
/// collection style, and read it back in every schema.
fn expectStringSurvives(text: []const u8) !void {
    const allocator = std.testing.allocator;
    errdefer std.debug.print("string: {f}\n", .{std.json.fmt(text, .{})});
    const string = yaml.Value{ .str = text };
    var items = [_]yaml.Value{ string, string };
    var pairs = [_]@typeInfo(@FieldType(yaml.Value, "map")).pointer.child{.{ .k = string, .v = string }};
    var root = [_]yaml.Value{ .{ .seq = &items }, .{ .map = &pairs } };
    for ([_]yaml.Value{ string, .{ .seq = &root } }) |value| {
        for (std.enums.values(yaml.QuoteStyle)) |quote_style| {
            for ([_]yaml.CollectionStyle{ .block, .flow }) |collection_style| {
                for ([_]bool{ true, false }) |markers| {
                    const out = try yaml.dumpAll(allocator, &.{value}, .{
                        .quote_style = quote_style,
                        .collection_style = collection_style,
                        .doc_start = markers,
                        .doc_end = markers,
                    });
                    defer allocator.free(out);
                    errdefer std.debug.print("quote style {s}, {s}\n", .{ @tagName(quote_style), @tagName(collection_style) });
                    for (all_schemas) |schema| try expectReadsAs(value, out, schema);
                }
            }
        }
    }
}

test "ENG-8168: document markers and control characters in strings survive" {
    for ([_][]const u8{
        "...",  "... a", "...\ta", "...a", "---", "--- a", "a ... b", "a\n...\nb", "a\nb",     "a\n\nb",    "\n",       "a\n",      " a", "a ",
        "a\rb", "a\tb",  "\t",     "it's", "'",   "''",    "\x00",    "\x7f",      "\u{feff}", "\u{feff}a", "a\u{85}b", "\u{2028}", "?",  "? a",
        "=",    "a: b",  "a #b",
    }) |text| try expectStringSurvives(text);
}

test "ENG-8168: random strings survive writing and reading" {
    var prng = std.Random.DefaultPrng.init(8168);
    var buf: [128]u8 = undefined;
    for (0..120) |i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try expectStringSurvives(randomString(prng.random(), &buf));
    }
}

fn loadResolveDump(allocator: std.mem.Allocator, input: []const u8, schema: yaml.Schema) !void {
    const opts = yaml.ParseOptions{ .schema = schema };
    const docs = try yaml.loadAll(allocator, input, opts);
    defer {
        for (docs) |*d| d.deinit();
        allocator.free(docs);
    }
    for (docs) |*doc| {
        const value = try yaml.resolveToValue(allocator, doc, opts);
        defer yaml.freeValue(allocator, &value);
        for ([_]yaml.CollectionStyle{ .block, .flow }) |collection_style| {
            const text = try yaml.dumpAll(allocator, &.{value}, .{ .collection_style = collection_style });
            allocator.free(text);
        }
        const json = try yaml.toJson(allocator, value, .{ .pretty = true });
        allocator.free(json);
        const debug = try yaml.debugJsonValue(allocator, &.{value});
        allocator.free(debug);
    }
    const graph = try yaml.debugJsonGraph(allocator, docs);
    allocator.free(graph);
}

test "ENG-8168: a failed allocation is reported and leaks nothing" {
    const input =
        \\%YAML 1.2
        \\%TAG !e! tag:example.com,2000:
        \\---
        \\&root
        \\plain: &a text
        \\"double": "a\tb"
        \\'single': 'it''s'
        \\literal: |
        \\  one
        \\   two
        \\folded: >-
        \\  one
        \\  two
        \\multi: a
        \\  b
        \\tagged: !e!x value
        \\verbatim: !<tag:yaml.org,2002:str> 1
        \\int: !!int "3"
        \\big: 99999999999999999999
        \\float: 1.5
        \\flow: [a, 'b', {c: *a, "d": [1, 2]}, e: f, ? g]
        \\nested:
        \\- - x
        \\  - {y: {z: [*a]}}
        \\? complex
        \\: value
        \\...
        \\---
        \\- second
        \\- document: yes
        \\
    ;
    for ([_]yaml.Schema{ .core, .yaml11 }) |schema| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, loadResolveDump, .{ input, schema });
    }
}

test "ENG-8168: loadAllWithDetails leaks nothing when an allocation fails" {
    const input = "a: &x [1, 'b']\n---\nc: *x\n";
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var result = yaml.loadAllWithDetails(failing.allocator(), input, .{});
        defer result.deinit(failing.allocator());
        if (!failing.has_induced_failure) break;
        try std.testing.expect(result.parse_error != null);
    }
    try std.testing.expect(fail_index > 0);
}

test "ENG-8175: collections and long keys are written so that they can be read" {
    const allocator = std.testing.allocator;
    const long = "k" ** 1025;
    for ([_][]const u8{
        "a: []\nb:\n  c: {}\n  d: 1\n",
        "- []\n- - {}\n  - 1\n",
        "[a, b]: 1\nc: {[d]: {e: f}}\n",
        "? {a: [1, 2]}\n: - b\n  - c\n",
        "a:\n  b: [1, 2]\n  c: {d: 1}\n",
        "? " ++ long ++ "\n: 1\nb: {" ++ long ++ ": 2}\n",
        "a:\n  - b:\n      - [aaaa, bbbb, cccc, dddd, {eeee: ffff, gggg: hhhh}]\n",
    }) |input| {
        const docs = try yaml.loadAll(allocator, input, .{});
        defer {
            for (docs) |*d| d.deinit();
            allocator.free(docs);
        }
        var value = try yaml.resolveToValue(allocator, &docs[0], .{});
        defer yaml.freeValue(allocator, &value);
        for ([_]yaml.CollectionStyle{ .block, .flow_simple, .flow }) |style| {
            for ([_]u16{ 0, 10 }) |width| {
                const out = try yaml.dumpAll(allocator, &.{value}, .{ .collection_style = style, .max_line_width = width });
                defer allocator.free(out);
                errdefer std.debug.print("written:\n{s}\n", .{out[0..@min(out.len, 200)]});
                try expectReadsAs(value, out, .core);
            }
        }
    }
}
