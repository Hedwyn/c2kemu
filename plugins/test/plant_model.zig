//! Plant of the lockstep tests: a staircase low-pass from the level of one
//! pin to a voltage, with a transport delay.
//!
//! The output only changes `delay_ps` after an edge of the pin, to a value
//! computed from the previous value and the time since the previous change, so
//! it is an exact function of the edge history, whatever the order or the
//! instants it is asked for. Two implementations feed it the same edges: a
//! plugin (analog input and pin tap roles) and a lockstep master. When the
//! master's step plus the instruction overshoot is shorter than the delay, the
//! master can stamp the new value in the future and both runs see the same
//! voltage at the same time.
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

/// Pin edge to voltage change.
pub const delay_ps: u64 = 1_000_000;
/// Time constant of the low-pass.
pub const tau_ps: u64 = 5_000_000;
pub const low_uv: i64 = 1_700_000;
pub const high_uv: i64 = 2_500_000;

pub const Plant = struct {
    gpa: std.mem.Allocator,
    /// Instants the output changes, with the value from there on.
    times_ps: std.ArrayList(u64) = .empty,
    values_uv: std.ArrayList(i64) = .empty,
    /// Level of the pin after the last edge.
    high: bool = false,

    pub fn deinit(self: *Plant) void {
        self.times_ps.deinit(self.gpa);
        self.values_uv.deinit(self.gpa);
    }

    /// The pin took level `level` at `ps`. Edges come in time order.
    pub fn onEdge(self: *Plant, ps: u64, level: bool) !void {
        const at_ps = ps + delay_ps;
        const previous_ps: u64 = if (self.times_ps.items.len == 0) 0 else self.times_ps.items[self.times_ps.items.len - 1];
        const previous_uv: i64 = if (self.values_uv.items.len == 0) low_uv else self.values_uv.items[self.values_uv.items.len - 1];
        const target_uv: i64 = if (self.high) high_uv else low_uv;
        const elapsed: i128 = at_ps - previous_ps;
        const step: i128 = @divTrunc((@as(i128, target_uv) - previous_uv) * elapsed, elapsed + tau_ps);
        try self.times_ps.append(self.gpa, at_ps);
        try self.values_uv.append(self.gpa, previous_uv + @as(i64, @intCast(step)));
        self.high = level;
    }

    /// Output at `at_ps`.
    pub fn microvolts(self: *const Plant, at_ps: u64) i64 {
        var low: usize = 0;
        var high: usize = self.times_ps.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.times_ps.items[middle] <= at_ps) low = middle + 1 else high = middle;
        }
        return if (low == 0) low_uv else self.values_uv.items[low - 1];
    }

    /// Instant and value of the last change.
    pub fn last(self: *const Plant) struct { at_ps: u64, uv: i64 } {
        return .{ .at_ps = self.times_ps.items[self.times_ps.items.len - 1], .uv = self.values_uv.items[self.values_uv.items.len - 1] };
    }
};

test "output follows the edges with a delay, as a function of the history only" {
    var plant: Plant = .{ .gpa = std.testing.allocator };
    defer plant.deinit();
    try std.testing.expectEqual(low_uv, plant.microvolts(0));
    try plant.onEdge(10_000_000, true);
    try std.testing.expectEqual(low_uv, plant.microvolts(10_000_000 + delay_ps));
    try plant.onEdge(20_000_000, false);
    const risen = plant.microvolts(20_000_000 + delay_ps);
    try std.testing.expect(risen > low_uv and risen < high_uv);
    // Not before the delay (the first edge's value still holds), and the same at any later query.
    try std.testing.expectEqual(plant.values_uv.items[0], plant.microvolts(20_000_000 + delay_ps - 1));
    try std.testing.expectEqual(risen, plant.microvolts(99_000_000));
}
