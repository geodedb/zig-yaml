// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! ENG-8265, ENG-8273: `yaml.parallel` works with the thread pool and gives the
//! same results as a loop. With `-Dthread-pool=false`, build.zig expects this
//! file to be refused with a clear compile error.

const std = @import("std");
const yaml = @import("yaml");

const testing = std.testing;
const parallel = yaml.parallel;

/// Around the limits for using the pool, for the smallest chunks and for 64 of
/// them.
const lengths = [_]usize{
    0,    1,    31,   32,    33,    511,   512,     513, 2047, 2048,
    2049, 2111, 5000, 32767, 32768, 32769, 100_000,
};

fn numbers(len: usize) ![]i64 {
    const items = try testing.allocator.alloc(i64, len);
    for (items, 0..) |*item, i| item.* = @intCast(i);
    return items;
}

fn double(x: i64) i64 {
    return 2 * x;
}

fn add(a: i64, b: i64) i64 {
    return a + b;
}

/// Numbers that follow each other. Joining is associative, but the order counts,
/// and every number has to be there once.
const Range = struct {
    first: i64,
    last: i64,
    broken: bool = false,

    fn join(a: Range, b: Range) Range {
        return .{ .first = a.first, .last = b.last, .broken = a.broken or b.broken or a.last + 1 != b.first };
    }
};

fn expectDoubled(items: []const i64, comptime mapFn: fn (i64) i64) !void {
    const results = try testing.allocator.alloc(i64, items.len);
    defer testing.allocator.free(results);
    @memset(results, -1);
    parallel.parallelMapArray(i64, i64, items, results, mapFn);
    for (items, results, 0..) |item, result, i| {
        errdefer std.debug.print("item {d} of {d}\n", .{ i, items.len });
        try testing.expectEqual(2 * item, result);
    }
}

test "ENG-8273: parallelMapArray writes every item" {
    defer parallel.deinitPool();
    for (lengths) |len| {
        const items = try numbers(len);
        defer testing.allocator.free(items);
        try expectDoubled(items, double);
    }
}

test "ENG-8273: parallelReduce takes every item and the initial value once" {
    defer parallel.deinitPool();
    for (lengths) |len| {
        errdefer std.debug.print("{d} items\n", .{len});
        const items = try numbers(len);
        defer testing.allocator.free(items);
        var expected: i64 = 10;
        for (items) |item| expected += item;
        try testing.expectEqual(expected, parallel.parallelReduce(i64, items, 10, add));
    }
}

test "ENG-8273: parallelReduce keeps the order" {
    defer parallel.deinitPool();
    for (lengths) |len| {
        errdefer std.debug.print("{d} items\n", .{len});
        const ranges = try testing.allocator.alloc(Range, len);
        defer testing.allocator.free(ranges);
        for (ranges, 0..) |*range, i| range.* = .{ .first = @intCast(i), .last = @intCast(i) };
        const expected: Range = .{ .first = -1, .last = @as(i64, @intCast(len)) - 1 };
        try testing.expectEqual(expected, parallel.parallelReduce(Range, ranges, .{ .first = -1, .last = -1 }, Range.join));
    }
}

/// Holds places in the pool until something opens it, or for at most 3 s.
const Gate = struct {
    var is_open: std.atomic.Value(bool) = .init(false);
    var deadline: i96 = 0;

    fn now() i96 {
        return std.Io.Clock.awake.now(testing.io).nanoseconds;
    }

    fn close() void {
        deadline = now() + 3 * std.time.ns_per_s;
        is_open.store(false, .release);
    }

    fn hold() void {
        while (!is_open.load(.acquire) and now() < deadline) std.Thread.yield() catch {};
    }

    /// Called for the chunks that the pool has no place for.
    fn openAndDouble(x: i64) i64 {
        is_open.store(true, .release);
        return 2 * x;
    }

    fn openAndAdd(a: i64, b: i64) i64 {
        is_open.store(true, .release);
        return a + b;
    }
};

test "ENG-8273: a full or nearly full pool loses no items" {
    defer parallel.deinitPool();
    const items = try numbers(100_000);
    defer testing.allocator.free(items);

    const pool = parallel.getPool();
    const Hold = std.meta.Child(@FieldType(BatchTask(@TypeOf(pool)), "task_fn"));
    const Holder = struct {
        fn run(_: *anyopaque, _: @typeInfo(Hold).@"fn".params[1].type.?) void {
            Gate.hold();
        }
    };
    var tasks: [1024]BatchTask(@TypeOf(pool)) = @splat(.{ .task_fn = &Holder.run, .ctx = @ptrCast(&Gate.is_open) });

    // The pool has 1024 places, and the functions make up to 64 tasks.
    for ([_]usize{ 0, 1, 20, 63 }) |free| {
        errdefer std.debug.print("{d} free places\n", .{free});
        for ([_]bool{ true, false }) |map| {
            Gate.close();
            var held = pool.waitGroup();
            const result = try pool.submitBatch(tasks[free..], .{ .wait_group = &held });
            defer held.wait();
            try testing.expectEqual(tasks.len - free, result.submitted);
            if (map) {
                try expectDoubled(items, Gate.openAndDouble);
            } else {
                try testing.expectEqual(10 + 99_999 * 50_000, parallel.parallelReduce(i64, items, 10, Gate.openAndAdd));
            }
        }
    }
}

fn BatchTask(comptime Pool: type) type {
    const Tasks = @typeInfo(@TypeOf(std.meta.Child(Pool).submitBatch)).@"fn".params[1].type.?;
    return std.meta.Child(Tasks);
}
