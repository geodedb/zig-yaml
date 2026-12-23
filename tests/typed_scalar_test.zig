// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! ENG-8176: a scalar with an explicit type has a value of that type or is an
//! error, and no number can bring text of its own into the output.

const std = @import("std");
const yaml = @import("yaml");

const testing = std.testing;
const Schema = yaml.Schema;
const typed_schemas = [_]Schema{ .json, .core, .yaml11 };

fn load(arena: std.mem.Allocator, input: []const u8, schema: Schema) !yaml.Value {
    const opts = yaml.ParseOptions{ .schema = schema };
    const docs = try yaml.loadAll(arena, input, opts);
    try testing.expectEqual(1, docs.len);
    return yaml.resolveToValue(arena, &docs[0], opts);
}

const Case = struct { input: []const u8, json: []const u8 };

fn expectJson(schema: Schema, cases: []const Case) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |case| {
        errdefer std.debug.print("schema {s}, input: {f}\n", .{ @tagName(schema), std.json.fmt(case.input, .{}) });
        const value = try load(arena, case.input, schema);
        try testing.expectEqualStrings(case.json, try yaml.toJson(arena, value, .{}));

        // What is written as YAML is the same number again.
        const text = try yaml.dumpAll(arena, &.{value}, .{});
        try testing.expectEqualStrings(case.json, try yaml.toJson(arena, try load(arena, text, schema), .{}));
    }
}

fn expectRefused(schema: Schema, inputs: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for (inputs) |input| {
        errdefer std.debug.print("schema {s}, input: {f}\n", .{ @tagName(schema), std.json.fmt(input, .{}) });
        try testing.expectError(error.InvalidTaggedScalar, load(arena_state.allocator(), input, schema));
    }
}

test "ENG-8176: text that is no integer is refused under !!int" {
    for (std.enums.values(Schema)) |schema| {
        try expectRefused(schema, &.{
            "id: !!int '1,\"admin\":true'\n",
            "- !!int \"1\\n- 2\"\n",
            "!!int \"99999999999999999999,\\\"admin\\\":true\"\n",
            "!!int \"99999999999999999999\\n- 2\"\n",
            "!!int x",
            "!!int",
            "!!int ''",
            "!!int '1 '",
            "!!int '+'",
            "!!int '--1'",
            "!!int '+-1'",
            "!!int 1.5",
            "!!int 1e3",
            "!!int 0x",
            "!!int 0xg",
            "!!int 0o8",
            "!!int '0x-1'",
            "!!int true",
            "{!!int a: 1}",
        });
    }
}

test "ENG-8176: big integers are canonical decimal numbers" {
    try expectJson(.core, &.{
        .{ .input = "99999999999999999999", .json = "99999999999999999999" },
        .{ .input = "+99999999999999999999", .json = "99999999999999999999" },
        .{ .input = "-99999999999999999999", .json = "-99999999999999999999" },
        .{ .input = "0x10000000000000000", .json = "18446744073709551616" },
        .{ .input = "0X10000000000000000", .json = "18446744073709551616" },
        .{ .input = "-0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF", .json = "-340282366920938463463374607431768211455" },
        .{ .input = "0o7777777777777777777777777", .json = "37778931862957161709567" },
        .{ .input = "0x0000000000000000000000000000001", .json = "1" },
        .{ .input = "9223372036854775807", .json = "9223372036854775807" },
        .{ .input = "9223372036854775808", .json = "9223372036854775808" },
        .{ .input = "0x8000000000000000", .json = "9223372036854775808" },
        .{ .input = "-9223372036854775808", .json = "-9223372036854775808" },
        .{ .input = "-0x8000000000000000", .json = "-9223372036854775808" },
        .{ .input = "{99999999999999999999: a, 0x10000000000000000: b}", .json = "{\"99999999999999999999\":\"a\",\"18446744073709551616\":\"b\"}" },
    });
    try expectJson(.json, &.{
        .{ .input = "-99999999999999999999", .json = "-99999999999999999999" },
    });
    try expectJson(.yaml11, &.{
        .{ .input = "99_999_999_999_999_999_999", .json = "99999999999999999999" },
        .{ .input = "07777777777777777777777777", .json = "37778931862957161709567" },
        .{ .input = "0b" ++ "1" ** 70, .json = "1180591620717411303423" },
        .{ .input = "0x1_0000_0000_0000_0000", .json = "18446744073709551616" },
    });
}

test "ENG-8176: !!int reads the notations of the schema and leading zeros" {
    try expectJson(.core, &.{
        .{ .input = "!!int \"12\"", .json = "12" },
        .{ .input = "!!int 0012", .json = "12" },
        .{ .input = "!!int 1_000", .json = "1000" },
        .{ .input = "!!int 0x1F", .json = "31" },
        .{ .input = "!!int -0o17", .json = "-15" },
        .{ .input = "!!int 00099999999999999999999", .json = "99999999999999999999" },
        .{ .input = "!!int 1_00000000000000000000", .json = "100000000000000000000" },
    });
    // Without the tag, the same texts have the same values.
    try expectJson(.yaml11, &.{
        .{ .input = "[!!int 010, 010]", .json = "[8,8]" },
        .{ .input = "[!!int 0b101, 0b101]", .json = "[5,5]" },
        .{ .input = "[!!int 1:30, 1:30]", .json = "[90,90]" },
        .{ .input = "[!!int 1_0, 1_0]", .json = "[10,10]" },
    });
    try expectRefused(.yaml11, &.{ "!!int 08", "!!int '1:'", "!!int _1" });
}

test "ENG-8176: a long number that is not decimal is refused, not converted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The conversion takes quadratic time.
    _ = try load(arena, "0x" ++ "f" ** 1024, .core);
    for ([_][]const u8{ "0x" ++ "f" ** 1025, "!!int 0x" ++ "f" ** 1025, "{0x" ++ "f" ** 1025 ++ ": 1}" }) |input| {
        try testing.expectError(error.IntegerTooLong, load(arena, input, .core));
    }
    const decimal = "9" ** 100_000;
    try testing.expectEqualStrings(decimal, (try load(arena, decimal, .core)).big_int);
}

test "ENG-8176: only YAML 1.1 has floats with underscores" {
    const input = "[1_0.5, 685.230_15e+03]";
    try expectJson(.core, &.{.{ .input = input, .json = "[\"1_0.5\",\"685.230_15e+03\"]" }});
    try expectJson(.yaml11, &.{.{ .input = input, .json = "[10.5,685230.15]" }});
    try expectRefused(.core, &.{"!!float 1_0.5"});
    try expectJson(.yaml11, &.{.{ .input = "[!!float 1_0.5, !!float 1:30.5]", .json = "[10.5,90.5]" }});
}

test "ENG-8176: !!bool uses the booleans of the schema" {
    try expectJson(.yaml11, &.{
        .{ .input = "[!!bool yes, !!bool No, !!bool \"on\", !!bool OFF, !!bool y, !!bool true]", .json = "[true,false,true,false,true,true]" },
    });
    try expectJson(.core, &.{.{ .input = "[!!bool true, !!bool False, !!bool \"TRUE\"]", .json = "[true,false,true]" }});
    try expectJson(.json, &.{.{ .input = "[!!bool true, !!bool false]", .json = "[true,false]" }});
    for (std.enums.values(Schema)) |schema| {
        try expectRefused(schema, &.{ "!!bool x", "!!bool 1", "!!bool", "!!bool ''", "!!bool 'true '" });
    }
    try expectRefused(.core, &.{ "!!bool yes", "!!bool tRue" });
    try expectRefused(.json, &.{ "!!bool yes", "!!bool True" });
}

test "ENG-8176: !!null accepts only the nulls of the schema" {
    for (std.enums.values(Schema)) |schema| {
        try expectRefused(schema, &.{ "!!null abc", "!!null 0", "!!null 'null '", "!!null false" });
    }
    for (typed_schemas) |schema| {
        try expectJson(schema, &.{.{ .input = "[!!null null, !!null \"null\", !!null , !!null '']", .json = "[null,null,null,null]" }});
    }
    try expectJson(.core, &.{.{ .input = "[!!null ~, !!null NULL]", .json = "[null,null]" }});
    try expectRefused(.json, &.{"!!null ~"});
}

test "ENG-8176: writers refuse a big_int that is no decimal number" {
    for ([_][]const u8{ "", "-", "1,\"admin\":true", "1\n- 2", "+1", "0x10", "01", "1.5", "1 ", "--1", "\"" }) |text| {
        errdefer std.debug.print("text: {f}\n", .{std.json.fmt(text, .{})});
        const value = yaml.Value{ .big_int = text };
        try testing.expectError(error.InvalidInteger, yaml.toJson(testing.allocator, value, .{}));
        try testing.expectError(error.InvalidInteger, yaml.dumpAll(testing.allocator, &.{value}, .{}));
        try testing.expectError(error.InvalidInteger, yaml.debugJsonValue(testing.allocator, &.{value}));
        var pairs = [_]yaml.ValueKVPair{.{ .k = value, .v = .null }};
        try testing.expectError(error.InvalidInteger, yaml.toJson(testing.allocator, .{ .map = &pairs }, .{}));
    }
}

test "ENG-8176: keys with the same value are duplicates" {
    const refused = [_][]const u8{
        "{0x1: a, 1: b}",
        "{0o7: a, 7: b}",
        "{+1: a, 1: b}",
        "{~: a, null: b}",
        "{: a, null: b}",
        "{True: a, true: b}",
        "{1.0: a, 1.00: b}",
        "{1e3: a, 1000.0: b}",
        "{.nan: a, .NaN: b}",
        "{!!int '1': a, 1: b}",
        "{!!str 1: a, '1': b}",
        "{0x10000000000000000: a, 18446744073709551616: b}",
        "{&x 1: a, *x : b}",
    };
    for (refused) |input| {
        errdefer std.debug.print("input: {s}\n", .{input});
        try testing.expectError(error.DuplicateKey, yaml.loadAll(testing.allocator, input, .{}));
        const docs = try yaml.loadAll(testing.allocator, input, .{ .unique_keys = false });
        docs[0].deinit();
        testing.allocator.free(docs);
    }
    const distinct = [_][]const u8{ "{1: a, '1': b}", "{1: a, 1.0: b}", "{null: a, 'null': b, '': c}", "{0x1: a, '0x1': b}", "{true: a, 'true': b}", "{yes: a, true: b}" };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (distinct) |input| {
        errdefer std.debug.print("input: {s}\n", .{input});
        const value = try load(arena, input, .core);
        _ = try load(arena, try yaml.dumpAll(arena, &.{value}, .{}), .core);
    }
    try testing.expectError(error.DuplicateKey, yaml.loadAll(testing.allocator, "{yes: a, true: b}", .{ .schema = .yaml11 }));
}

test "ENG-8176: the graph dump uses the schema of the document and escapes names" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { Schema, []const u8 }{ .{ .failsafe, "!!str" }, .{ .json, "!!str" }, .{ .core, "!!str" }, .{ .yaml11, "!!bool" } }) |case| {
        const docs = try yaml.loadAll(arena, "yes", .{ .schema = case[0] });
        const expected = try std.fmt.allocPrint(arena, "{{\"d\":[{{\"k\":\"s\",\"t\":\"{s}\",\"v\":\"yes\"}}]}}", .{case[1]});
        try testing.expectEqualStrings(expected, try yaml.debugJsonGraph(arena, docs));
    }
    const docs = try yaml.loadAll(arena, "- &a\"b !<x\\y> 1\n- *a\"b\n", .{});
    try testing.expectEqualStrings(
        "{\"d\":[{\"k\":\"q\",\"i\":[{\"k\":\"s\",\"t\":\"x\\\\y\",\"v\":\"1\",\"a\":\"a\\\"b\"},{\"k\":\"*\",\"r\":\"a\\\"b\"}]}]}",
        try yaml.debugJsonGraph(arena, docs),
    );
}

test "ENG-8175: an alias means the last anchor of that name before it" {
    try expectJson(.core, &.{
        .{ .input = "a: &x 1\nb: *x\nc: &x 2\nd: *x\n", .json = "{\"a\":1,\"b\":1,\"c\":2,\"d\":2}" },
    });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.UndefinedAnchor, load(arena, "- *x\n- &x 1\n", .core));
    // The anchor of a collection is there before its content.
    try testing.expectError(error.AliasCycle, load(arena, "- &x 1\n- &x [*x]\n", .core));
}
