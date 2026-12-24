// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Parallel YAML operations using thread-pool scheduling.

const std = @import("std");
const tp = @import("thread_pool");

var global_pool: ?tp.ThreadPool = null;
var pool_mutex: tp.sync.Mutex = .{};

pub fn getPool() *tp.ThreadPool {
    pool_mutex.lock();
    defer pool_mutex.unlock();

    if (global_pool == null) {
        global_pool = tp.ThreadPool.init(std.heap.page_allocator, .{}) catch @panic("thread-pool: init failed");
    }
    return &global_pool.?;
}

pub fn deinitPool() void {
    pool_mutex.lock();
    defer pool_mutex.unlock();

    if (global_pool) |*pool| {
        pool.deinit();
        global_pool = null;
    }
}

// ============================================================================
// Parallel Array/Sequence Processing
// ============================================================================

const MAX_CHUNKS = 64;

/// Cuts `len` items into at most MAX_CHUNKS chunks, of which only the last one
/// can have fewer than `size` items. None is empty.
const Split = struct {
    len: usize,
    size: usize,
    count: usize,

    fn init(len: usize, min_size: usize) Split {
        const size = @max(min_size, std.math.divCeil(usize, len, MAX_CHUNKS) catch unreachable);
        const split: Split = .{
            .len = len,
            .size = size,
            .count = std.math.divCeil(usize, len, size) catch unreachable,
        };
        std.debug.assert(split.count <= MAX_CHUNKS and split.end(split.count - 1) == len);
        return split;
    }

    fn start(self: Split, i: usize) usize {
        return i * self.size;
    }

    fn end(self: Split, i: usize) usize {
        return @min(self.start(i) + self.size, self.len);
    }
};

/// Call `process` of every chunk, in the pool and on this thread, and wait until
/// all are done.
fn runChunks(comptime Chunk: type, chunks: []Chunk) void {
    const Task = struct {
        chunk: *Chunk,
        is_done: bool = false,

        fn run(ctx: *anyopaque, _: *tp.TaskContext) void {
            const task: *@This() = @ptrCast(@alignCast(ctx));
            task.chunk.process();
            task.is_done = true;
        }
    };
    var tasks: [MAX_CHUNKS]Task = undefined;
    var batch: [MAX_CHUNKS]tp.BatchTask = undefined;
    for (chunks, tasks[0..chunks.len], batch[0..chunks.len]) |*chunk, *task, *entry| {
        task.* = .{ .chunk = chunk };
        entry.* = .{ .task_fn = &Task.run, .ctx = @ptrCast(task) };
    }

    // Not from pool.waitGroup(), which needs a pool that is not shut down.
    var wg: tp.WaitGroup = .{};
    // A full pool takes only the first tasks, without an error. With an error it
    // has taken none.
    const submitted = if (getPool().submitBatch(batch[0..chunks.len], .{ .wait_group = &wg })) |result| result.submitted else |_| 0;
    for (chunks[submitted..]) |*chunk| chunk.process();
    wg.wait();
    // A shutdown of the pool can cancel tasks, which also ends the wait.
    for (tasks[0..submitted]) |task| if (!task.is_done) task.chunk.process();
}

/// Set each item of `results` to `mapFn` of the item of `items` at the same
/// place. `results` needs the length of `items`.
///
/// `mapFn` runs on several threads at once, and cannot use the functions of this
/// file itself: it would wait for the pool on a thread of the pool.
pub fn parallelMapArray(
    comptime T: type,
    comptime R: type,
    items: []const T,
    results: []R,
    comptime mapFn: fn (T) R,
) void {
    std.debug.assert(items.len == results.len);

    const Chunk = struct {
        items: []const T,
        results: []R,

        fn process(self: *@This()) void {
            for (self.items, self.results) |item, *result| result.* = mapFn(item);
        }
    };

    const THRESHOLD = 32;
    if (items.len < THRESHOLD) {
        var all: Chunk = .{ .items = items, .results = results };
        return all.process();
    }

    const split = Split.init(items.len, THRESHOLD);
    var chunks: [MAX_CHUNKS]Chunk = undefined;
    for (chunks[0..split.count], 0..) |*chunk, i| chunk.* = .{
        .items = items[split.start(i)..split.end(i)],
        .results = results[split.start(i)..split.end(i)],
    };
    runChunks(Chunk, chunks[0..split.count]);
}

/// Combine `initial` and all items of `data` in their order, as
/// `reduceFn(reduceFn(initial, data[0]), data[1])` and so on. `initial` counts
/// once.
///
/// `reduceFn` has to be associative, because it also combines the results of
/// neighbouring parts: `T` is the type of an item and of a result. It need not be
/// commutative. A sum of floats can differ in its last digits from the one of a
/// loop. As in `parallelMapArray`, `reduceFn` cannot use the functions of this
/// file.
pub fn parallelReduce(
    comptime T: type,
    data: []const T,
    initial: T,
    comptime reduceFn: fn (T, T) T,
) T {
    const THRESHOLD = 512;
    if (data.len < THRESHOLD) {
        var acc = initial;
        for (data) |v| acc = reduceFn(acc, v);
        return acc;
    }

    const Chunk = struct {
        data: []const T,
        result: T,

        fn process(self: *@This()) void {
            var acc = self.data[0];
            for (self.data[1..]) |v| acc = reduceFn(acc, v);
            self.result = acc;
        }
    };

    const split = Split.init(data.len, THRESHOLD);
    var chunks: [MAX_CHUNKS]Chunk = undefined;
    for (chunks[0..split.count], 0..) |*chunk, i| chunk.* = .{
        .data = data[split.start(i)..split.end(i)],
        .result = undefined,
    };
    runChunks(Chunk, chunks[0..split.count]);

    var acc = initial;
    for (chunks[0..split.count]) |chunk| acc = reduceFn(acc, chunk.result);
    return acc;
}

test "parallel reduce" {
    const data = [_]i32{ 1, 2, 3, 4, 5 };
    const sum = parallelReduce(i32, &data, 0, struct {
        fn add(a: i32, b: i32) i32 {
            return a + b;
        }
    }.add);
    try std.testing.expectEqual(@as(i32, 15), sum);
}
