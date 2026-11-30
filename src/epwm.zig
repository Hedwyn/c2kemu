//! ePWM modules: the programmable PWM generators firmware uses for power
//! conversion and motor control. Each module is a time base (counter with
//! period, prescalers and phase synchronisation to other modules), counter
//! compares, an action qualifier turning counter events into the two output
//! levels EPWMxA/B, and an event trigger raising the module interrupt and the
//! ADC start-of-conversion (SOC) pulses.
//!
//! Counters are not stepped. A `Bank` owns every module of the device: it
//! finds the next counter position where anything can happen (counter at zero
//! or period, or on a compare value), moves all counters there and processes
//! the events of that instant. Idle time between events is skipped, and
//! modules synchronise each other inside the same instant, which is why the
//! modules live in one `Bank` rather than being independent devices. Each
//! module still has its own register frame (`Port`).
//!
//! Modelled: time base (up, down, up-down, period and phase, shadow load,
//! TBCLK prescalers, TBCLKSYNC gate), phase synchronisation, counter compare
//! A to D with shadow load, action qualifier with software forcing, event
//! trigger (interrupt and SOC with prescalers), trip zone (one-shot and
//! cycle-by-cycle latches, software forcing, output actions, interrupt) and the
//! digital compare events that feed it, and dead band (rising and falling edge
//! delays as pending edges, input selection, polarity, output swap, DBRED and
//! DBFED shadow loads; HALFCYCLE clocking and the DBCTL shadow are not
//! modelled). Chopper registers are plain storage. The outputs are routed to
//! the GPIO pins muxed to them (`Bank.routeOutputs`). TBCLK faster than SYSCLK
//! (EPWMCLK taken from a divided-down PLL output) is limited to one TBCLK per
//! SYSCLK cycle, and the 2 TBCLK latency of a synchronisation input is not
//! modelled. Trip zone covers the TZCTL layout (TZA/TZB and the four digital
//! compare event actions); the TZCTL2 early-trip actions, the filtered digital
//! compare path and the CBC clear on period are not modelled. A high-impedance
//! trip action is published as a low level.
//!
//! Trip inputs come from outside the module: `Bank.setTzInput` (TZ1 to TZ6)
//! and `Bank.setTripIn` (TRIPIN1 to TRIPIN15, the digital compare inputs). The
//! SOCA and SOCB pulses go to the ADCs (`Bank.adc_router`), stamped with the
//! time of the event. The period or zero pulse (HRPCTL.PWMSYNCSEL) goes to the
//! comparators as EPWMSYNCPER (`Bank.cmpss_router`), and to the buffered
//! DACs (`Bank.dac_router`).
//!
//! Output levels go through the action qualifier, the continuous software
//! forcing, the dead band, then the trip zone actions. A delayed edge is
//! counted in TBCLK, so a frozen time base holds it. Counter positions nothing
//! observes (a compare matching no action, event trigger source or
//! synchronisation output) are skipped when idle time is jumped.
//!
//! Signals under the scope of each instance (`epwm1`): `A` and `B` (output
//! levels), `INT` (ETFLG.INT, the interrupt request), `SOCA` and `SOCB`
//! (toggling at every start-of-conversion pulse).
//!
//! @date: 17.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const clk = @import("clocks.zig");
const gpio = @import("gpio.zig");
const pie = @import("pie.zig");
const trace = @import("trace.zig");
const adc = @import("adc.zig");
const cmpss = @import("cmpss.zig");
const dac = @import("dac.zig");
const pin_tap = @import("pin_tap.zig");

/// Instance capacity of a `Bank`.
pub const max_instances = 18;

/// Words of a module register frame.
pub const frame_words: u23 = 0x100;

/// How the SYNCIN of a module is chosen.
pub const SyncModel = enum {
    /// SYNCIN is the SYNCOUT of the previous module (TBCTL.SYNCOSEL selects
    /// what drives SYNCOUT).
    chain,
    /// EPWMSYNCINSEL selects any module's SYNCOUT, EPWMSYNCOUTEN what drives
    /// SYNCOUT.
    select,
};

const tbctl_ctrmode: u32 = 0x3;
const tbctl_phsen: u32 = 0x4;
const tbctl_prdld: u32 = 0x8;
const tbctl_syncosel: u32 = 0x30;
const tbctl_swfsync: u32 = 0x40;
const hrpctl_pwmsyncsel: u32 = 0x2;
const tbctl_hspclkdiv: u32 = 0x380;
const tbctl_clkdiv: u32 = 0x1C00;
const tbctl_phsdir: u32 = 0x2000;
const tbsts_ctrdir: u32 = 0x1;
const tbsts_synci: u32 = 0x2;
const tbsts_ctrmax: u32 = 0x4;
const syncouten_sw: u32 = 0x1;
const syncouten_zero: u32 = 0x2;
const syncouten_cmpb: u32 = 0x4;
const syncouten_cmpc: u32 = 0x8;
const syncouten_cmpd: u32 = 0x10;
const cmpctl_shdwamode: u32 = 0x10;
const cmpctl_shdwbmode: u32 = 0x40;
const cmpctl_shdwafull: u32 = 0x100;
const cmpctl_shdwbfull: u32 = 0x200;
const cmpctl2_shdwcmode: u32 = 0x10;
const cmpctl2_shdwdmode: u32 = 0x40;
const aqctl_shdwaqamode: u32 = 0x10;
const aqctl_shdwaqbmode: u32 = 0x40;
const aqsfrc_otsfa: u32 = 0x4;
const aqsfrc_otsfb: u32 = 0x20;
const dbctl_out_mode: u32 = 0x3;
const dbctl_shdwredmode: u32 = 0x400;
const dbctl_shdwfedmode: u32 = 0x800;
const dbctl_dedb_mode: u32 = 0x4000;
/// DBRED and DBFED hold a 14-bit delay.
const db_delay_mask: u32 = 0x3FFF;
const etsel_inten: u32 = 0x8;
const etsel_socaselcmp: u32 = 0x10;
const etsel_socbselcmp: u32 = 0x20;
const etsel_intselcmp: u32 = 0x40;
const etsel_socaen: u32 = 0x800;
const etsel_socben: u32 = 0x8000;
const etps_intpssel: u32 = 0x10;
const etps_socpssel: u32 = 0x20;
const tz_int: u32 = 0x1;
const tz_cbc: u32 = 0x2;
const tz_ost: u32 = 0x4;
/// TZSEL bits of the digital compare events.
const tzsel_dcaevt1: u32 = 0x4000;
const tzsel_dcaevt2: u32 = 0x40;
const tzsel_dcbevt1: u32 = 0x8000;
const tzsel_dcbevt2: u32 = 0x80;
/// Latch bits of the digital compare events in TZCBCFLG (event 2, cycle by
/// cycle) and TZOSTFLG (event 1, one-shot).
const tz_latch_dcaevt: u8 = 0x40;
const tz_latch_dcbevt: u8 = 0x80;
const et_int: u32 = 0x1;
const et_soca: u32 = 0x4;
const et_socb: u32 = 0x8;

pub const CtrMode = enum(u2) { up = 0, down = 1, up_down = 2, freeze = 3 };

const Dir = enum { up, down };

/// Registers of a module. The words of the 32-bit pairs of the register map
/// (`TBPHS`, `CMPA`...) are separate registers: the high-resolution word
/// comes first, firmware writes the 16-bit values at the second.
pub const Regs = mmio.RegisterFile(&.{
    // CTRMODE resets to freeze, HSPCLKDIV to /2.
    .{ .name = "TBCTL", .offset = 0x0, .reset = 0x83, .write_only = tbctl_swfsync },
    .{ .name = "SYNCINSEL", .offset = 0x3 },
    // TBCTR and the direction are computed from the counter state.
    .{ .name = "TBCTR", .offset = 0x4 },
    .{ .name = "TBSTS", .offset = 0x5, .reset = tbsts_ctrdir, .read_only = tbsts_ctrdir, .w1c = tbsts_synci | tbsts_ctrmax },
    .{ .name = "SYNCOUTEN", .offset = 0x6 },
    .{ .name = "CMPCTL", .offset = 0x8, .read_only = cmpctl_shdwafull | cmpctl_shdwbfull },
    .{ .name = "CMPCTL2", .offset = 0x9 },
    .{ .name = "AQCTL", .offset = 0x10 },
    .{ .name = "AQCTLA", .offset = 0x40 },
    .{ .name = "AQCTLB", .offset = 0x42 },
    // OTSFA and OTSFB are one-shot strobes.
    .{ .name = "AQSFRC", .offset = 0x47, .write_only = aqsfrc_otsfa | aqsfrc_otsfb },
    .{ .name = "AQCSFRC", .offset = 0x49 },
    .{ .name = "TBPHSHR", .offset = 0x60 },
    .{ .name = "TBPHS", .offset = 0x61 },
    .{ .name = "TBPRDHR", .offset = 0x62 },
    .{ .name = "TBPRD", .offset = 0x63 },
    .{ .name = "CMPAHR", .offset = 0x6A },
    .{ .name = "CMPA", .offset = 0x6B },
    .{ .name = "CMPBHR", .offset = 0x6C },
    .{ .name = "CMPB", .offset = 0x6D },
    .{ .name = "CMPC", .offset = 0x6F },
    .{ .name = "CMPD", .offset = 0x71 },
    .{ .name = "ETSEL", .offset = 0xA4 },
    // INTCNT, SOCACNT and SOCBCNT are counters.
    .{ .name = "ETPS", .offset = 0xA6, .read_only = 0xCC0C },
    .{ .name = "ETFLG", .offset = 0xA8, .read_only = 0xFFFF },
    // ETCLR and ETFRC act on write and read 0.
    .{ .name = "ETCLR", .offset = 0xAA, .write_only = 0xFFFF },
    .{ .name = "ETFRC", .offset = 0xAC, .write_only = 0xFFFF },
    .{ .name = "ETINTPS", .offset = 0xAE, .read_only = 0xF0 },
    .{ .name = "ETSOCPS", .offset = 0xB0, .read_only = 0xF0F0 },
    // Plain storage: trip zone, digital compare, dead band, chopper,
    // high-resolution and global load registers.
    .{ .name = "TBCTL2", .offset = 0x1 },
    .{ .name = "TBCTL3", .offset = 0x7 },
    .{ .name = "DBCTL", .offset = 0xC },
    .{ .name = "DBCTL2", .offset = 0xD },
    .{ .name = "AQTSRCSEL", .offset = 0x11 },
    .{ .name = "PCCTL", .offset = 0x14 },
    .{ .name = "VCAPCTL", .offset = 0x18 },
    .{ .name = "VCNTCFG", .offset = 0x19 },
    .{ .name = "HRCNFG", .offset = 0x20 },
    .{ .name = "HRPWR", .offset = 0x21 },
    .{ .name = "HRMSTEP", .offset = 0x26 },
    .{ .name = "HRCNFG2", .offset = 0x27 },
    .{ .name = "HRPCTL", .offset = 0x2D },
    .{ .name = "TRREM", .offset = 0x2E },
    .{ .name = "GLDCTL", .offset = 0x34 },
    .{ .name = "GLDCFG", .offset = 0x35 },
    .{ .name = "XLINK", .offset = 0x38 },
    .{ .name = "XLINK2", .offset = 0x3A },
    .{ .name = "AQCTLA2", .offset = 0x41 },
    .{ .name = "AQCTLB2", .offset = 0x43 },
    .{ .name = "DBREDHR", .offset = 0x50 },
    .{ .name = "DBRED", .offset = 0x51 },
    .{ .name = "DBFEDHR", .offset = 0x52 },
    .{ .name = "DBFED", .offset = 0x53 },
    .{ .name = "GLDCTL2", .offset = 0x74 },
    .{ .name = "SWVDELVAL", .offset = 0x77 },
    .{ .name = "TZSEL", .offset = 0x80 },
    .{ .name = "TZSEL2", .offset = 0x81 },
    .{ .name = "TZDCSEL", .offset = 0x82 },
    .{ .name = "TZCTL", .offset = 0x84 },
    .{ .name = "TZCTL2", .offset = 0x85 },
    .{ .name = "TZCTLDCA", .offset = 0x86 },
    .{ .name = "TZCTLDCB", .offset = 0x87 },
    .{ .name = "TZEINT", .offset = 0x8D },
    .{ .name = "TZFLG", .offset = 0x93, .read_only = 0xFFFF },
    .{ .name = "TZCBCFLG", .offset = 0x94, .read_only = 0xFFFF },
    .{ .name = "TZOSTFLG", .offset = 0x95, .read_only = 0xFFFF },
    .{ .name = "TZCLR", .offset = 0x97, .write_only = 0xFFFF },
    .{ .name = "TZCBCCLR", .offset = 0x98, .write_only = 0xFFFF },
    .{ .name = "TZOSTCLR", .offset = 0x99, .write_only = 0xFFFF },
    .{ .name = "TZFRC", .offset = 0x9B, .write_only = 0xFFFF },
    .{ .name = "TZTRIPOUTSEL", .offset = 0x9D },
    .{ .name = "ETCNTINITCTL", .offset = 0xB2 },
    .{ .name = "ETCNTINIT", .offset = 0xB4 },
    .{ .name = "ETINTMIXEN", .offset = 0xB6 },
    .{ .name = "ETSOCAMIXEN", .offset = 0xB8 },
    .{ .name = "ETSOCBMIXEN", .offset = 0xBA },
    .{ .name = "DCTRIPSEL", .offset = 0xC0 },
    .{ .name = "DCACTL", .offset = 0xC3 },
    .{ .name = "DCBCTL", .offset = 0xC4 },
    .{ .name = "DCFCTL", .offset = 0xC7 },
    .{ .name = "DCCAPCTL", .offset = 0xC8 },
    .{ .name = "DCFOFFSET", .offset = 0xC9 },
    .{ .name = "DCFOFFSETCNT", .offset = 0xCA },
    .{ .name = "DCFWINDOW", .offset = 0xCB },
    .{ .name = "DCFWINDOWCNT", .offset = 0xCC },
    .{ .name = "BLANKPULSEMIXSEL", .offset = 0xCD },
    .{ .name = "DCCAPMIXSEL", .offset = 0xCE },
    .{ .name = "DCCAP", .offset = 0xCF },
    .{ .name = "DCAHTRIPSEL", .offset = 0xD2 },
    .{ .name = "DCALTRIPSEL", .offset = 0xD3 },
    .{ .name = "DCBHTRIPSEL", .offset = 0xD4 },
    .{ .name = "DCBLTRIPSEL", .offset = 0xD5 },
    .{ .name = "CAPCTL", .offset = 0xD6 },
    .{ .name = "CAPGATETRIPSEL", .offset = 0xD7 },
    .{ .name = "CAPINTRIPSEL", .offset = 0xD8 },
    .{ .name = "CAPTRIPSEL", .offset = 0xD9 },
    .{ .name = "LOCK", .offset = 0xFA },
    .{ .name = "HWVDELVAL", .offset = 0xFD },
    .{ .name = "VCNTVAL", .offset = 0xFE },
});

/// Counter positions of one module where something can happen, as the flags
/// of one instant.
const Events = struct {
    zero: bool = false,
    period: bool = false,
    /// Counter equal to CMPA to CMPD, in any direction.
    compare: [4]bool = @splat(false),
    /// The compare matches seen while counting up and down.
    up: [4]bool = @splat(false),
    down: [4]bool = @splat(false),
};

/// Action qualifier events, by bit position in AQCTLA/B (2 bits each).
const AqEvent = enum(u4) { zero = 0, period = 2, a_up = 4, a_down = 6, b_up = 8, b_down = 10 };

/// Events in the order their actions are applied: lowest priority first, so
/// that the highest wins when several happen at once (TRM priority tables).
const aq_order_up = [_]AqEvent{ .zero, .a_up, .b_up, .period };
const aq_order_down = [_]AqEvent{ .period, .a_down, .b_down, .zero };
const aq_order_up_down = [_]AqEvent{ .a_down, .a_up, .b_down, .b_up, .period, .zero };

/// TBCLK per CPU cycle: `num / den`, with `num <= den`.
const Rate = struct { num: u64, den: u64 };

/// One ePWM module.
pub const Pwm = struct {
    regs: Regs = .init,
    index: u8 = 0,
    counter: u16 = 0,
    /// Direction the counter is counting in: the direction it arrived with
    /// while at a turning point.
    dir: Dir = .up,
    /// Progress towards the next TBCLK, in units of 1 / `Rate.den`.
    phase: u128 = 0,
    /// Values in use, loaded from their registers (shadows) at load events.
    period_active: u16 = 0,
    compare_active: [4]u16 = @splat(0),
    aq_active: [2]u16 = @splat(0),
    /// AQCSFRC.CSFA (bits 1:0) and CSFB (bits 3:2) in use.
    force_active: u4 = 0,
    /// Delays in use: DBRED, DBFED.
    db_active: [2]u16 = @splat(0),
    /// Output levels set by the action qualifier, the same with continuous
    /// forcing applied (the dead band inputs), the dead band outputs, and the
    /// pins (trip zone actions applied).
    aq_level: [2]bool = @splat(false),
    shaped: [2]bool = @splat(false),
    db_level: [2]bool = @splat(false),
    pin: [2]bool = @splat(false),
    /// Rising edge delay and falling edge delay blocks.
    db: [2]DeadBandBlock = @splat(.{}),
    /// Event trigger counters: INT, SOCA, SOCB.
    et_count: [3]u8 = @splat(0),
    soc_level: [2]bool = @splat(false),
    interrupt: ?pie.Line = null,
    /// Trip zone interrupt (EPWMx_TZINT).
    tz_interrupt: ?pie.Line = null,
    /// Trip inputs as asserted: TZ1 to TZ6 (bit 0 to 5) and TRIPIN1 to
    /// TRIPIN15 (bit 0 to 14). Owned by the outside world, kept over resets.
    tz_input: u8 = 0,
    trip_in: u16 = 0,
    /// TZFRC.CBC and TZFRC.OST: trips without a latch bit of their own.
    force_cbc: bool = false,
    force_ost: bool = false,
    signals: Signals = .{},
    /// TBCLK steps to the next position with events, as of the current
    /// counter; null when stale. Dropped whenever something it depends on
    /// changes (register writes, landings, phase loads, dead band delays
    /// starting); `advance` keeps it in step with the counter.
    steps_cache: ?u64 = null,
    /// `stepsToObservable` of the current counter, kept like `steps_cache`
    /// (and dropped when the comparators' wishes change, see
    /// `Bank.cyclesToObservable`).
    obs_cache: ?u64 = null,
    /// TBCLK divider from EPWMCLK (HSPCLKDIV * CLKDIV), following TBCTL.
    tb_div: u64 = 1,

    /// One delay block of the dead band: its output level, and the level
    /// change waiting to take effect after this many more TBCLK.
    const DeadBandBlock = struct { level: bool = false, pending: ?u64 = null };

    const Signals = struct {
        a: trace.SignalId = 0,
        b: trace.SignalId = 0,
        int: trace.SignalId = 0,
        soca: trace.SignalId = 0,
        socb: trace.SignalId = 0,
    };

    fn tbclkDivider(tbctl: u32) u64 {
        const hsp_field = (tbctl & tbctl_hspclkdiv) >> 7;
        const hsp: u64 = if (hsp_field == 0) 1 else 2 * hsp_field;
        return hsp * (@as(u64, 1) << @intCast((tbctl & tbctl_clkdiv) >> 10));
    }

    fn mode(self: *const Pwm) CtrMode {
        return @enumFromInt(self.regs.get("TBCTL") & tbctl_ctrmode);
    }

    fn read(self: *Pwm, offset: mmio.Offset, width: mmio.Width) u32 {
        self.refreshStatus();
        return self.regs.read(offset, width);
    }

    /// TBCTR and the direction flag in TBSTS follow the counter.
    fn refreshStatus(self: *Pwm) void {
        self.regs.set("TBCTR", self.counter);
        const sts = self.regs.get("TBSTS") & ~tbsts_ctrdir;
        self.regs.set("TBSTS", sts | @intFromBool(self.dir == .up));
    }

    // Counter positions. Whatever the mode, the counter walks a circle of
    // `len` positions: up counting 0 to PRD, down counting PRD to 0, up-down
    // counting 0 to PRD then back (positions PRD + 1 to 2 PRD - 1 on the way
    // down).

    const Circle = struct { len: u64, pos: u64 };

    fn circle(self: *const Pwm) Circle {
        const prd: u64 = self.period_active;
        const ctr: u64 = @min(self.counter, self.period_active);
        return switch (self.mode()) {
            .up => .{ .len = prd + 1, .pos = ctr },
            .down => .{ .len = prd + 1, .pos = prd - ctr },
            .up_down => if (prd == 0) .{ .len = 1, .pos = 0 } else .{
                .len = 2 * prd,
                .pos = if (self.dir == .up or ctr == 0) ctr else 2 * prd - ctr,
            },
            .freeze => unreachable,
        };
    }

    /// Counter and direction at position `pos` of the circle.
    fn setPosition(self: *Pwm, pos: u64) void {
        const prd: u64 = self.period_active;
        switch (self.mode()) {
            .up => {
                self.counter = @intCast(pos);
                self.dir = .up;
            },
            .down => {
                self.counter = @intCast(prd - pos);
                self.dir = .down;
            },
            .up_down => {
                if (prd == 0 or pos == 0) {
                    self.counter = 0;
                    self.dir = .down;
                } else if (pos <= prd) {
                    self.counter = @intCast(pos);
                    self.dir = .up;
                } else {
                    self.counter = @intCast(2 * prd - pos);
                    self.dir = .down;
                }
            },
            .freeze => unreachable,
        }
    }

    /// TBCLK steps until the counter next lands on counter value `target`,
    /// at least 1; null when it never does.
    fn stepsTo(self: *const Pwm, circ: Circle, target: u16) ?u64 {
        if (target > self.period_active) return null;
        const prd: u64 = self.period_active;
        const t: u64 = target;
        var best: u64 = std.math.maxInt(u64);
        const targets: [2]?u64 = switch (self.mode()) {
            .up => .{ t, null },
            .down => .{ prd - t, null },
            .up_down => if (prd == 0 or t == 0 or t == prd) .{ t, null } else .{ t, 2 * prd - t },
            .freeze => unreachable,
        };
        for (targets) |maybe| {
            const p = maybe orelse continue;
            const steps = (p + circ.len - circ.pos) % circ.len;
            best = @min(best, if (steps == 0) circ.len else steps);
        }
        return best;
    }

    /// Whether a match of compare `k` (CMPA to CMPD) is observed by anything:
    /// an action qualifier action, an event trigger source or a
    /// synchronisation output. Positions nobody observes are skipped.
    fn compareObserved(self: *const Pwm, k: usize) bool {
        if (k < 2 and (self.aq_active[0] | self.aq_active[1]) >> @intCast(4 + 4 * k) & 0xF != 0) return true;
        const etsel = self.regs.get("ETSEL");
        const sources = [_]struct { enabled: bool, select: u32, alternate: bool }{
            .{ .enabled = etsel & etsel_inten != 0, .select = etsel, .alternate = etsel & etsel_intselcmp != 0 },
            .{ .enabled = etsel & etsel_socaen != 0, .select = etsel >> 8, .alternate = etsel & etsel_socaselcmp != 0 },
            .{ .enabled = etsel & etsel_socben != 0, .select = etsel >> 12, .alternate = etsel & etsel_socbselcmp != 0 },
        };
        for (sources) |source| {
            const select = source.select & 7;
            if (!source.enabled or select < 4) continue;
            const first: usize = if (source.alternate) 2 else 0;
            if (k == first + @intFromBool(select >= 6)) return true;
        }
        // Synchronisation output on a compare: B on the chain model (SYNCOSEL),
        // B to D on the select model (SYNCOUTEN). Either is taken as
        // observing every compare B to D.
        const chain = (self.regs.get("TBCTL") & tbctl_syncosel) >> 4 == 2;
        const select = self.regs.get("SYNCOUTEN") & (syncouten_cmpb | syncouten_cmpc | syncouten_cmpd) != 0;
        return k >= 1 and (chain or select);
    }

    /// TBCLK steps until the counter lands on a position with events.
    fn stepsToEvent(self: *Pwm) u64 {
        if (self.steps_cache) |cached| return cached;
        const steps = self.computeStepsToEvent();
        self.steps_cache = steps;
        return steps;
    }

    fn computeStepsToEvent(self: *const Pwm) u64 {
        const circ = self.circle();
        var best = self.stepsTo(circ, 0).?;
        if (self.stepsTo(circ, self.period_active)) |steps| best = @min(best, steps);
        for (self.compare_active, 0..) |value, k| {
            if (!self.compareObserved(k)) continue;
            if (self.stepsTo(circ, value)) |steps| best = @min(best, steps);
        }
        for (self.db) |block| {
            if (block.pending) |steps| best = @min(best, @max(steps, 1));
        }
        return best;
    }

    /// Whether the events of a counter position are seen beyond the module's
    /// registers and outputs: an interrupt or SOC (event trigger), a
    /// synchronisation pulse on another module, or a period pulse for the
    /// comparators. Directions are not told apart.
    fn reachesOutside(self: *const Pwm, bank: *const Bank, position: u16) bool {
        var ev: Events = .{ .zero = position == 0, .period = position == self.period_active };
        for (self.compare_active, 0..) |value, k| {
            if (value != position) continue;
            ev.compare[k] = true;
            ev.up[k] = true;
            ev.down[k] = true;
        }
        const etsel = self.regs.get("ETSEL");
        if (etsel & etsel_inten != 0 and eventSelected(etsel, etsel & etsel_intselcmp != 0, ev)) return true;
        if (etsel & etsel_socaen != 0 and eventSelected(etsel >> 8, etsel & etsel_socaselcmp != 0, ev)) return true;
        if (etsel & etsel_socben != 0 and eventSelected(etsel >> 12, etsel & etsel_socbselcmp != 0, ev)) return true;
        if (self.drivesSyncOut(bank.sync_model, ev)) return true;
        if (bank.cmpss_router) |router| {
            const at_zero = self.regs.get("HRPCTL") & hrpctl_pwmsyncsel != 0;
            if ((if (at_zero) ev.zero else ev.period) and router.wantsSyncPeriod(self.index)) return true;
        }
        if (bank.dac_router) |router| if (router.active()) {
            const at_zero = self.regs.get("HRPCTL") & hrpctl_pwmsyncsel != 0;
            if ((if (at_zero) ev.zero else ev.period) and router.wantsSyncPeriod(self.index)) return true;
        };
        return false;
    }

    fn observableSteps(self: *Pwm, bank: *const Bank) u64 {
        if (self.obs_cache) |cached| return cached;
        const steps = self.stepsToObservable(bank);
        self.obs_cache = steps;
        return steps;
    }

    /// TBCLK steps until the counter lands on a position whose events reach
    /// beyond the module (`reachesOutside`), `maxInt(u64)` when none does.
    /// Pin edges, dead-band delays, action qualifier and shadow load events
    /// in between stay inside the module, which catches up with them when it
    /// is next advanced. Shadow loads happen at zero and period events, and
    /// move the positions of compare, period and synchronisation events:
    /// when one of those reaches outside, the loads are taken as reaching
    /// outside too.
    fn stepsToObservable(self: *const Pwm, bank: *const Bank) u64 {
        const circ = self.circle();
        var best: u64 = std.math.maxInt(u64);
        var later_positions = false;
        var zero_observed = self.reachesOutside(bank, 0);
        const period = self.period_active;
        for (self.compare_active) |value| {
            if (value > period) continue;
            if (!self.reachesOutside(bank, value)) continue;
            later_positions = true;
            if (self.stepsTo(circ, value)) |steps| best = @min(best, steps);
        }
        const period_observed = self.reachesOutside(bank, period);
        if (later_positions or period_observed) zero_observed = true;
        if (zero_observed) best = @min(best, self.stepsTo(circ, 0).?);
        if (period_observed or later_positions) {
            if (self.stepsTo(circ, period)) |steps| best = @min(best, steps);
        }
        return best;
    }

    /// CPU cycles until the counter has moved by `steps` TBCLK steps,
    /// `maxInt(u64)` when it does not run.
    fn cyclesForSteps(self: *const Pwm, rate: ?Rate, steps: u64) u64 {
        const r = rate orelse return std.math.maxInt(u64);
        if (steps == std.math.maxInt(u64)) return steps;
        // One CPU cycle per TBCLK: no phase.
        if (r.den == 1) return steps;
        const need: u128 = @as(u128, steps) * r.den - self.phase;
        const cycles = (need + r.num - 1) / r.num;
        return std.math.cast(u64, cycles) orelse std.math.maxInt(u64);
    }

    /// CPU cycles until the next position with events, `maxInt(u64)` when the
    /// counter is not running.
    fn cyclesToEvent(self: *Pwm, rate: ?Rate) u64 {
        const r = rate orelse return std.math.maxInt(u64);
        return self.cyclesForSteps(r, self.stepsToEvent());
    }

    /// Moves the counter by `cycles` CPU cycles: no more than the steps to
    /// the next event.
    fn advance(self: *Pwm, rate: ?Rate, cycles: u64) void {
        const r = rate orelse return;
        var steps: u64 = cycles;
        if (r.den != 1) {
            self.phase += @as(u128, cycles) * r.num;
            steps = @intCast(self.phase / r.den);
            self.phase %= r.den;
        }
        if (steps == 0) return;
        if (self.steps_cache) |cached| {
            self.steps_cache = if (steps < cached) cached - steps else null;
        }
        if (self.obs_cache) |cached| {
            self.obs_cache = if (steps < cached) cached - steps else null;
        }
        for (&self.db) |*block| {
            if (block.pending) |remaining| block.pending = remaining -| steps;
        }
        const circ = self.circle();
        self.setPosition((circ.pos + steps) % circ.len);
    }

    // Registers with shadows: a write goes to the register, which is the
    // shadow; the active value follows at the load event, or at once when
    // the shadow is disabled.

    fn loadWanted(load_mode: u32, events: Events) bool {
        return switch (load_mode & 3) {
            0 => events.zero,
            1 => events.period,
            2 => events.zero or events.period,
            else => false,
        };
    }

    /// Whether a shadowed register loads at these events, `load_mode` being
    /// its LOAD field (CMPCTL.LOADAMODE...). Loads on a synchronisation pulse
    /// (LOADASYNC) are not modelled.
    fn compareLoads(shadowed: bool, load_mode: u32, events: Events) bool {
        return shadowed and loadWanted(load_mode, events);
    }

    fn loadShadows(self: *Pwm, events: Events) void {
        const cmpctl = self.regs.get("CMPCTL");
        const cmpctl2 = self.regs.get("CMPCTL2");
        if (compareLoads(cmpctl & cmpctl_shdwamode == 0, cmpctl, events)) {
            self.compare_active[0] = @intCast(self.regs.get("CMPA"));
            self.regs.set("CMPCTL", self.regs.get("CMPCTL") & ~cmpctl_shdwafull);
        }
        if (compareLoads(cmpctl & cmpctl_shdwbmode == 0, cmpctl >> 2, events)) {
            self.compare_active[1] = @intCast(self.regs.get("CMPB"));
            self.regs.set("CMPCTL", self.regs.get("CMPCTL") & ~cmpctl_shdwbfull);
        }
        if (compareLoads(cmpctl2 & cmpctl2_shdwcmode == 0, cmpctl2, events)) {
            self.compare_active[2] = @intCast(self.regs.get("CMPC"));
        }
        if (compareLoads(cmpctl2 & cmpctl2_shdwdmode == 0, cmpctl2 >> 2, events)) {
            self.compare_active[3] = @intCast(self.regs.get("CMPD"));
        }
        const aqctl = self.regs.get("AQCTL");
        if (compareLoads(aqctl & aqctl_shdwaqamode != 0, aqctl, events)) self.aq_active[0] = @intCast(self.regs.get("AQCTLA"));
        if (compareLoads(aqctl & aqctl_shdwaqbmode != 0, aqctl >> 2, events)) self.aq_active[1] = @intCast(self.regs.get("AQCTLB"));
        const dbctl = self.regs.get("DBCTL");
        if (compareLoads(dbctl & dbctl_shdwredmode != 0, dbctl >> 6, events)) self.db_active[0] = @intCast(self.regs.get("DBRED") & db_delay_mask);
        if (compareLoads(dbctl & dbctl_shdwfedmode != 0, dbctl >> 8, events)) self.db_active[1] = @intCast(self.regs.get("DBFED") & db_delay_mask);
        const reload = (self.regs.get("AQSFRC") >> 6) & 3;
        if (reload != 3 and loadWanted(reload, events)) self.force_active = @intCast(self.regs.get("AQCSFRC") & 0xF);
    }

    /// The counter starts at zero with the shadow registers written: they load
    /// as at a zero event, so that the first period uses them.
    fn startLoad(self: *Pwm) void {
        self.steps_cache = null;
        self.obs_cache = null;
        if (self.counter != 0) return;
        if (self.regs.get("TBCTL") & tbctl_prdld == 0) self.period_active = @intCast(self.regs.get("TBPRD"));
        self.loadShadows(.{ .zero = true, .period = self.period_active == 0 });
    }

    // Outputs.

    fn applyAction(level: *bool, action: u32) void {
        switch (action & 3) {
            1 => level.* = false,
            2 => level.* = true,
            3 => level.* = !level.*,
            else => {},
        }
    }

    fn eventFlag(ev: Events, event: AqEvent) bool {
        return switch (event) {
            .zero => ev.zero,
            .period => ev.period,
            .a_up => ev.up[0],
            .a_down => ev.down[0],
            .b_up => ev.up[1],
            .b_down => ev.down[1],
        };
    }

    fn runActionQualifier(self: *Pwm, ev: Events) void {
        const order: []const AqEvent = switch (self.mode()) {
            .up => &aq_order_up,
            .down => &aq_order_down,
            else => &aq_order_up_down,
        };
        for (&self.aq_level, self.aq_active) |*level, actions| {
            for (order) |event| {
                if (eventFlag(ev, event)) applyAction(level, actions >> @intFromEnum(event));
            }
        }
    }

    /// One dead band delay block: the output follows the input at once on the
    /// edge that is not delayed, and `delay` TBCLK after the other one, provided
    /// the input still holds the new level by then. `delayed_level` is the level
    /// whose edge is delayed (true for the rising edge delay).
    fn delayEdge(block: *DeadBandBlock, input: bool, delayed_level: bool, delay: u16) void {
        if (input == block.level) {
            block.pending = null;
        } else if (input != delayed_level) {
            block.level = input;
            block.pending = null;
        } else if (block.pending) |remaining| {
            if (remaining == 0) {
                block.level = input;
                block.pending = null;
            }
        } else if (delay == 0) {
            block.level = input;
        } else {
            block.pending = delay;
        }
    }

    /// Dead band outputs from the action qualifier levels (`shaped`): rising
    /// and falling edge delay on the selected inputs, polarity, then output
    /// swap. Pending delayed edges are counted down by `advance`.
    fn runDeadBand(self: *Pwm) void {
        const dbctl = self.regs.get("DBCTL");
        const out_mode = dbctl & dbctl_out_mode;
        const red_input = self.shaped[dbctl >> 5 & 1];
        delayEdge(&self.db[0], red_input, true, self.db_active[0]);
        const fed_input = if (dbctl & dbctl_dedb_mode != 0) self.db[0].level else self.shaped[dbctl >> 4 & 1];
        delayEdge(&self.db[1], fed_input, false, self.db_active[1]);
        if (out_mode == 0) {
            // Bypassed: the blocks keep following their inputs.
            self.db = .{ .{ .level = red_input }, .{ .level = fed_input } };
            self.db_level = self.shaped;
            return;
        }
        // Polarity applies to the delayed signals only: a bypassed path is
        // never inverted.
        const path_a = if (out_mode & 2 != 0) self.db[0].level != (dbctl & 4 != 0) else self.shaped[0];
        const path_b = if (out_mode & 1 != 0) self.db[1].level != (dbctl & 8 != 0) else self.shaped[1];
        self.db_level = .{
            if (dbctl & 0x2000 != 0) path_b else path_a,
            if (dbctl & 0x1000 != 0) path_a else path_b,
        };
    }

    /// Pin levels from the action qualifier levels and the continuous forcing,
    /// through the dead band and the trip zone actions, published when they
    /// change.
    fn updatePins(self: *Pwm, bank: *Bank, t: u64) void {
        self.steps_cache = null;
        self.obs_cache = null;
        for (0..2) |channel| {
            const force: u2 = @truncate(self.force_active >> @intCast(2 * channel));
            self.shaped[channel] = switch (force) {
                1 => false,
                2 => true,
                else => self.aq_level[channel],
            };
        }
        self.runDeadBand();
        for (0..2) |channel| {
            const level = self.tripLevel(channel) orelse self.db_level[channel];
            if (level == self.pin[channel]) continue;
            self.pin[channel] = level;
            bank.publish(if (channel == 0) self.signals.a else self.signals.b, @intFromBool(level), t);
            bank.routeToPins(self.index, channel, level, t);
        }
    }

    // Trip zone.

    /// Whether a trip zone input (TZ1 to TZ6, or a forced trip) holds a
    /// cycle-by-cycle or one-shot latch.
    fn tzTripped(self: *const Pwm) bool {
        return self.force_cbc or self.force_ost or
            (self.regs.get("TZCBCFLG") | self.regs.get("TZOSTFLG")) & 0x3F != 0;
    }

    /// Level a trip zone action imposes on output `channel` (0 A, 1 B), null
    /// when none applies. Priority: TZ inputs, then DCxEVT1, then DCxEVT2.
    fn tripLevel(self: *const Pwm, channel: usize) ?bool {
        const tzctl = self.regs.get("TZCTL");
        const cbc = self.regs.get("TZCBCFLG");
        const ost = self.regs.get("TZOSTFLG");
        const dc_bit: u32 = if (channel == 0) tz_latch_dcaevt else tz_latch_dcbevt;
        const shift: u5 = @intCast(2 * channel);
        const action = if (self.tzTripped())
            (tzctl >> shift) & 3
        else if (ost & dc_bit != 0)
            (tzctl >> (4 + shift * 2)) & 3
        else if (cbc & dc_bit != 0)
            (tzctl >> (6 + shift * 2)) & 3
        else
            return null;
        return switch (action) {
            0, 2 => false,
            1 => true,
            else => null,
        };
    }

    /// Whether the trip inputs selected by `comp` (DCTRIPSEL field) and
    /// `mask` (DCxxTRIPSEL) are asserted.
    fn dcInput(self: *const Pwm, mask: u32, comp: u32) bool {
        var selected = mask & 0x7FFF;
        if (comp < 15) selected |= @as(u32, 1) << @intCast(comp);
        return self.trip_in & selected != 0;
    }

    /// A digital compare event from its TZDCSEL condition on the DCxH and
    /// DCxL levels.
    fn dcCondition(select: u32, high: bool, low: bool) bool {
        return switch (select & 7) {
            1 => !high,
            2 => high,
            3 => !low,
            4 => low,
            5 => high and !low,
            6 => !high and low,
            else => false,
        };
    }

    /// DCAEVT1, DCAEVT2, DCBEVT1, DCBEVT2.
    fn dcEvents(self: *const Pwm) [4]bool {
        const trip = self.regs.get("DCTRIPSEL");
        const dcah = self.dcInput(self.regs.get("DCAHTRIPSEL"), trip & 0xF);
        const dcal = self.dcInput(self.regs.get("DCALTRIPSEL"), (trip >> 4) & 0xF);
        const dcbh = self.dcInput(self.regs.get("DCBHTRIPSEL"), (trip >> 8) & 0xF);
        const dcbl = self.dcInput(self.regs.get("DCBLTRIPSEL"), (trip >> 12) & 0xF);
        const sel = self.regs.get("TZDCSEL");
        return .{
            dcCondition(sel, dcah, dcal),
            dcCondition(sel >> 3, dcah, dcal),
            dcCondition(sel >> 6, dcbh, dcbl),
            dcCondition(sel >> 9, dcbh, dcbl),
        };
    }

    /// Latches the trips the inputs and digital compare events currently
    /// request: a latch holds as long as it is not cleared, and sets again at
    /// once while its input stays asserted.
    fn evaluateTrips(self: *Pwm, bank: *Bank, t: u64) void {
        const sel = self.regs.get("TZSEL");
        const ev = self.dcEvents();
        var cbc: u8 = self.tz_input & @as(u8, @truncate(sel)) & 0x3F;
        var ost: u8 = self.tz_input & @as(u8, @truncate(sel >> 8)) & 0x3F;
        if (ev[0] and sel & tzsel_dcaevt1 != 0) ost |= tz_latch_dcaevt;
        if (ev[2] and sel & tzsel_dcbevt1 != 0) ost |= tz_latch_dcbevt;
        if (ev[1] and sel & tzsel_dcaevt2 != 0) cbc |= tz_latch_dcaevt;
        if (ev[3] and sel & tzsel_dcbevt2 != 0) cbc |= tz_latch_dcbevt;
        self.latch(bank, t, .{ .cbc = cbc, .ost = ost });
    }

    const Trips = struct { cbc: u8 = 0, ost: u8 = 0, force_cbc: bool = false, force_ost: bool = false };

    /// Sets latches. A latch that was clear is a trip event: it sets TZFLG
    /// and, when enabled in TZEINT and TZFLG.INT is clear, raises the
    /// interrupt.
    fn latch(self: *Pwm, bank: *Bank, t: u64, trips: Trips) void {
        const cbc_old: u8 = @truncate(self.regs.get("TZCBCFLG"));
        const ost_old: u8 = @truncate(self.regs.get("TZOSTFLG"));
        self.regs.set("TZCBCFLG", cbc_old | trips.cbc);
        self.regs.set("TZOSTFLG", ost_old | trips.ost);
        const new_cbc = trips.cbc & ~cbc_old;
        const new_ost = trips.ost & ~ost_old;
        var events: u32 = 0;
        if (new_cbc & 0x3F != 0 or (trips.force_cbc and !self.force_cbc)) events |= tz_cbc;
        if (new_ost & 0x3F != 0 or (trips.force_ost and !self.force_ost)) events |= tz_ost;
        if (new_ost & tz_latch_dcaevt != 0) events |= 0x8;
        if (new_cbc & tz_latch_dcaevt != 0) events |= 0x10;
        if (new_ost & tz_latch_dcbevt != 0) events |= 0x20;
        if (new_cbc & tz_latch_dcbevt != 0) events |= 0x40;
        self.force_cbc = self.force_cbc or trips.force_cbc;
        self.force_ost = self.force_ost or trips.force_ost;
        self.refreshTz(bank, t);
        if (events & self.regs.get("TZEINT") == 0) return;
        const flg = self.regs.get("TZFLG");
        if (flg & tz_int != 0) return;
        self.regs.set("TZFLG", flg | tz_int);
        if (self.tz_interrupt) |line| line.raise();
    }

    /// TZFLG summary bits from the latches, and the pins from the actions.
    fn refreshTz(self: *Pwm, bank: *Bank, t: u64) void {
        const cbc = self.regs.get("TZCBCFLG");
        const ost = self.regs.get("TZOSTFLG");
        var flg = self.regs.get("TZFLG") & tz_int;
        if (cbc != 0 or self.force_cbc) flg |= tz_cbc;
        if (ost != 0 or self.force_ost) flg |= tz_ost;
        if (ost & tz_latch_dcaevt != 0) flg |= 0x8;
        if (cbc & tz_latch_dcaevt != 0) flg |= 0x10;
        if (ost & tz_latch_dcbevt != 0) flg |= 0x20;
        if (cbc & tz_latch_dcbevt != 0) flg |= 0x40;
        self.regs.set("TZFLG", flg);
        self.updatePins(bank, t);
    }

    /// Clears latches, then sets again those whose input is still asserted.
    fn clearTrips(self: *Pwm, bank: *Bank, t: u64, cbc: u8, ost: u8) void {
        self.regs.set("TZCBCFLG", self.regs.get("TZCBCFLG") & ~@as(u32, cbc));
        self.regs.set("TZOSTFLG", self.regs.get("TZOSTFLG") & ~@as(u32, ost));
        self.evaluateTrips(bank, t);
    }

    fn writeTripZone(self: *Pwm, bank: *Bank, offset: mmio.Offset, new: u32, t: u64) void {
        switch (offset) {
            Regs.offsetOf("TZCLR") => {
                if (new & tz_int != 0) self.regs.set("TZFLG", self.regs.get("TZFLG") & ~tz_int);
                var cbc: u8 = 0;
                var ost: u8 = 0;
                if (new & tz_cbc != 0) {
                    cbc = 0xFF;
                    self.force_cbc = false;
                }
                if (new & tz_ost != 0) {
                    ost = 0xFF;
                    self.force_ost = false;
                }
                if (new & 0x8 != 0) ost |= tz_latch_dcaevt;
                if (new & 0x10 != 0) cbc |= tz_latch_dcaevt;
                if (new & 0x20 != 0) ost |= tz_latch_dcbevt;
                if (new & 0x40 != 0) cbc |= tz_latch_dcbevt;
                self.clearTrips(bank, t, cbc, ost);
                self.regs.set("TZCLR", 0);
            },
            Regs.offsetOf("TZCBCCLR") => {
                self.clearTrips(bank, t, @truncate(new), 0);
                self.regs.set("TZCBCCLR", 0);
            },
            Regs.offsetOf("TZOSTCLR") => {
                self.clearTrips(bank, t, 0, @truncate(new));
                self.regs.set("TZOSTCLR", 0);
            },
            Regs.offsetOf("TZFRC") => {
                var trips: Trips = .{ .force_cbc = new & tz_cbc != 0, .force_ost = new & tz_ost != 0 };
                if (new & 0x8 != 0) trips.ost |= tz_latch_dcaevt;
                if (new & 0x10 != 0) trips.cbc |= tz_latch_dcaevt;
                if (new & 0x20 != 0) trips.ost |= tz_latch_dcbevt;
                if (new & 0x40 != 0) trips.cbc |= tz_latch_dcbevt;
                self.latch(bank, t, trips);
                self.regs.set("TZFRC", 0);
            },
            // Selections and actions: the trips they request may change.
            else => self.evaluateTrips(bank, t),
        }
    }

    // Event trigger.

    fn eventSelected(select: u32, alternate: bool, ev: Events) bool {
        const first: usize = if (alternate) 2 else 0;
        return switch (select & 7) {
            1 => ev.zero,
            2 => ev.period,
            3 => ev.zero or ev.period,
            4 => ev.up[first],
            5 => ev.down[first],
            6 => ev.up[first + 1],
            7 => ev.down[first + 1],
            else => false,
        };
    }

    /// Prescale period (events per output) of source `source` (0 INT, 1 SOCA,
    /// 2 SOCB), from the 2-bit ETPS field or the 4-bit ETINTPS / ETSOCPS one.
    fn etPeriod(self: *const Pwm, source: usize) u8 {
        const etps = self.regs.get("ETPS");
        if (source == 0) {
            return @intCast(if (etps & etps_intpssel != 0) self.regs.get("ETINTPS") & 0xF else etps & 3);
        }
        const shift4: u5 = if (source == 1) 0 else 8;
        const shift2: u5 = if (source == 1) 8 else 12;
        return @intCast(if (etps & etps_socpssel != 0) (self.regs.get("ETSOCPS") >> shift4) & 0xF else (etps >> shift2) & 3);
    }

    /// Mirrors the event counters into the read-only fields of ETPS, ETINTPS
    /// and ETSOCPS.
    fn refreshEtCounters(self: *Pwm) void {
        var etps = self.regs.get("ETPS") & ~@as(u32, 0xCC0C);
        var intps = self.regs.get("ETINTPS") & ~@as(u32, 0xF0);
        var socps = self.regs.get("ETSOCPS") & ~@as(u32, 0xF0F0);
        const count_int: u32 = self.et_count[0];
        if (etps & etps_intpssel != 0) intps |= count_int << 4 else etps |= (count_int & 3) << 2;
        for ([_]usize{ 1, 2 }) |source| {
            const count: u32 = self.et_count[source];
            const shift: u5 = if (source == 1) 4 else 12;
            if (etps & etps_socpssel != 0) socps |= count << shift else etps |= (count & 3) << (if (source == 1) @as(u5, 10) else 14);
        }
        self.regs.set("ETPS", etps);
        self.regs.set("ETINTPS", intps);
        self.regs.set("ETSOCPS", socps);
    }

    /// An event of source `source` happened: counts it and, every `period`
    /// events, generates the interrupt or SOC pulse.
    fn countEvent(self: *Pwm, bank: *Bank, source: usize, t: u64) void {
        const period = self.etPeriod(source);
        if (period == 0) {
            self.et_count[source] = 0;
            return;
        }
        if (self.et_count[source] < period) self.et_count[source] += 1;
        if (self.et_count[source] != period) return;
        if (source == 0) {
            // No further interrupt until ETFLG.INT is cleared: the counter
            // stays at the period.
            if (self.regs.get("ETFLG") & et_int != 0) return;
        }
        self.et_count[source] = 0;
        self.generate(bank, source, t);
    }

    fn generate(self: *Pwm, bank: *Bank, source: usize, t: u64) void {
        const flag: u32 = switch (source) {
            0 => et_int,
            1 => et_soca,
            else => et_socb,
        };
        self.regs.set("ETFLG", self.regs.get("ETFLG") | flag);
        switch (source) {
            0 => {
                bank.publish(self.signals.int, 1, t);
                if (self.interrupt) |line| line.raise();
            },
            else => {
                self.soc_level[source - 1] = !self.soc_level[source - 1];
                if (bank.adc_router) |router| router.epwmPulse(self.index, source == 2, t);
                bank.publish(if (source == 1) self.signals.soca else self.signals.socb, @intFromBool(self.soc_level[source - 1]), t);
            },
        }
    }

    fn runEventTrigger(self: *Pwm, bank: *Bank, ev: Events, t: u64) void {
        const etsel = self.regs.get("ETSEL");
        if (etsel & etsel_inten != 0 and eventSelected(etsel, etsel & etsel_intselcmp != 0, ev)) self.countEvent(bank, 0, t);
        if (etsel & etsel_socaen != 0 and eventSelected(etsel >> 8, etsel & etsel_socaselcmp != 0, ev)) self.countEvent(bank, 1, t);
        if (etsel & etsel_socben != 0 and eventSelected(etsel >> 12, etsel & etsel_socbselcmp != 0, ev)) self.countEvent(bank, 2, t);
        self.refreshEtCounters();
    }

    // Synchronisation.

    /// Whether the events of this instant make the module pulse SYNCOUT.
    fn drivesSyncOut(self: *const Pwm, model: SyncModel, ev: Events) bool {
        switch (model) {
            .chain => return switch ((self.regs.get("TBCTL") & tbctl_syncosel) >> 4) {
                1 => ev.zero,
                2 => ev.compare[1],
                else => false,
            },
            .select => {
                const en = self.regs.get("SYNCOUTEN");
                return (en & syncouten_zero != 0 and ev.zero) or
                    (en & syncouten_cmpb != 0 and ev.compare[1]) or
                    (en & syncouten_cmpc != 0 and ev.compare[2]) or
                    (en & syncouten_cmpd != 0 and ev.compare[3]);
            },
        }
    }

    /// Phase load: the counter takes TBPHS, counting in the PHSDIR direction
    /// in up-down mode.
    fn loadPhase(self: *Pwm) void {
        self.steps_cache = null;
        self.obs_cache = null;
        const tbctl = self.regs.get("TBCTL");
        self.counter = @intCast(self.regs.get("TBPHS"));
        self.dir = switch (self.mode()) {
            .up => .up,
            .down => .down,
            else => if (tbctl & tbctl_phsdir != 0) .up else .down,
        };
        self.phase = 0;
    }

    /// Processes the events of the instant `t` the counter has just landed on.
    fn landing(self: *Pwm, bank: *Bank, t: u64) void {
        self.steps_cache = null;
        self.obs_cache = null;
        var ev: Events = .{ .zero = self.counter == 0 };
        if (ev.zero and self.regs.get("TBCTL") & tbctl_prdld == 0) self.period_active = @intCast(self.regs.get("TBPRD"));
        ev.period = self.counter == self.period_active;
        self.loadShadows(ev);
        if (ev.zero) {
            self.force_cbc = false;
            self.clearTrips(bank, t, 0xFF, 0);
        }
        for (self.compare_active, 0..) |value, k| {
            if (self.counter != value) continue;
            ev.compare[k] = true;
            if (self.dir == .up) ev.up[k] = true else ev.down[k] = true;
        }
        self.runActionQualifier(ev);
        self.updatePins(bank, t);
        self.runEventTrigger(bank, ev, t);
        if (self.drivesSyncOut(bank.sync_model, ev)) bank.pulseSyncOut(self.index);
        if (bank.cmpss_router) |router| {
            // HRPCTL.PWMSYNCSEL: 0 counter = period, 1 counter = zero.
            const at_zero = self.regs.get("HRPCTL") & hrpctl_pwmsyncsel != 0;
            if (if (at_zero) ev.zero else ev.period) router.syncPeriod(self.index, t);
        }
        if (bank.dac_router) |router| if (router.active()) {
            const at_zero = self.regs.get("HRPCTL") & hrpctl_pwmsyncsel != 0;
            if (if (at_zero) ev.zero else ev.period) router.syncPeriod(self.index, t);
        };
    }

    // CPU writes.

    fn write(self: *Pwm, bank: *Bank, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.steps_cache = null;
        self.obs_cache = null;
        // Register lookups by name in the switch below walk the whole table.
        @setEvalBranchQuota(100_000);
        if (width == .w32) {
            self.write(bank, offset, value & 0xFFFF, .w16);
            self.write(bank, offset + 1, value >> 16, .w16);
            return;
        }
        const t = bank.now;
        const old_tbctl = self.regs.get("TBCTL");
        self.regs.write(offset, value, .w16);
        const new = value;
        switch (offset) {
            Regs.offsetOf("TBCTL") => {
                self.tb_div = tbclkDivider(self.regs.get("TBCTL"));
                if ((old_tbctl ^ new) & (tbctl_ctrmode | tbctl_hspclkdiv | tbctl_clkdiv) != 0) self.phase = 0;
                if (old_tbctl & tbctl_ctrmode == @intFromEnum(CtrMode.freeze) and self.mode() != .freeze) self.startLoad();
                if (new & tbctl_swfsync != 0) {
                    self.regs.set("TBCTL", self.regs.get("TBCTL") & ~tbctl_swfsync);
                    bank.forceSync(self.index);
                }
            },
            Regs.offsetOf("TBCTR") => self.counter = @intCast(new),
            Regs.offsetOf("TBPRD") => if (self.regs.get("TBCTL") & tbctl_prdld != 0) {
                self.period_active = @intCast(new);
            },
            Regs.offsetOf("CMPA") => self.writeCompare(0, new, cmpctl_shdwamode, cmpctl_shdwafull),
            Regs.offsetOf("CMPB") => self.writeCompare(1, new, cmpctl_shdwbmode, cmpctl_shdwbfull),
            Regs.offsetOf("CMPC") => if (self.regs.get("CMPCTL2") & cmpctl2_shdwcmode != 0) {
                self.compare_active[2] = @intCast(new);
            },
            Regs.offsetOf("CMPD") => if (self.regs.get("CMPCTL2") & cmpctl2_shdwdmode != 0) {
                self.compare_active[3] = @intCast(new);
            },
            Regs.offsetOf("AQCTLA") => if (self.regs.get("AQCTL") & aqctl_shdwaqamode == 0) {
                self.aq_active[0] = @intCast(new);
            },
            Regs.offsetOf("AQCTLB") => if (self.regs.get("AQCTL") & aqctl_shdwaqbmode == 0) {
                self.aq_active[1] = @intCast(new);
            },
            Regs.offsetOf("AQSFRC") => {
                if (new & aqsfrc_otsfa != 0) applyAction(&self.aq_level[0], new);
                if (new & aqsfrc_otsfb != 0) applyAction(&self.aq_level[1], new >> 3);
                self.regs.set("AQSFRC", new & ~(aqsfrc_otsfa | aqsfrc_otsfb));
                self.updatePins(bank, t);
            },
            Regs.offsetOf("DBCTL") => self.updatePins(bank, t),
            Regs.offsetOf("DBRED") => if (self.regs.get("DBCTL") & dbctl_shdwredmode == 0) {
                self.db_active[0] = @intCast(new & db_delay_mask);
                self.updatePins(bank, t);
            },
            Regs.offsetOf("DBFED") => if (self.regs.get("DBCTL") & dbctl_shdwfedmode == 0) {
                self.db_active[1] = @intCast(new & db_delay_mask);
                self.updatePins(bank, t);
            },
            Regs.offsetOf("AQCSFRC") => if ((self.regs.get("AQSFRC") >> 6) & 3 == 3) {
                self.force_active = @intCast(new & 0xF);
                self.updatePins(bank, t);
            },
            Regs.offsetOf("ETCLR") => {
                const flags = self.regs.get("ETFLG") & ~new & 0xFFFF;
                if (self.regs.get("ETFLG") & et_int != 0 and flags & et_int == 0) bank.publish(self.signals.int, 0, t);
                self.regs.set("ETFLG", flags);
                self.regs.set("ETCLR", 0);
            },
            Regs.offsetOf("ETFRC") => {
                if (new & et_int != 0) self.generate(bank, 0, t);
                if (new & et_soca != 0) self.generate(bank, 1, t);
                if (new & et_socb != 0) self.generate(bank, 2, t);
                self.regs.set("ETFRC", 0);
            },
            Regs.offsetOf("ETPS"), Regs.offsetOf("ETINTPS"), Regs.offsetOf("ETSOCPS") => self.refreshEtCounters(),
            Regs.offsetOf("TZSEL"),
            Regs.offsetOf("TZSEL2"),
            Regs.offsetOf("TZDCSEL"),
            Regs.offsetOf("TZCTL"),
            Regs.offsetOf("TZCTL2"),
            Regs.offsetOf("TZEINT"),
            Regs.offsetOf("TZCLR"),
            Regs.offsetOf("TZCBCCLR"),
            Regs.offsetOf("TZOSTCLR"),
            Regs.offsetOf("TZFRC"),
            Regs.offsetOf("DCTRIPSEL"),
            Regs.offsetOf("DCAHTRIPSEL"),
            Regs.offsetOf("DCALTRIPSEL"),
            Regs.offsetOf("DCBHTRIPSEL"),
            Regs.offsetOf("DCBLTRIPSEL"),
            => self.writeTripZone(bank, offset, new, t),
            else => {},
        }
    }

    fn writeCompare(self: *Pwm, k: usize, value: u32, immediate_bit: u32, full_bit: u32) void {
        const cmpctl = self.regs.get("CMPCTL");
        if (cmpctl & immediate_bit != 0) {
            self.compare_active[k] = @intCast(value);
        } else {
            self.regs.set("CMPCTL", cmpctl | full_bit);
        }
    }
};

/// A pin an output of a module can be muxed to: GPIO `pin` at mux position
/// `position` (GMUX << 2 | MUX) carries `EPWMx` A (`channel` 0) or B (1) of
/// module `module` (0 for ePWM1).
pub const PinRoute = struct { pin: u8, position: u4, module: u5, channel: u1 };

/// Every ePWM module of the device, advanced together.
pub const Bank = struct {
    pwms: [max_instances]Pwm = @splat(.{}),
    ports: [max_instances]Port = undefined,
    count: u8 = 0,
    sync_model: SyncModel = .select,
    clocks: *const clk.Clocks,
    /// TBCLKSYNC: while 0, no TBCLK runs.
    tbclk_enabled: bool = false,
    /// Time the modules are advanced to, in CPU cycles since reset.
    now: u64 = 0,
    /// Modules that already pulsed SYNCOUT in the current instant, and those
    /// whose counter a phase load just replaced.
    sync_visited: u32 = 0,
    sync_loaded: u32 = 0,
    trace: ?*trace.Bus = null,
    /// GPIO module the module outputs are routed to, with the pins they can
    /// be muxed to.
    pins: ?*gpio.Gpio = null,
    pin_routes: []const PinRoute = &.{},
    /// ADCs the SOCA and SOCB pulses trigger.
    adc_router: ?*const adc.Router = null,
    /// Comparator modules the period or zero pulse (EPWMSYNCPER) goes to.
    cmpss_router: ?*const cmpss.Router = null,
    dac_router: ?*const dac.Bank.Router = null,
    /// Bus cycle count at `anchor_now`: events of earlier times are stamped
    /// relative to it.
    anchor_cycle: u64 = 0,
    anchor_now: u64 = 0,
    /// `outputsTraced`, once the trace selection is known.
    traced: bool = false,
    traced_known: bool = false,
    /// `Bus.generation` `traced` was computed at.
    traced_generation: u32 = 0,
    /// Modules whose period pulse a comparator takes, as of the last
    /// `cyclesToObservable`.
    cmpss_wants: u32 = 0,

    pub fn init(clocks: *const clk.Clocks, sync_model: SyncModel, count: u8) Bank {
        std.debug.assert(count <= max_instances);
        var bank: Bank = .{ .clocks = clocks, .sync_model = sync_model, .count = count };
        for (0..count) |i| {
            bank.pwms[i].index = @intCast(i);
            bank.ports[i] = .{ .bank = undefined, .index = @intCast(i) };
        }
        return bank;
    }

    /// Points the ports at the bank, which must not move afterwards.
    pub fn bind(self: *Bank) void {
        for (self.ports[0..self.count]) |*port| port.bank = self;
    }

    /// Registers the signals of every module on `bus`; `scopes` names the
    /// modules.
    pub fn connect(self: *Bank, gpa: std.mem.Allocator, bus: *trace.Bus, scopes: []const []const u8) !void {
        for (self.pwms[0..self.count], scopes) |*pwm, scope| {
            pwm.signals = .{
                .a = try bus.register(gpa, .{ .scope = scope, .name = "A" }),
                .b = try bus.register(gpa, .{ .scope = scope, .name = "B" }),
                .int = try bus.register(gpa, .{ .scope = scope, .name = "INT" }),
                .soca = try bus.register(gpa, .{ .scope = scope, .name = "SOCA" }),
                .socb = try bus.register(gpa, .{ .scope = scope, .name = "SOCB" }),
            };
        }
        self.trace = bus;
        self.traced_known = false;
    }

    /// Routes the outputs to the pins of `pins` listed in `routes`.
    pub fn routeOutputs(self: *Bank, pins: *gpio.Gpio, routes: []const PinRoute) void {
        self.pins = pins;
        self.pin_routes = routes;
        for (routes) |route| pins.claimPeripheral(route.pin, route.position);
    }

    /// Bus cycle of model time `t`.
    fn cycleOf(self: *const Bank, bus: *const trace.Bus, t: u64) u64 {
        return @max(self.anchor_cycle -| (self.anchor_now -| t), bus.time_base.start_cycle);
    }

    fn publish(self: *Bank, signal: trace.SignalId, value: u64, t: u64) void {
        const bus = self.trace orelse return;
        if (!bus.started) return;
        const cycle = self.cycleOf(bus, t);
        bus.publishAt(signal, value, cycle, bus.time_base.psAt(cycle));
    }

    /// Output `channel` (0 A, 1 B) of module `index` changed to `level` at time
    /// `t`: the pins it is muxed to follow.
    fn routeToPins(self: *Bank, index: usize, channel: usize, level: bool, t: u64) void {
        const pins = self.pins orelse return;
        // Levels follow whether or not anything records the changes.
        const cycle: ?u64 = if (self.trace) |bus| (if (bus.started) self.cycleOf(bus, t) else null) else null;
        for (self.pin_routes) |route| {
            if (route.module == index and route.channel == channel) pins.setPeripheralLevel(route.pin, route.position, level, cycle);
        }
    }

    /// Stamps the events of the next operation relative to the bus cycle
    /// count, taken as the time `now`.
    fn anchor(self: *Bank) void {
        const bus = self.trace orelse return;
        self.anchor_cycle = bus.time_base.cycles.*;
        self.anchor_now = self.now;
    }

    /// TBCLK rate of a module, null when its counter does not run.
    fn rate(self: *const Bank, pwm: *const Pwm) ?Rate {
        if (!self.tbclk_enabled or pwm.mode() == .freeze) return null;
        // EPWMCLK is the PLL output divided by 1 or 2 where the device has
        // the divider (PERCLKDIVSEL.EPWMCLKDIV).
        const epwm_div: u64 = if (self.clocks.regs.get("PERCLKDIVSEL") & 3 != 0) 2 else 1;
        const den = epwm_div * pwm.tb_div;
        return .{ .num = @min(self.clocks.sysclkDivider(), den), .den = den };
    }

    /// Whether anything records the outputs of the modules: trace subscribers
    /// receiving their signals or the pins they are routed to. Edges are then
    /// reported in the order they happen, which catching up later would
    /// change.
    fn outputsTraced(self: *Bank) bool {
        const bus = self.trace orelse return false;
        if (!bus.started) return true;
        if (self.traced_known and self.traced_generation == bus.generation) return self.traced;
        var traced = false;
        for (self.pwms[0..self.count]) |pwm| {
            for ([_]trace.SignalId{ pwm.signals.a, pwm.signals.b, pwm.signals.int, pwm.signals.soca, pwm.signals.socb }) |id| {
                if (bus.isSelected(id)) traced = true;
            }
        }
        if (self.pins) |pins| {
            for (self.pin_routes) |route| {
                if (pins.pinSignal(route.pin)) |id| if (bus.isSelected(id)) {
                    traced = true;
                };
            }
        }
        self.traced = traced;
        self.traced_known = true;
        self.traced_generation = bus.generation;
        return traced;
    }

    /// CPU cycles until a module next has something to do that reaches
    /// beyond the bank (`Pwm.reachesOutside`), `maxInt(u64)` when none does.
    fn cyclesToObservable(self: *Bank) u64 {
        if (self.outputsTraced()) return self.cyclesToEvent();
        const wants: u32 = (if (self.cmpss_router) |router| router.wantedModules() else 0) |
            (if (self.dac_router) |router| router.wantedModules() else 0);
        if (wants != self.cmpss_wants) {
            self.cmpss_wants = wants;
            for (self.pwms[0..self.count]) |*pwm| pwm.obs_cache = null;
        }
        var best: u64 = std.math.maxInt(u64);
        for (self.pwms[0..self.count]) |*pwm| {
            const tbclk = self.rate(pwm) orelse continue;
            best = @min(best, pwm.cyclesForSteps(tbclk, pwm.observableSteps(self)));
        }
        return best;
    }

    /// CPU cycles until a module next has something to do, `maxInt(u64)` when
    /// none does.
    fn cyclesToEvent(self: *Bank) u64 {
        var best: u64 = std.math.maxInt(u64);
        for (self.pwms[0..self.count]) |*pwm| best = @min(best, pwm.cyclesToEvent(self.rate(pwm)));
        return best;
    }

    /// Advances every module to `target` (CPU cycles since reset), processing
    /// the events on the way in time order.
    fn advanceTo(self: *Bank, target: u64) void {
        self.anchor_now = target;
        if (self.trace) |bus| self.anchor_cycle = bus.time_base.cycles.*;
        while (self.now < target) {
            var due: [max_instances]u64 = undefined;
            var best: u64 = std.math.maxInt(u64);
            for (self.pwms[0..self.count], due[0..self.count]) |*pwm, *cycles| {
                cycles.* = pwm.cyclesToEvent(self.rate(pwm));
                best = @min(best, cycles.*);
            }
            const remaining = target - self.now;
            if (best > remaining) {
                for (self.pwms[0..self.count]) |*pwm| pwm.advance(self.rate(pwm), remaining);
                self.now = target;
                return;
            }
            var landed: u32 = 0;
            for (self.pwms[0..self.count], 0..) |*pwm, i| {
                if (due[i] == best) landed |= @as(u32, 1) << @intCast(i);
                pwm.advance(self.rate(pwm), best);
            }
            self.now += best;
            self.sync_visited = 0;
            self.sync_loaded = 0;
            for (self.pwms[0..self.count], 0..) |*pwm, i| {
                const bit = @as(u32, 1) << @intCast(i);
                // A module whose counter was just replaced by a phase load
                // has no events at its old position.
                if (landed & bit == 0) continue;
                // The counter replaced by a phase load has no events at its
                // old position, but a load of zero is a zero event (shadow
                // loads, event trigger). Otherwise a delayed edge may still
                // come due.
                if (self.sync_loaded & bit == 0 or pwm.counter == 0) pwm.landing(self, self.now) else pwm.updatePins(self, self.now);
            }
        }
    }

    /// Module whose SYNCOUT drives the SYNCIN of module `index`.
    fn syncSource(self: *const Bank, index: usize) ?usize {
        switch (self.sync_model) {
            .chain => return if (index > 0) index - 1 else null,
            .select => {
                const selected = self.pwms[index].regs.get("SYNCINSEL") & 0x7F;
                const source: usize = switch (selected) {
                    1...16 => selected - 1,
                    0x1C => 16,
                    0x1D => 17,
                    else => return null,
                };
                return if (source < self.count) source else null;
            },
        }
    }

    /// Module `source` pulses SYNCOUT, once per instant.
    fn pulseSyncOut(self: *Bank, source: usize) void {
        const bit = @as(u32, 1) << @intCast(source);
        if (self.sync_visited & bit != 0) return;
        self.sync_visited |= bit;
        for (0..self.count) |i| {
            if (self.syncSource(i) == source) self.syncIn(i);
        }
    }

    /// Module `index` receives a synchronisation pulse.
    fn syncIn(self: *Bank, index: usize) void {
        const pwm = &self.pwms[index];
        pwm.regs.set("TBSTS", pwm.regs.get("TBSTS") | tbsts_synci);
        if (pwm.regs.get("TBCTL") & tbctl_phsen != 0) {
            pwm.loadPhase();
            self.sync_loaded |= @as(u32, 1) << @intCast(index);
        }
        // SYNCOSEL 0 passes SYNCIN on.
        if (self.sync_model == .chain and pwm.regs.get("TBCTL") & tbctl_syncosel == 0) self.pulseSyncOut(index);
    }

    /// TBCTL.SWFSYNC: a software synchronisation pulse on the SYNCIN of the
    /// module.
    fn forceSync(self: *Bank, index: usize) void {
        self.sync_visited = 0;
        self.sync_loaded = 0;
        self.syncIn(index);
        const pwm = &self.pwms[index];
        if (self.sync_model == .select and pwm.regs.get("SYNCOUTEN") & syncouten_sw != 0) self.pulseSyncOut(index);
    }

    /// Asserts or releases trip zone input TZ`input + 1` of module `index`.
    pub fn setTzInput(self: *Bank, index: usize, input: u3, active: bool) void {
        std.debug.assert(input < 6);
        const pwm = &self.pwms[index];
        const bit = @as(u8, 1) << input;
        pwm.tz_input = if (active) pwm.tz_input | bit else pwm.tz_input & ~bit;
        self.anchor();
        pwm.evaluateTrips(self, self.now);
    }

    /// Asserts or releases digital compare input TRIPIN`input + 1` of module
    /// `index`.
    pub fn setTripIn(self: *Bank, index: usize, input: u4, active: bool) void {
        std.debug.assert(input < 15);
        const pwm = &self.pwms[index];
        const bit = @as(u16, 1) << input;
        pwm.trip_in = if (active) pwm.trip_in | bit else pwm.trip_in & ~bit;
        self.anchor();
        pwm.evaluateTrips(self, self.now);
    }

    /// TBCLKSYNC changed: the modules start counting together.
    fn setTbclkEnabled(self: *Bank, enabled: bool) void {
        if (enabled == self.tbclk_enabled) return;
        self.tbclk_enabled = enabled;
        if (!enabled) return;
        for (self.pwms[0..self.count]) |*pwm| {
            pwm.phase = 0;
            if (pwm.mode() != .freeze) pwm.startLoad();
        }
    }

    fn resetModule(self: *Bank, index: usize) void {
        const pwm = &self.pwms[index];
        const signals = pwm.signals;
        const interrupt = pwm.interrupt;
        const tz_interrupt = pwm.tz_interrupt;
        const tz_input = pwm.tz_input;
        const trip_in = pwm.trip_in;
        const pin = pwm.pin;
        const soc_level = pwm.soc_level;
        const flag = pwm.regs.get("ETFLG") & et_int != 0;
        pwm.* = .{ .index = pwm.index, .signals = signals, .interrupt = interrupt, .tz_interrupt = tz_interrupt, .tz_input = tz_input, .trip_in = trip_in, .pin = pin, .soc_level = soc_level };
        self.anchor();
        pwm.updatePins(self, self.now);
        if (flag) self.publish(signals.int, 0, self.now);
    }
};

/// Register frame of one module, as the device attached to memory.
pub const Port = struct {
    bank: *Bank,
    index: u8,
    /// CPU cycles since reset this port was advanced to.
    synced: u64 = 0,

    pub fn read(self: *Port, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.bank.pwms[self.index].read(offset, width);
    }

    /// The counter is computed from elapsed time; flags and registers only
    /// change at events.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        return offset == Regs.offsetOf("TBCTR") or offset == Regs.offsetOf("TBSTS");
    }

    pub fn write(self: *Port, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.bank.anchor();
        self.bank.pwms[self.index].write(self.bank, offset, value, width);
    }

    /// Modules are advanced together: memory ticks the port of the first
    /// module only (`Memory.setOwner`), which carries them all.
    pub fn tick(self: *Port, cycles: u64) void {
        self.synced += cycles;
        if (self.synced > self.bank.now) self.bank.advanceTo(self.synced);
    }

    pub fn cyclesUntilChange(self: *const Port) u64 {
        const until = self.bank.cyclesToEvent();
        if (until == std.math.maxInt(u64)) return until;
        return self.bank.now + until - self.synced;
    }

    /// Cycles until the next change reaching beyond the modules (see
    /// `Pwm.reachesOutside`): the memory leaves the bank behind until then.
    pub fn cyclesUntilObservable(self: *const Port) u64 {
        const until = @constCast(self.bank).cyclesToObservable();
        if (until == std.math.maxInt(u64)) return until;
        return self.bank.now + until - self.synced;
    }

    pub fn reset(self: *Port, kind: mmio.ResetKind) void {
        _ = kind;
        self.synced = 0;
        self.bank.now = 0;
        self.bank.resetModule(self.index);
    }
};

/// PCLKCR0, holding TBCLKSYNC. Its other bits (peripheral clock enables) are
/// plain storage.
pub const ClockGate = struct {
    regs: GateRegs = .init,
    bank: *Bank,

    pub const GateRegs = mmio.RegisterFile(&.{
        .{ .name = "PCLKCR0", .offset = 0x0, .width = .w32 },
    });
    pub const tbclksync: u32 = 0x40000;

    pub fn read(self: *ClockGate, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    pub fn write(self: *ClockGate, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.regs.write(offset, value, width);
        self.bank.setTbclkEnabled(self.regs.get("PCLKCR0") & tbclksync != 0);
    }

    pub fn reset(self: *ClockGate, kind: mmio.ResetKind) void {
        _ = kind;
        self.regs = .init;
        self.bank.setTbclkEnabled(false);
    }
};

// Tests

const testing = std.testing;
const TimeBase = @import("timebase.zig").TimeBase;

/// Bank of `count` modules at 1 TBCLK per SYSCLK cycle with TBCLK running,
/// and a bus with a ring recording every signal.
const Fixture = struct {
    clocks: clk.Clocks,
    bank: Bank,
    cycles: u64 = 0,
    time: TimeBase,
    bus: trace.Bus,
    ring: trace.Ring,
    buffer: [64]trace.Event = undefined,
    scopes: [3][]const u8,
    pins: gpio.Gpio = .{},
    taps: pin_tap.Dispatcher = .{},
    /// Buffered DACs taking the period pulses of the modules (DACA only).
    dacs: dac.Bank = undefined,
    dac_router: dac.Bank.Router = undefined,

    /// Module 1 output A is muxed to GPIO0 at position 1.
    const routes = [_]PinRoute{.{ .pin = 0, .position = 1, .module = 0, .channel = 0 }};

    fn setUp(self: *Fixture, count: u8, sync_model: SyncModel) !void {
        try self.setUpWith(count, sync_model, true, null);
    }

    /// `setUp` with the recording ring subscribed or not, and `tap` listening
    /// to GPIO0.
    fn setUpWith(self: *Fixture, count: u8, sync_model: SyncModel, record: bool, tap: ?pin_tap.Tap) !void {
        self.taps = .{};
        self.clocks = .init(.f28004x);
        self.scopes = .{ "epwm1", "epwm2", "epwm3" };
        self.cycles = 0;
        self.clocks.regs.set("SYSCLKDIVSEL", 0);
        self.bank = .init(&self.clocks, sync_model, count);
        self.bank.bind();
        self.time = .init(&self.cycles, 100_000_000);
        self.bus = .init(&self.time);
        self.ring = .init(&self.buffer);
        try self.bank.connect(testing.allocator, &self.bus, self.scopes[0..count]);
        self.dacs.init(&self.clocks, .{ .syncsel_mask = 0xF0, .vdac_pin = null }, &.{.{ .name = "DACA", .index = 0 }});
        try self.dacs.connect(testing.allocator, &self.bus);
        self.dac_router = .{ .bank = &self.dacs };
        self.bank.dac_router = &self.dac_router;
        self.pins = .{};
        try self.pins.connect(testing.allocator, &self.bus);
        self.bank.routeOutputs(&self.pins, &routes);
        if (record) try self.bus.subscribe(testing.allocator, .{ .ring = &self.ring });
        if (tap) |listener| {
            try self.taps.add(testing.allocator, "gpio", "GPIO0", listener);
            try self.taps.connect(testing.allocator, &self.bus);
        }
        try self.bus.begin(testing.allocator);
        self.bank.setTbclkEnabled(true);
    }

    fn tearDown(self: *Fixture) void {
        self.taps.deinit(testing.allocator);
        self.taps.entries.deinit(testing.allocator);
        self.bus.deinit(testing.allocator);
    }

    fn port(self: *Fixture, index: usize) *Port {
        return &self.bank.ports[index];
    }

    fn poke(self: *Fixture, index: usize, comptime name: []const u8, value: u32) void {
        self.port(index).write(Regs.offsetOf(name), value, .w16);
    }

    /// Runs every port `cycles` further, as `Memory` does.
    fn run(self: *Fixture, cycles: u64) void {
        self.cycles += cycles;
        for (self.bank.ports[0..self.bank.count]) |*module| module.tick(cycles);
        self.dacs.tick(cycles);
    }

    fn signal(self: *Fixture, index: usize, offset: usize) trace.SignalId {
        return self.bank.pwms[index].signals.a + @as(trace.SignalId, @intCast(offset));
    }
};

const a_signal = 0;

/// Cycle and value of the events of `signal` recorded so far.
fn edgesOf(f: *Fixture, signal: trace.SignalId, out: *[16][2]u64) usize {
    var n: usize = 0;
    for (f.ring.readable()) |event| {
        if (event.signal != signal) continue;
        out[n] = .{ event.cycle, event.value };
        n += 1;
    }
    return n;
}

test "up counting: ZRO sets, CAU clears, period is PRD + 1 cycles" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    f.poke(0, "TBPRD", 9);
    f.poke(0, "CMPCTL", cmpctl_shdwamode | cmpctl_shdwbmode);
    f.poke(0, "CMPA", 3);
    f.poke(0, "AQCTLA", 0x2 | 0x1 << 4); // ZRO: set, CAU: clear
    f.poke(0, "TBCTL", 0); // up, running
    f.run(25);
    var edges: [16][2]u64 = undefined;
    const n = edgesOf(&f, f.signal(0, a_signal), &edges);
    try testing.expectEqual(4, n);
    try testing.expectEqual([2]u64{ 10, 1 }, edges[0]);
    try testing.expectEqual([2]u64{ 13, 0 }, edges[1]);
    try testing.expectEqual([2]u64{ 20, 1 }, edges[2]);
    try testing.expectEqual([2]u64{ 23, 0 }, edges[3]);
}

test "up-down counting: CAU sets, CAD clears, period is 2 PRD cycles" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    f.poke(0, "TBPRD", 4);
    f.poke(0, "CMPCTL", cmpctl_shdwamode);
    f.poke(0, "CMPA", 2);
    f.poke(0, "AQCTLA", 0x2 << 4 | 0x1 << 6); // CAU: set, CAD: clear
    f.poke(0, "TBCTL", 2);
    f.run(16);
    var edges: [16][2]u64 = undefined;
    const n = edgesOf(&f, f.signal(0, a_signal), &edges);
    try testing.expectEqual(4, n);
    try testing.expectEqual([2]u64{ 2, 1 }, edges[0]);
    try testing.expectEqual([2]u64{ 6, 0 }, edges[1]);
    try testing.expectEqual([2]u64{ 10, 1 }, edges[2]);
    try testing.expectEqual([2]u64{ 14, 0 }, edges[3]);
}

test "down counting: counter reloads PRD after zero" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    f.poke(0, "TBPRD", 4);
    f.poke(0, "CMPCTL", cmpctl_shdwamode);
    f.poke(0, "CMPA", 2);
    f.poke(0, "AQCTLA", 0x1 << 6 | 0x2 << 0); // CAD: clear, ZRO: set
    f.poke(0, "TBCTL", 1);
    f.run(12);
    var edges: [16][2]u64 = undefined;
    const n = edgesOf(&f, f.signal(0, a_signal), &edges);
    // Counter 0, then 4 (cycle 1), 3, 2 (CAD), 1, 0 (cycle 5, set), 4, 3, 2
    // (cycle 8, clear), 1, 0 (cycle 10, set).
    try testing.expectEqual(3, n);
    try testing.expectEqual([2]u64{ 5, 1 }, edges[0]);
    try testing.expectEqual([2]u64{ 8, 0 }, edges[1]);
    try testing.expectEqual([2]u64{ 10, 1 }, edges[2]);
}

test "CMPA shadow: a write mid-period takes effect at the next zero" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    f.poke(0, "TBPRD", 9);
    f.poke(0, "CMPA", 3);
    f.poke(0, "AQCTLA", 0x2 | 0x1 << 4);
    f.poke(0, "TBCTL", 0);
    f.run(12);
    f.poke(0, "CMPA", 6);
    f.run(16);
    var edges: [16][2]u64 = undefined;
    const n = edgesOf(&f, f.signal(0, a_signal), &edges);
    try testing.expectEqual(4, n);
    try testing.expectEqual([2]u64{ 10, 1 }, edges[0]);
    try testing.expectEqual([2]u64{ 13, 0 }, edges[1]);
    try testing.expectEqual([2]u64{ 20, 1 }, edges[2]);
    try testing.expectEqual([2]u64{ 26, 0 }, edges[3]);
}

test "TBCLK prescaler divides the counter rate" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    // CLKDIV /2 (field 1), HSPCLKDIV /1 (field 0): 2 cycles per count.
    f.poke(0, "TBPRD", 4);
    f.poke(0, "AQCTLA", 0x2);
    f.poke(0, "TBCTL", 1 << 10);
    f.run(20);
    var edges: [16][2]u64 = undefined;
    const n = edgesOf(&f, f.signal(0, a_signal), &edges);
    try testing.expectEqual(1, n);
    try testing.expectEqual([2]u64{ 10, 1 }, edges[0]);
}

test "counter is frozen until TBCLKSYNC, and reads follow the counter" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    f.bank.setTbclkEnabled(false);
    f.poke(0, "TBPRD", 99);
    f.poke(0, "TBCTL", 0);
    f.run(50);
    try testing.expectEqual(0, f.port(0).read(Regs.offsetOf("TBCTR"), .w16));
    f.bank.setTbclkEnabled(true);
    f.run(30);
    try testing.expectEqual(30, f.port(0).read(Regs.offsetOf("TBCTR"), .w16));
    try testing.expectEqual(tbsts_ctrdir, f.port(0).read(Regs.offsetOf("TBSTS"), .w16));
}

test "event trigger: INT every second zero, flag blocks until cleared" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    f.poke(0, "TBPRD", 9);
    f.poke(0, "ETSEL", etsel_inten | 1); // zero
    f.poke(0, "ETPS", 2); // every second event
    f.poke(0, "TBCTL", 0);
    f.run(45);
    var edges: [16][2]u64 = undefined;
    var n = edgesOf(&f, f.signal(0, 2), &edges);
    try testing.expectEqual(1, n);
    // Zeros at 10, 20 (second: interrupt), 30, 40: blocked while ETFLG.INT is set.
    try testing.expectEqual([2]u64{ 20, 1 }, edges[0]);
    try testing.expectEqual(et_int, f.port(0).read(Regs.offsetOf("ETFLG"), .w16));
    f.poke(0, "ETCLR", et_int);
    try testing.expectEqual(0, f.port(0).read(Regs.offsetOf("ETFLG"), .w16));
    n = edgesOf(&f, f.signal(0, 2), &edges);
    try testing.expectEqual(2, n);
    try testing.expectEqual(0, edges[1][1]);
}

test "SOCA every second period (up-down, CTR=PRD): toggling pulses" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    f.poke(0, "TBPRD", 4);
    f.poke(0, "ETSEL", etsel_socaen | 2 << 8); // period
    f.poke(0, "ETPS", 2 << 8);
    f.poke(0, "TBCTL", 2);
    f.run(40);
    var edges: [16][2]u64 = undefined;
    const n = edgesOf(&f, f.signal(0, 3), &edges);
    // PRD reached at 4, 12, 20, 28, 36: pulses on the 2nd, 4th.
    try testing.expectEqual(2, n);
    try testing.expectEqual(12, edges[0][0]);
    try testing.expectEqual(28, edges[1][0]);
}

test "sync chain: phase-shifted slave loads TBPHS when the master reaches zero" {
    var f: Fixture = undefined;
    try f.setUp(2, .chain);
    defer f.tearDown();
    f.poke(0, "TBPRD", 4);
    f.poke(0, "TBCTL", 2 | 1 << 4); // up-down, SYNCOUT on zero
    f.poke(1, "TBPRD", 4);
    f.poke(1, "TBPHS", 2);
    f.poke(1, "TBCTL", 2 | tbctl_phsen | tbctl_phsdir | 1 << 4);
    f.run(8); // master back at zero
    try testing.expectEqual(0, f.port(0).read(Regs.offsetOf("TBCTR"), .w16));
    try testing.expectEqual(2, f.port(1).read(Regs.offsetOf("TBCTR"), .w16));
    f.run(1);
    try testing.expectEqual(1, f.port(0).read(Regs.offsetOf("TBCTR"), .w16));
    try testing.expectEqual(3, f.port(1).read(Regs.offsetOf("TBCTR"), .w16));
}

test "sync select: SYNCINSEL picks the source module" {
    var f: Fixture = undefined;
    try f.setUp(3, .select);
    defer f.tearDown();
    f.poke(0, "TBPRD", 9);
    f.poke(0, "SYNCOUTEN", syncouten_zero);
    f.poke(0, "TBCTL", 0);
    // The third module follows the first (SYNCINSEL 1), the second none.
    f.poke(2, "TBPRD", 9);
    f.poke(2, "TBPHS", 5);
    f.poke(2, "SYNCINSEL", 1);
    f.poke(2, "TBCTL", tbctl_phsen);
    f.poke(1, "TBPRD", 9);
    f.poke(1, "TBPHS", 5);
    f.poke(1, "TBCTL", tbctl_phsen);
    f.run(10);
    try testing.expectEqual(5, f.port(2).read(Regs.offsetOf("TBCTR"), .w16));
    try testing.expectEqual(0, f.port(1).read(Regs.offsetOf("TBCTR"), .w16));
}

test "sync slaves with zero phase load their shadow registers at zero" {
    var f: Fixture = undefined;
    try f.setUp(3, .select);
    defer f.tearDown();
    for (0..3) |i| {
        f.poke(i, "TBPRD", 4);
        f.poke(i, "CMPB", 2);
        f.poke(i, "ETSEL", etsel_socaen | 6 << 8 | etsel_socben | 7 << 12);
        f.poke(i, "ETPS", 1 << 8 | 1 << 12);
    }
    f.poke(0, "SYNCOUTEN", syncouten_zero);
    f.poke(0, "TBCTL", 2);
    for (1..3) |i| {
        f.poke(i, "SYNCINSEL", 1);
        f.poke(i, "TBCTL", 2 | tbctl_phsen);
    }
    f.run(20);
    // New CMPB through the shadow, active at the next zero.
    for (0..3) |i| f.poke(i, "CMPB", 3);
    f.run(20);
    for (0..3) |i| {
        var edges: [16][2]u64 = undefined;
        const n = edgesOf(&f, f.signal(i, 3), &edges);
        try testing.expect(n >= 1);
        // Period 8 cycles, CMPB = 3 matched on the way up 3 cycles after each zero.
        try testing.expectEqual(35, edges[n - 1][0]);
        try testing.expectEqual(et_soca | et_socb, f.port(i).read(Regs.offsetOf("ETFLG"), .w16));
    }
}

test "sync slaves keep SOC pulses and ETFLG (up and up-down, zero and shifted phase)" {
    for ([_]u32{ 0, 2 }) |ctr_mode| {
        for ([_]u32{ 0, 2 }) |phase| {
            var f: Fixture = undefined;
            try f.setUp(3, .select);
            defer f.tearDown();
            for (0..3) |i| {
                f.poke(i, "TBPRD", 5);
                f.poke(i, "CMPB", 2);
                f.poke(i, "ETSEL", etsel_socaen | (if (ctr_mode == 0) @as(u32, 2) else 6) << 8 | etsel_socben | 1 << 12);
                f.poke(i, "ETPS", 1 << 8 | 1 << 12);
            }
            f.poke(0, "SYNCOUTEN", syncouten_zero);
            f.poke(0, "TBCTL", ctr_mode);
            for (1..3) |i| {
                f.poke(i, "SYNCINSEL", 1);
                f.poke(i, "TBPHS", phase);
                f.poke(i, "TBCTL", ctr_mode | tbctl_phsen);
            }
            f.run(60);
            for (0..3) |i| {
                var edges: [16][2]u64 = undefined;
                try testing.expect(edgesOf(&f, f.signal(i, 3), &edges) >= 3);
                try testing.expect(edgesOf(&f, f.signal(i, 4), &edges) >= 3);
                try testing.expectEqual(et_soca | et_socb, f.port(i).read(Regs.offsetOf("ETFLG"), .w16));
            }
        }
    }
}

test "idle bank reports no change; running bank reports the next event" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    try testing.expectEqual(std.math.maxInt(u64), f.port(0).cyclesUntilChange());
    f.poke(0, "TBPRD", 99);
    f.poke(0, "TBCTL", 0);
    // The counter next lands on PRD.
    try testing.expectEqual(99, f.port(0).cyclesUntilChange());
    f.run(40);
    try testing.expectEqual(59, f.port(0).cyclesUntilChange());
}

test "software forcing overrides the action qualifier until released" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    f.poke(0, "TBPRD", 9);
    f.poke(0, "TBCTL", 0);
    f.poke(0, "AQSFRC", 3 << 6); // AQCSFRC loads at once
    f.poke(0, "AQCSFRC", 2); // force A high
    try testing.expect(f.bank.pwms[0].pin[0]);
    f.poke(0, "AQCSFRC", 0);
    try testing.expect(!f.bank.pwms[0].pin[0]);
}

test "software OST force drives the outputs to the TZ state until cleared" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    f.poke(0, "TBPRD", 9);
    f.poke(0, "AQCTLA", 0x2); // ZRO: set
    f.poke(0, "TZCTL", 0x2 | 0x1 << 2); // A low, B high
    f.poke(0, "TBCTL", 0);
    f.run(12);
    try testing.expect(f.bank.pwms[0].pin[0]);
    f.poke(0, "TZFRC", tz_ost);
    try testing.expect(!f.bank.pwms[0].pin[0]);
    try testing.expect(f.bank.pwms[0].pin[1]);
    try testing.expectEqual(tz_ost, f.port(0).read(Regs.offsetOf("TZFLG"), .w16));
    f.run(30); // zeros pass: OST holds
    try testing.expect(!f.bank.pwms[0].pin[0]);
    f.poke(0, "TZCLR", tz_ost);
    f.run(10);
    try testing.expect(f.bank.pwms[0].pin[0]);
    try testing.expect(!f.bank.pwms[0].pin[1]);
    try testing.expectEqual(0, f.port(0).read(Regs.offsetOf("TZFLG"), .w16));
}

test "CBC trip clears at the next zero once the input is released" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    f.poke(0, "TBPRD", 9);
    f.poke(0, "AQCTLA", 0x2);
    f.poke(0, "TZCTL", 0x2);
    f.poke(0, "TZSEL", 0x1); // CBC1
    f.poke(0, "TBCTL", 0);
    f.run(12);
    f.bank.setTzInput(0, 0, true);
    try testing.expect(!f.bank.pwms[0].pin[0]);
    try testing.expectEqual(0x1, f.port(0).read(Regs.offsetOf("TZCBCFLG"), .w16));
    f.run(8); // zero at 20 with the input still asserted
    try testing.expectEqual(0x1, f.port(0).read(Regs.offsetOf("TZCBCFLG"), .w16));
    f.bank.setTzInput(0, 0, false);
    try testing.expectEqual(0x1, f.port(0).read(Regs.offsetOf("TZCBCFLG"), .w16));
    f.run(10); // zero at 30
    try testing.expectEqual(0, f.port(0).read(Regs.offsetOf("TZCBCFLG"), .w16));
    try testing.expect(f.bank.pwms[0].pin[0]);
}

test "digital compare event DCAEVT1 latches a one-shot trip" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    f.poke(0, "TBPRD", 9);
    f.poke(0, "AQCTLA", 0x2);
    f.poke(0, "TBCTL", 0);
    f.poke(0, "TZCTL", 0x1 << 4); // DCAEVT1: A high
    f.poke(0, "TZSEL", tzsel_dcaevt1);
    f.poke(0, "DCTRIPSEL", 0x2); // DCAH: TRIPIN3
    f.poke(0, "TZDCSEL", 0x2); // DCAEVT1: DCAH high
    f.bank.setTripIn(0, 2, true);
    try testing.expectEqual(0x40, f.port(0).read(Regs.offsetOf("TZOSTFLG"), .w16));
    try testing.expect(f.bank.pwms[0].pin[0]);
    f.bank.setTripIn(0, 2, false);
    try testing.expectEqual(0x40, f.port(0).read(Regs.offsetOf("TZOSTFLG"), .w16));
    f.poke(0, "TZOSTCLR", 0x40);
    try testing.expectEqual(0, f.port(0).read(Regs.offsetOf("TZOSTFLG"), .w16));
}

/// Output A high from ZRO to CAU (CMPA = 3) every 10 cycles, PRD = 9.
fn pulseSetUp(f: *Fixture) void {
    f.poke(0, "TBPRD", 9);
    f.poke(0, "CMPCTL", cmpctl_shdwamode | cmpctl_shdwbmode);
    f.poke(0, "CMPA", 3);
    f.poke(0, "AQCTLA", 0x2 | 0x1 << 4);
}

test "dead band: rising edge delay on A, falling edge delay on the inverted B" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    pulseSetUp(&f);
    f.poke(0, "DBCTL", dbctl_out_mode | 0x8);
    f.poke(0, "DBRED", 2);
    f.poke(0, "DBFED", 3);
    f.poke(0, "TBCTL", 0);
    f.run(25);
    var edges: [16][2]u64 = undefined;
    var n = edgesOf(&f, f.signal(0, a_signal), &edges);
    try testing.expectEqual(4, n);
    try testing.expectEqual([2]u64{ 12, 1 }, edges[0]);
    try testing.expectEqual([2]u64{ 13, 0 }, edges[1]);
    try testing.expectEqual([2]u64{ 22, 1 }, edges[2]);
    try testing.expectEqual([2]u64{ 23, 0 }, edges[3]);
    n = edgesOf(&f, f.signal(0, a_signal + 1), &edges);
    // Inverted: high from the moment the dead band is enabled.
    try testing.expectEqual(4, n);
    try testing.expectEqual([2]u64{ 0, 1 }, edges[0]);
    try testing.expectEqual([2]u64{ 10, 0 }, edges[1]);
    try testing.expectEqual([2]u64{ 16, 1 }, edges[2]);
    try testing.expectEqual([2]u64{ 20, 0 }, edges[3]);
}

test "dead band: a pulse shorter than the delay is swallowed" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    pulseSetUp(&f);
    f.poke(0, "CMPA", 1);
    f.poke(0, "DBCTL", 0x2);
    f.poke(0, "DBRED", 3);
    f.poke(0, "TBCTL", 0);
    f.run(25);
    var edges: [16][2]u64 = undefined;
    try testing.expectEqual(0, edgesOf(&f, f.signal(0, a_signal), &edges));
}

test "dead band: a trip overrides the output, which returns to the dead band level when cleared" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    pulseSetUp(&f);
    f.poke(0, "DBCTL", 0x2);
    f.poke(0, "DBRED", 2);
    f.poke(0, "TBCTL", 0);
    f.run(5);
    f.poke(0, "TZCTL", 1); // TZA: force high
    f.poke(0, "TZFRC", tz_ost);
    f.run(10);
    f.poke(0, "TZCLR", tz_ost);
    var edges: [16][2]u64 = undefined;
    const n = edgesOf(&f, f.signal(0, a_signal), &edges);
    try testing.expectEqual(2, n);
    try testing.expectEqual([2]u64{ 5, 1 }, edges[0]);
    try testing.expectEqual([2]u64{ 15, 0 }, edges[1]);
}

test "idle jumps stop at a pending delayed edge, and skip unobserved compares" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    f.poke(0, "TBPRD", 1000);
    f.poke(0, "CMPCTL", cmpctl_shdwamode | cmpctl_shdwbmode);
    f.poke(0, "CMPA", 500);
    f.poke(0, "AQCTLA", 0x2); // ZRO: set, nothing on CMPA
    f.poke(0, "DBCTL", 0x2);
    f.poke(0, "DBRED", 50);
    f.poke(0, "TBCTL", 0);
    try testing.expectEqual(1000, f.port(0).cyclesUntilChange());
    f.run(1001);
    try testing.expectEqual(50, f.port(0).cyclesUntilChange());
    f.run(50);
    var edges: [16][2]u64 = undefined;
    const n = edgesOf(&f, f.signal(0, a_signal), &edges);
    try testing.expectEqual(1, n);
    try testing.expectEqual([2]u64{ 1051, 1 }, edges[0]);
}

test "output A reaches GPIO0 at the cycle of its edges once the pin is muxed to it" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    pulseSetUp(&f);
    f.pins.write(gpio.ctrl_offset + gpio.ctrl_mux1, 1, .w32);
    f.poke(0, "TBCTL", 0);
    f.run(25);
    var edges: [16][2]u64 = undefined;
    const n = edgesOf(&f, f.pins.pinSignal(0).?, &edges);
    try testing.expectEqual(4, n);
    try testing.expectEqual([2]u64{ 10, 1 }, edges[0]);
    try testing.expectEqual([2]u64{ 13, 0 }, edges[1]);
    try testing.expectEqual([2]u64{ 20, 1 }, edges[2]);
    try testing.expectEqual([2]u64{ 23, 0 }, edges[3]);
    try testing.expectEqual(0, f.pins.read(gpio.data_read_offset, .w32));
}

test "observable events: edges and dead band delays stay inside, interrupts and SOCs reach outside" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    // Nothing records the outputs.
    f.bank.trace = null;
    f.poke(0, "TBPRD", 1000);
    f.poke(0, "CMPCTL", cmpctl_shdwamode | cmpctl_shdwbmode);
    f.poke(0, "CMPA", 500);
    f.poke(0, "AQCTLA", 0x2 | 0x1 << 4 | 0x2 << 2); // ZRO: set, CAU: clear, PRD: set
    f.poke(0, "TBCTL", 0);
    // Edges at the compare match and the period: no observer.
    try testing.expectEqual(500, f.port(0).cyclesUntilChange());
    try testing.expectEqual(std.math.maxInt(u64), f.port(0).cyclesUntilObservable());
    // An interrupt at the period.
    f.poke(0, "ETSEL", etsel_inten | 2);
    f.poke(0, "ETPS", 1);
    try testing.expectEqual(1000, f.port(0).cyclesUntilObservable());
    // On the compare, the zero and period events that load shadows count too.
    f.poke(0, "ETSEL", etsel_inten | 4);
    try testing.expectEqual(500, f.port(0).cyclesUntilObservable());
    f.run(500);
    try testing.expectEqual(500, f.port(0).cyclesUntilObservable());
    // Edges are in the trace again once something records them.
    f.bank.trace = &f.bus;
    f.poke(0, "ETSEL", 0);
    try testing.expectEqual(f.port(0).cyclesUntilChange(), f.port(0).cyclesUntilObservable());
}

/// Pin tap recording the changes it receives.
const EdgeRecorder = struct {
    count: usize = 0,
    cycles: [16]u64 = undefined,
    times_ps: [16]u64 = undefined,
    levels: [16]bool = undefined,

    fn tap(self: *EdgeRecorder) pin_tap.Tap {
        return .{ .ptr = self, .vtable = &.{ .on_change = onChange } };
    }

    fn onChange(ptr: *anyopaque, now: pin_tap.Time, _: [:0]const u8, value: u64) void {
        const self: *EdgeRecorder = @ptrCast(@alignCast(ptr));
        self.cycles[self.count] = now.cycle;
        self.times_ps[self.count] = now.ps;
        self.levels[self.count] = value != 0;
        self.count += 1;
    }
};

test "pin tap: routed, dead-banded edges arrive with the time stamps of the trace" {
    var recorder: EdgeRecorder = .{};
    var f: Fixture = undefined;
    try f.setUpWith(1, .chain, true, recorder.tap());
    defer f.tearDown();
    pulseSetUp(&f);
    f.poke(0, "DBCTL", dbctl_out_mode | 0x8);
    f.poke(0, "DBRED", 2);
    f.poke(0, "DBFED", 3);
    f.pins.write(gpio.ctrl_offset + gpio.ctrl_mux1, 1, .w32);
    f.poke(0, "TBCTL", 0);
    f.run(25);
    f.taps.flush();
    // What a VCD export of the pin receives.
    var expected: usize = 0;
    for (f.ring.readable()) |event| {
        if (event.signal != f.pins.pinSignal(0).?) continue;
        try testing.expectEqual(event.cycle, recorder.cycles[expected]);
        try testing.expectEqual(event.time_ps, recorder.times_ps[expected]);
        try testing.expectEqual(event.value != 0, recorder.levels[expected]);
        expected += 1;
    }
    // The dead band delays the rising edge by 2 cycles and the falling one
    // by 3, on top of the compare events at cycles 10 and 13 of each period.
    try testing.expectEqual(4, expected);
    try testing.expectEqual(4, recorder.count);
    try testing.expectEqualSlices(u64, &.{ 12, 13, 22, 23 }, recorder.cycles[0..4]);
    try testing.expectEqualSlices(bool, &.{ true, false, true, false }, recorder.levels[0..4]);
    // 10 ns per cycle, in picoseconds.
    try testing.expectEqual(120_000, recorder.times_ps[0]);
}

test "pin tap: a tapped pin makes the module events observable, an untapped one does not" {
    var recorder: EdgeRecorder = .{};
    var tapped: Fixture = undefined;
    try tapped.setUpWith(1, .chain, false, recorder.tap());
    defer tapped.tearDown();
    var free: Fixture = undefined;
    try free.setUpWith(1, .chain, false, null);
    defer free.tearDown();
    for ([_]*Fixture{ &tapped, &free }) |f| {
        f.poke(0, "TBPRD", 1000);
        f.poke(0, "CMPCTL", cmpctl_shdwamode | cmpctl_shdwbmode);
        f.poke(0, "CMPA", 500);
        f.poke(0, "AQCTLA", 0x2 | 0x1 << 4 | 0x2 << 2);
        f.poke(0, "TBCTL", 0);
    }
    try testing.expectEqual(500, tapped.port(0).cyclesUntilObservable());
    try testing.expectEqual(std.math.maxInt(u64), free.port(0).cyclesUntilObservable());
}

test "buffered DAC: DACVALA loads at the period event of the selected module, as the pin edge does" {
    var f: Fixture = undefined;
    try f.setUp(1, .chain);
    defer f.tearDown();
    f.poke(0, "TBPRD", 9);
    f.poke(0, "CMPCTL", cmpctl_shdwamode | cmpctl_shdwbmode);
    f.poke(0, "CMPA", 3);
    // Set at the period, clear at the compare match.
    f.poke(0, "AQCTLA", 0x2 << 2 | 0x1 << 4);
    f.poke(0, "TBCTL", 0);
    // Output enabled, reference VREFHI, loaded on EPWM1SYNCPER.
    f.dacs.write(1, 1 | 4, .w16);
    f.dacs.write(4, 1, .w16);
    f.dacs.write(3, 2048, .w16);
    f.run(5);
    try testing.expectEqual(0, f.dacs.read(2, .w16));
    f.run(20);
    try testing.expectEqual(2048, f.dacs.read(2, .w16));
    var out: [16][2]u64 = undefined;
    var n: usize = 0;
    for (f.ring.readable()) |event| {
        if (event.signal != f.dacs.modules[0].signal) continue;
        out[n] = .{ event.cycle, event.value };
        n += 1;
    }
    try testing.expectEqual(1, n);
    var edges: [16][2]u64 = undefined;
    const edge_count = edgesOf(&f, f.signal(0, a_signal), &edges);
    try testing.expect(edge_count >= 1);
    // The first period event is the first rising edge of A.
    try testing.expectEqual(edges[0][0], out[0][0]);
    try testing.expectEqual(1_650_000, out[0][1]);
}

test "buffered DAC: a waited-for period pulse stays inside the bank when nothing records the output" {
    var f: Fixture = undefined;
    try f.setUpWith(1, .chain, false, null);
    defer f.tearDown();
    f.poke(0, "TBPRD", 1000);
    f.poke(0, "AQCTLA", 0x2 << 2);
    f.poke(0, "TBCTL", 0);
    try testing.expectEqual(std.math.maxInt(u64), f.port(0).cyclesUntilObservable());
    f.dacs.write(1, 4, .w16);
    f.dacs.write(4, 1, .w16);
    try testing.expectEqual(std.math.maxInt(u64), f.port(0).cyclesUntilObservable());
}
