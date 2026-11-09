//! Real-time pacing: relates emulated time to the wall clock for runs
//! exchanging traffic with the host (host CAN interfaces), which runs on
//! wall-clock time.
//!
//! `Mode` sets how strictly the two clock domains are kept together. In
//! `accurate` mode the run loop calls `pace` before each CPU slice: it waits
//! until the wall clock map (`wallclock.zig`) reaches the end of the slice, so
//! that every host frame due within the slice has arrived before it runs.
//! Emulated time then stays between one slice and zero behind the map. When
//! the emulator is too slow to keep up, it falls further behind; slices
//! starting late by more than `tolerance_ps` are counted, and the drift is
//! reported at the end of the run along with the real-time load: the share of
//! wall time not spent waiting, i.e. how much of the host CPU the emulation
//! needs to keep up.
//!
//! Host bridges also freeze the emulation (`waitForPs`) until frames they send
//! are due on the wall clock; in `lazy` mode, these are the only waits.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const timebase = @import("timebase.zig");
const WallClock = @import("wallclock.zig").WallClock;

const ps_per_ns = 1000;

/// Waits end with a busy-wait over this last part: sleeps wake up late by up
/// to tens of microseconds (timer slack, scheduling latency).
const spin_margin: Io.Duration = .fromMicroseconds(20);

/// How emulated time follows the wall clock (`--real_time_mode`).
pub const Mode = enum {
    /// No pacing: the emulator runs as fast as it can, host frames are taken
    /// in at the slice they are polled in and sent when processed. The default
    /// without host interface.
    fast,
    /// Runs as fast as it can, frozen only until host frames it sends are due
    /// on the wall clock.
    lazy,
    /// Emulated time kept within one slice of the wall clock map. The default
    /// with a host interface.
    accurate,
};

pub const Pacer = struct {
    io: Io,
    clock: WallClock,
    /// Lag behind the wall clock map tolerated before a slice is counted late.
    tolerance_ps: u64 = 1_000_000_000,
    /// Slices ending behind the wall clock map by more than `tolerance_ps`.
    late_slices: u64 = 0,
    /// Largest lag seen at the end of a slice.
    max_lag_ps: u64 = 0,
    /// Waits, wall time spent in them, and how late they ended past their
    /// deadline.
    wait_count: u64 = 0,
    waited_ns: u64 = 0,
    wait_error_total_ns: u64 = 0,
    max_wait_error_ns: u64 = 0,

    /// Anchors the wall clock map at `now_ps`, emulated time then running
    /// `latency_ps` behind the wall clock. Lowers the timer slack of the
    /// calling thread (Linux) so that short sleeps wake up on time.
    pub fn start(io: Io, now_ps: u64, latency_ps: u64) Pacer {
        if (builtin.os.tag == .linux) _ = std.os.linux.prctl(@intFromEnum(std.os.linux.PR.SET_TIMERSLACK), 1, 0, 0, 0);
        return .{ .io = io, .clock = .start(io, now_ps, latency_ps) };
    }

    /// Emulated time minus the emulated time the wall clock maps to now:
    /// positive when emulated time is ahead.
    pub fn driftPs(self: *const Pacer, now_ps: u64) i128 {
        return self.driftAt(now_ps, .now(self.io, .awake));
    }

    fn driftAt(self: *const Pacer, now_ps: u64, wall: Io.Timestamp) i128 {
        return @as(i128, wall.durationTo(self.clock.wallAt(now_ps)).nanoseconds) * ps_per_ns;
    }

    /// Waits until the wall clock map reaches `slice_end_ps`, the end of the
    /// slice about to run, or records how late the slice starts.
    pub fn pace(self: *Pacer, slice_end_ps: u64) Io.Cancelable!void {
        const wall: Io.Timestamp = .now(self.io, .awake);
        self.clock.refresh(self.io, wall);
        const deadline = self.clock.wallAt(slice_end_ps);
        if (deadline.nanoseconds > wall.nanoseconds) return self.waitUntil(wall, deadline);
        const lag_ps: u64 = @intCast(@min(-self.driftAt(slice_end_ps, wall), std.math.maxInt(u64)));
        self.max_lag_ps = @max(self.max_lag_ps, lag_ps);
        if (lag_ps > self.tolerance_ps) self.late_slices += 1;
    }

    /// Freezes the emulation until the wall clock map reaches `ps` (host frame
    /// commitments). Returns how far the wall clock already is past it, 0
    /// when it waited.
    pub fn waitForPs(self: *Pacer, ps: u64) Io.Cancelable!u64 {
        const wall: Io.Timestamp = .now(self.io, .awake);
        const deadline = self.clock.wallAt(ps);
        if (deadline.nanoseconds > wall.nanoseconds) {
            try self.waitUntil(wall, deadline);
            return 0;
        }
        return @intCast(@as(i128, deadline.durationTo(wall).nanoseconds) * ps_per_ns);
    }

    /// Samples the REALTIME - MONOTONIC offset of the map again when due, for
    /// runs not calling `pace`.
    pub fn refresh(self: *Pacer) void {
        self.clock.refresh(self.io, .now(self.io, .awake));
    }

    /// Sleeps until `spin_margin` before `deadline`, then busy-waits.
    fn waitUntil(self: *Pacer, wall: Io.Timestamp, deadline: Io.Timestamp) Io.Cancelable!void {
        const wake = deadline.subDuration(spin_margin);
        if (wake.nanoseconds > wall.nanoseconds) try wake.withClock(.awake).wait(self.io);
        var now: Io.Timestamp = .now(self.io, .awake);
        while (now.nanoseconds < deadline.nanoseconds) : (now = .now(self.io, .awake)) std.atomic.spinLoopHint();
        const wait_error_ns: u64 = @intCast(deadline.durationTo(now).nanoseconds);
        self.wait_count += 1;
        self.waited_ns += @intCast(wall.durationTo(now).nanoseconds);
        self.wait_error_total_ns += wait_error_ns;
        self.max_wait_error_ns = @max(self.max_wait_error_ns, wait_error_ns);
    }

    /// `emulated <s>, wall clock <s>[, latency budget <s>], drift <s>`, then
    /// the real-time load and wait error.
    pub fn writeReport(self: *const Pacer, now_ps: u64, writer: *Io.Writer) Io.Writer.Error!void {
        const wall: Io.Timestamp = .now(self.io, .awake);
        const drift_ps = self.driftAt(now_ps, wall);
        const emulated_ps = now_ps - self.clock.anchor_ps;
        const wall_ns: u64 = @intCast(@max(self.clock.anchor_wall.durationTo(wall).nanoseconds, 1));
        try writer.writeAll("emulated ");
        try timebase.formatSeconds(emulated_ps, writer);
        try writer.writeAll(", wall clock ");
        try timebase.formatSeconds(wall_ns * ps_per_ns, writer);
        if (self.clock.latency_ps != 0) {
            try writer.writeAll(", latency budget ");
            try timebase.formatSeconds(self.clock.latency_ps, writer);
        }
        try writer.writeAll(", drift ");
        if (drift_ps < 0) try writer.writeAll("-");
        try timebase.formatSeconds(@intCast(@abs(drift_ps)), writer);
        const busy_ns = wall_ns -| self.waited_ns;
        try writer.print("\nreal-time load {d:.1} % ({d} waits", .{
            100.0 * @as(f64, @floatFromInt(busy_ns)) / @as(f64, @floatFromInt(wall_ns)),
            self.wait_count,
        });
        if (self.wait_count != 0) try writer.print(", ended {d:.1} us late on average, {d:.1} us max", .{
            @as(f64, @floatFromInt(self.wait_error_total_ns / self.wait_count)) / 1000.0,
            @as(f64, @floatFromInt(self.max_wait_error_ns)) / 1000.0,
        });
        try writer.writeAll(")");
    }
};

test "waits for the wall clock to reach the slice end, counts late slices" {
    const io = std.testing.io;
    var pacer: Pacer = .start(io, 0, 0);
    pacer.tolerance_ps = 1_000_000_000; // 1 ms
    try pacer.pace(2_000_000_000);
    try std.testing.expect(pacer.driftPs(2_000_000_000) <= 0);
    try std.testing.expectEqual(0, pacer.late_slices);
    try std.testing.expectEqual(1, pacer.wait_count);
    try std.testing.expect(pacer.waited_ns > 0);
    io.sleep(.fromMilliseconds(5), .awake) catch {};
    try pacer.pace(2_000_000_000);
    try std.testing.expectEqual(1, pacer.late_slices);
    try std.testing.expect(pacer.max_lag_ps >= 3_000_000_000);
}

test "latency budget delays the wall time an emulated time is reached" {
    const io = std.testing.io;
    var pacer: Pacer = .start(io, 0, 3_000_000_000); // 3 ms
    const start = pacer.clock.anchor_wall;
    try pacer.pace(1_000_000_000);
    try std.testing.expect(start.untilNow(io, .awake).nanoseconds >= 4 * std.time.ns_per_ms);
    try std.testing.expectEqual(0, pacer.late_slices);
}

test "short waits end within tens of microseconds of the deadline" {
    const io = std.testing.io;
    var pacer: Pacer = .start(io, 0, 0);
    var end_ps: u64 = 0;
    for (0..20) |_| {
        end_ps += 50_000_000; // 50 us
        try pacer.pace(end_ps);
    }
    try std.testing.expect(pacer.wait_count > 0);
    try std.testing.expect(pacer.wait_error_total_ns / pacer.wait_count < 50_000);
}
