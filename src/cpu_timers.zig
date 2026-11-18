//! CPU Timer0/1/2: the 32-bit down-counters firmware uses as time bases
//! (periodic interrupts, millisecond ticks, timeouts).
//!
//! Each timer clock decrements the 16-bit prescale counter (TPRH:TPR.PSC); one
//! clock after it reaches 0 it reloads with the divide-down value (TDDRH:TDDR)
//! and the counter (TIM) decrements. The decrement after TIM reaches 0 reloads
//! it with PRD, so the period is (PRD + 1) * (TDDR + 1) timer clocks. TIM
//! reaching 0 sets TCR.TIF. TCR.TSS stops the timer, TCR.TRB reloads TIM and PSC.
//!
//! Timer0 and Timer1 are clocked by SYSCLK. Timer2 takes its clock source and
//! prescaler from TMR2CLKCTL (CPU system registers): SYSCLK, INTOSC1, INTOSC2 or
//! XTAL, divided by 1 to 16. The AUXPLLCLK source is not modelled and stops the
//! timer.
//!
//! Counters are not stepped: they are computed from elapsed cycles when the
//! device is advanced, which happens before every access and when TIF is due.
//! TIF and the interrupt request (TIF and TIE) are published on the trace bus as
//! `cpu_timerN.TIF` and `cpu_timerN.TINT`.
//!
//! The interrupt (TINT0 to PIE channel 1.7, TINT1 to INT13, TINT2 to INT14) is
//! a pulse each time TIM reaches 0 with TIE set, whether TIF is still set or
//! not: ISRs commonly leave TIF set and still get one interrupt per period.
//! Emulation modes (TCR.FREE/SOFT) and peripheral clock gating (PCLKCR0) are
//! storage only.
//!
//! @date: 04.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const clk = @import("clocks.zig");
const trace = @import("trace.zig");
const pie = @import("pie.zig");
const adc = @import("adc.zig");

pub const frame_words = CpuTimer.Regs.len;

pub const tcr_tss = 0x10;
pub const tcr_trb = 0x20;
pub const tcr_tie = 0x4000;
pub const tcr_tif = 0x8000;
pub const tpr_tddr = 0xFF;
pub const tpr_psc = 0xFF00;
pub const tmr2clkctl_srcsel = 0x7;
pub const tmr2clkctl_prescale = 0x38;

pub const Timer2Source = enum(u3) { sysclk = 0, intosc1 = 1, intosc2 = 2, xtal = 3, _ };

pub const CpuTimer = struct {
    regs: Regs = .init,
    /// Source of SYSCLK, which converts CPU cycles into timer clocks.
    clocks: *const clk.Clocks,
    /// Timer2 clock selection. Null for Timer0/1, clocked by SYSCLK.
    clock_ctl: ?*const Timer2ClockCtl = null,
    /// Progress towards the next timer clock, in units of `Rate.den`.
    phase: u128 = 0,
    /// Interrupt output (TINTn), null when not wired.
    interrupt: ?pie.Line = null,
    /// ADCs triggered at each zero crossing, and the index of this timer.
    adc_router: ?*const adc.Router = null,
    index: u2 = 0,
    /// CPU cycles since reset the timer has been advanced to.
    elapsed: u64 = 0,
    /// Bus TIF/TINT changes are published on, and their signals.
    trace: ?*trace.Bus = null,
    tif_signal: trace.SignalId = 0,
    tint_signal: trace.SignalId = 0,

    pub const Regs = mmio.RegisterFile(&.{
        .{ .name = "TIM", .offset = 0x0, .width = .w32, .reset = 0xFFFF_FFFF },
        .{ .name = "PRD", .offset = 0x2, .width = .w32, .reset = 0xFFFF_FFFF },
        // TRB always reads 0.
        .{ .name = "TCR", .offset = 0x4, .w1c = tcr_tif, .write_only = tcr_trb },
        // PSC/PSCH: prescale counter, updated by the timer only.
        .{ .name = "TPR", .offset = 0x6, .read_only = tpr_psc },
        .{ .name = "TPRH", .offset = 0x7, .read_only = tpr_psc },
    });

    /// Timer clocks per CPU cycle: `num / den`.
    const Rate = struct { num: u64, den: u64 };

    /// Registers `TIF` and `TINT` under `scope` on `bus` and publishes their
    /// changes there.
    pub fn connect(self: *CpuTimer, gpa: std.mem.Allocator, bus: *trace.Bus, scope: []const u8) !void {
        self.tif_signal = try bus.register(gpa, .{ .scope = scope, .name = "TIF", .initial = @intFromBool(self.flag()) });
        self.tint_signal = try bus.register(gpa, .{ .scope = scope, .name = "TINT", .initial = @intFromBool(self.interruptRequest()) });
        self.trace = bus;
    }

    pub fn read(self: *CpuTimer, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    /// TIM and the prescale counter are computed from elapsed time; TCR and PRD
    /// only change on writes and when TIF sets.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        return switch (offset) {
            Regs.offsetOf("TIM"), Regs.offsetOf("TIM") + 1, Regs.offsetOf("TPR"), Regs.offsetOf("TPRH") => true,
            else => false,
        };
    }

    pub fn write(self: *CpuTimer, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        if (width == .w32 and offset == Regs.offsetOf("TCR")) {
            self.write(offset, value & 0xFFFF, .w16);
            return;
        }
        const tcr = self.regs.get("TCR");
        self.regs.write(offset, value, width);
        if (offset != Regs.offsetOf("TCR")) return;
        if (value & tcr_trb != 0) {
            self.regs.set("TCR", self.regs.get("TCR") & ~@as(u32, tcr_trb));
            self.regs.set("TIM", self.regs.get("PRD"));
            self.setPrescaleCounter(self.divideDown());
        }
        self.publishChanges(tcr);
    }

    pub fn tick(self: *CpuTimer, cycles: u64) void {
        self.elapsed += cycles;
        const rate = self.clockRate() orelse return;
        var timer_clocks: u64 = undefined;
        if (rate.num == 1) {
            // SYSCLK source, the common case: `den` is a power of two, no
            // division.
            const total = @as(u64, @intCast(self.phase)) + cycles;
            timer_clocks = total >> @intCast(@ctz(rate.den));
            self.phase = total & (rate.den - 1);
        } else {
            self.phase += @as(u128, cycles) * rate.num;
            timer_clocks = @intCast(self.phase / rate.den);
            self.phase %= rate.den;
        }
        if (timer_clocks != 0) self.countDown(timer_clocks);
    }

    /// Cycles until TIF sets, or with the interrupt wired and enabled, until
    /// TIM next reaches 0. Otherwise nothing changes on its own: TIM is only
    /// observed through reads, which advance the device first.
    pub fn cyclesUntilChange(self: *const CpuTimer) u64 {
        if (self.flag() and !self.interruptEnabled() and !self.triggersAdc()) return std.math.maxInt(u64);
        const rate = self.clockRate() orelse return std.math.maxInt(u64);
        const steps: u128 = self.stepsToZero();
        const timer_clocks = @as(u128, self.prescaleCounter()) + 1 + (steps - 1) * (@as(u128, self.divideDown()) + 1);
        if (rate.num == 1) {
            // SYSCLK source: at most 2^52 cycles, no 128-bit arithmetic.
            return @as(u64, @intCast(timer_clocks)) * rate.den - @as(u64, @intCast(self.phase));
        }
        const cycles = std.math.divCeil(u128, timer_clocks * rate.den - self.phase, rate.num) catch unreachable;
        return std.math.cast(u64, cycles) orelse std.math.maxInt(u64);
    }

    /// Device reset hook: counter and period at 0xFFFFFFFF, timer running, flags
    /// cleared.
    pub fn reset(self: *CpuTimer, kind: mmio.ResetKind) void {
        _ = kind;
        const tcr = self.regs.get("TCR");
        self.elapsed = 0;
        self.regs = .init;
        self.phase = 0;
        self.publishChanges(tcr);
    }

    pub fn running(self: *const CpuTimer) bool {
        return self.regs.get("TCR") & tcr_tss == 0;
    }

    pub fn flag(self: *const CpuTimer) bool {
        return self.regs.get("TCR") & tcr_tif != 0;
    }

    /// TIE set with the interrupt output wired.
    fn interruptEnabled(self: *const CpuTimer) bool {
        return self.interrupt != null and self.regs.get("TCR") & tcr_tie != 0;
    }

    pub fn interruptRequest(self: *const CpuTimer) bool {
        return self.regs.get("TCR") & (tcr_tif | tcr_tie) == tcr_tif | tcr_tie;
    }

    /// Timer clock rate relative to CPU cycles, null while the timer is stopped
    /// or its clock is not modelled.
    fn clockRate(self: *const CpuTimer) ?Rate {
        if (!self.running()) return null;
        const ctl = self.clock_ctl orelse return .{ .num = 1, .den = 1 };
        const prescale_log2 = ctl.prescaleLog2();
        const source_hz: u64 = switch (ctl.source()) {
            .sysclk => return .{ .num = 1, .den = @as(u64, 1) << prescale_log2 },
            .intosc1 => clk.intosc1_hz,
            .intosc2 => clk.intosc2_hz,
            .xtal => self.clocks.xtal_hz,
            _ => return null,
        };
        if (self.clocks.sysclk_hz == 0) return null;
        return .{ .num = source_hz, .den = self.clocks.sysclk_hz << prescale_log2 };
    }

    /// Applies `timer_clocks` clocks to the prescale counter, then the
    /// resulting decrements to TIM.
    fn countDown(self: *CpuTimer, timer_clocks: u64) void {
        const psc = self.prescaleCounter();
        if (timer_clocks <= psc) {
            self.setPrescaleCounter(@intCast(psc - timer_clocks));
            return;
        }
        const divider = @as(u64, self.divideDown()) + 1;
        const after_first = timer_clocks - psc - 1;
        if (divider == 1) {
            // No prescaling, the common case: no division.
            if (psc != 0) self.setPrescaleCounter(0);
            self.decrement(1 + after_first);
            return;
        }
        self.setPrescaleCounter(@intCast(divider - 1 - after_first % divider));
        self.decrement(1 + after_first / divider);
    }

    fn decrement(self: *CpuTimer, count: u64) void {
        const steps = self.stepsToZero();
        if (count < steps) {
            self.regs.set("TIM", @intCast(steps - count));
            return;
        }
        const period = @as(u64, self.regs.get("PRD")) + 1;
        const past_zero = (count - steps) % period;
        self.regs.set("TIM", if (past_zero == 0) 0 else @intCast(period - past_zero));
        const tcr = self.regs.get("TCR");
        self.regs.set("TCR", tcr | tcr_tif);
        self.publishChanges(tcr);
        // Zero crossings within one advance are seen as one interrupt, the
        // PIE flag latching them anyway.
        if (tcr & tcr_tie != 0) if (self.interrupt) |line| line.raise();
        if (self.adc_router) |router| router.timerPulse(self.index, self.elapsed);
    }

    /// Some ADC SOC takes its trigger from this timer: every zero crossing
    /// counts, whether or not TIF is already set.
    fn triggersAdc(self: *const CpuTimer) bool {
        const router = self.adc_router orelse return false;
        return router.wantsTimer(self.index);
    }

    /// Decrements until TIM next reaches 0: from 0, one reload to PRD first.
    fn stepsToZero(self: *const CpuTimer) u64 {
        const tim = self.regs.get("TIM");
        return if (tim == 0) @as(u64, self.regs.get("PRD")) + 1 else tim;
    }

    fn divideDown(self: *const CpuTimer) u16 {
        return @intCast((self.regs.get("TPRH") & tpr_tddr) << 8 | (self.regs.get("TPR") & tpr_tddr));
    }

    fn prescaleCounter(self: *const CpuTimer) u16 {
        return @intCast((self.regs.get("TPRH") & tpr_psc) | self.regs.get("TPR") >> 8);
    }

    fn setPrescaleCounter(self: *CpuTimer, psc: u16) void {
        self.regs.set("TPR", (self.regs.get("TPR") & tpr_tddr) | @as(u32, psc & 0xFF) << 8);
        self.regs.set("TPRH", (self.regs.get("TPRH") & tpr_tddr) | (psc & tpr_psc));
    }

    /// Publishes TIF and TINT if they differ from what `old_tcr` gave.
    fn publishChanges(self: *CpuTimer, old_tcr: u32) void {
        const bus = self.trace orelse return;
        const tcr = self.regs.get("TCR");
        if ((tcr ^ old_tcr) & tcr_tif != 0) bus.publish(self.tif_signal, @intFromBool(self.flag()));
        const old_request = old_tcr & (tcr_tif | tcr_tie) == tcr_tif | tcr_tie;
        if (old_request != self.interruptRequest()) bus.publish(self.tint_signal, @intFromBool(self.interruptRequest()));
    }
};

/// TMR2CLKCTL: Timer2 clock source and prescaler. Changing either restarts the
/// count towards the next Timer2 clock. The register lies in the reset
/// controller frame (CPU system registers), which forwards its accesses here.
pub const Timer2ClockCtl = struct {
    regs: Regs = .init,
    timer2: *CpuTimer,

    pub const Regs = mmio.RegisterFile(&.{
        .{ .name = "TMR2CLKCTL", .offset = 0x0 },
    });
    pub fn read(self: *Timer2ClockCtl, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    pub fn write(self: *Timer2ClockCtl, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        const old = self.regs.get("TMR2CLKCTL");
        self.regs.write(offset, value, width);
        if (self.regs.get("TMR2CLKCTL") != old) self.timer2.phase = 0;
    }

    pub fn reset(self: *Timer2ClockCtl, kind: mmio.ResetKind) void {
        _ = kind;
        self.regs = .init;
    }

    pub fn source(self: *const Timer2ClockCtl) Timer2Source {
        return @enumFromInt(self.regs.get("TMR2CLKCTL") & tmr2clkctl_srcsel);
    }

    /// Prescaler: /1 to /16. Reserved values above /16 are taken as /16.
    pub fn prescaleLog2(self: *const Timer2ClockCtl) u6 {
        const prescale: u6 = @intCast((self.regs.get("TMR2CLKCTL") & tmr2clkctl_prescale) >> 3);
        return @min(prescale, 4);
    }
};

const testing = std.testing;
const tim_offset = CpuTimer.Regs.offsetOf("TIM");
const prd_offset = CpuTimer.Regs.offsetOf("PRD");
const tcr_offset = CpuTimer.Regs.offsetOf("TCR");
const tpr_offset = CpuTimer.Regs.offsetOf("TPR");
const tprh_offset = CpuTimer.Regs.offsetOf("TPRH");

/// Period, prescaler and reload as driverlib's CPUTimer_* calls do, then start.
fn configure(timer: *CpuTimer, period: u32, prescaler: u16) void {
    timer.write(tcr_offset, tcr_tss, .w16);
    timer.write(prd_offset, period, .w32);
    timer.write(tprh_offset, prescaler >> 8, .w16);
    timer.write(tpr_offset, prescaler & 0xFF, .w16);
    timer.write(tcr_offset, tcr_tss | tcr_trb, .w16);
    timer.write(tcr_offset, timer.read(tcr_offset, .w16) | tcr_tif, .w16);
    timer.write(tcr_offset, timer.read(tcr_offset, .w16) & ~@as(u32, tcr_tss), .w16);
}

test "runs from reset, counts down from 0xFFFFFFFF" {
    const clocks: clk.Clocks = .{};
    var timer: CpuTimer = .{ .clocks = &clocks };
    try testing.expect(timer.running());
    timer.tick(10);
    try testing.expectEqual(0xFFFF_FFF5, timer.read(tim_offset, .w32));
    try testing.expectEqual(0xFFF5, timer.read(tim_offset, .w16));
    try testing.expectEqual(0xFFFF, timer.read(tim_offset + 1, .w16));
}

test "period and TIF, without prescaler" {
    const clocks: clk.Clocks = .{};
    var timer: CpuTimer = .{ .clocks = &clocks };
    configure(&timer, 9, 0);
    try testing.expectEqual(9, timer.read(tim_offset, .w32));
    try testing.expectEqual(9, timer.cyclesUntilChange());
    timer.tick(8);
    try testing.expectEqual(1, timer.read(tim_offset, .w32));
    try testing.expect(!timer.flag());
    timer.tick(1);
    try testing.expectEqual(0, timer.read(tim_offset, .w32));
    try testing.expect(timer.flag());
    try testing.expectEqual(std.math.maxInt(u64), timer.cyclesUntilChange());
    // Reload to PRD on the next decrement.
    timer.tick(1);
    try testing.expectEqual(9, timer.read(tim_offset, .w32));
    // W1C: writing 0 keeps the flag.
    timer.write(tcr_offset, 0, .w16);
    try testing.expect(timer.flag());
    timer.write(tcr_offset, tcr_tif, .w16);
    try testing.expect(!timer.flag());
    // Next zero: one full period of 10 decrements after the last one.
    try testing.expectEqual(9, timer.cyclesUntilChange());
    timer.tick(9 + 10 * 5 + 3);
    try testing.expectEqual(7, timer.read(tim_offset, .w32));
    try testing.expect(timer.flag());
}

test "prescaler: (PRD + 1) * (TDDR + 1) clocks per period, PSC readable" {
    const clocks: clk.Clocks = .{};
    var timer: CpuTimer = .{ .clocks = &clocks };
    // TDDRH:TDDR = 0x102: 259 clocks per decrement.
    configure(&timer, 3, 0x102);
    try testing.expectEqual(0x0202, timer.read(tpr_offset, .w16));
    try testing.expectEqual(0x0101, timer.read(tprh_offset, .w16));
    // PSC = TDDR after the reload: the first decrement takes 259 clocks.
    try testing.expectEqual(3 * 259, timer.cyclesUntilChange());
    timer.tick(258);
    try testing.expectEqual(0x0002, timer.read(tpr_offset, .w16));
    try testing.expectEqual(0x0001, timer.read(tprh_offset, .w16));
    try testing.expectEqual(3, timer.read(tim_offset, .w32));
    timer.tick(1);
    try testing.expectEqual(2, timer.read(tim_offset, .w32));
    try testing.expectEqual(0x0102, timer.prescaleCounter());
    timer.tick(2 * 259 - 1);
    try testing.expect(!timer.flag());
    timer.tick(1);
    try testing.expect(timer.flag());
    // TDDR is writable, PSC is not.
    timer.write(tpr_offset, 0xFF05, .w16);
    try testing.expectEqual(0x0205, timer.read(tpr_offset, .w16));
}

test "TSS stops the counter, TRB reloads TIM and PSC" {
    const clocks: clk.Clocks = .{};
    var timer: CpuTimer = .{ .clocks = &clocks };
    configure(&timer, 1000, 1);
    timer.tick(100);
    try testing.expectEqual(950, timer.read(tim_offset, .w32));
    timer.write(tcr_offset, tcr_tss, .w16);
    try testing.expectEqual(std.math.maxInt(u64), timer.cyclesUntilChange());
    timer.tick(100);
    try testing.expectEqual(950, timer.read(tim_offset, .w32));
    timer.write(tcr_offset, tcr_trb, .w16);
    try testing.expectEqual(1000, timer.read(tim_offset, .w32));
    try testing.expectEqual(0, timer.read(tcr_offset, .w16) & tcr_trb);
    try testing.expect(timer.running());
    // TIM is writable.
    timer.write(tim_offset, 2, .w32);
    timer.tick(6);
    try testing.expect(timer.flag());
    try testing.expectEqual(1000, timer.read(tim_offset, .w32));
}

test "Timer2 clock source and prescaler from TMR2CLKCTL" {
    const clocks: clk.Clocks = .{ .sysclk_hz = 200_000_000 };
    var timer: CpuTimer = .{ .clocks = &clocks };
    var ctl: Timer2ClockCtl = .{ .timer2 = &timer };
    timer.clock_ctl = &ctl;
    configure(&timer, 99, 0);
    // SYSCLK / 4.
    // From the reload, TIM = PRD: 99 decrements to the first zero.
    ctl.write(0, 2 << 3, .w16);
    try testing.expectEqual(99 * 4, timer.cyclesUntilChange());
    timer.tick(99 * 4);
    try testing.expect(timer.flag());
    // INTOSC1 / 1: 20 cycles per clock at 200 MHz.
    timer.write(tcr_offset, tcr_tif | tcr_trb, .w16);
    ctl.write(0, @intFromEnum(Timer2Source.intosc1), .w16);
    try testing.expectEqual(99 * 20, timer.cyclesUntilChange());
    timer.tick(99 * 20 - 1);
    try testing.expectEqual(1, timer.read(tim_offset, .w32));
    try testing.expect(!timer.flag());
    timer.tick(1);
    try testing.expect(timer.flag());
    // XTAL / 16: 25 MHz / 16, 128 cycles per clock.
    timer.write(tcr_offset, tcr_tif | tcr_trb, .w16);
    ctl.write(0, @as(u32, @intFromEnum(Timer2Source.xtal)) | 4 << 3, .w16);
    try testing.expectEqual(99 * 128, timer.cyclesUntilChange());
    // AUXPLLCLK: stopped.
    ctl.write(0, 6, .w16);
    try testing.expectEqual(std.math.maxInt(u64), timer.cyclesUntilChange());
}

test "TIF and TINT published on the trace bus, cleared by reset" {
    const TimeBase = @import("timebase.zig").TimeBase;
    const clocks: clk.Clocks = .{};
    var timer: CpuTimer = .{ .clocks = &clocks };
    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, clocks.sysclk_hz);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    try timer.connect(testing.allocator, &bus, "cpu_timer0");
    var buffer: [16]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(testing.allocator, .{ .ring = &ring });
    try bus.begin(testing.allocator);

    configure(&timer, 4, 0);
    timer.tick(5);
    timer.write(tcr_offset, tcr_tie, .w16);
    timer.write(tcr_offset, tcr_tie | tcr_tif, .w16);
    timer.tick(5);
    timer.reset(.warm);

    const expected = [_]struct { trace.SignalId, u64 }{
        .{ timer.tif_signal, 1 },
        .{ timer.tint_signal, 1 },
        .{ timer.tif_signal, 0 },
        .{ timer.tint_signal, 0 },
        .{ timer.tif_signal, 1 },
        .{ timer.tint_signal, 1 },
        .{ timer.tif_signal, 0 },
        .{ timer.tint_signal, 0 },
    };
    const events = ring.readable();
    try testing.expectEqual(expected.len, events.len);
    for (expected, events) |e, event| {
        try testing.expectEqual(e[0], event.signal);
        try testing.expectEqual(e[1], event.value);
    }
}

test "interrupt: one pulse per zero crossing with TIE set, TIF left set" {
    const clocks: clk.Clocks = .{};
    var p: pie.Pie = .{};
    var timer: CpuTimer = .{ .clocks = &clocks, .interrupt = .ofCpu(&p, .int13) };
    configure(&timer, 9, 0);
    // TIE clear: TIF sets, no interrupt, nothing due afterwards.
    timer.tick(9);
    try testing.expect(timer.flag());
    try testing.expectEqual(0, p.takeRequests());
    try testing.expectEqual(std.math.maxInt(u64), timer.cyclesUntilChange());
    // TIE set while TIF is set: no interrupt until the next zero.
    timer.write(tcr_offset, tcr_tie, .w16);
    try testing.expectEqual(0, p.takeRequests());
    try testing.expectEqual(10, timer.cyclesUntilChange());
    for (0..3) |_| {
        timer.tick(timer.cyclesUntilChange());
        try testing.expectEqual(1 << 12, p.takeRequests());
        try testing.expect(timer.flag());
    }
    // TINT0 through its PIE channel.
    p.channel_enables[0] = 1 << 6;
    timer.interrupt = .ofRoute(&p, .{ .source = .timer0, .group = 1, .channel = 7 });
    timer.tick(timer.cyclesUntilChange());
    try testing.expectEqual(1, p.takeRequests());
    try testing.expectEqual(1 << 6, p.flags[0]);
}
