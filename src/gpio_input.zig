//! Levels applied to GPIO pins from outside the device: switches, interlock
//! lines, pulled-up inputs, signal generators.
//!
//! Firmware reads status lines through `GPxDAT`; without a model of what is
//! wired to a pin, an input reads 0 and active-low lines look asserted. A
//! `Driver` says what level a pin carries over emulated time: a constant, a
//! square wave (board file `[gpio]` section) or a plugin. Drivers are pulled:
//! they give a level and the time of their next change, so the run loop can
//! stop at each edge and apply it at the right moment. `Inputs` holds the
//! drivers of a board and applies their edges to the GPIO block.
//!
//! @date: 18.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const gpio = @import("gpio.zig");
const ps_per_s = @import("timebase.zig").ps_per_s;

/// Emulated time of a call.
pub const Time = struct {
    cycle: u64,
    ps: u64,
};

/// Source of the level of one pin.
pub const Driver = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Level at `now`.
        level: *const fn (ptr: *anyopaque, now: Time) bool,
        /// Time in picoseconds of the first change after `now`, null for none.
        next_edge_ps: *const fn (ptr: *anyopaque, now: Time) ?u64,
    };

    /// Driver of `ptr`, whose type has `level(now)` and `nextEdgePs(now)`.
    pub fn of(comptime T: type, ptr: *T) Driver {
        const adapter = struct {
            fn level(p: *anyopaque, now: Time) bool {
                const self: *T = @ptrCast(@alignCast(p));
                return self.level(now);
            }
            fn nextEdgePs(p: *anyopaque, now: Time) ?u64 {
                const self: *T = @ptrCast(@alignCast(p));
                return self.nextEdgePs(now);
            }
            const table: VTable = .{ .level = level, .next_edge_ps = nextEdgePs };
        };
        return .{ .ptr = ptr, .vtable = &adapter.table };
    }
};

/// Fixed level for the whole run.
pub const Constant = struct {
    value: bool,

    pub fn level(self: *const Constant, now: Time) bool {
        _ = now;
        return self.value;
    }

    pub fn nextEdgePs(self: *const Constant, now: Time) ?u64 {
        _ = self;
        _ = now;
        return null;
    }
};

/// Square wave: each period starts high for `high_ps`, then goes low.
pub const Square = struct {
    period_ps: u64,
    /// Strictly between 0 and `period_ps`.
    high_ps: u64,

    pub fn level(self: *const Square, now: Time) bool {
        return now.ps % self.period_ps < self.high_ps;
    }

    pub fn nextEdgePs(self: *const Square, now: Time) ?u64 {
        const start = now.ps - now.ps % self.period_ps;
        return if (now.ps - start < self.high_ps) start + self.high_ps else start + self.period_ps;
    }
};

/// Square wave of `freq_hz` and `duty_pct` percent of high time. Null when
/// the period or the high time rounds to zero picoseconds.
pub fn square(freq_hz: u64, duty_pct: u64) ?Square {
    if (freq_hz == 0 or duty_pct == 0 or duty_pct >= 100) return null;
    const period_ps = ps_per_s / freq_hz;
    const high_ps = period_ps * duty_pct / 100;
    if (high_ps == 0 or high_ps >= period_ps) return null;
    return .{ .period_ps = period_ps, .high_ps = high_ps };
}

/// A driver on a pin, with the level it last applied.
pub const Input = struct {
    pin: u8,
    driver: Driver,
    /// Time of the next change, null once the driver has none.
    next_ps: ?u64 = null,
    /// The driver can get changes at any time (a lockstep master's input):
    /// `Inputs.refreshLive` asks it for its next edge again.
    live: bool = false,
};

/// Drivers of the pins of a board, applied to the GPIO block as time passes.
pub const Inputs = struct {
    entries: []Input = &.{},

    /// Applies the levels of time 0 and computes the first edges.
    pub fn start(self: *Inputs, pins: *gpio.Gpio) void {
        const origin: Time = .{ .cycle = 0, .ps = 0 };
        for (self.entries) |*entry| {
            pins.setExternalLevel(entry.pin, entry.driver.vtable.level(entry.driver.ptr, origin), 0);
            entry.next_ps = entry.driver.vtable.next_edge_ps(entry.driver.ptr, origin);
        }
    }

    /// Time of the next edge of any pin, null when none is left.
    pub fn nextPs(self: *const Inputs) ?u64 {
        var earliest: ?u64 = null;
        for (self.entries) |entry| {
            const at = entry.next_ps orelse continue;
            if (earliest == null or at < earliest.?) earliest = at;
        }
        return earliest;
    }

    /// Asks the drivers that can get changes at any time (`Input.live`) for
    /// their next edge again.
    pub fn refreshLive(self: *Inputs, now: Time) void {
        for (self.entries) |*entry| {
            if (entry.live) entry.next_ps = entry.driver.vtable.next_edge_ps(entry.driver.ptr, now);
        }
    }

    /// Applies the edges due at `now`.
    pub fn apply(self: *Inputs, now: Time, pins: *gpio.Gpio) void {
        for (self.entries) |*entry| {
            const due = entry.next_ps orelse continue;
            if (due > now.ps) continue;
            pins.setExternalLevel(entry.pin, entry.driver.vtable.level(entry.driver.ptr, now), now.cycle);
            entry.next_ps = entry.driver.vtable.next_edge_ps(entry.driver.ptr, now);
        }
    }
};

const testing = std.testing;

test "constant: no edges" {
    var constant: Constant = .{ .value = true };
    const driver: Driver = .of(Constant, &constant);
    try testing.expect(driver.vtable.level(driver.ptr, .{ .cycle = 0, .ps = 5 }));
    try testing.expectEqual(null, driver.vtable.next_edge_ps(driver.ptr, .{ .cycle = 0, .ps = 5 }));
}

test "square: levels and edges" {
    // 1 kHz, 25 %: high for 250 us of each 1 ms.
    var wave = square(1000, 25).?;
    try testing.expectEqual(@as(u64, 1_000_000_000), wave.period_ps);
    try testing.expect(wave.level(.{ .cycle = 0, .ps = 0 }));
    try testing.expect(wave.level(.{ .cycle = 0, .ps = 249_999_999 }));
    try testing.expect(!wave.level(.{ .cycle = 0, .ps = 250_000_000 }));
    try testing.expect(wave.level(.{ .cycle = 0, .ps = 1_000_000_000 }));
    try testing.expectEqual(@as(?u64, 250_000_000), wave.nextEdgePs(.{ .cycle = 0, .ps = 0 }));
    try testing.expectEqual(@as(?u64, 1_000_000_000), wave.nextEdgePs(.{ .cycle = 0, .ps = 250_000_000 }));
    try testing.expectEqual(@as(?u64, 1_250_000_000), wave.nextEdgePs(.{ .cycle = 0, .ps = 1_000_000_000 }));
}

test "square: invalid parameters" {
    try testing.expectEqual(null, square(0, 50));
    try testing.expectEqual(null, square(1000, 0));
    try testing.expectEqual(null, square(1000, 100));
    try testing.expectEqual(null, square(ps_per_s * 2, 50));
}

test "inputs reach GPxDAT and report edges" {
    var pins: gpio.Gpio = .{};
    var released: Constant = .{ .value = true };
    var wave = square(1000, 50).?;
    var entries = [_]Input{
        .{ .pin = 7, .driver = .of(Constant, &released) },
        .{ .pin = 40, .driver = .of(Square, &wave) },
    };
    var inputs: Inputs = .{ .entries = &entries };
    inputs.start(&pins);
    try testing.expect(pins.pinLevel(7));
    try testing.expect(pins.pinLevel(40));
    try testing.expectEqual(@as(?u64, 500_000_000), inputs.nextPs());
    inputs.apply(.{ .cycle = 100, .ps = 500_000_000 }, &pins);
    try testing.expect(pins.pinLevel(7));
    try testing.expect(!pins.pinLevel(40));
    try testing.expectEqual(@as(?u64, 1_000_000_000), inputs.nextPs());
}
