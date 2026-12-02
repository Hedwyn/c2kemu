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
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const ps_per_s: u64 = 1_000_000_000_000;

pub const TimeBase = struct {
    /// CPU cycle counter.
    cycles: *const u64,
    /// SYSCLK frequency of the current segment.
    hz: u64,
    /// SYSCLK period in picoseconds when it is a whole number (200 MHz: 5000),
    /// 0 otherwise; set with `hz`.
    ps_per_cycle: u64,
    /// Cycle count and time at the start of the current segment.
    start_cycle: u64,
    start_ps: u64 = 0,
    /// Segments so far, current one included.
    segment_count: u64 = 1,

    /// Time 0 is the current cycle count, running at `hz`.
    pub fn init(cycles: *const u64, hz: u64) TimeBase {
        return .{ .cycles = cycles, .hz = hz, .ps_per_cycle = wholePeriodPs(hz), .start_cycle = cycles.* };
    }

    fn wholePeriodPs(hz: u64) u64 {
        if (hz == 0 or ps_per_s % hz != 0) return 0;
        return ps_per_s / hz;
    }

    /// Time at cycle count `cycle`, which must be within the current segment.
    /// Exact when the SYSCLK period is a whole number of picoseconds, truncated
    /// to the picosecond otherwise.
    pub fn psAt(self: *const TimeBase, cycle: u64) u64 {
        std.debug.assert(cycle >= self.start_cycle);
        // No SYSCLK: the CPU would be halted, time does not advance in cycles.
        if (self.hz == 0) return self.start_ps;
        const cycles = cycle - self.start_cycle;
        // Whole picoseconds per cycle (SYSCLK of 200 MHz, 100 MHz...): the
        // same result without a division, called by devices on hot paths
        // (ADC samples, interrupt traces).
        if (self.ps_per_cycle != 0) {
            if (std.math.mul(u64, cycles, self.ps_per_cycle)) |elapsed| return self.start_ps + elapsed else |_| {}
        }
        const elapsed = @as(u128, cycles) * ps_per_s / self.hz;
        return self.start_ps + @as(u64, @intCast(elapsed));
    }

    /// First cycle count at or after time `ps`, assuming SYSCLK keeps its
    /// current frequency; the current cycle count when `ps` is already past,
    /// `maxInt(u64)` while SYSCLK is stopped.
    pub fn cycleAt(self: *const TimeBase, ps: u64) u64 {
        const now = self.cycles.*;
        if (ps <= self.psAt(now)) return now;
        if (self.hz == 0) return std.math.maxInt(u64);
        const elapsed = std.math.divCeil(u128, @as(u128, ps - self.start_ps) * self.hz, ps_per_s) catch unreachable;
        return std.math.cast(u64, self.start_cycle + elapsed) orelse std.math.maxInt(u64);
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
        self.ps_per_cycle = wholePeriodPs(hz);
        self.segment_count += 1;
    }
};

/// Formats a time in picoseconds as seconds with picosecond digits.
pub fn formatSeconds(ps: u64, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{d}.{d:0>12} s", .{ ps / ps_per_s, ps % ps_per_s });
}

/// Parses a duration with a unit, `s`, `ms`, `us` or `ns` (e.g. `10s`,
/// `2.5ms`), into picoseconds.
pub fn parseDuration(text: []const u8) error{InvalidDuration}!u64 {
    const units = [_]struct { suffix: []const u8, ps: u64 }{
        .{ .suffix = "ms", .ps = 1_000_000_000 },
        .{ .suffix = "us", .ps = 1_000_000 },
        .{ .suffix = "ns", .ps = 1_000 },
        .{ .suffix = "s", .ps = ps_per_s },
    };
    for (units) |unit| {
        if (!std.mem.endsWith(u8, text, unit.suffix)) continue;
        const number = text[0 .. text.len - unit.suffix.len];
        const dot = std.mem.indexOfScalar(u8, number, '.') orelse number.len;
        if (dot == 0) return error.InvalidDuration;
        const whole = std.fmt.parseUnsigned(u64, number[0..dot], 10) catch return error.InvalidDuration;
        var ps = std.math.mul(u64, whole, unit.ps) catch return error.InvalidDuration;
        if (dot == number.len) return ps;
        var digit_ps = unit.ps;
        for (number[dot + 1 ..]) |char| {
            // Below the picosecond.
            if (digit_ps % 10 != 0) return error.InvalidDuration;
            digit_ps /= 10;
            const digit = std.fmt.charToDigit(char, 10) catch return error.InvalidDuration;
            ps = std.math.add(u64, ps, digit * digit_ps) catch return error.InvalidDuration;
        }
        return ps;
    }
    return error.InvalidDuration;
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

test "whole and fractional picoseconds per cycle give the 128-bit quotient" {
    var cycles: u64 = 0;
    for ([_]u64{ 200_000_000, 100_000_000, 120_000_000, 1, 3, 7_000_000_000_000 }) |hz| {
        var time: TimeBase = .init(&cycles, hz);
        time.start_ps = 17;
        for ([_]u64{ 0, 1, 199_999_999, 200_000_001, 86_400 * 200_000_000, std.math.maxInt(u64) / ps_per_s + 1 }) |cycle| {
            const elapsed = @as(u128, cycle) * ps_per_s / hz;
            if (elapsed > std.math.maxInt(u64) - 17) continue;
            try testing.expectEqual(17 + @as(u64, @intCast(elapsed)), time.psAt(cycle));
        }
    }
    // Whole, then fractional, then whole again across segments.
    var time: TimeBase = .init(&cycles, 200_000_000);
    cycles = 1000;
    time.setFrequency(120_000_000);
    try testing.expectEqual(5_000_000, time.start_ps);
    cycles = 1003;
    try testing.expectEqual(5_000_000 + 3 * ps_per_s / 120_000_000, time.nowPs());
    time.setFrequency(100_000_000);
    cycles = 1005;
    try testing.expectEqual(5_025_000 + 2 * 10_000, time.nowPs());
}

test "seconds format" {
    var text: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&text);
    try formatSeconds(500_000_230_000, &writer);
    try testing.expectEqualStrings("0.500000230000 s", writer.buffered());
}

test "cycle at a given time" {
    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, 10_000_000);
    cycles = 1_000;
    time.setFrequency(200_000_000);
    // 100 us at 10 MHz, then 5 ns per cycle.
    try testing.expectEqual(1_000, time.cycleAt(0));
    try testing.expectEqual(1_000, time.cycleAt(100_000_000));
    try testing.expectEqual(1_001, time.cycleAt(100_005_000));
    try testing.expectEqual(1_002, time.cycleAt(100_005_001));
    try testing.expectEqual(1_000 + 200_000_000, time.cycleAt(ps_per_s + 100_000_000));
    time.setFrequency(0);
    try testing.expectEqual(std.math.maxInt(u64), time.cycleAt(ps_per_s));
}

test "duration parsing" {
    try testing.expectEqual(10 * ps_per_s, try parseDuration("10s"));
    try testing.expectEqual(2_500_000_000, try parseDuration("2.5ms"));
    try testing.expectEqual(100_000_000, try parseDuration("100us"));
    try testing.expectEqual(20_000, try parseDuration("20ns"));
    try testing.expectEqual(1, try parseDuration("0.001ns"));
    try testing.expectError(error.InvalidDuration, parseDuration("0.0001ns"));
    try testing.expectError(error.InvalidDuration, parseDuration("10"));
    try testing.expectError(error.InvalidDuration, parseDuration("s"));
    try testing.expectError(error.InvalidDuration, parseDuration(".5s"));
    try testing.expectError(error.InvalidDuration, parseDuration("1.x s"));
    try testing.expectError(error.InvalidDuration, parseDuration("99999999999s"));
}
