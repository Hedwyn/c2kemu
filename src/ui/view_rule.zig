//! How a source is shown: unit, linear scale and offset, color. Shared by the
//! plot panel and the watch panel; the text form of a rule belongs to the
//! watch panel.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const unit_len = 8;

pub const ViewRule = struct {
    /// Shown value = raw value * `scale` + `offset`.
    scale: f64 = 1,
    offset: f64 = 0,
    unit: [unit_len:0]u8 = std.mem.zeroes([unit_len:0]u8),
    /// Null: the plot picks one.
    color: ?[4]f32 = null,

    pub fn unitText(self: *const ViewRule) []const u8 {
        return std.mem.sliceTo(&self.unit, 0);
    }

    pub fn shown(self: *const ViewRule, raw: f64) f64 {
        return raw * self.scale + self.offset;
    }
};

test "shown applies scale then offset" {
    const rule: ViewRule = .{ .scale = 0.01, .offset = -1 };
    try std.testing.expectApproxEqAbs(@as(f64, 1), rule.shown(200), 1e-12);
}
