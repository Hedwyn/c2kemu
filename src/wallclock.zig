//! Wall clock map: relates emulated time to host wall-clock time, for runs
//! exchanging traffic with the host (host CAN interfaces), whose events happen
//! on wall-clock time.
//!
//! The map is affine, anchored at the start of the paced run:
//!
//!   emulated(wall) = anchor_ps + (wall - anchor_wall) - latency
//!   wall(emulated) = anchor_wall + (emulated - anchor_ps) + latency
//!
//! Wall time is CLOCK_MONOTONIC (`Io.Clock.awake`), which NTP steps do not
//! move. The latency budget runs emulated time a constant amount behind the
//! wall clock, leaving room to see host events before their emulated time is
//! reached. Kernel timestamps (socket receive times) are CLOCK_REALTIME: the
//! map keeps the REALTIME - MONOTONIC offset, sampled again every
//! `refresh_period` to follow clock steps and NTP slewing.
//!
//! @date: 09.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const Io = std.Io;

const ps_per_ns = 1000;

/// Time between samples of the REALTIME - MONOTONIC offset.
pub const refresh_period: Io.Duration = .fromSeconds(1);

pub const WallClock = struct {
    /// Monotonic wall time and emulated time at the anchor.
    anchor_wall: Io.Timestamp,
    anchor_ps: u64,
    /// Emulated time runs this far behind the wall clock.
    latency_ps: u64 = 0,
    /// CLOCK_REALTIME - CLOCK_MONOTONIC, and the monotonic time it was
    /// sampled at.
    realtime_offset: Io.Duration = .zero,
    offset_sampled_at: Io.Timestamp = .zero,

    /// Anchors emulated time `now_ps` at the current wall time.
    pub fn start(io: Io, now_ps: u64, latency_ps: u64) WallClock {
        var clock: WallClock = .{ .anchor_wall = .now(io, .awake), .anchor_ps = now_ps, .latency_ps = latency_ps };
        clock.sampleRealtimeOffset(io);
        return clock;
    }

    /// Emulated time at monotonic wall time `wall`; 0 when it maps before
    /// the emulated time origin.
    pub fn virtualAt(self: *const WallClock, wall: Io.Timestamp) u64 {
        const elapsed_ps = @as(i128, self.anchor_wall.durationTo(wall).nanoseconds) * ps_per_ns;
        const ps = @as(i128, self.anchor_ps) + elapsed_ps - self.latency_ps;
        return std.math.cast(u64, @max(ps, 0)) orelse std.math.maxInt(u64);
    }

    /// First monotonic wall time (to the nanosecond) at which emulated time
    /// `ps` is reached.
    pub fn wallAt(self: *const WallClock, ps: u64) Io.Timestamp {
        const offset_ps = @as(i128, ps) - self.anchor_ps + self.latency_ps;
        const offset_ns: i96 = @intCast(std.math.divCeil(i128, offset_ps, ps_per_ns) catch unreachable);
        return self.anchor_wall.addDuration(.fromNanoseconds(offset_ns));
    }

    /// Emulated time at CLOCK_REALTIME time `realtime` (kernel timestamps).
    pub fn virtualAtRealtime(self: *const WallClock, realtime: Io.Timestamp) u64 {
        return self.virtualAt(realtime.subDuration(self.realtime_offset));
    }

    /// Samples the REALTIME - MONOTONIC offset again when it is older than
    /// `refresh_period` at monotonic time `now`.
    pub fn refresh(self: *WallClock, io: Io, now: Io.Timestamp) void {
        if (self.offset_sampled_at.durationTo(now).nanoseconds >= refresh_period.nanoseconds) self.sampleRealtimeOffset(io);
    }

    /// REALTIME read between two MONOTONIC reads, paired with their midpoint.
    fn sampleRealtimeOffset(self: *WallClock, io: Io) void {
        const before: Io.Timestamp = .now(io, .awake);
        const realtime: Io.Timestamp = .now(io, .real);
        const after: Io.Timestamp = .now(io, .awake);
        const midpoint: Io.Timestamp = .fromNanoseconds(before.nanoseconds + @divFloor(after.nanoseconds - before.nanoseconds, 2));
        self.realtime_offset = midpoint.durationTo(realtime);
        self.offset_sampled_at = after;
    }
};

const testing = std.testing;

fn testClock(latency_ps: u64) WallClock {
    return .{ .anchor_wall = .fromNanoseconds(5_000_000_000), .anchor_ps = 2_000_000, .latency_ps = latency_ps };
}

test "no latency: emulated time follows the wall clock from the anchor" {
    const clock = testClock(0);
    try testing.expectEqual(2_000_000, clock.virtualAt(.fromNanoseconds(5_000_000_000)));
    try testing.expectEqual(2_000_000 + 1_500_000, clock.virtualAt(.fromNanoseconds(5_000_001_500)));
    try testing.expectEqual(Io.Timestamp.fromNanoseconds(5_000_001_500), clock.wallAt(2_000_000 + 1_500_000));
}

test "latency budget: emulated time runs behind the wall clock" {
    const clock = testClock(500_000_000); // 500 us
    try testing.expectEqual(0, clock.virtualAt(.fromNanoseconds(5_000_000_000)));
    try testing.expectEqual(2_000_000, clock.virtualAt(.fromNanoseconds(5_000_500_000)));
    try testing.expectEqual(Io.Timestamp.fromNanoseconds(5_000_500_000), clock.wallAt(2_000_000));
    try testing.expectEqual(Io.Timestamp.fromNanoseconds(5_001_500_000), clock.wallAt(1_002_000_000));
}

test "wallAt rounds up to the nanosecond, virtualAt inverts it" {
    const clock = testClock(250_000);
    for ([_]u64{ 2_000_000, 2_000_001, 2_000_999, 7_123_456_789, 1_000_000_000_000 }) |ps| {
        const wall = clock.wallAt(ps);
        try testing.expect(clock.virtualAt(wall) >= ps);
        try testing.expect(clock.virtualAt(wall) - ps < ps_per_ns);
    }
}

test "wall times before the origin map to 0" {
    const clock = testClock(0);
    try testing.expectEqual(0, clock.virtualAt(.fromNanoseconds(0)));
    try testing.expectEqual(0, clock.virtualAt(.fromNanoseconds(4_999_998_000)));
}

test "kernel REALTIME timestamps go through the offset" {
    var clock = testClock(0);
    clock.realtime_offset = .fromSeconds(1_700_000_000);
    const realtime: Io.Timestamp = .fromNanoseconds(1_700_000_000 * std.time.ns_per_s + 5_000_010_000);
    try testing.expectEqual(2_000_000 + 10_000_000, clock.virtualAtRealtime(realtime));
}

test "offset sampled at start, refreshed after the period" {
    const io = testing.io;
    var clock: WallClock = .start(io, 0, 0);
    const offset_ns = clock.realtime_offset.nanoseconds;
    const now_real: Io.Timestamp = .now(io, .real);
    const now_awake: Io.Timestamp = .now(io, .awake);
    // Within a millisecond of a fresh sample (no clock step in between).
    try testing.expect(@abs(now_awake.durationTo(now_real).nanoseconds - offset_ns) < std.time.ns_per_ms);
    const sampled_at = clock.offset_sampled_at;
    clock.refresh(io, sampled_at.addDuration(.fromMilliseconds(999)));
    try testing.expectEqual(sampled_at, clock.offset_sampled_at);
    // Stale sample: taken again.
    clock.offset_sampled_at = sampled_at.subDuration(refresh_period);
    clock.refresh(io, sampled_at);
    try testing.expect(clock.offset_sampled_at.nanoseconds >= sampled_at.nanoseconds);
}
