//! Real-time pacing: keeps emulated time from running ahead of the wall clock,
//! for runs exchanging traffic with the host (host CAN interfaces), which runs
//! on wall-clock time.
//!
//! The run loop calls `pace` between CPU slices: when emulated time is ahead,
//! it sleeps until the wall clock catches up. When the emulator is too slow to
//! keep up, emulated time falls behind; slices ending behind by more than
//! `tolerance_ps` are counted, and the drift is reported at the end of the run.
//! Runs without host traffic are free-running and not paced.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const Io = std.Io;
const timebase = @import("timebase.zig");

const ps_per_ns = 1000;

pub const Pacer = struct {
    io: Io,
    /// Wall clock and emulated time at the start of the paced run.
    wall_start: Io.Timestamp,
    start_ps: u64,
    /// Lag behind the wall clock tolerated before a slice is counted late.
    tolerance_ps: u64 = 1_000_000_000,
    /// Slices ending behind the wall clock by more than `tolerance_ps`.
    late_slices: u64 = 0,
    /// Largest lag seen at the end of a slice.
    max_lag_ps: u64 = 0,

    pub fn start(io: Io, now_ps: u64) Pacer {
        return .{ .io = io, .wall_start = .now(io, .awake), .start_ps = now_ps };
    }

    /// Emulated time minus wall-clock time since the start: positive when
    /// emulated time is ahead.
    pub fn driftPs(self: *const Pacer, now_ps: u64) i128 {
        const wall_ns = self.wall_start.untilNow(self.io, .awake).toNanoseconds();
        return @as(i128, now_ps - self.start_ps) - @as(i128, wall_ns) * ps_per_ns;
    }

    /// Sleeps until the wall clock reaches `now_ps`, or records the lag.
    pub fn pace(self: *Pacer, now_ps: u64) Io.Cancelable!void {
        const drift_ps = self.driftPs(now_ps);
        if (drift_ps > 0) {
            const ns: i96 = @intCast(@divFloor(drift_ps, ps_per_ns));
            return self.io.sleep(.fromNanoseconds(ns), .awake);
        }
        const lag_ps: u64 = @intCast(@min(-drift_ps, std.math.maxInt(u64)));
        self.max_lag_ps = @max(self.max_lag_ps, lag_ps);
        if (lag_ps > self.tolerance_ps) self.late_slices += 1;
    }

    /// `emulated <s>, wall clock <s>, drift <s>`.
    pub fn writeReport(self: *const Pacer, now_ps: u64, writer: *Io.Writer) Io.Writer.Error!void {
        const drift_ps = self.driftPs(now_ps);
        const emulated_ps = now_ps - self.start_ps;
        const wall_ps: u64 = @intCast(@as(i128, emulated_ps) - drift_ps);
        try writer.writeAll("emulated ");
        try timebase.formatSeconds(emulated_ps, writer);
        try writer.writeAll(", wall clock ");
        try timebase.formatSeconds(wall_ps, writer);
        try writer.writeAll(", drift ");
        if (drift_ps < 0) try writer.writeAll("-");
        try timebase.formatSeconds(@intCast(@abs(drift_ps)), writer);
    }
};

test "sleeps while emulated time is ahead, counts late slices" {
    const io = std.testing.io;
    var pacer: Pacer = .start(io, 0);
    pacer.tolerance_ps = 1_000_000_000; // 1 ms
    try pacer.pace(2_000_000_000);
    try std.testing.expect(pacer.driftPs(2_000_000_000) <= 0);
    try std.testing.expectEqual(0, pacer.late_slices);
    io.sleep(.fromMilliseconds(5), .awake) catch {};
    try pacer.pace(2_000_000_000);
    try std.testing.expectEqual(1, pacer.late_slices);
    try std.testing.expect(pacer.max_lag_ps >= 3_000_000_000);
}
