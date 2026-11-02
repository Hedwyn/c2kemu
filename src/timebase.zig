//! Emulated time: converts the CPU cycle count into elapsed device time, so that
//! traced events can be placed on a real time axis (seconds, as a logic analyzer
//! would show them) rather than only counted in cycles.
//!
//! CPU cycles are SYSCLK cycles, and SYSCLK changes during a run: INTOSC2 / 4 out
//! of reset, the PLL output once firmware has configured the clock tree. The run
//! is split in segments of constant SYSCLK frequency; the clock model closes the
//! current segment and opens a new one whenever a clock tree write changes
//! SYSCLK. Time is in integer picoseconds: a `u64` covers ~213 days.
//!
//! @date: 02.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");

pub const ps_per_s: u64 = 1_000_000_000_000;

pub const TimeBase = struct {
    /// CPU cycle counter.
    cycles: *const u64,
    /// SYSCLK frequency of the current segment.
    hz: u64,
    /// Cycle count and time at the start of the current segment.
    start_cycle: u64,
    start_ps: u64 = 0,
    /// Segments so far, current one included.
    segment_count: u64 = 1,

    /// Time 0 is the current cycle count, running at `hz`.
    pub fn init(cycles: *const u64, hz: u64) TimeBase {
        return .{ .cycles = cycles, .hz = hz, .start_cycle = cycles.* };
    }

    /// Time at cycle count `cycle`, which must be within the current segment.
    /// Exact when the SYSCLK period is a whole number of picoseconds, truncated
    /// to the picosecond otherwise.
    pub fn psAt(self: *const TimeBase, cycle: u64) u64 {
        std.debug.assert(cycle >= self.start_cycle);
        // No SYSCLK: the CPU would be halted, time does not advance in cycles.
        if (self.hz == 0) return self.start_ps;
        const elapsed = @as(u128, cycle - self.start_cycle) * ps_per_s / self.hz;
        return self.start_ps + @as(u64, @intCast(elapsed));
    }

    /// Current time.
    pub fn nowPs(self: *const TimeBase) u64 {
        return self.psAt(self.cycles.*);
    }

    /// Reports SYSCLK, called on every clock tree write. A new segment starts at
    /// the current cycle count when the frequency changed.
    pub fn setFrequency(self: *TimeBase, hz: u64) void {
        if (hz == self.hz) return;
        const cycle = self.cycles.*;
        self.start_ps = self.psAt(cycle);
        self.start_cycle = cycle;
        self.hz = hz;
        self.segment_count += 1;
    }
};

/// Formats a time in picoseconds as seconds with picosecond digits.
pub fn formatSeconds(ps: u64, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{d}.{d:0>12} s", .{ ps / ps_per_s, ps % ps_per_s });
}

const testing = std.testing;

test "segments at 10 MHz then 200 MHz" {
    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, 10_000_000);
    cycles = 1_000;
    try testing.expectEqual(100_000_000, time.nowPs());
    time.setFrequency(10_000_000);
    try testing.expectEqual(1, time.segment_count);

    time.setFrequency(200_000_000);
    try testing.expectEqual(2, time.segment_count);
    try testing.expectEqual(1_000, time.start_cycle);
    try testing.expectEqual(100_000_000, time.start_ps);
    cycles = 1_001;
    try testing.expectEqual(100_005_000, time.nowPs());
    // 1 s at 200 MHz.
    cycles = 1_000 + 200_000_000;
    try testing.expectEqual(ps_per_s + 100_000_000, time.nowPs());
}

test "no overflow over long segments" {
    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, 200_000_000);
    // One day.
    cycles = 86_400 * 200_000_000;
    try testing.expectEqual(86_400 * ps_per_s, time.nowPs());
}

test "seconds format" {
    var text: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&text);
    try formatSeconds(500_000_230_000, &writer);
    try testing.expectEqualStrings("0.500000230000 s", writer.buffered());
}
