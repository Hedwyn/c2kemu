//! ADC modules (ADCA to ADCC): 16 start-of-conversion (SOC) channels sampling
//! analog inputs, with their triggers, arbitration, conversion timing, result
//! registers and the four ADC interrupts (ADCINT1 to ADCINT4) that firmware
//! uses to run control loops synchronously with the PWM.
//!
//! Each module has two register frames: the control frame (`Adc`, attached
//! through `Control`) and the result frame (`Results`), which lies elsewhere in
//! the address space.
//!
//! A SOC is triggered by software (ADCSOCFRC1), an ePWM SOCA/SOCB pulse, a CPU
//! timer interrupt or an ADCINT pulse (ADCINTSOCSEL). A triggered SOC sets its
//! ADCSOCFLG1 bit; when the sample-and-hold unit is free, the arbiter grants it
//! the highest-priority pending SOC (ADCSOCPRIORITYCTL: the first SOCPRIORITY
//! SOCs in order, the others round-robin). The granted SOC samples for
//! ACQPS + 1 SYSCLK cycles, then converts; the sampling of the next SOC
//! overlaps the conversion of the previous one. The input is read at the end of
//! the sampling window and the result registers once the conversion has ended.
//! ADCINTx pulses at the end of conversion of its SOC (late position) or when the
//! conversion starts (early, ADCCTL1.INTPULSEPOS = 0).
//!
//! Events are not stepped: a module only wakes up at the next arbitration, end
//! of sampling or end of conversion, so idle time is skipped. Triggers carry
//! their emulated time, which lets an ePWM raise a SOC at an instant that lies
//! before the one the ADC has been advanced to.
//!
//! Timing is the technical reference manual's, not measured: the conversion
//! takes 10.5 ADCCLK in 12-bit mode (29.5 in 16-bit mode, F28P65x) and a
//! trigger reaches the arbiter `trigger_latency` cycles after the pulse.
//!
//! Not modelled: burst mode, repeaters, post-processing blocks (their registers
//! are plain storage, `ADCEVT` is never raised), differential and 16-bit
//! signalling, the GPIO trigger (ADCEXTSOC) and the ADCCOUNTER. Offset and
//! linearity trim registers are plain storage: the converter is ideal, so trims
//! loaded from TI OTP (erased: all ones) leave results unchanged. A module
//! with ADCPWDNZ clear ignores triggers.
//!
//! Signals under the scope of each instance (`adca`): `INT1` to `INT4` (ADCINTFLG).
//!
//! @date: 17.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const clk = @import("clocks.zig");
const pie = @import("pie.zig");
const trace = @import("trace.zig");
const analog = @import("analog.zig");
const memory = @import("memory.zig");

/// Instance capacity of a `Peripherals`.
pub const max_instances = 3;

/// Device family, which sets the field widths and the 16-bit conversion mode.
pub const Variant = enum { f28004x, f28p65x };

/// SYSCLK cycles from a trigger to its SOC entering arbitration.
pub const trigger_latency: u64 = 2;

pub const soc_count = 16;
pub const int_count = 4;

const ctl1_intpulsepos: u32 = 0x4;
const ctl1_adcpwdnz: u32 = 0x80;
const ctl1_adcbsychn: u32 = 0xF00;
const ctl1_adcbsy: u32 = 0x2000;
const ctl2_prescale: u32 = 0xF;
const ctl2_resolution: u32 = 0x40;
const socpri_priority: u32 = 0x1F;
const socpri_rrpointer: u32 = 0x3E0;
const intsel_enable: u32 = 0x20;
const intsel_cont: u32 = 0x40;

/// Conversion duration in half ADCCLK cycles.
const conversion_half_clocks_12: u64 = 21;
const conversion_half_clocks_16: u64 = 59;

const never = std.math.maxInt(u64);

/// SOC control register of SOC `n`.
const soc_names = blk: {
    var names: [soc_count][]const u8 = undefined;
    for (&names, 0..) |*name, n| name.* = std.fmt.comptimePrint("SOC{d}CTL", .{n});
    break :blk names;
};

fn socRegister(comptime n: usize) mmio.Register {
    return .{ .name = soc_names[n], .offset = 0x10 + 2 * n, .width = .w32 };
}

/// One storage-only register at `offset`.
fn plain(comptime name: []const u8, comptime offset: mmio.Offset, comptime width: mmio.Width) mmio.Register {
    return .{ .name = name, .offset = offset, .width = width };
}

const common_registers = blk: {
    var table: []const mmio.Register = &.{
        .{ .name = "CTL1", .offset = 0x0, .read_only = ctl1_adcbsychn | ctl1_adcbsy },
        plain("CTL2", 0x1, .w16),
        plain("BURSTCTL", 0x2, .w16),
        .{ .name = "INTFLG", .offset = 0x3, .read_only = 0xF },
        .{ .name = "INTFLGCLR", .offset = 0x4, .write_only = 0xF },
        .{ .name = "INTOVF", .offset = 0x5, .read_only = 0xF },
        .{ .name = "INTOVFCLR", .offset = 0x6, .write_only = 0xF },
        plain("INTSEL1N2", 0x7, .w16),
        plain("INTSEL3N4", 0x8, .w16),
        .{ .name = "SOCPRICTL", .offset = 0x9, .reset = socpri_rrpointer, .read_only = socpri_rrpointer },
        plain("INTSOCSEL1", 0xA, .w16),
        plain("INTSOCSEL2", 0xB, .w16),
        .{ .name = "SOCFLG1", .offset = 0xC, .read_only = 0xFFFF },
        .{ .name = "SOCFRC1", .offset = 0xD, .write_only = 0xFFFF },
        .{ .name = "SOCOVF1", .offset = 0xE, .read_only = 0xFFFF },
        .{ .name = "SOCOVFCLR1", .offset = 0xF, .write_only = 0xFFFF },
    };
    for (0..soc_count) |n| table = table ++ [_]mmio.Register{socRegister(n)};
    table = table ++ [_]mmio.Register{
        plain("EVTSTAT", 0x30, .w16),
        plain("EVTCLR", 0x32, .w16),
        plain("EVTSEL", 0x34, .w16),
        plain("EVTINTSEL", 0x36, .w16),
        plain("OSDETECT", 0x38, .w16),
        .{ .name = "COUNTER", .offset = 0x39, .read_only = 0xFFFF },
        plain("REV", 0x3A, .w16),
        plain("OFFTRIM", 0x3B, .w16),
    };
    // Post-processing blocks 1 to 4: configuration, time stamp, offset
    // calibration and reference, trip limits.
    for (0..4) |p| {
        const base = 0x40 + 8 * p;
        table = table ++ [_]mmio.Register{
            plain(std.fmt.comptimePrint("PPB{d}CONFIG", .{p + 1}), base, .w16),
            plain(std.fmt.comptimePrint("PPB{d}STAMP", .{p + 1}), base + 1, .w16),
            plain(std.fmt.comptimePrint("PPB{d}OFFCAL", .{p + 1}), base + 2, .w16),
            plain(std.fmt.comptimePrint("PPB{d}OFFREF", .{p + 1}), base + 3, .w16),
            plain(std.fmt.comptimePrint("PPB{d}TRIPHI", .{p + 1}), base + 4, .w32),
            plain(std.fmt.comptimePrint("PPB{d}TRIPLO", .{p + 1}), base + 6, .w32),
        };
    }
    table = table ++ [_]mmio.Register{
        plain("INTCYCLE", 0x6F, .w16),
        plain("INLTRIM1", 0x70, .w32),
        plain("INLTRIM2", 0x72, .w32),
        plain("INLTRIM3", 0x74, .w32),
    };
    break :blk table;
};

/// Registers of the F28P65x ADC beyond the common ones: further trims, more
/// linearity trims and the safety checker enable.
const p65x_registers = [_]mmio.Register{
    plain("OFFTRIM2", 0x3C, .w16),
    plain("OFFTRIM3", 0x3D, .w16),
    plain("SAFECHECKRESEN", 0x60, .w16),
    plain("INLTRIM4", 0x76, .w32),
    plain("INLTRIM5", 0x78, .w32),
    plain("INLTRIM6", 0x7A, .w32),
};

/// The registers of both families: the F28004x frame has no register at the
/// few offsets only the F28P65x uses, which then read back what is written.
pub const Regs = mmio.RegisterFile(common_registers ++ p65x_registers);

/// Words of the control frame.
pub fn controlWords() mmio.Offset {
    return Regs.len;
}

/// Words of the result frame: the 16 results, then the post-processing block
/// results (storage-only, reading 0).
pub fn resultWords(variant: Variant) mmio.Offset {
    return switch (variant) {
        .f28004x => 0x18,
        .f28p65x => 0x48,
    };
}

/// TRIGSEL value of the SOCA (`b` false) or SOCB pulse of ePWM `module`
/// (0 = ePWM1).
pub fn epwmTrigsel(module: u8, b: bool) u32 {
    const base: u32 = if (module < 12) 5 + 2 * @as(u32, module) else 88 + 2 * (@as(u32, module) - 12);
    return base + @intFromBool(b);
}

pub const Adc = struct {
    regs: Regs = .init,
    variant: Variant,
    /// Position among the ADCs of the device (0 = ADCA), which names its pins.
    index: u8,
    clocks: *const clk.Clocks,
    /// Input voltages, null for mid-scale everywhere.
    analog: ?*const analog.Analog = null,
    /// Stimulus of each channel, found by pin name once per input table
    /// (`channelInput`) instead of on every conversion.
    channel_inputs: [analog.channel_count]?*const analog.Entry = @splat(null),
    /// Input table `channel_inputs` comes from: the board sets the table after
    /// the module is wired, tests replace it between runs.
    channel_inputs_of: []const analog.Entry = &.{},
    /// ADCINT1 to ADCINT4 outputs, null when not wired.
    interrupts: [int_count]?pie.Line = @splat(null),
    trace: ?*trace.Bus = null,
    int_signals: [int_count]trace.SignalId = @splat(0),
    /// Reports triggers from other devices (ePWM, CPU timers) to memory, which
    /// then advances the module in the same device sync.
    sink: ?memory.Sink = null,

    /// Time the module has been advanced to, in CPU cycles since reset.
    now: u64 = 0,
    /// SOCs triggered and waiting for arbitration (ADCSOCFLG1), and when each
    /// may be granted.
    pending: u16 = 0,
    ready_at: [soc_count]u64 = @splat(0),
    /// SOCs granted whose conversion has not ended, with the time of their
    /// sampling instant, interrupt pulse and result.
    converting: u16 = 0,
    sample_at: [soc_count]u64 = @splat(0),
    pulse_at: [soc_count]u64 = @splat(0),
    done_at: [soc_count]u64 = @splat(0),
    /// SOCs whose interrupt pulse is still to come.
    pulse_due: u16 = 0,
    /// When the sample-and-hold unit and the converter are next free.
    sample_free_at: u64 = 0,
    convert_free_at: u64 = 0,
    results: [soc_count]u16 = @splat(0),
    /// SOCs that were triggered while pending (ADCSOCOVF1), and the interrupts
    /// raised while their flag was set (ADCINTOVF).
    soc_overflow: u16 = 0,
    int_overflow: u8 = 0,
    int_flags: u8 = 0,
    /// Round-robin pointer: the last SOC granted by round-robin (31: none).
    rr_pointer: u5 = 31,
    /// CPU timers some SOC takes its trigger from (bit n for timer n).
    timers_wanted: u3 = 0,
    /// SOCs whose channel stops the run where its conversion begins
    /// (`stoppingSocs`), kept up to date with the registers.
    stopping: u16 = 0,
    /// `timers_wanted` and `stopping` are to be found again at the next
    /// write: they only change with the SOC control registers, but out of
    /// reset they are cleared without looking at the registers.
    soc_config_stale: bool = true,
    /// Instant being processed by `advanceTo`.
    horizon: u64 = 0,

    pub fn init(variant: Variant, index: u8, clocks: *const clk.Clocks) Adc {
        return .{ .variant = variant, .index = index, .clocks = clocks };
    }

    /// Registers `INT1` to `INT4` under `scope` on `bus`.
    pub fn connect(self: *Adc, gpa: std.mem.Allocator, bus: *trace.Bus, scope: []const u8) !void {
        const names = [int_count][]const u8{ "INT1", "INT2", "INT3", "INT4" };
        for (&self.int_signals, names, 0..) |*signal, name, i| {
            signal.* = try bus.register(gpa, .{ .scope = scope, .name = name, .initial = (self.int_flags >> @intCast(i)) & 1 });
        }
        self.trace = bus;
    }

    pub fn read(self: *Adc, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    /// Every register changes at the times `cyclesUntilChange` reports.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        _ = offset;
        return false;
    }

    pub fn write(self: *Adc, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.regs.write(offset, value, width);
        const t = self.now;
        if (self.touches("SOCFRC1", offset, width)) {
            const forced: u16 = @intCast(self.regs.get("SOCFRC1"));
            self.regs.set("SOCFRC1", 0);
            for (0..soc_count) |n| {
                if (forced & (@as(u16, 1) << @intCast(n)) != 0) self.trigger(@intCast(n), t);
            }
        }
        if (self.touches("INTFLGCLR", offset, width)) {
            self.int_flags &= ~@as(u8, @intCast(self.regs.get("INTFLGCLR")));
            self.regs.set("INTFLGCLR", 0);
        }
        if (self.touches("INTOVFCLR", offset, width)) {
            self.int_overflow &= ~@as(u8, @intCast(self.regs.get("INTOVFCLR")));
            self.regs.set("INTOVFCLR", 0);
        }
        if (self.touches("SOCOVFCLR1", offset, width)) {
            self.soc_overflow &= ~@as(u16, @intCast(self.regs.get("SOCOVFCLR1")));
            self.regs.set("SOCOVFCLR1", 0);
        }
        if (self.regs.get("CTL1") & ctl1_adcpwdnz == 0) self.abort();
        // Every write goes through here, flag clears from interrupt handlers
        // included: the SOC configuration is only looked at again when the
        // write reaches it.
        const soc_first = Regs.offsetOf(soc_names[0]);
        const soc_end = Regs.offsetOf(soc_names[soc_count - 1]) + 2;
        if (self.soc_config_stale or (offset < soc_end and offset + width.words() > soc_first)) {
            self.soc_config_stale = false;
            self.timers_wanted = self.wantedTimers();
            self.stopping = self.stoppingSocs();
        }
        self.refresh();
    }

    pub fn tick(self: *Adc, cycles: u64) void {
        self.advanceTo(self.now + cycles);
    }

    /// Cycles until the next arbitration, interrupt pulse or result, at least
    /// 1; never when nothing is in progress.
    pub fn cyclesUntilChange(self: *const Adc) u64 {
        const at = self.nextEvent().time;
        if (at == never) return never;
        return @max(at, self.now + 1) - self.now;
    }

    /// Cycles until the next change reaching beyond the module: an interrupt
    /// pulse that some ADCINT selects (flag, PIE request, SOCs it triggers).
    /// Arbitrations, results and the other pulses only change registers the
    /// CPU reads through the module, which then catches up.
    pub fn cyclesUntilObservable(self: *const Adc) u64 {
        var at: u64 = never;
        const observed = self.observedSocs();
        if (observed != 0) at = self.nextObservedPulse(observed);
        // Where a conversion of a stopping pin may begin: the arbitration of
        // a pending SOC (a lower bound, another SOC may win it).
        var stoppers = self.pending & self.stopping;
        while (stoppers != 0) : (stoppers &= stoppers - 1) {
            at = @min(at, @max(self.ready_at[@ctz(stoppers)], self.sample_free_at));
        }
        if (at == never) return never;
        return @max(at, self.now + 1) - self.now;
    }

    /// SOCs whose channel is a pin that stops the run (`analog.Entry.sample_stop`).
    fn stoppingSocs(self: *Adc) u16 {
        const inputs = self.analog orelse return 0;
        var set: u16 = 0;
        for (0..soc_count) |n| {
            const entry = self.channelInput(inputs, self.channel(n)) orelse continue;
            if (entry.sample_stop) set |= @as(u16, 1) << @intCast(n);
        }
        return set;
    }

    /// Stimulus of channel `ch` in `inputs`, null when none. The entries of a
    /// table never change once set: a table at the same address and length
    /// is the one `channel_inputs` was built from.
    fn channelInput(self: *Adc, inputs: *const analog.Analog, ch: u8) ?*const analog.Entry {
        const known = self.channel_inputs_of;
        if (inputs.entries.ptr != known.ptr or inputs.entries.len != known.len) {
            for (&self.channel_inputs, 0..) |*entry, c| entry.* = inputs.channelEntry(self.index, @intCast(c));
            self.channel_inputs_of = inputs.entries;
        }
        return self.channel_inputs[ch];
    }

    /// SOCs whose interrupt pulse some enabled ADCINT selects.
    fn observedSocs(self: *const Adc) u16 {
        var set: u16 = 0;
        inline for (.{ .{ "INTSEL1N2", 0 }, .{ "INTSEL1N2", 8 }, .{ "INTSEL3N4", 0 }, .{ "INTSEL3N4", 8 } }) |spec| {
            const field = self.regs.get(spec[0]) >> spec[1];
            const n = field & 0x1F;
            if (field & intsel_enable != 0 and n < soc_count) set |= @as(u16, 1) << @intCast(n);
        }
        return set;
    }

    /// Time of the next interrupt pulse of one of the `observed` SOCs, never
    /// if none is coming. The pending SOCs are arbitrated ahead on a copy of
    /// the schedule, as `arbitrate` will: until that pulse, only the module's
    /// own events happen (a trigger from outside reschedules the module), and
    /// pulses of the other SOCs raise nothing.
    fn nextObservedPulse(self: *const Adc, observed: u16) u64 {
        var at: u64 = never;
        var socs = self.pulse_due & observed;
        while (socs != 0) : (socs &= socs - 1) at = @min(at, self.pulse_at[@ctz(socs)]);
        var pending = self.pending;
        var rr_pointer = self.rr_pointer;
        var sample_free_at = self.sample_free_at;
        var convert_free_at = self.convert_free_at;
        const late = self.regs.get("CTL1") & ctl1_intpulsepos != 0;
        const conversion = self.conversionCycles();
        while (pending != 0) {
            var first_ready: u64 = never;
            socs = pending;
            while (socs != 0) : (socs &= socs - 1) first_ready = @min(first_ready, self.ready_at[@ctz(socs)]);
            const t = @max(first_ready, sample_free_at);
            // Pulses of later grants come after their arbitration.
            if (t >= at) break;
            const granted = self.grant(self.readyAt(pending, t), rr_pointer);
            rr_pointer = granted.rr_pointer;
            const bit = @as(u16, 1) << granted.soc;
            pending &= ~bit;
            const sample_end = t + self.acquisitionCycles(granted.soc);
            const convert_start = @max(sample_end, convert_free_at);
            sample_free_at = sample_end;
            convert_free_at = convert_start + conversion;
            if (observed & bit != 0) at = @min(at, if (late) convert_free_at else convert_start);
        }
        return at;
    }

    pub fn reset(self: *Adc, kind: mmio.ResetKind) void {
        _ = kind;
        const old_flags = self.int_flags;
        self.* = .{
            .variant = self.variant,
            .index = self.index,
            .clocks = self.clocks,
            .analog = self.analog,
            .interrupts = self.interrupts,
            .trace = self.trace,
            .int_signals = self.int_signals,
            .sink = self.sink,
        };
        self.publishFlags(old_flags, 0);
    }

    /// Whether the CPU access at `offset` covers register `name`.
    fn touches(_: *const Adc, comptime name: []const u8, offset: mmio.Offset, width: mmio.Width) bool {
        const at = Regs.offsetOf(name);
        return offset <= at and at < offset + width.words();
    }

    /// Whether CPU timer `n` pulses are a trigger of some SOC.
    pub fn wantsTimer(self: *const Adc, n: u2) bool {
        return self.timers_wanted & (@as(u3, 1) << n) != 0;
    }

    fn wantedTimers(self: *const Adc) u3 {
        var mask: u3 = 0;
        for (0..soc_count) |n| {
            const source = self.trigsel(n);
            if (source >= 1 and source <= 3) mask |= @as(u3, 1) << @intCast(source - 1);
        }
        return mask;
    }

    fn socCtl(self: *const Adc, n: usize) u32 {
        return switch (n) {
            inline 0...soc_count - 1 => |i| self.regs.get(soc_names[i]),
            else => unreachable,
        };
    }

    fn trigsel(self: *const Adc, n: usize) u32 {
        return (self.socCtl(n) >> 20) & switch (self.variant) {
            .f28004x => @as(u32, 0x1F),
            .f28p65x => 0x7F,
        };
    }

    fn channel(self: *const Adc, n: usize) u8 {
        return @intCast((self.socCtl(n) >> 15) & switch (self.variant) {
            .f28004x => @as(u32, 0xF),
            .f28p65x => 0x1F,
        });
    }

    fn acquisitionCycles(self: *const Adc, n: usize) u64 {
        return @as(u64, self.socCtl(n) & 0x1FF) + 1;
    }

    fn sixteenBit(self: *const Adc) bool {
        return self.variant == .f28p65x and self.regs.get("CTL2") & ctl2_resolution != 0;
    }

    /// Conversion time in SYSCLK cycles. ADCCLK is SYSCLK divided by
    /// PRESCALE / 2 + 1 (PRESCALE odd: half steps).
    fn conversionCycles(self: *const Adc) u64 {
        const half_clocks = if (self.sixteenBit()) conversion_half_clocks_16 else conversion_half_clocks_12;
        const prescale = self.regs.get("CTL2") & ctl2_prescale;
        return std.math.divCeil(u64, half_clocks * (prescale + 2), 4) catch unreachable;
    }

    /// Triggers SOC `n` at time `t`, unless the module is powered down. A SOC
    /// still pending misses the trigger: its overflow flag sets.
    pub fn trigger(self: *Adc, n: u4, t: u64) void {
        if (self.regs.get("CTL1") & ctl1_adcpwdnz == 0) return;
        const bit = @as(u16, 1) << n;
        if (self.pending & bit != 0) {
            self.soc_overflow |= bit;
        } else {
            self.pending |= bit;
            self.ready_at[n] = t + trigger_latency;
        }
        self.refresh();
        if (self.sink) |target| target.pushed();
    }

    /// ePWM `module` raised its SOCA (`b` false) or SOCB pulse at time `t`.
    pub fn epwmPulse(self: *Adc, module: u8, b: bool, t: u64) void {
        const code = epwmTrigsel(module, b);
        for (0..soc_count) |n| {
            if (self.trigsel(n) != code) continue;
            self.catchUpBefore(t);
            self.trigger(@intCast(n), t);
        }
    }

    /// The module was left behind with changes of its own due
    /// (`cyclesUntilObservable`): those before time `t` happen before a
    /// trigger at `t` is registered (a SOC arbitrated by then is not pending
    /// any more).
    fn catchUpBefore(self: *Adc, t: u64) void {
        const target = self.sink orelse return;
        if (self.now >= t) return;
        self.horizon = target.elapsed();
        self.processBefore(t);
    }

    /// CPU timer `timer` (0 to 2) interrupted at time `t`.
    pub fn timerPulse(self: *Adc, timer: u2, t: u64) void {
        for (0..soc_count) |n| {
            if (self.trigsel(n) != @as(u32, timer) + 1) continue;
            self.catchUpBefore(t);
            self.trigger(@intCast(n), t);
        }
    }

    /// Drops every SOC in progress, as powering down does.
    fn abort(self: *Adc) void {
        self.pending = 0;
        self.converting = 0;
        self.pulse_due = 0;
        self.refresh();
    }

    /// In the order they are processed at equal times: a result is latched
    /// before the interrupt it raises, and both before the next arbitration.
    const EventKind = enum { done, pulse, arbitrate };
    const Event = struct { time: u64, kind: EventKind, soc: u4 = 0 };

    fn earlier(candidate: Event, best: Event) bool {
        return candidate.time < best.time or
            (candidate.time == best.time and @intFromEnum(candidate.kind) < @intFromEnum(best.kind));
    }

    /// Earliest thing to happen: a result, an interrupt pulse or an
    /// arbitration.
    /// At equal times, the lowest SOC number.
    fn nextEvent(self: *const Adc) Event {
        var best: Event = .{ .time = never, .kind = .arbitrate };
        if (self.pending != 0) {
            var first_ready: u64 = never;
            var socs = self.pending;
            while (socs != 0) : (socs &= socs - 1) first_ready = @min(first_ready, self.ready_at[@ctz(socs)]);
            best.time = @max(first_ready, self.sample_free_at);
        }
        inline for (.{ .{ "converting", "done_at", EventKind.done }, .{ "pulse_due", "pulse_at", EventKind.pulse } }) |spec| {
            var socs = @field(self, spec[0]);
            while (socs != 0) : (socs &= socs - 1) {
                const n: u4 = @intCast(@ctz(socs));
                const candidate: Event = .{ .time = @field(self, spec[1])[n], .kind = spec[2], .soc = n };
                if (earlier(candidate, best)) best = candidate;
            }
        }
        return best;
    }

    fn advanceTo(self: *Adc, target: u64) void {
        self.horizon = target;
        self.processBefore(target +| 1);
        self.now = @max(self.now, target);
        self.refresh();
    }

    /// Processes the events at times before `bound`, in order.
    fn processBefore(self: *Adc, bound: u64) void {
        while (true) {
            const event = self.nextEvent();
            if (event.time >= bound) break;
            switch (event.kind) {
                .arbitrate => self.arbitrate(event.time),
                .pulse => self.firePulse(event.soc, event.time),
                .done => self.finish(event.soc, event.time),
            }
        }
    }

    /// Grants the sample-and-hold unit at time `t` to the pending SOC that has
    /// priority among those ready.
    fn arbitrate(self: *Adc, t: u64) void {
        const granted = self.grant(self.readyAt(self.pending, t), self.rr_pointer);
        self.rr_pointer = granted.rr_pointer;
        const n = granted.soc;
        const bit = @as(u16, 1) << n;
        self.pending &= ~bit;
        const sample_end = t + self.acquisitionCycles(n);
        // The master of a lockstep run refreshes the pin before the sample is
        // taken: the run returns to it by then.
        if (self.stopping & bit != 0) if (self.sink) |target| target.requestStop(sample_end);
        const convert_start = @max(sample_end, self.convert_free_at);
        const convert_end = convert_start + self.conversionCycles();
        self.sample_free_at = sample_end;
        self.convert_free_at = convert_end;
        self.sample_at[n] = sample_end;
        self.done_at[n] = convert_end;
        self.pulse_at[n] = if (self.regs.get("CTL1") & ctl1_intpulsepos != 0) convert_end else convert_start;
        self.converting |= bit;
        self.pulse_due |= bit;
    }

    /// The SOCs of `pending` that may be granted at time `t`.
    fn readyAt(self: *const Adc, pending: u16, t: u64) u16 {
        var ready: u16 = 0;
        var socs = pending;
        while (socs != 0) : (socs &= socs - 1) {
            const n = @ctz(socs);
            if (self.ready_at[n] <= t) ready |= @as(u16, 1) << @intCast(n);
        }
        return ready;
    }

    const Grant = struct { soc: u4, rr_pointer: u5 };

    /// The SOC of `ready` (not empty) granted the sample-and-hold unit: the
    /// first of the SOCPRIORITY high-priority SOCs, else the others
    /// round-robin from the one after `rr_pointer`, which then points to it.
    fn grant(self: *const Adc, ready: u16, rr_pointer: u5) Grant {
        const priority: usize = @min(self.regs.get("SOCPRICTL") & socpri_priority, soc_count);
        for (0..priority) |n| {
            if (ready & (@as(u16, 1) << @intCast(n)) != 0) return .{ .soc = @intCast(n), .rr_pointer = rr_pointer };
        }
        const start: usize = (@as(usize, rr_pointer) + 1) % soc_count;
        for (0..soc_count) |step| {
            const n = (start + step) % soc_count;
            if (n >= priority and ready & (@as(u16, 1) << @intCast(n)) != 0) return .{ .soc = @intCast(n), .rr_pointer = @intCast(n) };
        }
        unreachable;
    }

    /// The conversion of SOC `n` ended at time `t`: its result is latched.
    fn finish(self: *Adc, n: u4, t: u64) void {
        _ = t;
        const bit = @as(u16, 1) << n;
        self.converting &= ~bit;
        const full: i128 = if (self.sixteenBit()) 65535 else 4095;
        const uv: i128 = if (self.analog) |inputs| blk: {
            const stimulus = self.channelInput(inputs, self.channel(n));
            const sample_ps = self.timePs(self.sample_at[n]);
            if (stimulus) |entry| if (entry.signal) |signal| {
                if (signal.live()) signal.publish(sample_ps, analog.evaluate(entry.source, sample_ps));
            };
            break :blk inputs.entryMicrovolts(stimulus, sample_ps);
        } else analog.idle_uv;
        const code = std.math.clamp(@divFloor(uv * full * 2 + analog.full_scale_uv, 2 * analog.full_scale_uv), 0, full);
        self.results[n] = @intCast(code);
    }

    /// The interrupt pulse of SOC `n` is due at time `t`: ADCINTx that select
    /// it fire.
    fn firePulse(self: *Adc, n: u4, t: u64) void {
        self.pulse_due &= ~(@as(u16, 1) << n);
        inline for (.{ .{ "INTSEL1N2", 0 }, .{ "INTSEL1N2", 8 }, .{ "INTSEL3N4", 0 }, .{ "INTSEL3N4", 8 } }, 0..) |spec, k| {
            const field = self.regs.get(spec[0]) >> spec[1];
            if (field & intsel_enable != 0 and (field & 0x1F) == n) self.raiseInterrupt(k, t);
        }
    }

    fn raiseInterrupt(self: *Adc, k: usize, t: u64) void {
        const bit = @as(u8, 1) << @intCast(k);
        const cont = switch (k) {
            0 => self.regs.get("INTSEL1N2") & intsel_cont != 0,
            1 => self.regs.get("INTSEL1N2") & (intsel_cont << 8) != 0,
            2 => self.regs.get("INTSEL3N4") & intsel_cont != 0,
            else => self.regs.get("INTSEL3N4") & (intsel_cont << 8) != 0,
        };
        if (self.int_flags & bit != 0) {
            self.int_overflow |= bit;
            if (!cont) return;
        }
        self.int_flags |= bit;
        if (self.interrupts[k]) |line| line.raise();
        // ADCINT1 and ADCINT2 can trigger SOCs.
        if (k < 2) {
            for (0..soc_count) |n| {
                const reg = if (n < 8) self.regs.get("INTSOCSEL1") else self.regs.get("INTSOCSEL2");
                if ((reg >> @intCast(2 * (n % 8))) & 3 == k + 1) self.trigger(@intCast(n), t);
            }
        }
    }

    /// Time in picoseconds of CPU cycle `cycle` since reset.
    fn timePs(self: *const Adc, cycle: u64) u64 {
        if (self.trace) |bus| {
            const absolute = bus.time_base.cycles.* -| (self.horizon -| cycle);
            return bus.time_base.psAt(@max(absolute, bus.time_base.start_cycle));
        }
        const hz = self.clocks.sysclk_hz;
        if (hz == 0) return 0;
        return @intCast(@as(u128, cycle) * 1_000_000_000_000 / hz);
    }

    fn publishFlags(self: *Adc, old: u8, new: u8) void {
        const bus = self.trace orelse return;
        for (self.int_signals, 0..) |signal, i| {
            const bit = @as(u8, 1) << @intCast(i);
            if ((old ^ new) & bit != 0) bus.publish(signal, @intFromBool(new & bit != 0));
        }
    }

    /// Copies the module state into the registers that show it, and publishes
    /// flag changes.
    fn refresh(self: *Adc) void {
        const old_flags: u8 = @intCast(self.regs.get("INTFLG"));
        self.regs.set("INTFLG", self.int_flags);
        self.regs.set("INTOVF", self.int_overflow);
        self.regs.set("SOCFLG1", self.pending);
        self.regs.set("SOCOVF1", self.soc_overflow);
        var ctl1 = self.regs.get("CTL1") & ~(ctl1_adcbsy | ctl1_adcbsychn);
        if (self.converting != 0) {
            // The converting SOC that finishes first.
            var channel_of_first: u8 = 0;
            var first: u64 = never;
            for (0..soc_count) |n| {
                if (self.converting & (@as(u16, 1) << @intCast(n)) != 0 and self.done_at[n] < first) {
                    first = self.done_at[n];
                    channel_of_first = self.channel(n);
                }
            }
            ctl1 |= ctl1_adcbsy | (@as(u32, channel_of_first & 0xF) << 8);
        }
        self.regs.set("CTL1", ctl1);
        self.regs.set("SOCPRICTL", (self.regs.get("SOCPRICTL") & ~socpri_rrpointer) | @as(u32, self.rr_pointer) << 5);
        if (old_flags != self.int_flags) self.publishFlags(old_flags, self.int_flags);
    }
};

/// Control frame of an ADC, as the device attached to memory.
pub const Control = struct {
    adc: *Adc,

    pub fn read(self: *Control, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.adc.read(offset, width);
    }

    pub fn readNeedsSync(offset: mmio.Offset) bool {
        return Adc.readNeedsSync(offset);
    }

    pub fn write(self: *Control, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.adc.write(offset, value, width);
    }

    pub fn tick(self: *Control, cycles: u64) void {
        self.adc.tick(cycles);
    }

    pub fn cyclesUntilChange(self: *const Control) u64 {
        return self.adc.cyclesUntilChange();
    }

    pub fn cyclesUntilObservable(self: *const Control) u64 {
        return self.adc.cyclesUntilObservable();
    }

    pub fn reset(self: *Control, kind: mmio.ResetKind) void {
        self.adc.reset(kind);
    }
};

/// Result frame of an ADC: ADCRESULT0 to ADCRESULT15. The module is advanced
/// through its control frame, results change only at the times it reports.
pub const Results = struct {
    adc: *const Adc,

    pub fn read(self: *Results, offset: mmio.Offset, width: mmio.Width) u32 {
        var value: u32 = 0;
        for (0..width.words()) |w| {
            const at = offset + w;
            const word: u32 = if (at < soc_count) self.adc.results[at] else 0;
            value |= word << @intCast(16 * w);
        }
        return value;
    }

    pub fn write(self: *Results, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        _ = .{ self, offset, value, width };
    }
};

/// Sends the trigger sources outside the ADCs to every ADC of the device.
pub const Router = struct {
    adcs: []Adc = &.{},

    pub fn epwmPulse(self: *const Router, module: u8, b: bool, t: u64) void {
        for (self.adcs) |*module_adc| module_adc.epwmPulse(module, b, t);
    }

    pub fn timerPulse(self: *const Router, timer: u2, t: u64) void {
        for (self.adcs) |*module_adc| module_adc.timerPulse(timer, t);
    }

    /// Whether any SOC is triggered by CPU timer `timer`.
    pub fn wantsTimer(self: *const Router, timer: u2) bool {
        for (self.adcs) |*module_adc| if (module_adc.wantsTimer(timer)) return true;
        return false;
    }
};

// Tests

const testing = std.testing;

const Fixture = struct {
    clocks: clk.Clocks,
    adc: Adc,
    inputs: analog.Analog = .{},

    fn init(self: *Fixture, variant: Variant) void {
        self.clocks = .init(.f28004x);
        self.clocks.sysclk_hz = 100_000_000;
        self.adc = .init(variant, 0, &self.clocks);
        self.inputs = .{};
        self.adc.analog = &self.inputs;
    }

    fn poke(self: *Fixture, comptime name: []const u8, value: u32) void {
        self.adc.write(Regs.offsetOf(name), value, .w16);
    }

    fn peek(self: *Fixture, comptime name: []const u8) u32 {
        return self.adc.read(Regs.offsetOf(name), .w16);
    }

    /// Powers up, ADCCLK = SYSCLK / 2, SOC `n` samples channel `chan` for `acqps + 1` cycles.
    fn setUp(self: *Fixture) void {
        self.poke("CTL1", ctl1_adcpwdnz | ctl1_intpulsepos);
        self.poke("CTL2", 2);
    }

    fn setSoc(self: *Fixture, comptime n: usize, chan: u32, acqps: u32, trigsel_value: u32) void {
        self.adc.write(Regs.offsetOf(soc_names[n]), chan << 15 | acqps | trigsel_value << 20, .w32);
    }
};

test "forced SOC: result after S+H and conversion, flag at the end" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.inputs = .{ .entries = &.{.{ .pin = "A3", .source = .{ .constant = 825_000 } }} };
    f.setUp();
    f.setSoc(0, 3, 14, 0);
    f.poke("INTSEL1N2", intsel_enable | 0);
    f.poke("SOCFRC1", 1);
    try testing.expectEqual(1, f.peek("SOCFLG1"));
    // Arbitration at +2, S+H 15 cycles, conversion 10.5 ADCCLK = 21 cycles.
    const total = trigger_latency + 15 + 21;
    try testing.expectEqual(trigger_latency, f.adc.cyclesUntilChange());
    f.adc.tick(total - 1);
    try testing.expectEqual(0, f.peek("INTFLG"));
    f.adc.tick(1);
    try testing.expectEqual(1, f.peek("INTFLG"));
    try testing.expectEqual(0, f.peek("SOCFLG1"));
    // A quarter of the span: 1024 (825 mV of 3.3 V).
    try testing.expectEqual(1024, f.adc.results[0]);
    try testing.expectEqual(never, f.adc.cyclesUntilChange());
}

test "plugin input is queried at the end of the sample window, not at the trigger" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    var driver: analog.RampDriver = .{ .to_uv = 3_300_000, .period_ps = 1_000_000_000, .with_slope = false };
    f.inputs = .{ .entries = &.{.{ .pin = "A3", .source = .{ .plugin = .{ .driver = .of(analog.RampDriver, &driver), .pin = "A3" } } }} };
    f.setUp();
    f.setSoc(0, 3, 14, 0);
    f.poke("SOCFRC1", 1);
    f.adc.tick(1000);
    // Sample window ends trigger_latency + 15 cycles after the start, 10 ns each.
    const sample_ps: u64 = (trigger_latency + 15) * 10_000;
    try testing.expectEqual(sample_ps, driver.last_query_ps);
    const expected_uv: i128 = analog.evaluate(.{ .ramp = .{ .from_uv = 0, .to_uv = 3_300_000, .period_ps = 1_000_000_000 } }, sample_ps);
    const code = @divFloor(expected_uv * 4095 * 2 + analog.full_scale_uv, 2 * analog.full_scale_uv);
    try testing.expectEqual(code, f.adc.results[0]);
}

test "a stimulus that is a function of time is traced at the conversions that sample it" {
    const analog_trace = @import("analog_trace.zig");
    var f: Fixture = undefined;
    f.init(.f28004x);
    var cycles: u64 = 0;
    var time: @import("timebase.zig").TimeBase = .init(&cycles, 100_000_000);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    var registry: analog_trace.Registry = .{};
    defer {
        for (registry.signals.items) |signal| testing.allocator.destroy(signal);
        registry.signals.deinit(testing.allocator);
    }
    const signal = try registry.add(testing.allocator, "A3", "A", 0);
    try registry.connect(testing.allocator, &bus);
    var buffer: [8]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(testing.allocator, .{ .ring = &ring });
    try bus.begin(testing.allocator);
    f.adc.trace = &bus;
    f.inputs = .{ .entries = &.{.{ .pin = "A3", .source = .{ .constant = 825_000 }, .noise_uv = 100, .signal = signal }} };
    f.setUp();
    f.setSoc(0, 3, 14, 0);
    for (0..2) |_| {
        f.poke("SOCFRC1", 1);
        f.adc.tick(1000);
    }
    // The noise-free value, once: the second sample did not change it.
    try testing.expectEqual(1, ring.readable().len);
    try testing.expectEqual(825_000, @as(i64, @bitCast(ring.readable()[0].value)));
}

test "a stopping pin asks the run to return when its conversion begins, others do not" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    var mem = try memory.Memory.init(testing.allocator, &.{});
    defer mem.deinit(testing.allocator);
    f.adc.sink = .{ .mem = &mem, .index = 0 };
    f.inputs = .{ .entries = &.{
        .{ .pin = "A3", .source = .{ .constant = 825_000 }, .sample_stop = true },
        .{ .pin = "A4", .source = .{ .constant = 825_000 } },
    } };
    f.setUp();
    f.setSoc(0, 3, 14, 0);
    f.setSoc(1, 4, 14, 0);
    // Nothing observable for a pin that does not stop (no ADCINT enabled).
    f.poke("SOCFRC1", 2);
    try testing.expectEqual(never, f.adc.cyclesUntilObservable());
    f.adc.tick(100);
    try testing.expect(!mem.run_stop);
    // The stopping pin is observable from the trigger on: the arbitration.
    f.poke("SOCFRC1", 1);
    try testing.expectEqual(trigger_latency, f.adc.cyclesUntilObservable());
    f.adc.tick(trigger_latency - 1);
    try testing.expect(!mem.run_stop);
    f.adc.tick(1);
    try testing.expect(mem.run_stop);
    // The master has until the end of the sample window (S+H of 15 cycles).
    try testing.expectEqual(f.adc.now + 15, mem.run_stop_deadline);
}

test "SOC configuration found again on SOC writes, and on the first write after a reset" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.inputs = .{ .entries = &.{.{ .pin = "A3", .source = .{ .constant = 825_000 }, .sample_stop = true }} };
    f.setUp();
    try testing.expectEqual(0, f.adc.timers_wanted);
    // SOC0 on channel 3 (stopping), triggered by CPU timer 1; SOC1 by timer 0.
    f.setSoc(0, 3, 14, 2);
    f.setSoc(1, 4, 14, 1);
    try testing.expectEqual(0b011, f.adc.timers_wanted);
    try testing.expectEqual(0b1, f.adc.stopping);
    f.poke("INTFLGCLR", 1);
    try testing.expectEqual(0b011, f.adc.timers_wanted);
    try testing.expectEqual(0b1, f.adc.stopping);
    // Cleared by the reset; the next write, whatever the register, looks at
    // the SOCs again (channel 0 for all: not a stopping pin).
    f.adc.reset(.power_on);
    try testing.expectEqual(0, f.adc.timers_wanted);
    f.inputs = .{ .entries = &.{.{ .pin = "A0", .source = .{ .constant = 825_000 }, .sample_stop = true }} };
    f.poke("INTFLGCLR", 1);
    try testing.expectEqual(0, f.adc.timers_wanted);
    try testing.expectEqual(0xFFFF, f.adc.stopping);
}

test "unconnected input converts to mid-scale" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.setUp();
    f.setSoc(5, 7, 10, 0);
    f.poke("SOCFRC1", 1 << 5);
    f.adc.tick(1000);
    try testing.expectEqual(2048, f.adc.results[5]);
}

test "a replaced input table is the one converted" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.inputs = .{ .entries = &.{.{ .pin = "A7", .source = .{ .constant = 0 } }} };
    f.setUp();
    f.setSoc(5, 7, 10, 0);
    f.poke("SOCFRC1", 1 << 5);
    f.adc.tick(1000);
    try testing.expectEqual(0, f.adc.results[5]);
    f.inputs = .{ .entries = &.{.{ .pin = "A3/A7", .source = .{ .constant = analog.full_scale_uv } }} };
    f.poke("SOCFRC1", 1 << 5);
    f.adc.tick(1000);
    try testing.expectEqual(4095, f.adc.results[5]);
}

test "early interrupt pulse comes when conversion starts, before the result" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.poke("CTL1", ctl1_adcpwdnz);
    f.poke("CTL2", 2);
    f.setSoc(0, 0, 14, 0);
    f.poke("INTSEL1N2", intsel_enable);
    f.poke("SOCFRC1", 1);
    f.adc.tick(trigger_latency + 15);
    try testing.expectEqual(1, f.peek("INTFLG"));
    try testing.expectEqual(0, f.adc.results[0]);
    try testing.expectEqual(ctl1_adcbsy, f.peek("CTL1") & ctl1_adcbsy);
    f.adc.tick(21);
    try testing.expectEqual(2048, f.adc.results[0]);
    try testing.expectEqual(0, f.peek("CTL1") & ctl1_adcbsy);
}

test "triggers are ignored while the module is powered down" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.setSoc(0, 0, 14, 0);
    f.poke("SOCFRC1", 1);
    try testing.expectEqual(0, f.peek("SOCFLG1"));
    try testing.expectEqual(never, f.adc.cyclesUntilChange());
}

test "forced SOCs convert in order, sampling overlaps the previous conversion" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.setUp();
    f.setSoc(0, 0, 14, 0);
    f.setSoc(1, 1, 14, 0);
    f.setSoc(2, 2, 14, 0);
    f.poke("INTSEL1N2", intsel_enable | 2);
    f.poke("SOCFRC1", 0b111);
    // SOC0: S+H 2..17, conversion 17..38. SOC1: S+H 17..32, conversion 38..59.
    // SOC2: S+H 32..47, conversion 59..80.
    f.adc.tick(79);
    try testing.expectEqual(0, f.peek("INTFLG"));
    f.adc.tick(1);
    try testing.expectEqual(1, f.peek("INTFLG"));
}

test "priority: high priority SOCs go first, the rest round-robin" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.setUp();
    f.inputs = .{ .entries = &.{
        .{ .pin = "A0", .source = .{ .constant = 0 } },
        .{ .pin = "A1", .source = .{ .constant = 3_300_000 } },
    } };
    f.setSoc(0, 0, 14, 0);
    f.setSoc(1, 1, 14, 0);
    f.setSoc(2, 0, 14, 0);
    f.setSoc(3, 1, 14, 0);
    // SOC0 and SOC1 have priority, then SOC2 and SOC3 in rotation.
    f.poke("SOCPRICTL", 2);
    f.poke("INTSEL1N2", intsel_enable | 3);
    f.poke("SOCFRC1", 0b1111);
    f.adc.tick(1000);
    try testing.expectEqual(0, f.adc.results[0]);
    try testing.expectEqual(4095, f.adc.results[1]);
    try testing.expectEqual(0, f.adc.results[2]);
    try testing.expectEqual(4095, f.adc.results[3]);
    try testing.expectEqual(3, f.adc.rr_pointer);
    // SOC3 ended last: the interrupt follows it.
    try testing.expectEqual(1, f.peek("INTFLG"));
    try testing.expectEqual(3 << 5, f.peek("SOCPRICTL") & socpri_rrpointer);
}

test "flag blocks further interrupts until cleared, overflow set; CONT keeps pulsing" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.setUp();
    f.setSoc(0, 0, 14, 0);
    f.poke("INTSEL1N2", intsel_enable);
    f.poke("SOCFRC1", 1);
    f.adc.tick(100);
    f.poke("SOCFRC1", 1);
    f.adc.tick(100);
    try testing.expectEqual(1, f.peek("INTFLG"));
    try testing.expectEqual(1, f.peek("INTOVF"));
    f.poke("INTFLGCLR", 1);
    f.poke("INTOVFCLR", 1);
    try testing.expectEqual(0, f.peek("INTFLG"));
    try testing.expectEqual(0, f.peek("INTOVF"));
    f.poke("INTSEL1N2", intsel_enable | intsel_cont);
    f.poke("SOCFRC1", 1);
    f.adc.tick(100);
    f.poke("SOCFRC1", 1);
    f.adc.tick(100);
    try testing.expectEqual(1, f.peek("INTFLG"));
    try testing.expectEqual(1, f.peek("INTOVF"));
}

test "a trigger on a pending SOC sets its overflow flag" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.setUp();
    f.setSoc(0, 0, 14, 0);
    f.poke("SOCFRC1", 1);
    f.poke("SOCFRC1", 1);
    try testing.expectEqual(1, f.peek("SOCOVF1"));
    f.poke("SOCOVFCLR1", 1);
    try testing.expectEqual(0, f.peek("SOCOVF1"));
}

test "ePWM trigger source: SOCA of the selected module only" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.setUp();
    f.setSoc(0, 0, 14, epwmTrigsel(2, false));
    f.setSoc(1, 0, 14, epwmTrigsel(2, true));
    f.adc.epwmPulse(1, false, 0);
    try testing.expectEqual(0, f.peek("SOCFLG1"));
    f.adc.epwmPulse(2, false, 0);
    try testing.expectEqual(1, f.peek("SOCFLG1"));
    f.adc.epwmPulse(2, true, 0);
    try testing.expectEqual(3, f.peek("SOCFLG1"));
}

test "a trigger stamped before the module's time converts from that time" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.setUp();
    f.setSoc(0, 0, 14, epwmTrigsel(0, false));
    f.poke("INTSEL1N2", intsel_enable);
    f.adc.tick(1000);
    f.adc.epwmPulse(0, false, 900);
    f.adc.tick(1);
    // 900 + 2 + 15 + 21 = 938, past already.
    try testing.expectEqual(1, f.peek("INTFLG"));
}

test "timer triggers are wanted only for the timers a SOC selects" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.setUp();
    try testing.expect(!f.adc.wantsTimer(0));
    f.setSoc(4, 0, 14, 2);
    try testing.expect(f.adc.wantsTimer(1));
    try testing.expect(!f.adc.wantsTimer(0));
    f.adc.timerPulse(1, 0);
    try testing.expectEqual(1 << 4, f.peek("SOCFLG1"));
}

test "ADCINT1 retriggers its SOCs: a self-sustaining loop advances time" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.setUp();
    f.setSoc(0, 0, 14, 0);
    f.poke("INTSEL1N2", intsel_enable | intsel_cont);
    f.poke("INTSOCSEL1", 1);
    f.poke("SOCFRC1", 1);
    f.adc.tick(1000);
    // One conversion takes 36 cycles from the trigger, plus the latency of each retrigger.
    try testing.expect(f.adc.pending != 0 or f.adc.converting != 0);
    try testing.expect(f.adc.now == 1000);
}

test "result registers: 32-bit reads cover two results, frames are sized per variant" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.adc.results[0] = 0x111;
    f.adc.results[1] = 0x222;
    var port: Results = .{ .adc = &f.adc };
    try testing.expectEqual(0x0222_0111, port.read(0, .w32));
    try testing.expectEqual(0x111, port.read(0, .w16));
    try testing.expectEqual(0x18, resultWords(.f28004x));
    try testing.expect(controlWords() <= 0x80);
}

test "trim registers read back what was written" {
    var f: Fixture = undefined;
    f.init(.f28p65x);
    f.poke("OFFTRIM", 0xFFFF);
    f.poke("OFFTRIM2", 0xFFFF);
    try testing.expectEqual(0xFFFF, f.peek("OFFTRIM"));
    try testing.expectEqual(0xFFFF, f.peek("OFFTRIM2"));
    f.adc.write(Regs.offsetOf("INLTRIM1"), 0xFFFF_FFFF, .w32);
    try testing.expectEqual(0xFFFF_FFFF, f.adc.read(Regs.offsetOf("INLTRIM1"), .w32));
}

test "16-bit mode (F28P65x): longer conversion, 16-bit range" {
    var f: Fixture = undefined;
    f.init(.f28p65x);
    f.poke("CTL1", ctl1_adcpwdnz | ctl1_intpulsepos);
    f.poke("CTL2", 2 | ctl2_resolution);
    f.setSoc(0, 0, 14, 0);
    f.poke("SOCFRC1", 1);
    // 29.5 ADCCLK at SYSCLK / 2: 59 cycles.
    f.adc.tick(trigger_latency + 15 + 58);
    try testing.expectEqual(0, f.adc.results[0]);
    f.adc.tick(1);
    try testing.expectEqual(32768, f.adc.results[0]);
}

test "observable events: only the interrupt pulses an ADCINT selects, SOCs not arbitrated yet included" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.poke("CTL1", ctl1_adcpwdnz);
    f.poke("CTL2", 2);
    f.setSoc(0, 0, 14, 0);
    f.poke("SOCFRC1", 1);
    // No ADCINT selected: arbitration and result stay inside the module.
    try testing.expectEqual(trigger_latency, f.adc.cyclesUntilChange());
    try testing.expectEqual(never, f.adc.cyclesUntilObservable());
    f.poke("INTSEL1N2", intsel_enable);
    try testing.expectEqual(trigger_latency + 15, f.adc.cyclesUntilObservable());
    f.adc.tick(trigger_latency);
    // Pulse when the conversion starts, then the result.
    try testing.expectEqual(15, f.adc.cyclesUntilObservable());
    try testing.expectEqual(15, f.adc.cyclesUntilChange());
    f.adc.tick(15);
    try testing.expectEqual(never, f.adc.cyclesUntilObservable());
    try testing.expectEqual(21, f.adc.cyclesUntilChange());
}

test "observable events: the pulse of a selected SOC granted after others is forecast exactly" {
    var f: Fixture = undefined;
    f.init(.f28004x);
    f.setUp();
    // Conversion: 21 cycles; acquisition: 15 cycles; ADCINT1 at the end of conversion of SOC2 only.
    inline for (0..3) |n| f.setSoc(n, 0, 14, 0);
    f.poke("INTSEL1N2", intsel_enable | 2);
    f.poke("SOCFRC1", 0b111);
    // Round-robin from SOC0: SOC2 is sampled third, converts after SOC0 and SOC1.
    const pulse = trigger_latency + 15 + 21 + 21 + 21;
    try testing.expectEqual(pulse, f.adc.cyclesUntilObservable());
    f.adc.tick(pulse - 1);
    try testing.expectEqual(0, f.peek("INTFLG"));
    try testing.expectEqual(1, f.adc.cyclesUntilObservable());
    f.adc.tick(1);
    try testing.expectEqual(1, f.peek("INTFLG"));
    try testing.expectEqual(never, f.adc.cyclesUntilObservable());
}
