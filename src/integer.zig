// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Integers in the notations of the schemas, and their canonical decimal text.

const std = @import("std");

/// Which notations are integers.
pub const Grammar = enum {
    /// `-?(0|[1-9][0-9]*)`
    json,
    /// YAML 1.2 core schema: decimal without leading zeros, `0x`, `0o`
    core,
    /// YAML 1.1: `_` between digits, `0b`, `0x`, octal with a leading zero.
    /// Also `0o`. Base 60 (`1:30`) is not read here.
    yaml11,
    /// What `!!int` accepts: like `core`, but with leading zeros and `_`
    /// between digits, because the tag says that it is an integer.
    tagged,
};

/// The most digits of a number in another base than 10 that does not fit an
/// i64: its conversion to decimal takes quadratic time.
pub const max_converted_digits = 1024;

pub const Literal = struct {
    negative: bool,
    base: u8,
    /// Digits of the base and `_`; at least one digit.
    digits: []const u8,

    /// The value, or null when it does not fit.
    pub fn toI64(self: Literal) ?i64 {
        var value: i64 = 0;
        for (self.digits) |c| {
            if (c == '_') continue;
            const digit: i64 = std.fmt.charToDigit(c, self.base) catch unreachable;
            value = std.math.mul(i64, value, self.base) catch return null;
            // Counts down for negative numbers, so that minInt fits.
            value = (if (self.negative) std.math.sub(i64, value, digit) else std.math.add(i64, value, digit)) catch return null;
        }
        return value;
    }

    /// The value as `-?(0|[1-9][0-9]*)`.
    pub fn toDecimal(self: Literal, allocator: std.mem.Allocator) error{ OutOfMemory, IntegerTooLong }![]u8 {
        const digits = try allocator.alloc(u8, self.digits.len + 1);
        defer allocator.free(digits);
        digits[0] = '-';
        var len: usize = 1;
        for (self.digits) |c| {
            if (c == '_' or (c == '0' and len == 1)) continue;
            digits[len] = c;
            len += 1;
        }
        if (len == 1) return allocator.dupe(u8, "0");
        if (self.base == 10) return allocator.dupe(u8, digits[@intFromBool(!self.negative)..len]);
        if (len - 1 > max_converted_digits) return error.IntegerTooLong;

        var number = try std.math.big.int.Managed.init(allocator);
        defer number.deinit();
        number.setString(self.base, digits[1..len]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCharacter, error.InvalidBase => unreachable,
        };
        if (self.negative) number.negate();
        return number.toString(allocator, 10, .lower) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidBase => unreachable,
        };
    }
};

/// Read `text` as an integer. Returns null when it is none under `grammar`.
pub fn parse(grammar: Grammar, text: []const u8) ?Literal {
    if (text.len == 0) return null;
    const has_sign = text[0] == '-' or (text[0] == '+' and grammar != .json);
    const s = text[@intFromBool(has_sign)..];
    if (s.len == 0) return null;

    var base: u8 = 10;
    var digits: []const u8 = s;
    if (s.len > 1 and s[0] == '0' and grammar != .json) {
        switch (s[1]) {
            'x', 'X' => base = 16,
            'o', 'O' => base = 8,
            'b', 'B' => if (grammar == .yaml11) {
                base = 2;
            },
            else => {},
        }
        if (base != 10) {
            digits = s[2..];
        } else if (grammar == .yaml11) {
            base = 8;
        }
    }
    const leading_zero = base == 10 and s.len > 1 and s[0] == '0';
    if (leading_zero and grammar != .tagged) return null;

    var previous: u8 = '_';
    var has_digit = false;
    for (digits) |c| {
        if (c == '_') {
            switch (grammar) {
                .json, .core => return null,
                .tagged => if (previous == '_') return null,
                .yaml11 => if (base == 10 and !has_digit) return null,
            }
        } else {
            _ = std.fmt.charToDigit(c, base) catch return null;
            has_digit = true;
        }
        previous = c;
    }
    if (!has_digit) return null;
    if (grammar == .tagged and previous == '_') return null;
    return .{ .negative = text[0] == '-', .base = base, .digits = digits };
}

/// `text` if it is a decimal number that JSON and every YAML schema with
/// integers read as the same integer. Zero has no sign: JSON readers take `-0`
/// for a float.
pub fn canonical(text: []const u8) ?[]const u8 {
    if (parse(.json, text) == null) return null;
    return if (std.mem.eql(u8, text, "-0")) "0" else text;
}
