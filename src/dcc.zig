//! Dual-clock comparator (DCC): counts two clocks against each other to check a
//! clock frequency. Driverlib's `SysCtl_setClock` uses DCC0 to validate the PLL
//! output before switching SYSCLK to it.
//!
//! A measurement starts when the module is enabled. Counter 0 counts down
//! COUNTSEED0 clock-0 cycles, then the valid counter counts down VALIDSEED0 more;
//! counter 1 counts down COUNTSEED1 clock-1 cycles. The measurement passes if
//! counter 1 reaches 0 while the valid counter runs, and fails (ERR) otherwise.
//! In single-shot mode a pass sets DONE; in continuous mode the counters reload
//! and the measurement repeats until it fails.
//!
//! The outcome and its completion time are computed when the measurement starts,
//! from the clock frequencies at that point: later clock changes are not seen.
//! Clock source encodings (CLKSRC0, CLKSRC1) differ between devices
//! (`Variant`); sources without a model count as stopped clocks.
//! Counter registers (CNT0, VALID0, CNT1) are not updated. Single-shot mode 2
//! (stop when counter 1 reaches 0) is not emulated and behaves as continuous mode.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const clk = @import("clocks.zig");

pub const frame_words = 0x40;

pub const status_err = 0x1;
pub const status_done = 0x2;

pub const gctrl_dccena = 0x000F;
pub const gctrl_singleshot = 0x0F00;
/// Field value enabling the module, or single-shot mode 1 (stop when counter 0
/// and the valid counter both reach 0) once shifted in place.
pub const enable_value = 0xA;

/// Clock counted by a DCC counter, among the emulated ones.
pub const Source = enum { xtal, intosc1, intosc2, pllraw, sysclk };

/// Clock source selected by a CLKSRCx code.
pub const Encoding = struct { code: u32, source: Source };

/// DCC as implemented by a device: clock source encodings of each counter.
/// Codes not listed select clocks that are not emulated.
pub const Variant = struct {
    clock0: []const Encoding,
    clock1: []const Encoding,

    pub const f28p65x: Variant = .{
        .clock0 = &.{
            .{ .code = 0x0, .source = .xtal },
            .{ .code = 0x1, .source = .intosc1 },
            .{ .code = 0x2, .source = .intosc2 },
            .{ .code = 0x5, .source = .sysclk },
        },
        .clock1 = &.{
            .{ .code = 0x0, .source = .pllraw },
            .{ .code = 0x2, .source = .intosc1 },
            .{ .code = 0x3, .source = .intosc2 },
            .{ .code = 0x6, .source = .sysclk },
        },
    };

    pub const f28004x: Variant = .{
        .clock0 = &.{
            .{ .code = 0x0, .source = .xtal },
            .{ .code = 0x1, .source = .intosc1 },
            .{ .code = 0x2, .source = .intosc2 },
        },
        .clock1 = &.{
            .{ .code = 0x0, .source = .pllraw },
            .{ .code = 0x2, .source = .intosc1 },
            .{ .code = 0x3, .source = .intosc2 },
        },
    };
};

pub const Dcc = struct {
    regs: Regs = .init,
    /// Source of the frequencies of the counted clocks.
    clocks: *const clk.Clocks,
    variant: Variant = .f28p65x,
    /// Running measurement, null when idle.
    pending: ?Measurement = null,

    // Registers are 32-bit, but the two halves of a register are two words apart
    // (driverlib reaches the upper half of CNTSEED0 at offset 0x0A), so each half
    // is modelled as a 16-bit register.
    pub const Regs = mmio.RegisterFile(&.{
        .{ .name = "GCTRL", .offset = 0x00 },
        .{ .name = "CNTSEED0", .offset = 0x08 },
        .{ .name = "CNTSEED0_H", .offset = 0x0A, .read_only = 0xFFF0 },
        .{ .name = "VALIDSEED0", .offset = 0x0C },
        .{ .name = "CNTSEED1", .offset = 0x10 },
        .{ .name = "CNTSEED1_H", .offset = 0x12, .read_only = 0xFFF0 },
        .{ .name = "STATUS", .offset = 0x14, .read_only = 0xFFFC, .w1c = status_err | status_done },
        .{ .name = "CNT0", .offset = 0x18, .read_only = 0xFFFF },
        .{ .name = "CNT0_H", .offset = 0x1A, .read_only = 0xFFFF },
        .{ .name = "VALID0", .offset = 0x1C, .read_only = 0xFFFF },
        .{ .name = "CNT1", .offset = 0x20, .read_only = 0xFFFF },
        .{ .name = "CNT1_H", .offset = 0x22, .read_only = 0xFFFF },
        // Clock source selection only accepts writes carrying KEY = 0xA.
        .{ .name = "CLKSRC1", .offset = 0x24, .key = .{ .mask = 0xF000, .value = 0xA000 } },
        .{ .name = "CLKSRC0", .offset = 0x28 },
    });

    pub const Measurement = struct {
        /// CPU cycles left before the measurement ends.
        cycles: u64,
        /// STATUS flags set when it ends. 0 restarts the measurement.
        flags: u32,
    };

    pub fn read(self: *Dcc, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    /// STATUS only changes when a measurement ends, at the time
    /// `cyclesUntilChange` reports; the live counters are not modelled.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        _ = offset;
        return false;
    }

    pub fn write(self: *Dcc, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        const was_enabled = self.enabled();
        self.regs.write(offset, value, width);
        if (offset != Regs.offsetOf("GCTRL")) return;
        if (!self.enabled()) {
            self.pending = null;
        } else if (!was_enabled) {
            self.pending = self.measure();
        }
    }

    /// Device reset hook: module disabled, measurement dropped.
    pub fn reset(self: *Dcc, kind: mmio.ResetKind) void {
        _ = kind;
        self.regs = .init;
        self.pending = null;
    }

    pub fn tick(self: *Dcc, cycles: u64) void {
        const m = &(self.pending orelse return);
        if (cycles < m.cycles) {
            m.cycles -= cycles;
            return;
        }
        if (m.flags == 0) {
            self.pending = self.measure();
            return;
        }
        self.regs.set("STATUS", self.regs.get("STATUS") | m.flags);
        self.pending = null;
    }

    pub fn cyclesUntilChange(self: *const Dcc) u64 {
        const m = self.pending orelse return std.math.maxInt(u64);
        return m.cycles;
    }

    fn enabled(self: *const Dcc) bool {
        return self.regs.get("GCTRL") & gctrl_dccena == enable_value;
    }

    fn singleShot(self: *const Dcc) bool {
        return self.regs.get("GCTRL") & gctrl_singleshot == enable_value << 8;
    }

    /// Outcome of a measurement started now, or null if it never ends (clock 0
    /// stopped and clock 1 never expiring first).
    fn measure(self: *const Dcc) ?Measurement {
        const f0 = self.clock0Hz();
        const f1 = self.clock1Hz();
        const seed0: u64 = self.regs.get("CNTSEED0") | (self.regs.get("CNTSEED0_H") & 0xF) << 16;
        const seed1: u64 = self.regs.get("CNTSEED1") | (self.regs.get("CNTSEED1_H") & 0xF) << 16;
        const window_end = seed0 + self.regs.get("VALIDSEED0");
        const pass_flags: u32 = if (self.singleShot()) status_done else 0;

        // Counter 1 expires at seed1 / f1, compared to the valid window
        // [seed0 / f0, window_end / f0) by cross-multiplication.
        if (f1 != 0) {
            if (f0 == 0 or seed1 * f0 < seed0 * f1)
                return .{ .cycles = self.cpuCycles(seed1, f1), .flags = status_err };
            if (seed1 * f0 < window_end * f1)
                return .{ .cycles = self.cpuCycles(seed1, f1), .flags = pass_flags };
        }
        if (f0 == 0) return null;
        return .{ .cycles = self.cpuCycles(window_end, f0), .flags = status_err };
    }

    /// CPU cycles spanned by `ticks` cycles of a clock running at `hz`, rounded up.
    fn cpuCycles(self: *const Dcc, ticks: u64, hz: u64) u64 {
        return std.math.divCeil(u64, ticks * self.clocks.sysclkHz(), hz) catch unreachable;
    }

    /// Frequency of the counter 0 clock, 0 for sources that are not emulated.
    fn clock0Hz(self: *const Dcc) u64 {
        return self.sourceHz(self.variant.clock0, self.regs.get("CLKSRC0") & 0x1F);
    }

    /// Frequency of the counter 1 clock, 0 for sources that are not emulated.
    fn clock1Hz(self: *const Dcc) u64 {
        return self.sourceHz(self.variant.clock1, self.regs.get("CLKSRC1") & 0x3F);
    }

    fn sourceHz(self: *const Dcc, encodings: []const Encoding, code: u32) u64 {
        for (encodings) |entry| {
            if (entry.code != code) continue;
            return switch (entry.source) {
                .xtal => self.clocks.xtal_hz,
                .intosc1 => clk.intosc1_hz,
                .intosc2 => clk.intosc2_hz,
                .pllraw => self.clocks.pllRawHz(),
                .sysclk => self.clocks.sysclkHz(),
            };
        }
        return 0;
    }
};

test "STATUS flags are write-1-to-clear" {
    var clocks: clk.Clocks = .{};
    var dcc: Dcc = .{ .clocks = &clocks };
    const status = Dcc.Regs.offsetOf("STATUS");
    dcc.regs.set("STATUS", status_err | status_done);
    // DCC_clearErrorFlag then DCC_clearDoneFlag: read-modify-write ORs.
    dcc.write(status, dcc.read(status, .w16) | status_err, .w16);
    try std.testing.expectEqual(0, dcc.read(status, .w16));
    dcc.regs.set("STATUS", status_done);
    dcc.write(status, dcc.read(status, .w16) | status_done, .w16);
    try std.testing.expectEqual(0, dcc.read(status, .w16));
}

test "CLKSRC1 is key-protected" {
    var clocks: clk.Clocks = .{};
    var dcc: Dcc = .{ .clocks = &clocks };
    const clksrc1 = Dcc.Regs.offsetOf("CLKSRC1");
    dcc.write(clksrc1, 0x0002, .w16);
    try std.testing.expectEqual(0, dcc.read(clksrc1, .w16));
    dcc.write(clksrc1, 0xA002, .w16);
    try std.testing.expectEqual(0x0002, dcc.read(clksrc1, .w16));
}

/// Starts a single-shot measurement of SYSCLK (counter 1) against INTOSC2
/// (counter 0), with the counter 0 seeds `SysCtl_isPLLValid` uses: a valid window
/// of [1188, 1212) INTOSC2 cycles.
fn startSysclkCheck(dcc: *Dcc, seed1: u32) void {
    dcc.write(Dcc.Regs.offsetOf("GCTRL"), 0x5, .w16);
    dcc.write(Dcc.Regs.offsetOf("CLKSRC0"), 0xA000 | 0x2, .w16);
    dcc.write(Dcc.Regs.offsetOf("CLKSRC1"), 0xA000 | 0x6, .w16);
    dcc.write(Dcc.Regs.offsetOf("CNTSEED0"), 1188, .w16);
    dcc.write(Dcc.Regs.offsetOf("VALIDSEED0"), 24, .w16);
    dcc.write(Dcc.Regs.offsetOf("CNTSEED1"), seed1 & 0xFFFF, .w16);
    dcc.write(Dcc.Regs.offsetOf("CNTSEED1_H"), seed1 >> 16, .w16);
    dcc.write(Dcc.Regs.offsetOf("GCTRL"), 0xA00 | enable_value, .w16);
}

// SYSCLK at reset is INTOSC2 / 4: the valid window spans [297, 303) SYSCLK cycles.

test "single-shot measurement passes when the clock ratio matches" {
    var clocks: clk.Clocks = .{};
    var dcc: Dcc = .{ .clocks = &clocks };
    const status = Dcc.Regs.offsetOf("STATUS");
    startSysclkCheck(&dcc, 300);
    dcc.tick(299);
    try std.testing.expectEqual(0, dcc.read(status, .w16));
    dcc.tick(1);
    try std.testing.expectEqual(status_done, dcc.read(status, .w16));
}

test "single-shot measurement fails on a clock ratio mismatch" {
    var clocks: clk.Clocks = .{};
    var dcc: Dcc = .{ .clocks = &clocks };
    const status = Dcc.Regs.offsetOf("STATUS");
    // Counter 1 expires before counter 0: error as soon as it does.
    startSysclkCheck(&dcc, 100);
    dcc.tick(99);
    try std.testing.expectEqual(0, dcc.read(status, .w16));
    dcc.tick(1);
    try std.testing.expectEqual(status_err, dcc.read(status, .w16));
    // Counter 1 still running at the end of the valid window.
    dcc.write(status, status_err, .w16);
    startSysclkCheck(&dcc, 400);
    dcc.tick(302);
    try std.testing.expectEqual(0, dcc.read(status, .w16));
    dcc.tick(1);
    try std.testing.expectEqual(status_err, dcc.read(status, .w16));
}

test "disabling the module cancels the measurement" {
    var clocks: clk.Clocks = .{};
    var dcc: Dcc = .{ .clocks = &clocks };
    startSysclkCheck(&dcc, 300);
    dcc.write(Dcc.Regs.offsetOf("GCTRL"), 0xA00 | 0x5, .w16);
    dcc.tick(1_000_000);
    try std.testing.expectEqual(0, dcc.read(Dcc.Regs.offsetOf("STATUS"), .w16));
}
