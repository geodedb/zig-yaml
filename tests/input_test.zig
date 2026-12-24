// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! ENG-8269: documents from files and readers.

const std = @import("std");
const builtin = @import("builtin");
const yaml = @import("yaml");

const testing = std.testing;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

/// Gives `data` in parts of at most `part` bytes, and then ends, fails or
/// starts again.
const PartReader = struct {
    data: []const u8,
    part: usize,
    end: enum { stop, fail, repeat },
    pos: usize = 0,
    interface: Reader = .{ .vtable = &.{ .stream = stream }, .buffer = &.{}, .seek = 0, .end = 0 },

    fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const self: *PartReader = @alignCast(@fieldParentPtr("interface", r));
        if (self.pos == self.data.len) switch (self.end) {
            .stop => return error.EndOfStream,
            .fail => return error.ReadFailed,
            .repeat => self.pos = 0,
        };
        const rest = self.data[self.pos..];
        const n = try w.write(limit.sliceConst(rest[0..@min(rest.len, self.part)]));
        self.pos += n;
        return n;
    }
};

const File = struct {
    tmp: testing.TmpDir,
    path_buf: [64]u8 = undefined,

    fn init(data: []const u8) !File {
        var self: File = .{ .tmp = testing.tmpDir(.{}) };
        errdefer self.tmp.cleanup();
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "in.yaml", .data = data });
        return self;
    }

    fn deinit(self: *File) void {
        self.tmp.cleanup();
    }

    /// The path of `name` in the folder, from the current folder.
    fn path(self: *File, name: []const u8) ![]const u8 {
        return std.fmt.bufPrint(&self.path_buf, ".zig-cache/tmp/{s}/{s}", .{ self.tmp.sub_path, name });
    }
};

fn free(docs: []yaml.Document) void {
    for (docs) |*d| d.deinit();
    testing.allocator.free(docs);
}

/// Free `docs` after checking that they are one document, a sequence of `n`
/// scalars `text`.
fn expectItems(docs: []yaml.Document, n: usize, text: []const u8) !void {
    defer free(docs);
    try testing.expectEqual(1, docs.len);
    const items = docs[0].node(docs[0].root()).q.items;
    try testing.expectEqual(n, items.len);
    for (items) |id| try testing.expectEqualStrings(text, docs[0].node(id).s.v);
}

test "loadAllFromFile reads a file" {
    var file = try File.init("- abc\n" ** 50_000);
    defer file.deinit();
    const docs = try yaml.loadAllFromFile(testing.allocator, testing.io, try file.path("in.yaml"), .{});
    try expectItems(docs, 50_000, "abc");
}

test "loadAllFromFile reads an empty file like an empty string" {
    var file = try File.init("");
    defer file.deinit();
    const docs = try yaml.loadAllFromFile(testing.allocator, testing.io, try file.path("in.yaml"), .{});
    defer free(docs);
    const expected = try yaml.loadAll(testing.allocator, "", .{});
    defer free(expected);
    try testing.expectEqual(expected.len, docs.len);
}

test "loadAllFromFile accepts max_bytes and refuses one byte more" {
    var file = try File.init("- abc\n" ** 3);
    defer file.deinit();
    const path = try file.path("in.yaml");
    try expectItems(try yaml.loadAllFromFile(testing.allocator, testing.io, path, .{ .max_bytes = 18 }), 3, "abc");
    try testing.expectError(error.InputTooLarge, yaml.loadAllFromFile(testing.allocator, testing.io, path, .{ .max_bytes = 17 }));
    try testing.expectError(error.InputTooLarge, yaml.loadAllFromFile(testing.allocator, testing.io, path, .{ .max_bytes = 0 }));
}

test "loadAllFromFile returns the error of the file system" {
    var file = try File.init("a: 1");
    defer file.deinit();
    try testing.expectError(error.FileNotFound, yaml.loadAllFromFile(testing.allocator, testing.io, try file.path("missing.yaml"), .{}));
    try testing.expectError(error.IsDir, yaml.loadAllFromFile(testing.allocator, testing.io, try file.path(""), .{}));
}

test "loadAllFromFile reads files whose size the system gives as 0" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const path = "/proc/sys/kernel/ostype"; // Linux, and a line break
    for ([_]usize{ 6, 100 }) |max_bytes| {
        const docs = try yaml.loadAllFromFile(testing.allocator, testing.io, path, .{ .max_bytes = max_bytes });
        defer free(docs);
        try testing.expectEqual(1, docs.len);
        try testing.expectEqualStrings("Linux", docs[0].node(docs[0].root()).s.v);
    }
    for ([_]usize{ 0, 1, 5 }) |max_bytes| {
        try testing.expectError(error.InputTooLarge, yaml.loadAllFromFile(testing.allocator, testing.io, path, .{ .max_bytes = max_bytes }));
    }
}

test "loadAllFromFile returns the error of a read that fails" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // It can be opened, but nothing is at address 0.
    try testing.expectError(error.InputOutput, yaml.loadAllFromFile(testing.allocator, testing.io, "/proc/self/mem", .{}));
}

test "loadAllFromReader reads until the end" {
    for ([_]usize{ 1, 7, 100_000 }) |part| {
        var source: PartReader = .{ .data = "- abc\n" ** 1000, .part = part, .end = .stop };
        try expectItems(try yaml.loadAllFromReader(testing.allocator, &source.interface, .{}), 1000, "abc");
    }
}

test "loadAllFromReader reads an open file" {
    var file = try File.init("- abc\n" ** 1000);
    defer file.deinit();
    const handle = try file.tmp.dir.openFile(testing.io, "in.yaml", .{});
    defer handle.close(testing.io);
    var buffer: [100]u8 = undefined;
    var reader = handle.reader(testing.io, &buffer);
    try expectItems(try yaml.loadAllFromReader(testing.allocator, &reader.interface, .{}), 1000, "abc");
}

test "readers accept max_bytes and refuse more" {
    const a = testing.allocator;
    var exact: PartReader = .{ .data = "- abc\n", .part = 4, .end = .stop };
    try expectItems(try yaml.loadAllFromReader(a, &exact.interface, .{ .max_bytes = 6 }), 1, "abc");
    var fixed: Reader = .fixed("- abc\n");
    try testing.expectError(error.InputTooLarge, yaml.loadAllFromReader(a, &fixed, .{ .max_bytes = 5 }));
    var endless: PartReader = .{ .data = "- abc\n", .part = 6, .end = .repeat };
    try testing.expectError(error.InputTooLarge, yaml.loadAllFromReader(a, &endless.interface, .{ .max_bytes = 10_000 }));
    try testing.expectError(error.InputTooLarge, yaml.streamEventsFromReader(a, &endless.interface, .{ .max_bytes = 10_000 }));
    var unlimited: Reader = .fixed("- abc\n");
    try expectItems(try yaml.loadAllFromReader(a, &unlimited, .{ .max_bytes = std.math.maxInt(usize) }), 1, "abc");
}

test "a reader that fails half-way is an error, not the end of the input" {
    const a = testing.allocator;
    var source: PartReader = .{ .data = "- abc\n", .part = 6, .end = .fail };
    try testing.expectError(error.ReadFailed, yaml.loadAllFromReader(a, &source.interface, .{}));
    source.pos = 0;
    try testing.expectError(error.ReadFailed, yaml.streamEventsFromReader(a, &source.interface, .{}));
}

test "streamEventsFromReader gives the events and owns the text" {
    var source: PartReader = .{ .data = "- abc\n" ** 1000, .part = 7, .end = .stop };
    var events = try yaml.streamEventsFromReader(testing.allocator, &source.interface, .{});
    defer events.deinit(testing.allocator);
    var scalars: usize = 0;
    while (try events.iterator.next()) |event| {
        if (event != .scalar) continue;
        try testing.expectEqualStrings("abc", event.scalar.value);
        scalars += 1;
    }
    try testing.expectEqual(1000, scalars);
}

fn loadWithFailures(a: std.mem.Allocator) !void {
    var first: Reader = .fixed("a: [b, c]\n");
    const docs = try yaml.loadAllFromReader(a, &first, .{});
    for (docs) |*d| d.deinit();
    a.free(docs);
    var second: Reader = .fixed("a: [b, c]\n");
    var events = try yaml.streamEventsFromReader(a, &second, .{});
    defer events.deinit(a);
    while (try events.iterator.next()) |_| {}
}

test "readers do not leak when an allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, loadWithFailures, .{});
}
