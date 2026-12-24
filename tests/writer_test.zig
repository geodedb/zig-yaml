// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! ENG-8203: what the writers write can be read back, or they return an error.

const std = @import("std");
const yaml = @import("yaml");

const testing = std.testing;
const Value = yaml.Value;

fn valuesEqual(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    switch (a) {
        .str => |s| return std.mem.eql(u8, s, b.str),
        .big_int => |s| return std.mem.eql(u8, s, b.big_int),
        .seq => |items| {
            if (items.len != b.seq.len) return false;
            for (items, b.seq) |x, y| if (!valuesEqual(x, y)) return false;
            return true;
        },
        .map => |pairs| {
            if (pairs.len != b.map.len) return false;
            for (pairs, b.map) |x, y| {
                if (!valuesEqual(x.k, y.k) or !valuesEqual(x.v, y.v)) return false;
            }
            return true;
        },
        else => return std.meta.eql(a, b),
    }
}

fn expectSurvives(arena: std.mem.Allocator, value: Value, opts: yaml.EmitOptions) !void {
    const text = try yaml.dumpAll(arena, &.{value}, opts);
    errdefer std.debug.print("options: {any}\nwritten:\n{s}\n", .{ opts, text[0..@min(text.len, 2000)] });
    for ([_]yaml.Schema{ .core, .yaml11 }) |schema| {
        const docs = try yaml.loadAll(arena, text, .{ .schema = schema });
        try testing.expectEqual(1, docs.len);
        const actual = try yaml.resolveToValue(arena, &docs[0], .{ .schema = schema });
        try testing.expect(valuesEqual(value, actual));
    }
}

const all_options = options: {
    var list: []const yaml.EmitOptions = &.{};
    for (std.enums.values(yaml.CollectionStyle)) |collection_style| {
        for (std.enums.values(yaml.QuoteStyle)) |quote_style| {
            for ([_]u16{ 0, 12 }) |max_line_width| {
                for ([_]u8{ 1, 2, 5 }) |indent| {
                    list = list ++ [1]yaml.EmitOptions{.{
                        .collection_style = collection_style,
                        .quote_style = quote_style,
                        .max_line_width = max_line_width,
                        .indent = indent,
                        .blank_lines_between_keys = indent == 1,
                    }};
                }
            }
        }
    }
    break :options list;
};

/// Random values with every type, also collections as keys.
const Generator = struct {
    arena: std.mem.Allocator,
    random: std.Random,

    fn value(self: Generator, depth: usize) error{OutOfMemory}!Value {
        const kinds: u8 = if (depth == 0) 8 else 14;
        return switch (self.random.uintLessThan(u8, kinds)) {
            0 => .null,
            1 => .{ .bool = self.random.boolean() },
            2 => .{ .int = self.random.int(i64) >> self.random.int(u6) },
            3 => .{ .big_int = try std.fmt.allocPrint(self.arena, "{s}9{d:0>20}", .{
                if (self.random.boolean()) "-" else "", self.random.int(u64),
            }) },
            4 => .{ .float = self.random.floatNorm(f64) * std.math.pow(f64, 10, self.random.floatNorm(f64) * 20) },
            5 => switch (self.random.uintLessThan(u8, 3)) {
                0 => .inf_pos,
                1 => .inf_neg,
                else => .nan,
            },
            6, 7 => .{ .str = try self.string() },
            8...10 => .{ .seq = try self.sequence(depth - 1) },
            else => .{ .map = try self.mapping(depth - 1) },
        };
    }

    fn sequence(self: Generator, depth: usize) ![]Value {
        const items = try self.arena.alloc(Value, self.random.uintAtMost(usize, 4));
        for (items) |*item| item.* = try self.value(depth);
        return items;
    }

    fn mapping(self: Generator, depth: usize) ![]yaml.ValueKVPair {
        var pairs: std.ArrayList(yaml.ValueKVPair) = .empty;
        next: for (0..self.random.uintAtMost(usize, 4)) |_| {
            const key = try self.value(depth);
            for (pairs.items) |pair| if (valuesEqual(pair.k, key)) continue :next;
            try pairs.append(self.arena, .{ .k = key, .v = try self.value(depth) });
        }
        return pairs.items;
    }

    fn string(self: Generator) ![]const u8 {
        const pieces = [_][]const u8{
            "a",    "bc",   " ",   "  ",   "\n",   "\r",     "\t",     "-",        "---",      "...",      ".",         ":", ": ", "#", " #",
            "?",    "? ",   "- ",  ",",    "[",    "]",      "{",      "}",        "&",        "*",        "!",         "|", ">",  "'", "\"",
            "\\",   "%",    "@",   "`",    "0",    "17",     "0x",     "e",        "+",        "_",        "~",         "=", "<<",
            "é",
            "null", "true", "yes", "\x00", "\x7f", "\u{85}", "\u{a0}", "\u{2028}", "\u{2029}", "\u{feff}", "\u{1f600}",
        };
        var text: std.ArrayList(u8) = .empty;
        for (0..self.random.uintAtMost(usize, 5)) |_| {
            try text.appendSlice(self.arena, pieces[self.random.uintLessThan(usize, pieces.len)]);
        }
        // Around the 1024 characters of a key without `?`, which are not bytes.
        if (self.random.uintLessThan(u8, 200) == 0) {
            const unit = if (self.random.boolean()) "é" else "k";
            for (0..1000 + self.random.uintAtMost(usize, 40)) |_| try text.appendSlice(self.arena, unit);
        }
        return text.items;
    }
};

test "ENG-8203: random values survive every collection style" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var prng = std.Random.DefaultPrng.init(8203);
    for (0..3000) |i| {
        _ = arena_state.reset(.retain_capacity);
        errdefer std.debug.print("case {d}\n", .{i});
        const generator = Generator{ .arena = arena_state.allocator(), .random = prng.random() };
        const value = try generator.value(4);
        // Every style for each value, the other options in turn.
        const turn = i % (all_options.len / 3);
        for (0..3) |style| {
            try expectSurvives(arena_state.allocator(), value, all_options[style * all_options.len / 3 + turn]);
        }
    }
}

test "ENG-8203: collections and long texts as keys inside of flow collections" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "{[{1: 2}]: 3}",
        "{{a: [b]}: 3, c: d}",
        "- {[[a], {b: c}]: {d: [e]}}\n",
        "{[aaaa, bbbb, cccc, dddd, eeee]: 1}",
        "[{[aaaa, bbbb, cccc, dddd, eeee]: {[ffff, gggg, hhhh]: iiii}}]",
        "{? " ++ "k" ** 1025 ++ " : 1, b: 2}",
        "{? [" ++ "k, " ** 400 ++ "] : 1, b: 2}",
        "{" ++ "é" ** 600 ++ ": 1, b: 2}",
    }) |input| {
        const docs = try yaml.loadAll(arena, input, .{});
        const value = try yaml.resolveToValue(arena, &docs[0], .{});
        for (all_options) |opts| try expectSurvives(arena, value, opts);
    }
}

test "ENG-8203: an indentation of 0 is refused" {
    for (std.enums.values(yaml.CollectionStyle)) |style| {
        const opts = yaml.EmitOptions{ .indent = 0, .collection_style = style };
        try testing.expectError(error.InvalidIndent, yaml.dumpAll(testing.allocator, &.{.null}, opts));
    }
}

test "ENG-8203: writers refuse text that is not UTF-8" {
    for ([_][]const u8{ "\xff", "a\x80", "\xc3", "\xc0\xaf", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\"\xc3\"", "\xe2\x80" }) |text| {
        errdefer std.debug.print("text: {x}\n", .{text});
        const string = Value{ .str = text };
        var items = [_]Value{string};
        var pairs = [_]yaml.ValueKVPair{.{ .k = string, .v = .null }};
        for ([_]Value{ string, .{ .seq = &items }, .{ .map = &pairs } }) |value| {
            for (std.enums.values(yaml.QuoteStyle)) |quote_style| {
                try testing.expectError(error.InvalidUtf8, yaml.dumpAll(testing.allocator, &.{value}, .{ .quote_style = quote_style }));
            }
            try testing.expectError(error.InvalidUtf8, yaml.toJson(testing.allocator, value, .{}));
            try testing.expectError(error.InvalidUtf8, yaml.toJsonArray(testing.allocator, &.{value}, .{}));
            try testing.expectError(error.InvalidUtf8, yaml.debugJsonValue(testing.allocator, &.{value}));
        }
    }
}

test "ENG-8203: line separators, control characters and byte order marks are escaped" {
    const text = "a\u{85}b\u{2028}c\u{2029}d\u{feff}e\u{9f}f\u{ffff}g\u{a0}\u{2027}\u{202a}é\u{1f600}";
    const escaped = "\"a\\u0085b\\u2028c\\u2029d\\uFEFFe\\u009Ff\\uFFFFg\u{a0}\u{2027}\u{202a}é\u{1f600}\"";
    const a = testing.allocator;
    const value = Value{ .str = text };
    for (std.enums.values(yaml.QuoteStyle)) |quote_style| {
        const written = try yaml.dumpAll(a, &.{value}, .{ .quote_style = quote_style, .doc_start = false, .doc_end = false });
        defer a.free(written);
        try testing.expectEqualStrings(escaped ++ "\n", written);
    }
    const json = try yaml.toJson(a, value, .{});
    defer a.free(json);
    try testing.expectEqualStrings(escaped, json);
    const parsed = try std.json.parseFromSlice([]const u8, a, json, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(text, parsed.value);
}

test "a big_int has no negative zero" {
    const a = testing.allocator;
    const zero: Value = .{ .big_int = "-0" };
    const text = try yaml.dumpAll(a, &.{zero}, .{ .doc_start = false, .doc_end = false });
    defer a.free(text);
    try testing.expectEqualStrings("0\n", text);
    const json = try yaml.toJson(a, zero, .{});
    defer a.free(json);
    try testing.expectEqualStrings("0", json);
    const debug = try yaml.debugJsonValue(a, &.{zero});
    defer a.free(debug);
    try testing.expect(std.mem.indexOf(u8, debug, "-") == null);
}

test "every character survives in strings, next to others and alone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var text: std.ArrayList(u8) = .empty;
    var code_point: u21 = 0;
    while (code_point < 0x11000) : (code_point += 1) {
        if (code_point >= 0xD800 and code_point < 0xE000) continue;
        var buf: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(code_point, &buf);
        try text.appendSlice(arena, buf[0..len]);
        if (code_point % 3 == 0) try text.appendSlice(arena, "ab");
    }
    const value: Value = .{ .str = text.items };

    const json = try yaml.toJson(arena, value, .{});
    try testing.expectEqualStrings(text.items, try std.json.parseFromSliceLeaky([]const u8, arena, json, .{}));
    const opts: yaml.EmitOptions = .{ .quote_style = .double };
    try expectSurvives(arena, value, opts);

    const written = try yaml.dumpAll(arena, &.{value}, opts);
    for ([_][]const u8{ json, written }) |output| {
        for ([_][]const u8{ "\u{85}", "\u{9F}", "\u{2028}", "\u{2029}", "\u{FEFF}", "\u{FFFE}", "\u{FFFF}", "\x00", "\x1F" }) |raw| {
            try testing.expect(std.mem.indexOf(u8, output, raw) == null);
        }
    }
}
