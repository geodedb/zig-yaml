// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! ENG-8265: `yaml.parallel` works with the thread pool. With
//! `-Dthread-pool=false`, build.zig expects this file to be refused with a
//! clear compile error.

const std = @import("std");
const yaml = @import("yaml");

fn add(a: i32, b: i32) i32 {
    return a + b;
}

fn double(x: i32) i32 {
    return 2 * x;
}

test "ENG-8265: yaml.parallel is reachable and uses the pool" {
    defer yaml.parallel.deinitPool();
    // Enough items for both functions to use the pool.
    var items: [2000]i32 = undefined;
    for (&items, 0..) |*item, i| item.* = @intCast(i);
    try std.testing.expectEqual(1999 * 1000, yaml.parallel.parallelReduce(i32, &items, 0, add));

    var results: [items.len]i32 = undefined;
    yaml.parallel.parallelMapArray(i32, i32, &items, &results, double);
    for (items, results) |item, result| try std.testing.expectEqual(2 * item, result);
}
