//! Synthetic run for measuring the plot panel without an emulator: 16 sources
//! (8 digital, 8 analog) holding millions of samples over one emulated second.
//! The first digital source toggles like the others, except for a quiet
//! stretch around 0.5 s that holds one 20 ns pulse.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const watch_data = @import("watch_data.zig");

pub const source_count = 16;
/// Time of the rising edge of the pulse, in ps.
pub const pulse_ps: u64 = 500_000_000_000;
pub const pulse_width_ps: u64 = 20_000;
const quiet_start_ps: u64 = 450_000_000_000;
const quiet_end_ps: u64 = 550_000_000_000;

pub fn fill(data: *watch_data.Data, samples_per_source: usize) !void {
    data.lock();
    defer data.unlock();
    data.clear();
    for (0..source_count) |i| {
        var name: [16]u8 = undefined;
        const digital = i % 2 == 0;
        const text = try std.fmt.bufPrint(&name, "{s}{d}", .{ if (digital) "pwm" else "sense", i });
        try data.addSource("synthetic", text, if (digital) 1 else 64, digital, .{ .signed = 64 }, 0);
        try data.subscribe(@intCast(i), false);
    }
    const period_ps: u64 = 1_000_000_000_000 / @as(u64, @max(samples_per_source, 1));
    for (0..source_count) |i| {
        const history = data.histories.items[i].?;
        history.depth = samples_per_source + 1;
        var prng = std.Random.DefaultPrng.init(i);
        const random = prng.random();
        var pulse_done = false;
        var quiet_entered = false;
        for (0..samples_per_source) |k| {
            const time = k * period_ps;
            if (i == 0) {
                if (time >= quiet_start_ps and time < quiet_end_ps) {
                    // Quiet, low: the pulse comes in the middle of it.
                    if (!quiet_entered) try history.append(time, 0);
                    quiet_entered = true;
                    continue;
                }
                if (!pulse_done and time >= quiet_end_ps) {
                    try history.append(pulse_ps, 1);
                    try history.append(pulse_ps + pulse_width_ps, 0);
                    pulse_done = true;
                }
            }
            if (i % 2 == 0) {
                try history.append(time, @floatFromInt(k % 2));
            } else {
                const phase = @as(f64, @floatFromInt(k)) * 2e-5 * @as(f64, @floatFromInt(i));
                try history.append(time, @sin(phase) * 1000 + random.float(f64) * 5);
            }
        }
    }
    data.end_ps = 1_000_000_000_000;
}

test "the pulse in the quiet stretch of the first source survives the reduction of a one second window" {
    const history = @import("history.zig");
    var data: watch_data.Data = .init(std.testing.allocator, std.testing.io);
    defer data.deinit();
    try fill(&data, 200_000);
    const quiet = data.histories.items[0].?;
    var points: history.Points = .{};
    defer points.deinit(std.testing.allocator);
    // 1 s over 250 columns (4 px each at 1000 px): a column is 4 ms, the pulse is 20 ns.
    try quiet.decimate(std.testing.allocator, 0, 1e12, 250, .digital, .{}, &points);
    var pulse_seen = false;
    for (points.xs.items, points.ys.items) |x, y| {
        if (x >= 4.9e11 and x <= 5.1e11 and y == 1) pulse_seen = true;
    }
    try std.testing.expect(pulse_seen);
    // No line slopes across more than a column: after the pulse the signal goes back to 0 at once.
    for (points.xs.items[1..], points.ys.items[1..], 0..) |x, y, k| {
        if (y != points.ys.items[k]) try std.testing.expect(x - points.xs.items[k] <= 1e10);
    }
    try std.testing.expectEqual(@as(?u64, pulse_ps), quiet.nearestEdge(pulse_ps + 5_000));
    try std.testing.expectEqual(@as(?f64, 1), quiet.valueAt(pulse_ps + 10_000));
    try std.testing.expectEqual(@as(?f64, 0), quiet.valueAt(pulse_ps + pulse_width_ps + 1));
}
