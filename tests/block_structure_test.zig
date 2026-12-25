// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! ENG-8175: where a mapping key may stand, and where a node ends.
//!
//! A key without `?` is recognised when the `:` follows the node that has just
//! ended (the "simple key" of libyaml), not by searching the line for ": ".

const std = @import("std");
const yaml = @import("yaml");

const testing = std.testing;

const Case = struct { []const u8, []const u8 };

/// Compare the core-schema values of all documents with `expected`, the JSON
/// of `debugJsonValue` without its `{"d":[...]}` frame.
fn expectValues(input: []const u8, expected: []const u8) !void {
    const a = testing.allocator;
    errdefer std.debug.print("input: {f}\n", .{std.json.fmt(input, .{})});
    const docs = try yaml.loadAll(a, input, .{});
    defer {
        for (docs) |*d| d.deinit();
        a.free(docs);
    }
    var values: std.ArrayList(yaml.Value) = .empty;
    defer {
        for (values.items) |*v| yaml.freeValue(a, v);
        values.deinit(a);
    }
    for (docs) |*d| {
        try values.ensureUnusedCapacity(a, 1);
        values.appendAssumeCapacity(try yaml.resolveToValue(a, d, .{}));
    }
    const json = try yaml.debugJsonValue(a, values.items);
    defer a.free(json);
    const framed = try std.fmt.allocPrint(a, "{{\"d\":[{s}]}}", .{expected});
    defer a.free(framed);
    try testing.expectEqualStrings(framed, json);
}

fn expectCases(cases: []const Case) !void {
    for (cases) |case| try expectValues(case[0], case[1]);
}

fn expectRefused(inputs: []const []const u8) !void {
    for (inputs) |input| {
        errdefer std.debug.print("input: {f}\n", .{std.json.fmt(input, .{})});
        try testing.expectError(error.ParseFailed, yaml.loadAll(testing.allocator, input, .{}));
    }
}

test "ENG-8175: an empty value ends at the next line with the same or a smaller indent" {
    try expectCases(&.{
        .{ "a:\nb:\n", "{\"@\":[[\"a\",null],[\"b\",null]]}" },
        .{ "a:\nb: 1\n", "{\"@\":[[\"a\",null],[\"b\",1]]}" },
        .{ "on:\n  push:\n  pull_request:\n", "{\"@\":[[\"on\",{\"@\":[[\"push\",null],[\"pull_request\",null]]}]]}" },
        .{ "a:\n  b:\nc: 1\n", "{\"@\":[[\"a\",{\"@\":[[\"b\",null]]}],[\"c\",1]]}" },
        .{ "- a:\n- b:\n", "[{\"@\":[[\"a\",null]]},{\"@\":[[\"b\",null]]}]" },
        .{ "a: &x\nb: *x\n", "{\"@\":[[\"a\",null],[\"b\",null]]}" },
        .{ "a: !!str\nb: 1\n", "{\"@\":[[\"a\",\"\"],[\"b\",1]]}" },
        .{ "a: # none\n\n# more\nb: 1\n", "{\"@\":[[\"a\",null],[\"b\",1]]}" },
        .{ "- \n-\n- a\n", "[null,null,\"a\"]" },
        .{ "a:\n- b\n-\nc:\n", "{\"@\":[[\"a\",[\"b\",null]],[\"c\",null]]}" },
        .{ "? a\n? b\n", "{\"@\":[[\"a\",null],[\"b\",null]]}" },
    });
}

test "ENG-8175: an empty block scalar leaves the next key alone" {
    try expectCases(&.{
        .{ "a: |\nb: 1\n", "{\"@\":[[\"a\",\"\"],[\"b\",1]]}" },
        .{ "a: >\n\nb: 1\n", "{\"@\":[[\"a\",\"\"],[\"b\",1]]}" },
        .{ "a: |+\n\nb: 1\n", "{\"@\":[[\"a\",\"\\n\"],[\"b\",1]]}" },
        .{ "a:\n  b: |-\n  c: 1\n", "{\"@\":[[\"a\",{\"@\":[[\"b\",\"\"],[\"c\",1]]}]]}" },
        .{ "- |\n- b\n", "[\"\",\"b\"]" },
        .{ "--- |\n---\na\n", "\"\",\"a\"" },
        .{ "--- |\na: 1\n--- b\n", "\"a: 1\\n\",\"b\"" },
    });
}

test "ENG-8175: a colon in the text of a value makes no mapping" {
    try expectCases(&.{
        .{ "a: !!str \"x: y\"\n", "{\"@\":[[\"a\",\"x: y\"]]}" },
        .{ "a: &x \"x: y\"\n", "{\"@\":[[\"a\",\"x: y\"]]}" },
        .{ "a: ! \"x: y\"\n", "{\"@\":[[\"a\",\"x: y\"]]}" },
        .{ "a: &x 'x: y'\nb: *x\n", "{\"@\":[[\"a\",\"x: y\"],[\"b\",\"x: y\"]]}" },
        .{ "a: &x 1 # see: there\n", "{\"@\":[[\"a\",1]]}" },
        .{ "a: !!int 1 # see: there\nb: 2\n", "{\"@\":[[\"a\",1],[\"b\",2]]}" },
        .{ "--- &a a # a: b\n", "\"a\"" },
        .{ "--- !!str a # a: b\n", "\"a\"" },
        .{ "- &a a # a: b\n- *a # c: d\n", "[\"a\",\"a\"]" },
        .{ "a: &x [b] # c: d\n", "{\"@\":[[\"a\",[\"b\"]]]}" },
        .{ "a: http://h:80/p\n", "{\"@\":[[\"a\",\"http://h:80/p\"]]}" },
    });
}

test "ENG-8175: every node on one line can be a key" {
    try expectCases(&.{
        .{ "[a]: b\n", "{\"@\":[[[\"a\"],\"b\"]]}" },
        .{ "{a: 1}: b\nc: d\n", "{\"@\":[[{\"@\":[[\"a\",1]]},\"b\"],[\"c\",\"d\"]]}" },
        .{ "a:\n  [b]: c\n", "{\"@\":[[\"a\",{\"@\":[[[\"b\"],\"c\"]]}]]}" },
        .{ "- [b]: c\n  d: e\n", "[{\"@\":[[[\"b\"],\"c\"],[\"d\",\"e\"]]}]" },
        .{ "&x a: 1\nb: {*x : 2}\n", "{\"@\":[[\"a\",1],[\"b\",{\"@\":[[\"a\",2]]}]]}" },
        .{ "!!str 1: b\n", "{\"@\":[[\"1\",\"b\"]]}" },
        .{ "&m\n&k a: 1\n", "{\"@\":[[\"a\",1]]}" },
        .{ "\"a b\" : 1\n'c d'\t: 2\n", "{\"@\":[[\"a b\",1],[\"c d\",2]]}" },
        .{ ": a\n", "{\"@\":[[null,\"a\"]]}" },
        .{ "[[a]: b, {c: d}: e]\n", "[{\"@\":[[[\"a\"],\"b\"]]},{\"@\":[[{\"@\":[[\"c\",\"d\"]]},\"e\"]]}]" },
        .{ "{[a]: b, \"c\":d, \"e\"\n: f}\n", "{\"@\":[[[\"a\"],\"b\"],[\"c\",\"d\"],[\"e\",\"f\"]]}" },
    });
}

test "ENG-8175: a key is refused where none can stand" {
    try expectRefused(&.{
        "- a: [b]: c\n",
        "a: b: c\n",
        "a: \"b\": c\n",
        "a: 'b' : c\n",
        "a: &x b: c\n",
        "a: - b\n",
        "--- a: b\n",
        "&x - a\n",
        "[a,\nb]: c\n",
        "\"a\n b\": c\n",
        "a\n b: c\n",
        "a: b\n c: d\n",
        "a: 1\nb\nc: 2\n",
        "a: 1\n- b\n",
        "- a\nb: 1\n",
        "a:\n    b: 1\n  c: 2\n",
        "a: 1\n  b: 2\n",
        "a:\n\tb: 1\n",
        "-\t- a\n",
        "[a\n: b]\n",
        "{a: b: c}\n",
        "[a b: c d: e]\n",
        "&a &b x\n",
        "&a *b\n",
        "a: \"b\" c\n",
        "a: [b] c\n",
        "a: [b\n",
        "%TAG !e! x\na: 1\n",
    });
}

test "ENG-8175: a key has at most 1024 characters" {
    const a = testing.allocator;
    for ([_][]const u8{ "k", "\u{e9}" }) |char| {
        for ([_]usize{ 1024, 1025 }) |len| {
            const key = try a.alloc(u8, char.len * len);
            defer a.free(key);
            for (0..len) |i| @memcpy(key[i * char.len ..][0..char.len], char);
            const input = try std.fmt.allocPrint(a, "{s}: 1\n", .{key});
            defer a.free(input);
            if (len == 1024) {
                const expected = try std.fmt.allocPrint(a, "{{\"@\":[[\"{s}\",1]]}}", .{key});
                defer a.free(expected);
                try expectValues(input, expected);
            } else try expectRefused(&.{input});
        }
    }
}

test "ENG-8175: line folding of quoted and plain scalars" {
    try expectCases(&.{
        .{ "a: \"b  \n  c\"\n", "{\"@\":[[\"a\",\"b c\"]]}" },
        .{ "a: \"\n  b\"\n", "{\"@\":[[\"a\",\" b\"]]}" },
        .{ "a: 'b\t\n\n  c '\n", "{\"@\":[[\"a\",\"b\\nc \"]]}" },
        .{ "a: \"b\\\n\n  c\\\n  \\ d\"\n", "{\"@\":[[\"a\",\"b\\nc d\"]]}" },
        .{ "a: b  \n\n  c\n  d\ne: f\n", "{\"@\":[[\"a\",\"b\\nc d\"],[\"e\",\"f\"]]}" },
        .{ "a: b\n  - c\n", "{\"@\":[[\"a\",\"b - c\"]]}" },
        .{ "\u{feff}a: 1\n", "{\"@\":[[\"a\",1]]}" },
    });
}

test "ENG-8175: quoted scalars and flow collections can continue in any column" {
    try expectCases(&.{
        .{ "a:\n  b: \"c\n  d\"\n  e: 1\n", "{\"@\":[[\"a\",{\"@\":[[\"b\",\"c d\"],[\"e\",1]]}]]}" },
        .{ "a: \"b\nc\n\nd: e\"\nf: 'g\n'\n", "{\"@\":[[\"a\",\"b c\\nd: e\"],[\"f\",\"g \"]]}" },
        .{ "- a: \"b \\\n{ c }\n}}\"\n  d: 1\n", "[{\"@\":[[\"a\",\"b { c } }}\"],[\"d\",1]]}]" },
        .{ "a:\n  b: [c,\n  d,\ne f\n g]\nh: 1\n", "{\"@\":[[\"a\",{\"@\":[[\"b\",[\"c\",\"d\",\"e f g\"]]]}],[\"h\",1]]}" },
    });
    // Not where it would be a document marker, and not after a tab.
    try expectRefused(&.{ "a: \"b\n---\nc\"\n", "a: [b,\n---\nc]\n", "a: [b\n...\n]\n", "a: \"b\n\tc\"\n", "a: [b,\n\tc]\n" });
}

test "ENG-8175: indicators inside of flow collections" {
    try expectCases(&.{
        .{ "[?a, -b, :c, a?b, d:e]\n", "[\"?a\",\"-b\",\":c\",\"a?b\",\"d:e\"]" },
        .{ "{?a: b, ? c : d, ? e}\n", "{\"@\":[[\"?a\",\"b\"],[\"c\",\"d\"],[\"e\",null]]}" },
        .{ "[? a : b, ? c, : d]\n", "[{\"@\":[[\"a\",\"b\"]]},{\"@\":[[\"c\",null]]},{\"@\":[[null,\"d\"]]}]" },
        .{ "{a, b: , : c}\n", "{\"@\":[[\"a\",null],[\"b\",null],[null,\"c\"]]}" },
        .{ "a: {\n  b: c\n}\nd: [\n  e,\n]\n", "{\"@\":[[\"a\",{\"@\":[[\"b\",\"c\"]]}],[\"d\",[\"e\"]]]}" },
        .{ "{\n\t\"a\": [\n\t\t1\n\t]\n}\n", "{\"@\":[[\"a\",[1]]]}" },
    });
}

test "ENG-8177: empty lines before the text of a block scalar are kept" {
    try expectCases(&.{
        .{ "|\n\n  a\n", "\"\\na\\n\"" },
        .{ "|\n\n\n  a\n", "\"\\n\\na\\n\"" },
        .{ ">\n\n  a\n  b\n", "\"\\na b\\n\"" },
        .{ ">\n\n\n  a\n", "\"\\n\\na\\n\"" },
        .{ "a: |-\n\n  b\nc: 1\n", "{\"@\":[[\"a\",\"\\nb\"],[\"c\",1]]}" },
        .{ "|2\n\n  a\n", "\"\\na\\n\"" },
        .{ "|\n  \n  a\n", "\"\\na\\n\"" },
        .{ "|\r\n\r\n  a\r\n", "\"\\na\\n\"" },
    });
    // More spaces than the text would make the indentation unclear.
    try expectRefused(&.{"|\n    \n  a\n"});
}

test "ENG-8203: a tag ends at white space, and text after it is not lost" {
    try expectRefused(&.{
        "a: !!int\"5\"\n",
        "- !!str\"? x\"\n",
        "a: !\"x\"\n",
        "!a\\b c\n",
        "!a|b c\n",
        "!a`b c\n",
        "!a^b c\n",
        "!é c\n",
        "!a\x01b c\n",
        "!!str{a: b}\n",
        "[!!str\"a\"]\n",
        // An escape has two hexadecimal digits.
        "!a%4 b\n",
        "!a%4g b\n",
        "!a%+1 b\n",
        // The same in verbatim tags and directives.
        "!<a\"b> c\n",
        "!<a%4> c\n",
        "!<é> c\n",
        "!<> c\n",
        "%TAG !a\"b! x:\n--- !a\"b!c d\n",
        "%TAG !e! x\"y:\n--- !e!c d\n",
        "%TAG !e! ,x\n--- !e!c d\n",
    });
    try expectCases(&.{
        .{ "a: !!int \"5\"\n", "{\"@\":[[\"a\",5]]}" },
        .{ "[!!str 1, !!str, !!str]\n", "[\"1\",\"\",\"\"]" },
        .{ "{a: !!str}\n", "{\"@\":[[\"a\",\"\"]]}" },
        .{ "- !!str\n- !x-1#;/?:@&=+$_.~*'()%41 b\n", "[\"\",\"b\"]" },
        .{ "- !<tag:yaml.org,2002:str> 1\n- !<!a[b],c> d\n", "[\"1\",\"d\"]" },
        .{ "%TAG !e-1! !p,[x]\n--- !e-1!c d\n", "\"d\"" },
        .{ "%TAG ! tag:x,2000:\n--- !c d\n", "\"d\"" },
        .{ "%TAG !! tag:x,2000:\n--- !!int d\n", "\"d\"" },
    });
}
