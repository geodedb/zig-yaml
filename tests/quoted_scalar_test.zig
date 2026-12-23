// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! ENG-8166: the style of a scalar takes part in tag resolution.
//!
//! YAML 1.2.2, 3.3.2: a scalar without a tag gets the non-specific tag "!" when
//! it is not plain and "?" when it is plain. "!" always resolves to a string;
//! only "?" is resolved by the schema.

const std = @import("std");
const yaml = @import("yaml");

const testing = std.testing;
const all_schemas = [_]yaml.Schema{ .failsafe, .json, .core, .yaml11 };

/// Parse and resolve the first document (caller must freeValue).
fn load(input: []const u8, schema: yaml.Schema) !yaml.Value {
    const allocator = testing.allocator;
    const opts = yaml.ParseOptions{ .schema = schema };
    const docs = try yaml.loadAll(allocator, input, opts);
    defer {
        for (docs) |*d| d.deinit();
        allocator.free(docs);
    }
    return yaml.resolveToValue(allocator, &docs[0], opts);
}

/// Assert that `input` resolves to `expected` (debugJsonValue notation).
fn expectResolved(schema: yaml.Schema, input: []const u8, expected: []const u8) !void {
    const allocator = testing.allocator;
    const value = try load(input, schema);
    defer yaml.freeValue(allocator, &value);
    const actual = try yaml.debugJsonValue(allocator, &.{value});
    defer allocator.free(actual);
    testing.expectEqualStrings(expected, actual) catch |err| {
        std.debug.print("schema {s}, input: {s}\n", .{ @tagName(schema), input });
        return err;
    };
}

fn expectString(schema: yaml.Schema, input: []const u8, expected: []const u8) !void {
    const value = try load(input, schema);
    defer yaml.freeValue(testing.allocator, &value);
    errdefer std.debug.print("schema {s}, input: {s}\n", .{ @tagName(schema), input });
    try testing.expectEqualStrings("str", @tagName(value));
    try testing.expectEqualStrings(expected, value.str);
}

/// Every text below is null, a boolean or a number in at least one schema.
const typed_texts = [_][]const u8{
    "null",  "Null", "NULL",  "~",      "true",  "True", "FALSE", "false",
    "yes",   "No",   "on",    "OFF",    "y",     "N",    "0",     "12",
    "-7",    "+7",   "8080",  "0755",   "0o17",  "0x1F", "0b101", "1_000",
    "1:30",  "1.0",  "1.10",  "-2.5e3", "1e5",   ".5",   ".inf",  "-.INF",
    "+.inf", ".nan", "1_0.5", "1:30.5", "1:3:0", "+0b1", "-0755", "9223372036854775808",
};

test "ENG-8166: non-plain and '!' scalars are strings in every schema" {
    const Style = struct { before: []const u8, after: []const u8 };
    const styles = [_]Style{
        .{ .before = "'", .after = "'\n" },
        .{ .before = "\"", .after = "\"\n" },
        .{ .before = "|-\n  ", .after = "\n" },
        .{ .before = ">-\n  ", .after = "\n" },
        .{ .before = "! ", .after = "\n" },
        .{ .before = "! '", .after = "'\n" },
        .{ .before = "!!str ", .after = "\n" },
        .{ .before = "&a \"", .after = "\"\n" },
    };
    for (all_schemas) |schema| {
        for (styles) |style| {
            for (typed_texts) |text| {
                var in_buf: [128]u8 = undefined;
                const input = try std.fmt.bufPrint(&in_buf, "--- {s}{s}{s}", .{ style.before, text, style.after });
                try expectString(schema, input, text);
            }
        }
        for ([_][]const u8{ "''\n", "\"\"\n", "--- |\n", "--- >\n", "--- !\n" }) |input| {
            try expectString(schema, input, "");
        }
    }
}

test "ENG-8166: plain scalars are still resolved by the schema" {
    const input = "[null, true, 12, 1.5, yes, 0755, ]\n";
    try expectResolved(.failsafe, input, "{\"d\":[[\"null\",\"true\",\"12\",\"1.5\",\"yes\",\"0755\"]]}");
    try expectResolved(.json, input, "{\"d\":[[null,true,12,1.5,\"yes\",\"0755\"]]}");
    try expectResolved(.core, input, "{\"d\":[[null,true,12,1.5,\"yes\",\"0755\"]]}");
    try expectResolved(.yaml11, input, "{\"d\":[[null,true,12,1.5,true,493]]}");
}

test "ENG-8166: keys and values in block and flow collections" {
    const expected = "{\"d\":[{\"@\":[[\"1\",\"2\"],[\"null\",[\"true\",\"\"]],[\"1.10\",{\"@\":[[\"no\",\"3\"]]}]]}]}";
    for ([_]yaml.Schema{ .json, .core, .yaml11 }) |schema| {
        try expectResolved(schema,
            \\"1": '2'
            \\'null':
            \\  - "true"
            \\  - ""
            \\"1.10":
            \\  'no': "3"
            \\
        , expected);
        try expectResolved(schema, "{\"1\": '2', 'null': [\"true\", \"\"], \"1.10\": {'no': \"3\"}}\n", expected);
    }
}

test "ENG-8166: aliases keep the style of the anchored scalar" {
    for ([_]yaml.Schema{ .json, .core, .yaml11 }) |schema| {
        try expectResolved(
            schema,
            "- &q \"8080\"\n- &p 8080\n- *q\n- *p\n- {*q : *p}\n",
            "{\"d\":[[\"8080\",8080,\"8080\",8080,{\"@\":[[\"8080\",8080]]}]]}",
        );
    }
}

test "ENG-8166: specific tags still apply to non-plain scalars" {
    for (all_schemas) |schema| {
        try expectResolved(
            schema,
            "[!!int \"3\", !!float '1.5', !!bool \"true\", !!null '', !!str 4]\n",
            "{\"d\":[[3,1.5,true,null,\"4\"]]}",
        );
    }
}

test "ENG-8166: spec example 6.28, non-specific tags" {
    try expectResolved(.core, "- \"12\"\n- 12\n- ! 12\n", "{\"d\":[[\"12\",12,\"12\"]]}");
}

test "ENG-8166: '<<' is an ordinary string key, plain or quoted" {
    for (all_schemas) |schema| {
        for ([_][]const u8{ "<<", "\"<<\"", "'<<'" }) |key| {
            var buf: [64]u8 = undefined;
            const input = try std.fmt.bufPrint(&buf, "- &b {{x: z}}\n- {s}: *b\n", .{key});
            try expectResolved(schema, input, "{\"d\":[[{\"@\":[[\"x\",\"z\"]]},{\"@\":[[\"<<\",{\"@\":[[\"x\",\"z\"]]}]]}]]}");
        }
    }
}

test "ENG-8166: graph dump reports the string tag for non-plain scalars" {
    const allocator = testing.allocator;
    const docs = try yaml.loadAll(allocator, "[\"1\", '', ! 1, 1, !!int \"1\"]\n", .{});
    defer {
        for (docs) |*d| d.deinit();
        allocator.free(docs);
    }
    const json = try yaml.debugJsonGraph(allocator, docs);
    defer allocator.free(json);
    try testing.expectEqualStrings("{\"d\":[{\"k\":\"q\",\"i\":[" ++
        "{\"k\":\"s\",\"t\":\"!!str\",\"v\":\"1\"}," ++
        "{\"k\":\"s\",\"t\":\"!!str\",\"v\":\"\"}," ++
        "{\"k\":\"s\",\"t\":\"!!str\",\"v\":\"1\"}," ++
        "{\"k\":\"s\",\"t\":\"!!int\",\"v\":\"1\"}," ++
        "{\"k\":\"s\",\"t\":\"!!int\",\"v\":\"1\"}]}]}", json);

    const inner = &docs[0].inner;
    const items = inner.node(inner.root).q.items;
    try testing.expectEqualStrings("!!str", yaml.debug_json.getResolvedTag(inner, items[0], .yaml11));
    try testing.expectEqualStrings("!!int", yaml.debug_json.getResolvedTag(inner, items[3], .yaml11));
}

test "ENG-8166: unique_keys compares the string \"1\" and the integer 1 as different keys" {
    const allocator = testing.allocator;
    try expectResolved(.core, "{1: a, \"1\": b}\n", "{\"d\":[{\"@\":[[1,\"a\"],[\"1\",\"b\"]]}]}");
    try expectResolved(.core, "'null': a\nnull: b\n", "{\"d\":[{\"@\":[[\"null\",\"a\"],[null,\"b\"]]}]}");

    const Case = struct { schema: yaml.Schema, input: []const u8 };
    for ([_]Case{
        .{ .schema = .core, .input = "{a: 1, \"a\": 2}" },
        .{ .schema = .core, .input = "{1: a, 1: b}" },
        .{ .schema = .core, .input = "{\"1\": a, '1': b}" },
        .{ .schema = .core, .input = "{1: a, \"1\": b, '1': c}" },
        .{ .schema = .core, .input = "{\"1\": a, 1: b, 1: c}" },
        .{ .schema = .core, .input = "{\"1\": a, ! 1: b}" },
        .{ .schema = .core, .input = "{1: a, !!int \"1\": b}" },
        .{ .schema = .core, .input = "{yes: a, \"yes\": b}" },
        .{ .schema = .json, .input = "{Null: a, \"Null\": b}" },
        .{ .schema = .failsafe, .input = "{1: a, \"1\": b}" },
    }) |case| {
        errdefer std.debug.print("schema {s}, input: {s}\n", .{ @tagName(case.schema), case.input });
        try testing.expectError(error.DuplicateKey, yaml.loadAll(allocator, case.input, .{ .schema = case.schema }));
    }
    // The same text is a boolean and a string in YAML 1.1.
    try expectResolved(.yaml11, "{yes: a, \"yes\": b}", "{\"d\":[{\"@\":[[true,\"a\"],[\"yes\",\"b\"]]}]}");
}

test "ENG-8166: strings survive a round trip in every schema, quote and collection style" {
    const allocator = testing.allocator;
    var items: [typed_texts.len + 2]yaml.Value = undefined;
    for (typed_texts, 0..) |text, i| items[i] = .{ .str = text };
    items[typed_texts.len] = .{ .str = "" };
    items[typed_texts.len + 1] = .{ .str = "plain text" };

    var pairs: [items.len]@typeInfo(@FieldType(yaml.Value, "map")).pointer.child = undefined;
    for (items, 0..) |item, i| pairs[i] = .{ .k = item, .v = item };

    var root = [_]yaml.Value{ .{ .seq = &items }, .{ .map = &pairs } };
    const original = yaml.Value{ .seq = &root };
    const expected = try yaml.debugJsonValue(allocator, &.{original});
    defer allocator.free(expected);

    for (all_schemas) |schema| {
        for ([_]yaml.QuoteStyle{ .minimal, .single, .double }) |quote_style| {
            for ([_]yaml.CollectionStyle{ .block, .flow }) |collection_style| {
                const text = try yaml.dumpAll(allocator, &.{original}, .{
                    .quote_style = quote_style,
                    .collection_style = collection_style,
                });
                defer allocator.free(text);
                try expectResolved(schema, text, expected);
            }
        }
    }
}

test "ENG-8166: the emitter leaves ordinary strings plain" {
    const allocator = testing.allocator;
    for ([_][]const u8{ "hello", "yesterday", "nullable", "v1.10", "e2e", "node", "<<" }) |text| {
        const out = try yaml.dumpAll(allocator, &.{.{ .str = text }}, .{ .doc_start = false, .doc_end = false });
        defer allocator.free(out);
        try testing.expectEqualStrings(text, std.mem.trimEnd(u8, out, "\n"));
    }
}

test "ENG-8166: JSON output keeps quoted scalars as strings" {
    const allocator = testing.allocator;
    const value = try load("version: \"1.10\"\nport: 8080\nzip: '01234'\nnone: \"null\"\n", .core);
    defer yaml.freeValue(allocator, &value);
    const json = try yaml.toJson(allocator, value, .{});
    defer allocator.free(json);
    try testing.expectEqualStrings("{\"version\":\"1.10\",\"port\":8080,\"zip\":\"01234\",\"none\":\"null\"}", json);
}

test "ENG-8166: JSON output refuses two keys with the same text" {
    const allocator = testing.allocator;
    for ([_][]const u8{
        "{1: a, \"1\": b}",
        "{null: a, \"null\": b}",
        "{true: a, 'true': b}",
        "{0x1: a, 1: b}",
        "{1.5: a, '1.5': b}",
        "{x: {1: a, \"1\": b}}",
        "{99999999999999999999: a, '99999999999999999999': b}",
    }) |input| {
        const value = try load(input, .core);
        defer yaml.freeValue(allocator, &value);
        errdefer std.debug.print("input: {s}\n", .{input});
        try testing.expectError(error.DuplicateKey, yaml.toJson(allocator, value, .{}));
        try testing.expectError(error.DuplicateKey, yaml.toJsonArray(allocator, &.{value}, .{ .pretty = true }));
    }

    // The same key in different mappings, and keys that only look alike.
    const value = try load("{a: {a: 1}, b: {a: 2}, A: 3, 'a ': 4, \"\\n\": 5, '\\n': 6}", .core);
    defer yaml.freeValue(allocator, &value);
    const json = try yaml.toJson(allocator, value, .{});
    defer allocator.free(json);
    try testing.expectEqualStrings("{\"a\":{\"a\":1},\"b\":{\"a\":2},\"A\":3,\"a \":4,\"\\n\":5,\"\\\\n\":6}", json);
}

test "ENG-8166: a number with two signs is a string" {
    const allocator = testing.allocator;
    const texts = [_][]const u8{
        "--9223372036854775808", "-0b-1" ++ "0" ** 63, "-0x-8000000000000000",
        "-0o-1" ++ "0" ** 21,    "-0-1" ++ "0" ** 21,  "-_-9223372036854775808",
        "--1",                   "-+1",                "+-1",
        "++1",                   "0x-1",               "0b+1",
        "0o-7",                  "_-5",                "--1.5",
        "+-.5",                  "-+.inf",             "--1:30",
        "1:-30",                 "1:30.-5",            "1:30.+5",
    };
    for (all_schemas) |schema| {
        for (texts) |text| {
            errdefer std.debug.print("schema {s}, text: {s}\n", .{ @tagName(schema), text });
            try expectString(schema, text, text);

            const key_input = try std.fmt.allocPrint(allocator, "? {s}\n: a\n", .{text});
            defer allocator.free(key_input);
            const map = try load(key_input, schema);
            defer yaml.freeValue(allocator, &map);
            try testing.expectEqualStrings(text, map.map[0].k.str);

            const out = try yaml.dumpAll(allocator, &.{.{ .str = text }}, .{});
            defer allocator.free(out);
            try expectString(schema, out, text);
        }
    }
    // `!!int` keeps the text of what it cannot read as an i64.
    for (texts) |text| {
        const input = try std.fmt.allocPrint(allocator, "!!int {s}", .{text});
        defer allocator.free(input);
        const value = try load(input, .core);
        defer yaml.freeValue(allocator, &value);
        errdefer std.debug.print("text: {s}\n", .{text});
        try testing.expectEqualStrings("big_int", @tagName(value));
        try testing.expectEqualStrings(text, value.big_int);
    }
    try expectResolved(.core, "[-9223372036854775808, !!int -9223372036854775807]", "{\"d\":[[-9223372036854775808,-9223372036854775807]]}");
}

test "ENG-8166: validation does not coerce a quoted number to an integer" {
    const allocator = testing.allocator;
    const Case = struct { input: []const u8, schema: yaml.ValidationSchema, valid: bool };
    for ([_]Case{
        .{ .input = "8080\n", .schema = yaml.schema.int, .valid = true },
        .{ .input = "\"8080\"\n", .schema = yaml.schema.int, .valid = false },
        .{ .input = "!!int \"8080\"\n", .schema = yaml.schema.int, .valid = true },
        .{ .input = "\"8080\"\n", .schema = yaml.schema.str, .valid = true },
        .{ .input = "\"true\"\n", .schema = yaml.schema.bool, .valid = false },
    }) |case| {
        const value = try load(case.input, .core);
        defer yaml.freeValue(allocator, &value);
        var result = try yaml.validateValue(allocator, value, case.schema);
        defer result.deinit(allocator);
        errdefer std.debug.print("input: {s}\n", .{case.input});
        try testing.expectEqual(case.valid, result.valid);
    }
}

test "ENG-8166: comptime parser keeps quoted scalars as strings" {
    const root = comptime yaml.comptimeParse("a: \"8080\"\nb: 'true'\nc: 8080\n");
    try testing.expectEqualStrings("8080", root.get("a").?.asString().?);
    try testing.expectEqualStrings("true", root.get("b").?.asString().?);
    try testing.expectEqual(@as(?i64, 8080), root.get("c").?.asInt());
}

const TextCase = struct { input: []const u8, expected: []const u8 };

fn expectTexts(cases: []const TextCase) !void {
    for (cases) |case| {
        errdefer std.debug.print("input: {f}\n", .{std.json.fmt(case.input, .{})});
        try expectResolved(.core, case.input, case.expected);
    }
}

test "ENG-8168: an indentation indicator counts from the parent node" {
    try expectTexts(&.{
        .{ .input = "- a: |2-\n    x\n  b: 1\n", .expected = "{\"d\":[[{\"@\":[[\"a\",\"x\"],[\"b\",1]]}]]}" },
        .{ .input = "- - |1-\n    x\n", .expected = "{\"d\":[[[\" x\"]]]}" },
        .{ .input = "a:\n  |2-\n   x\n", .expected = "{\"d\":[{\"@\":[[\"a\",\" x\"]]}]}" },
        .{ .input = "a: |2-\n    x\n", .expected = "{\"d\":[{\"@\":[[\"a\",\"  x\"]]}]}" },
        .{ .input = "a:\n  b: |2-\n     x\n", .expected = "{\"d\":[{\"@\":[[\"a\",{\"@\":[[\"b\",\" x\"]]}]]}]}" },
        .{ .input = "--- |1-\n  x\n", .expected = "{\"d\":[\" x\"]}" },
    });
}

test "ENG-8168: a clipped block scalar keeps its last line break" {
    try expectTexts(&.{
        .{ .input = "|\n  a\n", .expected = "{\"d\":[\"a\\n\"]}" },
        .{ .input = ">\n  a\n  b\n", .expected = "{\"d\":[\"a b\\n\"]}" },
        .{ .input = "|\n  a\n\n\n", .expected = "{\"d\":[\"a\\n\"]}" },
        .{ .input = "|\r\n  a\r\n  b\r\n", .expected = "{\"d\":[\"a\\nb\\n\"]}" },
        .{ .input = "a: |\n  x\nb: >\n  y\n\nc: z\n", .expected = "{\"d\":[{\"@\":[[\"a\",\"x\\n\"],[\"b\",\"y\\n\"],[\"c\",\"z\"]]}]}" },
        // YAML test suite M6YH
        .{ .input = "- |\n x\n-\n foo: bar\n-\n - 42\n", .expected = "{\"d\":[[\"x\\n\",{\"@\":[[\"foo\",\"bar\"]]},[42]]]}" },
        // No line break in the input, none in the value
        .{ .input = "|\n  a", .expected = "{\"d\":[\"a\"]}" },
        .{ .input = "|\n", .expected = "{\"d\":[\"\"]}" },
        // The other indicators
        .{ .input = "|-\n  a\n", .expected = "{\"d\":[\"a\"]}" },
        .{ .input = ">-\n  a\n\n", .expected = "{\"d\":[\"a\"]}" },
        .{ .input = "|+\n  a\n", .expected = "{\"d\":[\"a\\n\"]}" },
        .{ .input = "|+\n  a\n\n", .expected = "{\"d\":[\"a\\n\\n\"]}" },
    });
}

test "ENG-8168: comptime parser reads quoted scalars with syntax in them" {
    @setEvalBranchQuota(10_000);
    const scalar = comptime yaml.comptimeParse("\"a: 1\"\n");
    try testing.expectEqualStrings("a: 1", scalar.asString().?);

    const items = comptime yaml.comptimeParse("- 'http://x'\n- \"b: 2\"\n").asSeq().?;
    try testing.expectEqual(2, items.len);
    try testing.expectEqualStrings("http://x", items[0].asString().?);
    try testing.expectEqualStrings("b: 2", items[1].asString().?);

    const quoted_keys = comptime yaml.comptimeParse("\"c\": 3\n'd: e' : f\n");
    try testing.expectEqual(3, quoted_keys.get("c").?.asInt().?);
    try testing.expectEqualStrings("f", quoted_keys.get("d: e").?.asString().?);

    const flow = comptime yaml.comptimeParse("a: [\"8080\", 'x, y', \"]\", 8080, '']\nb: {\"k: 1\": 'v}', 'n' : \"null\", m: 1}\n");
    const seq = flow.get("a").?.asSeq().?;
    try testing.expectEqual(5, seq.len);
    for ([_][]const u8{ "8080", "x, y", "]" }, seq[0..3]) |expected, actual| {
        try testing.expectEqualStrings(expected, actual.asString().?);
    }
    try testing.expectEqual(8080, seq[3].asInt().?);
    try testing.expectEqualStrings("", seq[4].asString().?);
    const map = flow.get("b").?;
    try testing.expectEqual(3, map.asMap().?.len);
    try testing.expectEqualStrings("v}", map.get("k: 1").?.asString().?);
    try testing.expectEqualStrings("null", map.get("n").?.asString().?);
    try testing.expectEqual(1, map.get("m").?.asInt().?);
}

test "ENG-8168: a scalar tagged !!float is a float or an error" {
    try expectTexts(&.{
        .{ .input = "[!!float 3, !!float \"-7\", !!float +0, !!float 1.5, !!float 1e3]", .expected = "{\"d\":[[3,-7,0,1.5,1000]]}" },
        .{ .input = "!!float 100000000000000000000", .expected = "{\"d\":[1e20]}" },
        .{ .input = "[!!float .inf, !!float -.INF, !!float .nan]", .expected = "{\"d\":[[\".inf\",\"-.inf\",\".nan\"]]}" },
    });
    const value = try load("!!float 3", .core);
    try testing.expectEqual(@as(f64, 3), value.float);

    const allocator = testing.allocator;
    for (all_schemas) |schema| {
        for ([_][]const u8{ "x", "''", "--3", "0x10", "1_0", "3 4", "inf" }) |text| {
            const input = try std.fmt.allocPrint(allocator, "- a\n- !!float {s}\n", .{text});
            defer allocator.free(input);
            errdefer std.debug.print("schema {s}, input: {s}\n", .{ @tagName(schema), input });
            try testing.expectError(error.InvalidTaggedScalar, load(input, schema));
        }
    }
}

test "ENG-8168: getResolvedTag agrees with the resolver" {
    const allocator = testing.allocator;
    const more_texts = [_][]const u8{
        "0o",  "0O17", "0X1f", "0755",  "08", "007", "-0",  "+1.5", "1.",    "+.5",  "1e",                   "Null", "True",
        "yEs", "1__0", "_1",   "1:60",  "1:", ":1",  "1_0", "0x_1", "0x1p3", "nan",  "1.5e+3",               "~~",   "--1",
        "1-1", "0b2",  "0b",   "1:30.", "a",  "-",   ".",   "e",    "1e5e5", "-.5e", "99999999999999999999",
    };
    for (all_schemas) |schema| {
        const inner_schema = std.meta.stringToEnum(yaml.resolver_mod.Schema, @tagName(schema)).?;
        for (typed_texts ++ more_texts) |text| {
            const input = try std.fmt.allocPrint(allocator, "? {s}\n", .{text});
            defer allocator.free(input);
            const opts = yaml.ParseOptions{ .schema = schema };
            const docs = yaml.loadAll(allocator, input, opts) catch continue; // such as "- "
            defer {
                for (docs) |*d| d.deinit();
                allocator.free(docs);
            }
            const inner = &docs[0].inner;
            const key_id = inner.node(inner.root).m.items[0].k;
            const value = try yaml.resolveToValue(allocator, &docs[0], opts);
            defer yaml.freeValue(allocator, &value);
            const expected = switch (value.map[0].k) {
                .null => "!!null",
                .bool => "!!bool",
                .int, .big_int => "!!int",
                .float, .inf_pos, .inf_neg, .nan => "!!float",
                .str => "!!str",
                .seq, .map => continue,
            };
            errdefer std.debug.print("schema {s}, text: {s}\n", .{ @tagName(schema), text });
            try testing.expectEqualStrings(expected, yaml.debug_json.getResolvedTag(inner, key_id, inner_schema));
        }
    }
}
