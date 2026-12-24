// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! ENG-8269: Zig does not look at functions that nothing uses. These tests use
//! every public declaration that a program can reach through `yaml`, so that one
//! that does not compile cannot hide.

const std = @import("std");
const yaml = @import("yaml");
const options = @import("options");

const testing = std.testing;

/// Without the thread pool, using this declaration is a compile error.
fn isMissing(comptime T: type, comptime name: []const u8) bool {
    return T == yaml and !options.thread_pool and std.mem.eql(u8, name, "parallel");
}

/// Whether the source of `T` is in this package. The name of a type starts with
/// the one of its file.
fn isOwn(comptime T: type) bool {
    const name = @typeName(T);
    const file = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
    if (std.mem.eql(u8, file, "json")) return true; // also a name in std
    for (.{ "std", "pool" }) |foreign| { // pool.zig is in thread_pool
        if (std.mem.eql(u8, file, foreign)) return false;
    }
    return !@hasDecl(std, file);
}

fn contains(comptime types: []const type, comptime T: type) bool {
    for (types) |t| if (t == T) return true;
    return false;
}

/// `seen` and all types of this package that `T` leads to: by public
/// declarations, fields, parameters and results.
fn collect(comptime seen: []const type, comptime T: type) []const type {
    var types = seen;
    switch (@typeInfo(T)) {
        .pointer => |p| return collect(types, p.child),
        .optional => |o| return collect(types, o.child),
        .array => |a| return collect(types, a.child),
        .error_union => |e| return collect(types, e.payload),
        .@"fn" => |f| {
            for (f.params) |param| if (param.type) |P| {
                types = collect(types, P);
            };
            if (f.return_type) |R| types = collect(types, R);
            return types;
        },
        .@"struct", .@"union", .@"enum", .@"opaque" => {},
        else => return types,
    }
    if (!isOwn(T) or contains(types, T)) return types;
    types = types ++ .{T};
    switch (@typeInfo(T)) {
        inline .@"struct", .@"union" => |info| for (info.fields) |field| {
            types = collect(types, field.type);
        },
        else => {},
    }
    for (std.meta.declarations(T)) |decl| {
        if (isMissing(T, decl.name)) continue;
        const D = @TypeOf(@field(T, decl.name));
        types = collect(types, if (D == type) @field(T, decl.name) else D);
    }
    return types;
}

const all_types = blk: {
    @setEvalBranchQuota(1_000_000);
    break :blk collect(&.{}, yaml);
};

fn isGeneric(comptime D: type) bool {
    return @typeInfo(D) == .@"fn" and @typeInfo(D).@"fn".is_generic;
}

test "every public declaration compiles" {
    @setEvalBranchQuota(1_000_000);
    inline for (all_types) |T| {
        inline for (comptime std.meta.declarations(T)) |decl| {
            if (comptime isMissing(T, decl.name)) continue;
            if (comptime isGeneric(@TypeOf(@field(T, decl.name)))) continue;
            _ = &@field(T, decl.name);
        }
    }
}

test "the walk reaches the files and nested types" {
    inline for (.{
        yaml.scanner.Scanner,
        yaml.composer_mod.Composer,
        yaml.validate_mod.Validator,
        yaml.json_mod,
        yaml.debug_json,
        yaml.comptime_mod.Value.KVPair,
        yaml.limits.LimitChecker,
        yaml.EventIterator,
    }) |T| try testing.expect(comptime contains(all_types, T));
    if (options.thread_pool) try testing.expect(comptime contains(all_types, yaml.parallel));
}

// Functions with `anytype` or `comptime` parameters compile only when something
// calls them. This list has to name each of them, with a call.

const Call = struct { name: []const u8, run: *const fn () anyerror!void };

const common_calls = [_]Call{
    .{ .name = "yaml.writeError", .run = writeErrors },
    .{ .name = "error.writeError", .run = writeErrors },
    .{ .name = "yaml.comptimeParse", .run = parseAtCompileTime },
    .{ .name = "yaml.comptimeParseField", .run = parseAtCompileTime },
    .{ .name = "comptime.parse", .run = parseAtCompileTime },
    .{ .name = "comptime.parseField", .run = parseAtCompileTime },
    .{ .name = "comptime.tryParse", .run = parseAtCompileTime },
    .{ .name = "yaml.schema.optional", .run = makeSchemas },
    .{ .name = "yaml.schema.seqOf", .run = makeSchemas },
    .{ .name = "yaml.schema.mapOf", .run = makeSchemas },
    .{ .name = "validate.optional", .run = makeSchemas },
    .{ .name = "validate.seqOf", .run = makeSchemas },
    .{ .name = "validate.mapOf", .run = makeSchemas },
    .{ .name = "limits.LimitChecker.init", .run = makeLimits },
    .{ .name = "limits.LimitChecker.initFromParseOptions", .run = makeLimits },
    .{ .name = "scanner.Scanner.init", .run = scan },
};

const calls = common_calls ++ if (options.thread_pool) [_]Call{
    .{ .name = "parallel.parallelMapArray", .run = runParallel },
    .{ .name = "parallel.parallelReduce", .run = runParallel },
} else [_]Call{};

fn isCalled(name: []const u8) bool {
    for (calls) |call| if (std.mem.eql(u8, call.name, name)) return true;
    return false;
}

test "every generic public function is called" {
    @setEvalBranchQuota(1_000_000);
    var found: usize = 0;
    inline for (all_types) |T| {
        inline for (comptime std.meta.declarations(T)) |decl| {
            if (comptime isMissing(T, decl.name)) continue;
            if (comptime !isGeneric(@TypeOf(@field(T, decl.name)))) continue;
            const name = @typeName(T) ++ "." ++ decl.name;
            errdefer std.debug.print("{s} is generic: add it to `calls`\n", .{name});
            try testing.expect(isCalled(name));
            found += 1;
        }
    }
    try testing.expectEqual(calls.len, found);
    for (calls) |call| try call.run();
}

fn writeErrors() !void {
    var buffer: [200]u8 = undefined;
    var err: yaml.ParseError = .{ .code = .duplicate_key, .line = 2, .col = 3, .offset = 9, .context = "" };
    for ([_][]const u8{ "", "name" }) |context| {
        err.context = context;
        var writer: std.Io.Writer = .fixed(&buffer);
        try yaml.writeError(&writer, err);
        try testing.expect(std.mem.endsWith(u8, writer.buffered(), if (context.len == 0) "column 3" else ": name"));
        writer = .fixed(&buffer);
        try yaml.err_mod.writeError(&writer, err);
        try testing.expect(writer.buffered().len > 0);
    }
}

fn parseAtCompileTime() !void {
    const text = "a: 1";
    try testing.expectEqual(1, (comptime yaml.comptimeParse(text)).get("a").?.asInt().?);
    try testing.expectEqual(1, (comptime yaml.comptimeParseField(text, "a")).?.asInt().?);
    try testing.expectEqual(1, (comptime yaml.comptime_mod.parse(text)).get("a").?.asInt().?);
    try testing.expectEqual(1, (comptime yaml.comptime_mod.parseField(text, "a")).?.asInt().?);
    try testing.expectEqual(1, (comptime yaml.comptime_mod.tryParse(text)).value.get("a").?.asInt().?);
}

fn makeSchemas() !void {
    inline for (.{ yaml.schema, yaml.validate_mod }) |from| {
        const pairs = [_]yaml.ValueKVPair{.{ .k = .{ .str = "a" }, .v = .{ .seq = &.{} } }};
        const schema = from.mapOf(.str, from.optional(from.seqOf(.int)));
        var result = try yaml.validateValue(testing.allocator, .{ .map = @constCast(&pairs) }, schema);
        defer result.deinit(testing.allocator);
        try testing.expect(result.valid);
    }
}

fn makeLimits() !void {
    const Checker = yaml.limits.LimitChecker;
    try testing.expectEqual(7, Checker.init(.{ .max_bytes = 7 }).max_bytes);
    try testing.expectEqual(7, Checker.initFromParseOptions(yaml.ParseOptions{ .max_bytes = 7 }).max_bytes);
}

fn scan() !void {
    var scanner = try yaml.scanner.Scanner.init(testing.allocator, "a", yaml.ParseOptions{});
    defer scanner.deinit();
    try testing.expect(try scanner.nextToken() != null);
}

fn double(x: i64) i64 {
    return 2 * x;
}

fn add(a: i64, b: i64) i64 {
    return a + b;
}

fn runParallel() !void {
    const input = [_]i64{ 1, 2, 3 };
    var output: [3]i64 = undefined;
    yaml.parallel.parallelMapArray(i64, i64, &input, &output, double);
    try testing.expectEqual([_]i64{ 2, 4, 6 }, output);
    try testing.expectEqual(6, yaml.parallel.parallelReduce(i64, &input, 0, add));
}
