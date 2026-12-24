// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! ENG-8177: the compile-time parser reads what the runtime parser reads, or
//! refuses it.

const std = @import("std");
const yaml = @import("yaml");

const testing = std.testing;

fn expectSame(input: []const u8, expected: yaml.Value, actual: yaml.ComptimeValue) !void {
    errdefer std.debug.print("input: {f}\n", .{std.json.fmt(input, .{})});
    switch (actual) {
        .null => try testing.expect(expected == .null),
        .bool => |b| try testing.expectEqual(expected.bool, b),
        .int => |i| try testing.expectEqual(expected.int, i),
        .str => |s| switch (expected) {
            .str, .big_int => |text| try testing.expectEqualStrings(text, s),
            // Has no type at compile time and keeps its text.
            .float => |f| try testing.expectEqual(f, try std.fmt.parseFloat(f64, s)),
            else => return error.TestUnexpectedResult,
        },
        .seq => |items| {
            try testing.expectEqual(expected.seq.len, items.len);
            for (expected.seq, items) |a, b| try expectSame(input, a, b);
        },
        .map => |pairs| {
            try testing.expectEqual(expected.map.len, pairs.len);
            for (expected.map, pairs) |a, b| {
                if (a.k == .str) try testing.expectEqualStrings(a.k.str, b.key);
                try expectSame(input, a.v, b.value);
            }
        },
    }
}

const readable = [_][]const u8{
    "",
    "# only a comment\n",
    "---\n",
    "--- a\n...\n# end\n",
    "a",
    "- a: 1\n  b: 2\n- c: 3\n",
    "- a: 1\n  b:\n    - x\n    - y: 2\n      z: 3\n  c: 4\n- d\n",
    "- http://h/p\n- a:b\n- http://h:80/p?x=1#y\n",
    "x: 'it''s'\ny: ''''\nz: 'a \\ b'\n",
    "x: \"a \\\"b\\\" \\\\ \\t \\x41 \\u00e9 \\U0001F600 \\/\"\n",
    "- - a\n  - - b\n    - c\n-\n  - d\n-\n- e\n",
    "a:\n- b\n- c: 1\n  d: 2\ne: 3\n",
    "a:\nb:\n  c:\n  d: 1\ne:\n",
    "a: 1 # comment\n\n# another: one\nb: x#y\nc: # nothing\n",
    "a: [1, [b, 'c, d'], {e: f}, http://x, g h]\nb: {c: [], d: {}, 'e': 1, \"f\":2, g, h: }\n",
    "a: [1,\n  2, # two\n  3,\n]\nb: {\n  c: 1,\n\n  d: 2\n}\n",
    "a:\n  b: [1,\n2,\n   \t3\n]\nc: {\n\t}\n",
    "a b : c d\n\"e: f\": g\n'': h\n",
    "- -1\n- +2\n- 0x1F\n- 0o17\n- 0755\n- 1_000\n- 1.5\n- 1e3\n- 99999999999999999999\n",
    "- ~\n- null\n- Null\n- 'null'\n- TRUE\n- yes\n- False\n- \"true\"\n- tRue\n",
    "a: 1\r\nb:\r\n  - x\r\n  - y\r\n",
    "  a: 1\n  b:\n   c: 2\n",
    "- ?x\n- -y\n- :z\n- a?\n- b-\n",
    "-\ta\n-\t[b]\n- c:\td\n",
    "\"a\" : 1\n",
    "a: '---'\nb: ---x\n",
    "\u{feff}a: 1\nb: 2\n",
    "\u{feff}--- {a: 1}\n",
    "\u{feff}",
    "{0: a, 0.0: b, -0.0: c, 1: d, 1.0: e, 'x': f, 1e1: g, '~x': h}\n",
    "0755: a\n755: b\n",
    "9223372036854775807: a\n9223372036854775808: b\n",
    "é" ** 1024 ++ ": a\n",
    "{\"" ++ "k" ** 1022 ++ "\": a}\n",
    // Is no key, so that its length does not matter.
    "- " ++ "k" ** 1100 ++ "\n- {" ++ "k" ** 1100 ++ "}\n",
};

test "ENG-8177: the compile-time parser agrees with the runtime parser" {
    @setEvalBranchQuota(1000);
    inline for (readable) |input| {
        errdefer std.debug.print("input: {f}\n", .{std.json.fmt(input, .{})});
        const actual = comptime yaml.comptimeParse(input);

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const docs = try yaml.loadAll(arena, input, .{});
        const expected: yaml.Value = if (docs.len == 0) .null else try yaml.resolveToValue(arena, &docs[0], .{});
        try expectSame(input, expected, actual);
    }
}

test "ENG-8177: the compile-time parser refuses what it cannot read" {
    const cases = [_]struct { []const u8, usize, []const u8 }{
        .{ "a: &x 1\n", 1, "an anchor or alias" },
        .{ "a: 1\nb: *x\n", 2, "an anchor or alias" },
        .{ "a: !!str 1\n", 1, "a tag" },
        .{ "a: |\n  text\n", 1, "a block scalar" },
        .{ "- >-\n  text\n", 1, "a block scalar" },
        .{ "%YAML 1.2\n---\na\n", 1, "a directive" },
        .{ "a: b\n  c\n", 2, "text that is indented too far, or a scalar over several lines" },
        .{ "a: 'b\n  c'\n", 1, "a quoted scalar without an end on its line" },
        .{ "a: \"b\n", 1, "a quoted scalar without an end on its line" },
        .{ "a: \"\\q\"\n", 1, "an unknown escape" },
        .{ "a: \"\\ud800\"\n", 1, "an escape that is no character" },
        .{ "? a\n: b\n", 1, "a key with '?'" },
        .{ "[a]: b\n", 1, "a mapping cannot start here" },
        .{ "a: b: c\n", 1, "a mapping cannot start here" },
        .{ "a: - b\n", 1, "a sequence cannot start here" },
        .{ "[a: b]\n", 1, "expected ',' or ']'" },
        .{ "a: [b\n", 2, "a flow collection without an end" },
        .{ "a: [b,\n\tc]\n", 2, "a tab in the indentation" },
        .{ "a: 1\nb\n", 2, "expected a key with ':'" },
        .{ "a: 1\n b: 2\n", 2, "text that is indented too far, or a scalar over several lines" },
        .{ "a:\n  b: 1\n c: 2\n", 3, "text that is indented too far, or a scalar over several lines" },
        .{ "a: 1\n- b\n", 2, "text after the end of the document" },
        .{ "- a\nb: 1\n", 2, "text after the end of the document" },
        .{ "a: 1\na: 2\n", 2, "a key that occurs twice" },
        .{ "{a: 1, 'a': 2}\n", 1, "a key that occurs twice" },
        // The same value in two notations (ENG-8203).
        .{ "{1: a, 0x1: b}\n", 1, "a key that occurs twice" },
        .{ "1: a\n0o1: b\n", 2, "a key that occurs twice" },
        .{ "{~: a, null: b}\n", 1, "a key that occurs twice" },
        .{ "{true: 1, True: 2}\n", 1, "a key that occurs twice" },
        .{ "{1.0: 1, 10e-1: 2}\n", 1, "a key that occurs twice" },
        .{ "{.inf: 1, +.Inf: 2}\n", 1, "a key that occurs twice" },
        .{ "{.nan: 1, .NaN: 2}\n", 1, "a key that occurs twice" },
        .{ "{99999999999999999999: 1, 0x56bc75e2d630fffff: 2}\n", 1, "a key that occurs twice" },
        .{ "a: 1\n" ++ "k" ** 1025 ++ ": 1\n", 2, "a key of more than 1024 characters" },
        .{ "{" ++ "k" ** 1025 ++ ": 1}\n", 1, "a key of more than 1024 characters" },
        .{ "{'" ++ "k" ** 1000 ++ "'" ++ " " ** 100 ++ ": 1}\n", 1, "a key of more than 1024 characters" },
        .{ "a:\n\tb: 1\n", 2, "a tab in the indentation" },
        .{ "a\n---\nb\n", 2, "more than one document" },
        .{ "a: @b\n", 1, "a character that cannot start a value" },
        .{ ": a\n", 1, "a character that cannot start a value" },
        .{ "'a' b\n", 1, "text after the end of a value" },
        .{ "[" ** 65, 1, "too many levels of nesting" },
    };
    inline for (cases) |case| {
        errdefer std.debug.print("input: {f}\n", .{std.json.fmt(case[0], .{})});
        const failure = comptime yaml.comptime_mod.tryParse(case[0]).failure;
        try testing.expectEqualStrings(case[2], failure.message);
        try testing.expectEqual(case[1], failure.line);
    }
}

test "ENG-8177: the size of the input is not limited" {
    const entry = "- name: some-name\n  value: \"text # with\"\n  list: [1, 2, 3]\n";
    const items = comptime yaml.comptimeParse(entry ** 300).asSeq().?;
    try testing.expectEqual(300, items.len);
    try testing.expectEqual(3, items[299].get("list").?.asSeq().?.len);
}
