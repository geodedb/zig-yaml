// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Text of floats for the emitters.

const std = @import("std");

/// Enough for the 17 significant digits of an f64 with sign, point, up to four
/// zeros and an exponent.
pub const max_len = 32;

/// The shortest text that reads back as `value`: decimal notation for common
/// magnitudes, exponent notation for the others. Decimal notation alone needs
/// more than 300 digits for values such as 1e300.
pub fn format(buf: *[max_len]u8, value: f64) []const u8 {
    const magnitude = @abs(value);
    const decimal = magnitude == 0 or !std.math.isFinite(value) or (magnitude >= 1e-5 and magnitude < 1e16);
    const result = if (decimal)
        std.fmt.bufPrint(buf, "{d}", .{value})
    else
        std.fmt.bufPrint(buf, "{e}", .{value});
    return result catch unreachable; // max_len holds every f64 in this notation
}
