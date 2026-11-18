//! Clock configuration registers (CLKCFG frame of system control) and the clock
//! tree they drive: oscillator selection, system PLL and SYSCLK divider.
//!
//! Firmware programs these registers at startup (driverlib's `SysCtl_setClock`),
//! and other device models derive their timing from the resulting frequencies:
//! the DCC compares clocks against each other, and CPU cycles are SYSCLK cycles,
//! so SYSCLK changes are reported to the emulated time base. They are also
//! published on the trace bus, as the `clocks.sysclk_hz` signal.
//!
//! The register table, PLL multiplier encoding, X1CNT width, SYSCLK limit and
//! whether a SYSPLLMULT write powers the PLL up differ between devices
//! (`Variant`).
//!
//! The PLL locks as soon as it is enabled: lock time, slip and missing-clock
//! detection are not emulated. The crystal runs as soon as it is powered up
//! (no start-up time): X1CNT counts its cycles from then on, which is what
//! driverlib polls before switching to it. AUXPLL registers, on devices that
//! have one, are storage only.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");
const trace = @import("trace.zig");
const TimeBase = @import("timebase.zig").TimeBase;

pub const base: memory.Address = 0x05D200;

pub const intosc1_hz: u64 = 10_000_000;
pub const intosc2_hz: u64 = 10_000_000;
/// Crystal fitted on the LAUNCHXL-F28P65X.
pub const default_xtal_hz: u64 = 25_000_000;

pub const clksrcctl1_oscclksrcsel = 0x3;
pub const syspllctl1_pllen = 0x1;
pub const syspllctl1_pllclken = 0x2;
pub const syspllsts_locks = 0x1;
pub const sysclkdivsel_div = 0x3F;
pub const sysclkdivsel_lsb = 0x100;
pub const mcdcr_mclksts = 0x1;
pub const x1cnt_clr = 0x1_0000;
pub const xtalcr_oscoff = 0x1;

/// Register tables, see `Clocks.Regs`.
pub const Layout = enum {
    /// With AUXPLL, EtherCAT and CLB clock control.
    f28p65x,
    /// System PLL only, no clock semaphore.
    f28004x,
};

/// SYSPLLMULT encoding and the PLL output it gives.
pub const PllFormula = enum {
    /// OSCCLK * IMULT / ((REFDIV + 1) * (ODIV + 1)); IMULT bits 7:0, ODIV bits
    /// 20:16, REFDIV bits 28:24.
    imult_refdiv_odiv,
    /// OSCCLK * (IMULT + FMULT / 4) / (ODIV + 1); IMULT bits 6:0, FMULT
    /// (quarters) bits 9:8, ODIV bits 18:16.
    imult_fmult_odiv,

    /// PLLRAWCLK for an OSCCLK of `oscclk_hz` and a SYSPLLMULT of `mult`.
    pub fn outputHz(self: PllFormula, oscclk_hz: u64, mult: u32) u64 {
        switch (self) {
            .imult_refdiv_odiv => {
                const imult: u64 = mult & 0xFF;
                const odiv: u64 = (mult >> 16) & 0x1F;
                const refdiv: u64 = (mult >> 24) & 0x1F;
                return oscclk_hz * imult / ((refdiv + 1) * (odiv + 1));
            },
            .imult_fmult_odiv => {
                const quarters: u64 = 4 * @as(u64, mult & 0x7F) + ((mult >> 8) & 0x3);
                const odiv: u64 = (mult >> 16) & 0x7;
                return oscclk_hz * quarters / (4 * (odiv + 1));
            },
        }
    }
};

/// Clock control as implemented by a device.
pub const Variant = struct {
    layout: Layout,
    pll: PllFormula,
    /// Value X1CNT saturates at (counter width).
    x1cnt_max: u32,
    /// Highest SYSCLK frequency the device is specified for.
    sysclk_max_hz: u64,
    /// Writing SYSPLLMULT powers the PLL up (sets SYSPLLCTL1.PLLEN): driverlib
    /// never sets PLLEN itself on such devices.
    mult_write_enables_pll: bool = false,

    pub const f28p65x: Variant = .{
        .layout = .f28p65x,
        .pll = .imult_refdiv_odiv,
        .x1cnt_max = 0x7FF,
        .sysclk_max_hz = 200_000_000,
    };

    pub const f28004x: Variant = .{
        .layout = .f28004x,
        .pll = .imult_fmult_odiv,
        .x1cnt_max = 0x3FF,
        .sysclk_max_hz = 100_000_000,
        .mult_write_enables_pll = true,
    };
};

pub const Clocks = struct {
    /// Defaults to the F28P65x; `init` sets both from a variant.
    variant: Variant = .f28p65x,
    regs: Regs = .init(.f28p65x),
    xtal_hz: u64 = default_xtal_hz,
    /// Told the SYSCLK frequency after every register write.
    time_base: ?*TimeBase = null,
    /// SYSCLK frequency, updated on every register write. Starts at the reset
    /// value, INTOSC2 / 4.
    sysclk_hz: u64 = intosc2_hz / 4,
    /// Bus SYSCLK changes are published on, and the `sysclk_hz` signal.
    trace: ?*trace.Bus = null,
    sysclk_signal: trace.SignalId = 0,
    /// Time X1CNT last restarted from 0: cleared, or crystal powered up.
    x1cnt_start_ps: u64 = 0,

    // Registers are 32-bit; driverlib mostly uses 16-bit accesses to the low half.
    pub const Regs = mmio.LayoutRegisterFile(Layout, .{ .f28004x = &.{
        .{ .name = "CLKCFGLOCK1", .offset = 0x02, .width = .w32 },
        .{ .name = "CLKSRCCTL1", .offset = 0x08, .width = .w32 },
        .{ .name = "CLKSRCCTL2", .offset = 0x0A, .width = .w32 },
        .{ .name = "CLKSRCCTL3", .offset = 0x0C, .width = .w32 },
        .{ .name = "SYSPLLCTL1", .offset = 0x0E, .width = .w32 },
        .{ .name = "SYSPLLMULT", .offset = 0x14, .width = .w32 },
        .{ .name = "SYSPLLSTS", .offset = 0x16, .width = .w32, .read_only = 0xFFFF_FFFF },
        .{ .name = "SYSCLKDIVSEL", .offset = 0x22, .width = .w32, .reset = 0x2 },
        .{ .name = "XCLKOUTDIVSEL", .offset = 0x28, .width = .w32 },
        // Resets to /4.
        .{ .name = "LOSPCP", .offset = 0x2C, .width = .w32, .reset = 0x2 },
        .{ .name = "MCDCR", .offset = 0x2E, .width = .w32, .read_only = mcdcr_mclksts },
        .{ .name = "X1CNT", .offset = 0x30, .width = .w32, .read_only = 0xFFFE_FFFF },
        .{ .name = "XTALCR", .offset = 0x32, .width = .w32, .reset = 0x1 },
    }, .f28p65x = &.{
        .{ .name = "CLKSEM", .offset = 0x00, .width = .w32, .key = .{ .mask = 0xFFFF_0000, .value = 0xA5A5_0000 } },
        .{ .name = "CLKCFGLOCK1", .offset = 0x02, .width = .w32 },
        // OSCCLKSRCSEL resets to INTOSC2.
        .{ .name = "CLKSRCCTL1", .offset = 0x08, .width = .w32 },
        .{ .name = "CLKSRCCTL2", .offset = 0x0A, .width = .w32 },
        .{ .name = "CLKSRCCTL3", .offset = 0x0C, .width = .w32 },
        .{ .name = "SYSPLLCTL1", .offset = 0x0E, .width = .w32 },
        .{ .name = "SYSPLLMULT", .offset = 0x14, .width = .w32 },
        .{ .name = "SYSPLLSTS", .offset = 0x16, .width = .w32, .read_only = 0xFFFF_FFFF },
        .{ .name = "AUXPLLCTL1", .offset = 0x18, .width = .w32 },
        .{ .name = "AUXPLLMULT", .offset = 0x1E, .width = .w32 },
        .{ .name = "AUXPLLSTS", .offset = 0x20, .width = .w32, .read_only = 0xFFFF_FFFF },
        // Resets to /4.
        .{ .name = "SYSCLKDIVSEL", .offset = 0x22, .width = .w32, .reset = 0x2 },
        .{ .name = "AUXCLKDIVSEL", .offset = 0x24, .width = .w32 },
        .{ .name = "PERCLKDIVSEL", .offset = 0x26, .width = .w32 },
        .{ .name = "XCLKOUTDIVSEL", .offset = 0x28, .width = .w32 },
        .{ .name = "CLBCLKCTL", .offset = 0x2A, .width = .w32 },
        // Resets to /4.
        .{ .name = "LOSPCP", .offset = 0x2C, .width = .w32, .reset = 0x2 },
        // MCLKSTS is never set: no missing clock is ever detected.
        .{ .name = "MCDCR", .offset = 0x2E, .width = .w32, .read_only = mcdcr_mclksts },
        // Count computed on read; CLR (bit 16) restarts it.
        .{ .name = "X1CNT", .offset = 0x30, .width = .w32, .read_only = 0xFFFE_FFFF },
        // Crystal oscillator powered down at reset.
        .{ .name = "XTALCR", .offset = 0x32, .width = .w32, .reset = 0x1 },
        .{ .name = "XTALCR2", .offset = 0x3A, .width = .w32 },
        .{ .name = "CLKFAILCFG", .offset = 0x3C, .width = .w32 },
        .{ .name = "ETHERCATCLKCTL", .offset = 0x40, .width = .w32 },
        .{ .name = "SYNCBUSY", .offset = 0x42, .width = .w32, .read_only = 0xFFFF_FFFF },
    } });

    pub fn init(variant: Variant) Clocks {
        return .{ .variant = variant, .regs = .init(variant.layout) };
    }

    /// Words of the register frame.
    pub fn frameWords(self: *const Clocks) mmio.Offset {
        return Regs.frameWords(self.variant.layout);
    }

    /// Registers `sysclk_hz` as a signal of `bus` and publishes its changes there.
    pub fn connect(self: *Clocks, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        self.sysclk_signal = try bus.register(gpa, .{
            .scope = "clocks",
            .name = "sysclk_hz",
            .width = 64,
            .initial = self.sysclk_hz,
            .kind = .real,
        });
        self.trace = bus;
    }

    pub fn read(self: *Clocks, offset: mmio.Offset, width: mmio.Width) u32 {
        const x1cnt = Regs.offsetOf("X1CNT");
        if (offset == x1cnt or offset == x1cnt + 1) self.regs.set("X1CNT", self.x1Count());
        return self.regs.read(offset, width);
    }

    pub fn write(self: *Clocks, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        const xtal_was_off = self.regs.get("XTALCR") & xtalcr_oscoff != 0;
        self.regs.write(offset, value, width);
        const mult = Regs.offsetOf("SYSPLLMULT");
        if (self.variant.mult_write_enables_pll and (offset == mult or offset == mult + 1)) {
            self.regs.set("SYSPLLCTL1", self.regs.get("SYSPLLCTL1") | syspllctl1_pllen);
        }
        const xtal_on = self.regs.get("XTALCR") & xtalcr_oscoff == 0;
        if (self.regs.get("X1CNT") & x1cnt_clr != 0 or (xtal_was_off and xtal_on)) {
            self.regs.set("X1CNT", 0);
            self.x1cnt_start_ps = self.nowPs();
        }
        self.update();
    }

    /// X1CNT: crystal cycles since the last restart, saturating at the
    /// variant's `x1cnt_max`.
    /// Stays 0 while the crystal is powered down. Without a time base, the
    /// counter reads saturated.
    fn x1Count(self: *const Clocks) u32 {
        if (self.regs.get("XTALCR") & xtalcr_oscoff != 0) return 0;
        const max = self.variant.x1cnt_max;
        const time = self.time_base orelse return max;
        const cycles = (time.nowPs() - self.x1cnt_start_ps) * self.xtal_hz / 1_000_000_000_000;
        return @intCast(@min(cycles, max));
    }

    fn nowPs(self: *const Clocks) u64 {
        return if (self.time_base) |time| time.nowPs() else 0;
    }

    /// Device reset hook: back to INTOSC2 / 4.
    pub fn reset(self: *Clocks, kind: mmio.ResetKind) void {
        _ = kind;
        self.regs = .init(self.variant.layout);
        self.x1cnt_start_ps = self.nowPs();
        self.update();
    }

    /// Derives PLL status and SYSCLK from the registers, reports SYSCLK.
    fn update(self: *Clocks) void {
        // Immediate lock: LOCKS follows PLLEN.
        const pllen = self.regs.get("SYSPLLCTL1") & syspllctl1_pllen != 0;
        self.regs.set("SYSPLLSTS", if (pllen) syspllsts_locks else 0);
        const hz = self.sysclkHz();
        if (self.time_base) |time| time.setFrequency(hz);
        if (hz == self.sysclk_hz) return;
        self.sysclk_hz = hz;
        if (self.trace) |bus| bus.publish(self.sysclk_signal, hz);
    }

    /// OSCCLK: oscillator selected as PLL reference and bypass clock.
    pub fn oscclkHz(self: *const Clocks) u64 {
        return switch (self.regs.get("CLKSRCCTL1") & clksrcctl1_oscclksrcsel) {
            0 => intosc2_hz,
            1 => self.xtal_hz,
            else => intosc1_hz,
        };
    }

    /// PLLRAWCLK: system PLL output, 0 while the PLL is powered down.
    pub fn pllRawHz(self: *const Clocks) u64 {
        if (self.regs.get("SYSPLLCTL1") & syspllctl1_pllen == 0) return 0;
        return self.variant.pll.outputHz(self.oscclkHz(), self.regs.get("SYSPLLMULT"));
    }

    /// PLLSYSCLK divided by SYSCLKDIVSEL. CPU cycles are SYSCLK cycles.
    pub fn sysclkHz(self: *const Clocks) u64 {
        const ctl1 = self.regs.get("SYSPLLCTL1");
        const pll_used = ctl1 & (syspllctl1_pllen | syspllctl1_pllclken) == syspllctl1_pllen | syspllctl1_pllclken;
        const pllsysclk = if (pll_used) self.pllRawHz() else self.oscclkHz();
        return pllsysclk / self.sysclkDivider();
    }

    /// Divider from PLLSYSCLK to SYSCLK: 2 * PLLSYSCLKDIV + LSB, with 0
    /// meaning /1.
    pub fn sysclkDivider(self: *const Clocks) u64 {
        const divsel = self.regs.get("SYSCLKDIVSEL");
        const div: u64 = 2 * @as(u64, divsel & sysclkdivsel_div) + @intFromBool(divsel & sysclkdivsel_lsb != 0);
        return @max(div, 1);
    }

    /// Divider from SYSCLK to LSPCLK: 2 * LSPCLKDIV, with 0 meaning /1.
    pub fn lspclkDivider(self: *const Clocks) u64 {
        return @max(2 * @as(u64, self.regs.get("LOSPCP") & 0x7), 1);
    }
};

const testing = std.testing;

/// Clock variants of the emulated devices.
const test_variants = blk: {
    const devices = @import("device/root.zig").all;
    var list: [devices.len]Variant = undefined;
    for (devices, &list) |device, *variant| variant.* = device.peripherals.variants.clocks;
    break :blk list;
};

test "SYSCLK at reset is INTOSC2 / 4" {
    for (test_variants) |variant| {
        const clk: Clocks = .init(variant);
        try testing.expectEqual(2_500_000, clk.sysclkHz());
        try testing.expectEqual(2_500_000, clk.sysclk_hz);
    }
}

test "PLL configuration drives SYSCLK" {
    for (test_variants) |variant| {
        var clk: Clocks = .init(variant);
        const ctl1 = Clocks.Regs.offsetOf("SYSPLLCTL1");
        const sts = Clocks.Regs.offsetOf("SYSPLLSTS");
        const divsel = Clocks.Regs.offsetOf("SYSCLKDIVSEL");
        // INTOSC2 * 40 / ODIV 2, encoded alike by every formula.
        clk.write(Clocks.Regs.offsetOf("SYSPLLMULT"), 40 | 1 << 16, .w32);
        const locked_by_mult: u32 = if (variant.mult_write_enables_pll) syspllsts_locks else 0;
        try testing.expectEqual(locked_by_mult, clk.read(sts, .w16));
        clk.write(ctl1, syspllctl1_pllen, .w16);
        try testing.expectEqual(syspllsts_locks, clk.read(sts, .w16));
        try testing.expectEqual(200_000_000, clk.pllRawHz());
        // PLL locked but still bypassed.
        clk.write(divsel, 0, .w16);
        try testing.expectEqual(10_000_000, clk.sysclkHz());
        clk.write(ctl1, syspllctl1_pllen | syspllctl1_pllclken, .w16);
        try testing.expectEqual(200_000_000, clk.sysclkHz());
        // /3.
        clk.write(divsel, 1 | sysclkdivsel_lsb, .w16);
        try testing.expectEqual(66_666_666, clk.sysclkHz());
        clk.write(ctl1, 0, .w16);
        try testing.expectEqual(0, clk.read(sts, .w16));
        try testing.expectEqual(3_333_333, clk.sysclkHz());
    }
}

test "F28004x: SYSPLLMULT write powers the PLL up (SysCtl_setClock)" {
    var clk: Clocks = .init(.f28004x);
    clk.xtal_hz = 20_000_000;
    const ctl1 = Clocks.Regs.offsetOf("SYSPLLCTL1");
    // XTAL, PLL off, then IMULT 10, ODIV 1: 200 MHz PLLRAWCLK.
    clk.write(Clocks.Regs.offsetOf("CLKSRCCTL1"), 1, .w16);
    clk.write(ctl1, 0, .w16);
    clk.write(Clocks.Regs.offsetOf("SYSPLLMULT"), 10, .w32);
    try testing.expectEqual(syspllctl1_pllen, clk.read(ctl1, .w16));
    try testing.expectEqual(syspllsts_locks, clk.read(Clocks.Regs.offsetOf("SYSPLLSTS"), .w16));
    try testing.expectEqual(200_000_000, clk.pllRawHz());
    // PLLSYSCLKDIV 1: /2, then PLLCLKEN.
    clk.write(Clocks.Regs.offsetOf("SYSCLKDIVSEL"), 1, .w16);
    clk.write(ctl1, clk.read(ctl1, .w16) | syspllctl1_pllclken, .w16);
    try testing.expectEqual(100_000_000, clk.sysclkHz());
    try testing.expect(clk.sysclkHz() <= Variant.f28004x.sysclk_max_hz);
}

test "PLL formulas" {
    const f = 10_000_000;
    // IMULT 40, ODIV 2, REFDIV 2.
    try testing.expectEqual(100_000_000, PllFormula.imult_refdiv_odiv.outputHz(f, 40 | 1 << 16 | 1 << 24));
    // IMULT 0xFF: no bit lost.
    try testing.expectEqual(2_550_000_000, PllFormula.imult_refdiv_odiv.outputHz(f, 0xFF));
    // (IMULT 10 + FMULT 3 / 4) / ODIV 1: 107.5 MHz.
    try testing.expectEqual(107_500_000, PllFormula.imult_fmult_odiv.outputHz(f, 10 | 3 << 8));
    // IMULT 0x7F, ODIV 8; bits 7 and 24 are not part of the fields.
    try testing.expectEqual(158_750_000, PllFormula.imult_fmult_odiv.outputHz(f, 0xFF | 7 << 16 | 1 << 24));
}

test "SYSCLK changes open time base segments" {
    for (test_variants) |variant| {
        var clk: Clocks = .init(variant);
        const divsel = Clocks.Regs.offsetOf("SYSCLKDIVSEL");
        const ctl1 = Clocks.Regs.offsetOf("SYSPLLCTL1");
        var cycles: u64 = 0;
        var time: TimeBase = .init(&cycles, clk.sysclkHz());
        clk.time_base = &time;
        // 100 cycles at 2.5 MHz, then /1: 10 MHz.
        cycles = 100;
        clk.write(divsel, 0, .w16);
        try testing.expectEqual(2, time.segment_count);
        try testing.expectEqual(40_000_000, time.start_ps);
        cycles = 1_100;
        try testing.expectEqual(140_000_000, time.nowPs());
        // PLL locked but bypassed: same segment.
        clk.write(Clocks.Regs.offsetOf("SYSPLLMULT"), 40 | 1 << 16, .w32);
        clk.write(ctl1, syspllctl1_pllen, .w16);
        try testing.expectEqual(2, time.segment_count);
        clk.write(ctl1, syspllctl1_pllen | syspllctl1_pllclken, .w16);
        try testing.expectEqual(3, time.segment_count);
        try testing.expectEqual(1_100, time.start_cycle);
        cycles = 1_300;
        try testing.expectEqual(141_000_000, time.nowPs());
    }
}

test "SYSCLK changes are published" {
    for (test_variants) |variant| {
        var clk: Clocks = .init(variant);
        var cycles: u64 = 0;
        var time: TimeBase = .init(&cycles, clk.sysclkHz());
        clk.time_base = &time;
        var bus: trace.Bus = .init(&time);
        defer bus.deinit(testing.allocator);
        try clk.connect(testing.allocator, &bus);
        var buffer: [4]trace.Event = undefined;
        var ring: trace.Ring = .init(&buffer);
        try bus.subscribe(testing.allocator, .{ .ring = &ring });
        try bus.begin(testing.allocator);

        try testing.expectEqual(2_500_000, bus.signals.items[clk.sysclk_signal].initial);
        cycles = 100;
        clk.write(Clocks.Regs.offsetOf("SYSCLKDIVSEL"), 0, .w16);
        // No change: nothing published.
        clk.write(Clocks.Regs.offsetOf("SYSPLLMULT"), 40 | 1 << 16, .w32);
        try testing.expectEqualSlices(trace.Event, &.{
            .{ .cycle = 100, .time_ps = 40_000_000, .signal = clk.sysclk_signal, .value = 10_000_000 },
        }, ring.readable());
    }
}

test "oscillator source selection" {
    for (test_variants) |variant| {
        var clk: Clocks = .init(variant);
        const sel = Clocks.Regs.offsetOf("CLKSRCCTL1");
        clk.write(sel, 1, .w16);
        try testing.expectEqual(default_xtal_hz, clk.oscclkHz());
        clk.write(sel, 2, .w16);
        try testing.expectEqual(intosc1_hz, clk.oscclkHz());
    }
}

test "X1CNT counts crystal cycles once powered up, saturates, restarts on CLR" {
    for (test_variants) |variant| {
        var clk: Clocks = .init(variant);
        var cycles: u64 = 0;
        var time: TimeBase = .init(&cycles, clk.sysclkHz());
        clk.time_base = &time;
        const x1cnt = Clocks.Regs.offsetOf("X1CNT");
        // Crystal powered down at reset.
        cycles = 1000;
        try testing.expectEqual(0, clk.read(x1cnt, .w32));
        clk.write(Clocks.Regs.offsetOf("XTALCR"), 0, .w16);
        // 10 SYSCLK cycles at 2.5 MHz: 100 cycles of the 25 MHz crystal.
        cycles = 1010;
        try testing.expectEqual(100, clk.read(x1cnt, .w16));
        cycles = 2000;
        try testing.expectEqual(variant.x1cnt_max, clk.read(x1cnt, .w32));
        clk.write(x1cnt, variant.x1cnt_max | x1cnt_clr, .w32);
        try testing.expectEqual(0, clk.read(x1cnt, .w32));
        cycles = 2001;
        try testing.expectEqual(10, clk.read(x1cnt, .w32));
    }
}
