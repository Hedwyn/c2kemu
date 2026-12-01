//! Number formatting for the UI.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

/// Time with an engineering unit: `1.5 ms`.
pub fn timeText(buffer: []u8, ps: f64) [:0]u8 {
    const magnitude = @abs(ps);
    const scale: f64, const unit: []const u8 = if (magnitude >= 1e12)
        .{ 1e12, "s" }
    else if (magnitude >= 1e9)
        .{ 1e9, "ms" }
    else if (magnitude >= 1e6)
        .{ 1e6, "us" }
    else if (magnitude >= 1e3)
        .{ 1e3, "ns" }
    else
        .{ 1, "ps" };
    const rounded = @round(ps / scale * 1e6) / 1e6;
    return std.fmt.bufPrintSentinel(buffer, "{d} {s}", .{ rounded, unit }, 0) catch blk: {
        buffer[0] = 0;
        break :blk buffer[0..0 :0];
    };
}

test "time text picks an engineering unit" {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1.5 ms", timeText(&buffer, 1.5e9));
    try std.testing.expectEqualStrings("20 ns", timeText(&buffer, 20e3));
    try std.testing.expectEqualStrings("0 ps", timeText(&buffer, 0));
    try std.testing.expectEqualStrings("2 s", timeText(&buffer, 2e12));
}
