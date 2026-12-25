// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! ENG-8167: the work done for an input is bounded by its size and the limits.
//!
//! The bounds are counts (events, scanned bytes, allocated bytes), never
//! wall-clock time, so the tests give the same result on a loaded machine.

const std = @import("std");
const yaml = @import("yaml");

const testing = std.testing;

const Stream = struct {
    events: usize,
    failed: bool,
    /// Bytes of input consumed when the stream ended or failed.
    consumed: usize,
    /// The most tokens the scanner held back to find out what a node is.
    held: usize,
};

/// Drain the event stream. Fails when it does not end within a fixed number of
/// events per input byte, or when start and end events are not nested properly.
fn drain(input: []const u8, opts: yaml.ParseOptions) !Stream {
    errdefer std.debug.print("input ({d} bytes): {f}\n", .{ input.len, std.json.fmt(input[0..@min(input.len, 60)], .{}) });
    var parser = try yaml.Parser.init(testing.allocator, input, opts);
    defer parser.deinit();

    var open: std.ArrayList(std.meta.Tag(yaml.Event)) = .empty;
    defer open.deinit(testing.allocator);

    const max_events = 8 * input.len + 16;
    var events: usize = 0;
    var held: usize = 0;
    while (events < max_events) : (events += 1) {
        const event = parser.nextEvent() catch {
            return .{ .events = events, .failed = true, .consumed = parser.inner.scan.pos, .held = held };
        };
        held = @max(held, parser.inner.scan.queue.items.len);
        switch (event) {
            .stream_end => {
                try testing.expectEqual(@as(usize, 0), open.items.len);
                return .{ .events = events, .failed = false, .consumed = parser.inner.scan.pos, .held = held };
            },
            .doc_start, .seq_start, .map_start => try open.append(testing.allocator, event),
            .doc_end => try testing.expectEqual(.doc_start, open.pop()),
            .seq_end => try testing.expectEqual(.seq_start, open.pop()),
            .map_end => try testing.expectEqual(.map_start, open.pop()),
            else => {},
        }
    }
    return error.TooManyEvents;
}

/// `prefix` followed by `unit` repeated up to `size` bytes (caller frees).
fn repeated(prefix: []const u8, unit: []const u8, size: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, prefix);
    while (buf.items.len + unit.len <= size) try buf.appendSlice(testing.allocator, unit);
    return buf.toOwnedSlice(testing.allocator);
}

test "ENG-8167: a stray flow indicator after a document is an error, not endless documents" {
    for ([_][]const u8{
        "]",       "}",    ",",       " ]",         "a: 1\n]", "- a\n}", "[a]]",
        "{a: b}}", "[a],", "--- ]",   "...\n]",     "&a ]",    "!t }",   "? ]",
        "- ]",     "a: }", "[a]\n[b", "\"a\"\n, b", "!,",      ", ]|",   ", '",
    }) |input| {
        const result = try drain(input, .{});
        try testing.expect(result.failed);
        try testing.expectError(error.ParseFailed, yaml.loadAll(testing.allocator, input, .{ .max_nodes = 64 }));
    }
}

test "ENG-8167: every short token sequence ends within a bounded number of events" {
    const tokens = [_][]const u8{
        "a", " ", "\n", "- ", ":", "?",   ",",   "[", "]",  "{",
        "}", "&", "*a", "!",  "'", "|\n", "...", "#", "\t", "---",
    };
    var buf: [16]u8 = undefined;
    for (tokens) |a| for (tokens) |b| for (tokens) |c| {
        const input = try std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ a, b, c });
        _ = try drain(input, .{});
        const docs = yaml.loadAll(testing.allocator, input, .{ .max_nodes = 64 }) catch |err| {
            errdefer std.debug.print("input: {f}\n", .{std.json.fmt(input, .{})});
            try testing.expect(err != error.MaxNodesExceeded);
            continue;
        };
        for (docs) |*d| d.deinit();
        testing.allocator.free(docs);
    };
}

test "ENG-8167: single-pair mappings in a flow sequence have balanced events" {
    const Case = struct { input: []const u8, expected: []const u8 };
    for ([_]Case{
        .{ .input = "[:]", .expected = "{\"d\":[[{\"@\":[[null,null]]}]]}" },
        .{ .input = "[a: ]", .expected = "{\"d\":[[{\"@\":[[\"a\",null]]}]]}" },
        .{ .input = "[a: 1, b]", .expected = "{\"d\":[[{\"@\":[[\"a\",1]]},\"b\"]]}" },
        .{ .input = "[a: [1, 2], b]", .expected = "{\"d\":[[{\"@\":[[\"a\",[1,2]]]},\"b\"]]}" },
        .{ .input = "[a: {b: 1}]", .expected = "{\"d\":[[{\"@\":[[\"a\",{\"@\":[[\"b\",1]]}]]}]]}" },
    }) |case| {
        const result = try drain(case.input, .{});
        try testing.expect(!result.failed);

        const docs = try yaml.loadAll(testing.allocator, case.input, .{});
        defer {
            for (docs) |*d| d.deinit();
            testing.allocator.free(docs);
        }
        const value = try yaml.resolveToValue(testing.allocator, &docs[0], .{});
        defer yaml.freeValue(testing.allocator, &value);
        const json = try yaml.debugJsonValue(testing.allocator, &.{value});
        defer testing.allocator.free(json);
        try testing.expectEqualStrings(case.expected, json);
    }
}

test "ENG-8167: document end markers do not use the native stack" {
    // One stack frame per marker overflowed the stack for this input.
    const input = try repeated("", "...\n", 4 * 1024 * 1024);
    defer testing.allocator.free(input);
    const result = try drain(input, .{});
    try testing.expect(!result.failed);
    try testing.expect(result.events <= 2);
}

test "ENG-8167: the tokens held back for a possible key are bounded" {
    // The first token of each input may turn out to be a key, and so may many
    // after it. A key has at most 1024 characters.
    for ([_][]const u8{ "a,", "\u{e9},", "[],", "{},", "&a b,", "a: b,", "[a]: b,", "[[a]: b]: c," }) |unit| {
        for ([_][]const u8{ "[", "- [", "{a: [", "? [" }) |prefix| {
            const input = try repeated(prefix, unit, 32 * 1024);
            defer testing.allocator.free(input);
            const result = try drain(input, .{});
            try testing.expect(result.events > 1000);
            try testing.expect(result.held <= 1100);
        }
    }
}

test "ENG-8167: nesting is limited to max_depth and to the hard limit" {
    for ([_][]const u8{ "[", "- ", "? ", "{a: ", "[a: " }) |unit| {
        const input = try repeated("", unit, 64 * 1024);
        defer testing.allocator.free(input);
        for ([_]u16{ 1, 200, std.math.maxInt(u16) }) |max_depth| {
            const opts = yaml.ParseOptions{ .max_depth = max_depth };
            const limit: usize = yaml.limits.effectiveMaxDepth(max_depth);
            const result = try drain(input, opts);
            try testing.expect(result.failed);
            try testing.expect(result.consumed <= (limit + 4) * unit.len);
            try testing.expectError(error.ParseFailed, yaml.loadAll(testing.allocator, input, opts));
        }
    }
}

test "ENG-8167: long lines, keys and scalars are limited and copied a bounded number of times" {
    const size = 128 * 1024;
    const line = try repeated("", "a", size + 1);
    defer testing.allocator.free(line);

    for ([_][]const u8{ "{s}", "{{s}: b}", "'{s}'", "{\"{s}\": b}", "|\n  {s}", "[{s}]" }) |shape| {
        for ([_]usize{ size, size + 1 }) |len| {
            const input = try std.mem.replaceOwned(u8, testing.allocator, shape, "{s}", line[0..len]);
            defer testing.allocator.free(input);

            var counter = testing.FailingAllocator.init(testing.allocator, .{});
            const a = counter.allocator();
            if (yaml.loadAll(a, input, .{ .max_scalar_bytes = size })) |docs| {
                for (docs) |*d| d.deinit();
                a.free(docs);
                try testing.expectEqual(size, len);
            } else |err| {
                try testing.expectEqual(error.ParseFailed, err);
                try testing.expectEqual(size + 1, len);
            }
            try testing.expect(counter.allocated_bytes <= 16 * size);
        }
    }
}

test "ENG-8167: tag prefixes expand to a bounded number of bytes" {
    // 4 KiB of prefix, used 4096 times: 16 MiB of tags from 24 KiB of input.
    const prefix = "p" ** 4096;
    const input = try repeated("%TAG !e! " ++ prefix ++ "\n---\n[", "!e!x,", 24 * 1024);
    defer testing.allocator.free(input);
    const max_bytes = 32 * 1024;
    const opts = yaml.ParseOptions{ .max_bytes = max_bytes, .max_scalar_bytes = max_bytes };

    var counter = testing.FailingAllocator.init(testing.allocator, .{});
    try testing.expectError(error.ParseFailed, yaml.loadAll(counter.allocator(), input, opts));
    try testing.expect(counter.allocated_bytes <= 64 * max_bytes);

    const result = yaml.loadAllWithDetails(testing.allocator, input, opts);
    try testing.expectEqual(yaml.ErrorCode.input_too_large, result.parse_error.?.code);
}

test "ENG-8167: built-in tags never reach the expansion limit" {
    const input = try repeated("[", "!!a,", 32 * 1024 - 1);
    defer testing.allocator.free(input);
    const closed = try std.mem.concat(testing.allocator, u8, &.{ input, "]" });
    defer testing.allocator.free(closed);
    try testing.expect(!(try drain(closed, .{ .max_bytes = closed.len, .max_scalar_bytes = 16 })).failed);
}

test "ENG-8167: aliases expand to a bounded number of bytes and nodes" {
    const allocator = testing.allocator;
    // A long scalar behind few aliases stays far below max_nodes.
    const big = "x" ** 4096;
    const flat = try repeated("- &a " ++ big ++ "\n", "- *a\n", 24 * 1024);
    defer allocator.free(flat);
    // Ten levels of ten aliases each: 10^9 leaves.
    var nested: std.ArrayList(u8) = .empty;
    defer nested.deinit(allocator);
    try nested.appendSlice(allocator, "- &l0 lol\n");
    for (1..10) |level| {
        try nested.print(allocator, "- &l{d} [", .{level});
        for (0..10) |_| try nested.print(allocator, "*l{d},", .{level - 1});
        try nested.appendSlice(allocator, "]\n");
    }

    const Case = struct { input: []const u8, opts: yaml.ParseOptions, err: anyerror };
    for ([_]Case{
        .{ .input = flat, .opts = .{ .max_bytes = 32 * 1024 }, .err = error.MaxExpansionExceeded },
        .{ .input = nested.items, .opts = .{ .max_nodes = 10_000 }, .err = error.MaxNodesExceeded },
    }) |case| {
        const docs = try yaml.loadAll(allocator, case.input, case.opts);
        defer {
            for (docs) |*d| d.deinit();
            allocator.free(docs);
        }
        var counter = testing.FailingAllocator.init(allocator, .{});
        try testing.expectError(case.err, yaml.resolveToValue(counter.allocator(), &docs[0], case.opts));
        try testing.expect(counter.allocated_bytes <= 2 * 1024 * 1024);
    }
}

test "ENG-8167: expansion stops exactly behind its limit" {
    const allocator = testing.allocator;
    // Three aliases to 10 bytes add 30 bytes.
    const input = "[&a 0123456789, *a, *a, *a]";
    for ([_]struct { usize, bool }{ .{ 29, false }, .{ 30, true }, .{ 31, true } }) |case| {
        const docs = try yaml.loadAll(allocator, input, .{});
        defer {
            for (docs) |*d| d.deinit();
            allocator.free(docs);
        }
        const opts = yaml.ParseOptions{ .max_bytes = 1, .max_scalar_bytes = case[0] };
        const result = yaml.resolveToValue(allocator, &docs[0], opts);
        if (case[1]) {
            const value = try result;
            yaml.freeValue(allocator, &value);
        } else {
            try testing.expectError(error.MaxExpansionExceeded, result);
        }
    }

    // Two tags with a prefix of 20 bytes add 40 bytes.
    const tags = "%TAG ! 01234567890123456789\n--- [!a b, !a c]\n";
    try testing.expect((try drain(tags, .{ .max_bytes = tags.len, .max_scalar_bytes = 1 })).failed == false);
    const long = "%TAG ! 01234567890123456789\n--- [!a b, !a b, !a b, !a b]\n";
    try testing.expect(4 * 20 > long.len);
    try testing.expect((try drain(long, .{ .max_bytes = long.len, .max_scalar_bytes = 79 })).failed);
    try testing.expect(!(try drain(long, .{ .max_bytes = long.len, .max_scalar_bytes = 80 })).failed);
}

test "ENG-8167: Scanner.init leaks nothing when an allocation fails" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var scanner = yaml.scanner.Scanner.init(failing.allocator(), "a", .{}) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        scanner.deinit();
        break;
    }
    try testing.expect(fail_index > 0);
}

test "ENG-8176: aliases as keys do not copy the number that they mean" {
    const allocator = testing.allocator;
    const input = try repeated("- &a +" ++ "9" ** 4096 ++ "\n", "- {*a : 1}\n", 24 * 1024);
    defer allocator.free(input);
    var counter = testing.FailingAllocator.init(allocator, .{});
    const docs = try yaml.loadAll(counter.allocator(), input, .{});
    defer {
        for (docs) |*d| d.deinit();
        counter.allocator().free(docs);
    }
    // 1800 copies would take 7 MiB.
    try testing.expect(counter.allocated_bytes <= 3 * 1024 * 1024);
}
