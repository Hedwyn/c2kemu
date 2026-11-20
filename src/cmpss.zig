//! Comparator subsystem (CMPSS1 to CMPSS7 on F28004x) and the ePWM X-BAR that
//! carries its trips to the ePWM digital compare.
//!
//! Firmware uses the comparators as fast overcurrent trips and in start-up
//! self-tests that sweep the DAC until a comparator flips. Each module has a
//! high and a low comparator. The positive input is an analog pin picked by the
//! analog subsystem input mux (`CMPxHPMXSEL`, `CMPxLPMXSEL`); the negative
//! input is the 12-bit reference DAC or, with COMPxSOURCE, a pin (`CMPxHNMXSEL`).
//! The pin voltages come from the board `[analog]` stimuli, the same ones the
//! ADC converts. The high DAC can follow a falling ramp generator that restarts
//! on an ePWM period pulse (EPWMSYNCPER) and stops when the comparator trips.
//!
//! Comparator output goes through a synchroniser (2 SYSCLK), a majority-vote
//! digital filter and a latch. CTRIPH/CTRIPL pick the asynchronous, synchronised,
//! filtered or latched signal. The latch is cleared by software or by EPWMSYNCPER.
//! The ePWM X-BAR ORs the enabled CTRIP sources into TRIP4, 5 and 7 to 12, which
//! feed the digital compare of every ePWM module (TRIPIN4 to TRIPIN12).
//!
//! The model is event driven. A comparator output is recomputed at the next
//! instant it can change: the time a linear stimulus (constant, ramp, table
//! segment) meets the DAC, found by stepping at the closing speed, so idle time
//! is skipped. Noisy pins are sampled every `noise_step` cycles. The filter only
//! samples while its FIFO and output disagree with its input.
//!
//! Simplifications: the DAC reference is VDDA whatever SELREF says, DAC output is
//! `value * 3.3 V / 4096`, hysteresis raises the rising threshold by
//! `COMPHYS * 12` LSB, the latch adds no delay of its own, and the filter output
//! follows its input at sample instants. Not modelled: EPWMBLANK, the
//! EPWMSYNCPER sources other than period and zero (PWMSYNCSELX), COMPLOCK,
//! the clock gate (PCLKCR14), the Output X-BAR, X-BAR sources other than CMPSS,
//! PGA as a comparator input (HP2 reads mid-scale).
//!
//! Signals under the scope of each instance (`cmpss1`): `CTRIPH`, `CTRIPL`.
//!
//! @date: 18.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const clk = @import("clocks.zig");
const trace = @import("trace.zig");
const analog = @import("analog.zig");
const epwm = @import("epwm.zig");
const memory = @import("memory.zig");

/// Instance capacity of a `Bank`.
pub const max_instances = 8;

/// Highest ePWM module the CMPSS can take an EPWMSYNCPER from.
const never = std.math.maxInt(u64);

/// Cycles between samples of a pin with noise.
pub const noise_step: u64 = 16;

/// Cycles added by the synchroniser.
const sync_delay: u64 = 2;

/// Hysteresis of COMPHYS = 1, in LSB of the 12-bit DAC.
const hysteresis_lsb: i64 = 12;

const dac_codes: i64 = 4096;

/// X-BAR trip outputs of the device (TRIP4, TRIP5, TRIP7 to TRIP12).
pub const trip_numbers = [8]u5{ 4, 5, 7, 8, 9, 10, 11, 12 };

/// Analog pins a module can take its inputs from, by mux position: HP0 to HP4
/// (also LP0 to LP4) for the positive inputs, HN0 and HN1 for the negative
/// ones. Null: no ADC pin (PGA output, unconnected).
pub const Inputs = struct {
    positive: [5]?[]const u8,
    negative: [2]?[]const u8,
};

const com_dace: u32 = 0x8000;
const com_hsource: u32 = 0x1;
const com_lsource: u32 = 0x100;
const com_hinv: u32 = 0x2;
const com_linv: u32 = 0x200;
const com_asynchen: u32 = 0x40;
const com_asynclen: u32 = 0x4000;

const clr_hlatch: u32 = 0x2;
const clr_hsyncclren: u32 = 0x4;
const clr_llatch: u32 = 0x200;
const clr_lsyncclren: u32 = 0x400;

const dac_dacsource: u32 = 0x1;
const dac_rampsource: u32 = 0x1E;
const dac_ramploadsel: u32 = 0x40;
const dac_swloadsel: u32 = 0x80;

const fil_filinit: u32 = 0x8000;

const hrpctl_pwmsyncsel: u32 = 0x2;

const high = 0;
const low = 1;

const Regs = mmio.RegisterFile(&.{
    .{ .name = "COMPCTL", .offset = 0x0 },
    .{ .name = "COMPHYSCTL", .offset = 0x1 },
    .{ .name = "COMPSTS", .offset = 0x2, .read_only = 0x303 },
    .{ .name = "COMPSTSCLR", .offset = 0x3 },
    .{ .name = "COMPDACCTL", .offset = 0x4 },
    .{ .name = "DACHVALS", .offset = 0x6 },
    .{ .name = "DACHVALA", .offset = 0x7, .read_only = 0xFFFF },
    .{ .name = "RAMPMAXREFA", .offset = 0x8, .read_only = 0xFFFF },
    .{ .name = "RAMPMAXREFS", .offset = 0xA },
    .{ .name = "RAMPDECVALA", .offset = 0xC, .read_only = 0xFFFF },
    .{ .name = "RAMPDECVALS", .offset = 0xE },
    .{ .name = "RAMPSTS", .offset = 0x10, .read_only = 0xFFFF },
    .{ .name = "DACLVALS", .offset = 0x12 },
    .{ .name = "DACLVALA", .offset = 0x13, .read_only = 0xFFFF },
    .{ .name = "RAMPDLYA", .offset = 0x14, .read_only = 0xFFFF },
    .{ .name = "RAMPDLYS", .offset = 0x15 },
    .{ .name = "CTRIPLFILCTL", .offset = 0x16 },
    .{ .name = "CTRIPLFILCLKCTL", .offset = 0x17 },
    .{ .name = "CTRIPHFILCTL", .offset = 0x18 },
    .{ .name = "CTRIPHFILCLKCTL", .offset = 0x19 },
    .{ .name = "COMPLOCK", .offset = 0x1A },
});

/// Words of a module's register frame.
pub const frame_words: mmio.Offset = 0x20;

/// One comparator with its synchroniser, filter and latch.
const Half = struct {
    /// Comparator state before inversion (the hysteresis memory), and the
    /// output after the enable and the inversion.
    raw: bool = false,
    out: bool = false,
    /// Synchroniser output, and the value and time it takes next.
    sync: bool = false,
    sync_next: bool = false,
    sync_at: u64 = never,
    /// Next time the comparator is looked at.
    check_at: u64 = 0,
    /// Filter FIFO (bit 0 is the newest sample), output and latch.
    fifo: u32 = 0,
    filt: bool = false,
    latch: bool = false,
    /// Next filter sample, and the time the sample clock counts from.
    sample_at: u64 = never,
    epoch: u64 = 0,
    /// CTRIP output as selected.
    trip: bool = false,
};

pub const Cmpss = struct {
    regs: Regs = .init,
    /// Position among the modules (0 = CMPSS1).
    index: u8,
    clocks: *const clk.Clocks,
    bank: *Bank,
    halves: [2]Half = @splat(.{}),
    /// Ramp generator: value at the start, the cycle the countdown starts at,
    /// and whether it runs.
    ramp_base: u16 = 0,
    ramp_start: u64 = 0,
    ramp_running: bool = false,
    /// EPWMSYNCPER received and not processed yet.
    syncper_at: u64 = never,
    trace: ?*trace.Bus = null,
    trip_signals: [2]trace.SignalId = @splat(0),
    /// Time the module has been advanced to, in CPU cycles since reset, and
    /// the instant being processed (for the conversion to picoseconds).
    now: u64 = 0,
    horizon: u64 = 0,

    pub fn read(self: *Cmpss, offset: mmio.Offset, width: mmio.Width) u32 {
        self.refreshRegs(self.now);
        return self.regs.read(offset, width);
    }

    pub fn write(self: *Cmpss, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        const before_ctl = self.regs.get("COMPDACCTL");
        self.regs.write(offset, value, width);
        defer self.bank.refreshRampSources();
        const t = self.now;
        self.horizon = t;
        self.maskRegisters();
        const dac_ctl = self.regs.get("COMPDACCTL");
        if (dac_ctl & dac_dacsource != 0 and before_ctl & dac_dacsource == 0) {
            self.loadRamp();
            self.ramp_base = @intCast(self.regs.get("RAMPMAXREFS"));
            self.ramp_running = false;
        }
        // Shadow to active, on SYSCLK unless an EPWMSYNCPER is waited for.
        if (dac_ctl & dac_swloadsel == 0) {
            if (dac_ctl & dac_dacsource == 0) self.regs.set("DACHVALA", self.regs.get("DACHVALS"));
            self.regs.set("DACLVALA", self.regs.get("DACLVALS"));
        }
        const clear = self.regs.get("COMPSTSCLR");
        if (clear & clr_hlatch != 0) self.clearHalf(high, t);
        if (clear & clr_llatch != 0) self.clearHalf(low, t);
        self.regs.set("COMPSTSCLR", clear & ~(clr_hlatch | clr_llatch));
        inline for (.{ .{ "CTRIPHFILCTL", high }, .{ "CTRIPLFILCTL", low } }) |spec| {
            const control = self.regs.get(spec[0]);
            if (control & fil_filinit != 0) self.initFilter(spec[1], t);
            self.regs.set(spec[0], control & ~fil_filinit);
        }
        for (0..2) |h| {
            self.halves[h].check_at = t;
            self.armFilter(h, t, offset >= 0x16 and offset <= 0x19);
            self.setOut(h, self.comparatorOutput(h), t);
        }
        self.updateTrips(t);
        self.refreshRegs(t);
        self.bank.updateTrips();
    }

    pub fn tick(self: *Cmpss, cycles: u64) void {
        self.advanceTo(self.now + cycles);
    }

    /// Cycles until the next change of an output or status, at least 1; never
    /// when nothing moves.
    pub fn cyclesUntilChange(self: *const Cmpss) u64 {
        const at = self.nextEvent();
        if (at == never) return never;
        return @max(at, self.now + 1) - self.now;
    }

    pub fn reset(self: *Cmpss, kind: mmio.ResetKind) void {
        _ = kind;
        self.* = .{ .index = self.index, .clocks = self.clocks, .bank = self.bank, .trace = self.trace, .trip_signals = self.trip_signals };
        self.publishTrips(.{ false, false });
        self.bank.refreshRampSources();
        self.bank.updateTrips();
    }

    /// Registers `CTRIPH` and `CTRIPL` under `scope` on `bus`.
    pub fn connect(self: *Cmpss, gpa: std.mem.Allocator, bus: *trace.Bus, scope: []const u8) !void {
        for (&self.trip_signals, [2][]const u8{ "CTRIPH", "CTRIPL" }) |*signal, name| {
            signal.* = try bus.register(gpa, .{ .scope = scope, .name = name, .initial = 0 });
        }
        self.trace = bus;
    }

    /// EPWMSYNCPER of ePWM module `module` at time `t`.
    fn syncPeriod(self: *Cmpss, module: usize, t: u64) void {
        if ((self.regs.get("COMPDACCTL") & dac_rampsource) >> 1 != module) return;
        if (self.syncper_at != never) return;
        self.syncper_at = @max(t, self.now);
        if (self.bank.sink) |target| target.pushed();
    }

    /// CTRIPH or CTRIPL level as selected by CTRIPxSEL.
    pub fn tripLevel(self: *const Cmpss, h: usize) bool {
        return self.halves[h].trip;
    }

    // Time.

    fn timePs(self: *const Cmpss, cycle: u64) u64 {
        if (self.trace) |bus| {
            const absolute = bus.time_base.cycles.* -| (self.horizon -| cycle);
            return bus.time_base.psAt(@max(absolute, bus.time_base.start_cycle));
        }
        const hz = self.clocks.sysclk_hz;
        if (hz == 0) return 0;
        return @intCast(@as(u128, cycle) * 1_000_000_000_000 / hz);
    }

    fn nextEvent(self: *const Cmpss) u64 {
        var best = self.syncper_at;
        for (self.halves) |half| best = @min(best, @min(half.check_at, @min(half.sync_at, half.sample_at)));
        return best;
    }

    fn advanceTo(self: *Cmpss, target: u64) void {
        self.horizon = target;
        // Idle: nothing due and no ramp moving, so no state or register
        // changes before the next event.
        if (self.nextEvent() > target and !self.ramp_running and !self.rampActive()) {
            self.now = target;
            return;
        }
        while (true) {
            const t = self.nextEvent();
            if (t > target) break;
            self.step(@max(t, self.now));
        }
        self.now = target;
        self.refreshRegs(target);
        if (self.bank.trips_dirty) self.bank.updateTrips();
    }

    /// Handles everything due at instant `t`.
    fn step(self: *Cmpss, t: u64) void {
        self.now = t;
        if (self.syncper_at <= t) {
            const at = self.syncper_at;
            self.syncper_at = never;
            self.applySyncPeriod(at);
        }
        for (0..2) |h| {
            const half = &self.halves[h];
            if (half.sync_at <= t) {
                half.sync = half.sync_next;
                half.sync_at = never;
                self.armFilter(h, t, false);
            }
            if (half.check_at <= t) self.evaluate(h, t);
            if (half.sample_at <= t) self.sample(h, t);
        }
        self.updateTrips(t);
    }

    // Comparator.

    fn enabled(self: *const Cmpss) bool {
        return self.regs.get("COMPCTL") & com_dace != 0;
    }

    fn analogInputs(self: *const Cmpss) ?*const analog.Analog {
        return self.bank.analog;
    }

    /// Pin the positive input is wired to, null when none.
    fn positivePin(self: *const Cmpss, h: usize) ?[]const u8 {
        const inputs = self.bank.inputsOf(self.index) orelse return null;
        const select = self.bank.mux.positiveSelect(self.index, h);
        return if (select < inputs.positive.len) inputs.positive[select] else null;
    }

    /// Pin the negative input is wired to when it does not come from the DAC.
    fn negativePin(self: *const Cmpss, h: usize) ?[]const u8 {
        const inputs = self.bank.inputsOf(self.index) orelse return null;
        return inputs.negative[self.bank.mux.negativeSelect(self.index, h)];
    }

    fn pinSourced(self: *const Cmpss, h: usize) bool {
        return self.regs.get("COMPCTL") & (if (h == high) com_hsource else com_lsource) != 0;
    }

    fn pinMicrovolts(self: *const Cmpss, name: ?[]const u8, cycle: u64) i64 {
        const pin = name orelse return analog.idle_uv;
        const inputs = self.analogInputs() orelse return analog.idle_uv;
        return inputs.pinMicrovolts(pin, self.timePs(cycle));
    }

    fn rampActive(self: *const Cmpss) bool {
        return self.regs.get("COMPDACCTL") & dac_dacsource != 0;
    }

    /// RAMPSTS at `cycle`.
    fn rampValue(self: *const Cmpss, cycle: u64) u16 {
        if (!self.ramp_running or cycle <= self.ramp_start) return self.ramp_base;
        const decrement: u64 = self.regs.get("RAMPDECVALA");
        const down = decrement * (cycle - self.ramp_start);
        return @intCast(self.ramp_base -| @min(down, self.ramp_base));
    }

    /// Code the DAC of comparator `h` drives.
    fn dacCode(self: *const Cmpss, h: usize, cycle: u64) u16 {
        if (h == high and self.rampActive()) return self.rampValue(cycle) >> 4;
        return @intCast(if (h == high) self.regs.get("DACHVALA") else self.regs.get("DACLVALA"));
    }

    fn dacMicrovolts(code: u16) i64 {
        return @divFloor(@as(i64, code) * analog.full_scale_uv, dac_codes);
    }

    fn hysteresisMicrovolts(self: *const Cmpss) i64 {
        const level: i64 = @min(self.regs.get("COMPHYSCTL") & 0xF, 4);
        return @divFloor(level * hysteresis_lsb * analog.full_scale_uv, dac_codes);
    }

    /// Positive minus negative input, in microvolts.
    fn difference(self: *const Cmpss, h: usize, cycle: u64) i64 {
        const positive = self.pinMicrovolts(self.positivePin(h), cycle);
        const negative = if (self.pinSourced(h))
            self.pinMicrovolts(self.negativePin(h), cycle)
        else
            dacMicrovolts(self.dacCode(h, cycle));
        return positive - negative;
    }

    /// Output after enable and inversion for the current comparator state.
    fn comparatorOutput(self: *const Cmpss, h: usize) bool {
        if (!self.enabled()) return false;
        const inverted = self.regs.get("COMPCTL") & (if (h == high) com_hinv else com_linv) != 0;
        return self.halves[h].raw != inverted;
    }

    /// Recomputes comparator `h` at `t` and schedules the next look.
    fn evaluate(self: *Cmpss, h: usize, t: u64) void {
        const half = &self.halves[h];
        if (!self.enabled()) {
            half.raw = false;
            half.check_at = never;
            self.setOut(h, false, t);
            return;
        }
        const diff = self.difference(h, t);
        half.raw = if (half.raw) diff > 0 else diff > self.hysteresisMicrovolts();
        self.setOut(h, self.comparatorOutput(h), t);
        half.check_at = self.nextCheck(h, t, diff);
    }

    /// New asynchronous output: the synchroniser follows 2 cycles later.
    fn setOut(self: *Cmpss, h: usize, out: bool, t: u64) void {
        const half = &self.halves[h];
        if (out == half.out) return;
        half.out = out;
        half.sync_next = out;
        half.sync_at = t + sync_delay;
    }

    /// When comparator `h`, which had difference `diff` at cycle `t`, can next
    /// change: the closing speed of its inputs bounds how soon the difference
    /// reaches the threshold, and no slope holds beyond the end of its segment.
    fn nextCheck(self: *const Cmpss, h: usize, t: u64, diff: i64) u64 {
        const hz = self.clocks.sysclk_hz;
        if (hz == 0) return never;
        const ps_cycle: f64 = 1.0e12 / @as(f64, @floatFromInt(hz));
        const ps = self.timePs(t);
        var closing: f64 = 0; // d(positive - negative) per cycle, in microvolts
        var limit: u64 = never;
        var noisy = false;
        const sides = [2]struct { pin: ?[]const u8, sign: f64 }{
            .{ .pin = self.positivePin(h), .sign = 1 },
            .{ .pin = if (self.pinSourced(h)) self.negativePin(h) else null, .sign = -1 },
        };
        for (sides) |side| {
            const name = side.pin orelse continue;
            const inputs = self.analogInputs() orelse continue;
            const entry = inputs.find(name) orelse continue;
            if (entry.noise_uv != 0) noisy = true;
            const trend = analog.trend(entry.source, ps);
            closing += side.sign * trend.slope * ps_cycle;
            if (trend.until_ps) |until| {
                const span: f64 = @floatFromInt(until - ps);
                limit = @min(limit, @max(1, @as(u64, @intFromFloat(@ceil(span / ps_cycle)))));
            }
        }
        if (!self.pinSourced(h) and h == high and self.rampActive()) {
            const value = self.rampValue(t);
            const decrement: f64 = @floatFromInt(self.regs.get("RAMPDECVALA"));
            if (self.ramp_running and t < self.ramp_start) {
                limit = @min(limit, self.ramp_start - t);
            } else if (self.ramp_running and value > 0 and decrement > 0) {
                const lsb_uv: f64 = @as(f64, analog.full_scale_uv) / dac_codes;
                closing += decrement / 16.0 * lsb_uv;
                const to_zero: u64 = @intFromFloat(@ceil(@as(f64, @floatFromInt(value)) / decrement));
                limit = @min(limit, @max(1, to_zero));
            }
        }
        if (noisy) return t + noise_step;
        const raw = self.halves[h].raw;
        const distance: f64 = @floatFromInt(if (raw) diff else self.hysteresisMicrovolts() - diff);
        const approaching = if (raw) closing < 0 else closing > 0;
        if (!approaching) return if (limit == never) never else t + limit;
        const steps: u64 = @max(1, @as(u64, @intFromFloat(@max(0, @floor(distance / @abs(closing))))));
        return t + @min(steps, limit);
    }

    // Digital filter and latch.

    fn filterControl(self: *const Cmpss, h: usize) u32 {
        return if (h == high) self.regs.get("CTRIPHFILCTL") else self.regs.get("CTRIPLFILCTL");
    }

    fn filterWindow(self: *const Cmpss, h: usize) u6 {
        return @intCast(((self.filterControl(h) >> 4) & 0x1F) + 1);
    }

    fn filterThreshold(self: *const Cmpss, h: usize) u6 {
        return @intCast(((self.filterControl(h) >> 9) & 0x1F) + 1);
    }

    fn filterPeriod(self: *const Cmpss, h: usize) u64 {
        const clock_control = if (h == high) self.regs.get("CTRIPHFILCLKCTL") else self.regs.get("CTRIPLFILCLKCTL");
        return (clock_control & 0x3FF) + 1;
    }

    fn windowMask(window: u6) u32 {
        return if (window >= 32) std.math.maxInt(u32) else (@as(u32, 1) << @intCast(window)) - 1;
    }

    /// Whether the filter has nothing to do: its FIFO and output all equal its
    /// input.
    fn filterSettled(self: *const Cmpss, h: usize) bool {
        const half = &self.halves[h];
        const full = if (half.sync) windowMask(self.filterWindow(h)) else 0;
        return half.fifo == full and half.filt == half.sync;
    }

    /// Next sample instant after `t` on the sample clock of comparator `h`.
    fn nextSample(self: *const Cmpss, h: usize, t: u64) u64 {
        const half = &self.halves[h];
        const period = self.filterPeriod(h);
        return half.epoch + ((t + 1 - half.epoch + period - 1) / period) * period;
    }

    /// Starts the sample clock when the filter has work to do. `restart`
    /// re-aligns the clock to `t` (the filter settings changed).
    fn armFilter(self: *Cmpss, h: usize, t: u64, restart: bool) void {
        const half = &self.halves[h];
        if (restart) {
            half.epoch = t;
            half.sample_at = never;
        }
        if (half.sample_at == never and !self.filterSettled(h)) half.sample_at = self.nextSample(h, t);
    }

    fn initFilter(self: *Cmpss, h: usize, t: u64) void {
        const half = &self.halves[h];
        half.fifo = if (half.sync) windowMask(self.filterWindow(h)) else 0;
        self.vote(h, t);
        self.armFilter(h, t, true);
    }

    /// Majority rule on the current FIFO.
    fn vote(self: *Cmpss, h: usize, t: u64) void {
        const half = &self.halves[h];
        const window = self.filterWindow(h);
        const ones: u6 = @intCast(@popCount(half.fifo & windowMask(window)));
        const threshold = self.filterThreshold(h);
        const old = half.filt;
        if (!half.filt and ones >= threshold) half.filt = true else if (half.filt and window - ones >= threshold) half.filt = false;
        if (half.filt and !old) self.filterRose(h, t);
    }

    fn sample(self: *Cmpss, h: usize, t: u64) void {
        const half = &self.halves[h];
        half.fifo = ((half.fifo << 1) | @intFromBool(half.sync)) & windowMask(self.filterWindow(h));
        self.vote(h, t);
        if (half.filt) half.latch = true;
        half.sample_at = if (self.filterSettled(h)) never else t + self.filterPeriod(h);
    }

    /// The filter output of comparator `h` went high: the high one stops the
    /// ramp generator.
    fn filterRose(self: *Cmpss, h: usize, t: u64) void {
        _ = t;
        if (h != high or !self.rampActive()) return;
        const from_shadow = self.regs.get("COMPDACCTL") & dac_ramploadsel != 0;
        if (from_shadow) self.loadRamp();
        self.ramp_base = @intCast(if (from_shadow) self.regs.get("RAMPMAXREFS") else self.regs.get("RAMPMAXREFA"));
        self.ramp_running = false;
        self.halves[high].check_at = @min(self.halves[high].check_at, self.now + 1);
    }

    /// Resets the synchroniser, filter and latch of comparator `h`
    /// (LATCHCLR); they rebuild from the comparator output.
    fn clearHalf(self: *Cmpss, h: usize, t: u64) void {
        const half = &self.halves[h];
        half.latch = false;
        half.filt = false;
        half.fifo = 0;
        half.sync = false;
        half.sync_at = never;
        if (half.out) {
            half.sync_next = true;
            half.sync_at = t + sync_delay;
        }
        self.armFilter(h, t, true);
    }

    // EPWMSYNCPER and the ramp generator.

    /// Active ramp registers from the shadow ones.
    fn loadRamp(self: *Cmpss) void {
        self.regs.set("RAMPMAXREFA", self.regs.get("RAMPMAXREFS"));
        self.regs.set("RAMPDECVALA", self.regs.get("RAMPDECVALS"));
        self.regs.set("RAMPDLYA", self.regs.get("RAMPDLYS"));
    }

    fn applySyncPeriod(self: *Cmpss, t: u64) void {
        const dac_ctl = self.regs.get("COMPDACCTL");
        if (dac_ctl & dac_swloadsel != 0) {
            if (dac_ctl & dac_dacsource == 0) self.regs.set("DACHVALA", self.regs.get("DACHVALS"));
            self.regs.set("DACLVALA", self.regs.get("DACLVALS"));
        }
        if (dac_ctl & dac_dacsource != 0) {
            self.loadRamp();
            self.ramp_base = @intCast(self.regs.get("RAMPMAXREFS"));
            self.ramp_start = t + self.regs.get("RAMPDLYA");
            self.ramp_running = true;
        }
        const clear = self.regs.get("COMPSTSCLR");
        if (clear & clr_hsyncclren != 0) self.clearHalf(high, t);
        if (clear & clr_lsyncclren != 0) self.clearHalf(low, t);
        // The DAC moved: look at both comparators again.
        for (&self.halves) |*half| half.check_at = @min(half.check_at, t + 1);
    }

    // Outputs and registers.

    fn selected(self: *const Cmpss, h: usize, choice: u32) bool {
        const half = &self.halves[h];
        const async_enable = self.regs.get("COMPCTL") & (if (h == high) com_asynchen else com_asynclen) != 0;
        return switch (choice & 3) {
            0 => half.out,
            1 => half.sync,
            2 => half.filt,
            else => half.latch or (async_enable and half.out),
        };
    }

    /// Updates CTRIPH and CTRIPL after a state change, publishing changes.
    fn updateTrips(self: *Cmpss, t: u64) void {
        _ = t;
        const ctl = self.regs.get("COMPCTL");
        const levels = [2]bool{ self.selected(high, ctl >> 2), self.selected(low, ctl >> 10) };
        if (levels[0] == self.halves[0].trip and levels[1] == self.halves[1].trip) return;
        self.halves[0].trip = levels[0];
        self.halves[1].trip = levels[1];
        self.bank.trips_dirty = true;
        self.publishTrips(levels);
    }

    fn publishTrips(self: *Cmpss, levels: [2]bool) void {
        const bus = self.trace orelse return;
        for (self.trip_signals, levels) |signal, level| bus.publish(signal, @intFromBool(level));
    }

    fn maskRegisters(self: *Cmpss) void {
        inline for (.{ "DACHVALS", "DACLVALS" }) |name| self.regs.set(name, self.regs.get(name) & 0xFFF);
        self.regs.set("RAMPDLYS", self.regs.get("RAMPDLYS") & 0x1FFF);
    }

    fn refreshRegs(self: *Cmpss, cycle: u64) void {
        const status: u32 = @as(u32, @intFromBool(self.halves[high].filt)) |
            @as(u32, @intFromBool(self.halves[high].latch)) << 1 |
            @as(u32, @intFromBool(self.halves[low].filt)) << 8 |
            @as(u32, @intFromBool(self.halves[low].latch)) << 9;
        self.regs.set("COMPSTS", status);
        self.regs.set("RAMPSTS", self.rampValue(cycle));
        if (self.rampActive()) self.regs.set("DACHVALA", self.rampValue(cycle) >> 4);
    }
};

/// Analog subsystem comparator input mux registers (CMPHPMXSEL, CMPLPMXSEL,
/// CMPHNMXSEL, CMPLNMXSEL, LOCK), the tail of the analog subsystem frame.
pub const Mux = struct {
    regs: mmio.RegisterFile(&.{
        .{ .name = "CMPHPMXSEL", .offset = 0x2, .width = .w32 },
        .{ .name = "CMPLPMXSEL", .offset = 0x4, .width = .w32 },
        .{ .name = "CMPHNMXSEL", .offset = 0x6 },
        .{ .name = "CMPLNMXSEL", .offset = 0x7 },
        .{ .name = "LOCK", .offset = 0xE, .width = .w32 },
    }) = .init,
    bank: *Bank,

    /// Words from the base of the mux frame (`0x5D780` on F28004x).
    pub const frame_words: mmio.Offset = 0x10;

    /// Position (HP0 to HP4) the positive input of comparator `h` of module
    /// `module` is wired to.
    fn positiveSelect(self: *const Mux, module: usize, h: usize) usize {
        const value = if (h == high) self.regs.get("CMPHPMXSEL") else self.regs.get("CMPLPMXSEL");
        const shift: u5 = @intCast(if (module < 5) 3 * module else 16 + 3 * (module - 5));
        return (value >> shift) & 7;
    }

    fn negativeSelect(self: *const Mux, module: usize, h: usize) usize {
        const value = if (h == high) self.regs.get("CMPHNMXSEL") else self.regs.get("CMPLNMXSEL");
        return (value >> @intCast(module)) & 1;
    }

    pub fn read(self: *Mux, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    pub fn write(self: *Mux, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.regs.write(offset, value, width);
        self.bank.inputsChanged();
    }

    pub fn reset(self: *Mux, kind: mmio.ResetKind) void {
        _ = kind;
        self.regs = .init;
        self.bank.inputsChanged();
    }
};

/// ePWM X-BAR registers: TRIPxMUX0TO15CFG, TRIPxMUX16TO31CFG, TRIPxMUXENABLE,
/// TRIPOUTINV, TRIPLOCK.
pub const Xbar = struct {
    regs: XbarRegs = .init,
    bank: *Bank,

    const XbarRegs = mmio.RegisterFile(xbar_table);

    const xbar_table = blk: {
        var table: []const mmio.Register = &.{};
        for (trip_numbers, 0..) |number, j| {
            table = table ++ [_]mmio.Register{
                .{ .name = std.fmt.comptimePrint("TRIP{d}MUX0TO15CFG", .{number}), .offset = 4 * j, .width = .w32 },
                .{ .name = std.fmt.comptimePrint("TRIP{d}MUX16TO31CFG", .{number}), .offset = 4 * j + 2, .width = .w32 },
                .{ .name = std.fmt.comptimePrint("TRIP{d}MUXENABLE", .{number}), .offset = 0x20 + 2 * j, .width = .w32 },
            };
        }
        table = table ++ [_]mmio.Register{
            .{ .name = "TRIPOUTINV", .offset = 0x38, .width = .w32 },
            .{ .name = "TRIPLOCK", .offset = 0x3E, .width = .w32 },
        };
        break :blk table;
    };

    pub const frame_words: mmio.Offset = 0x40;

    /// Level of TRIP output `j` (0 = TRIP4) given the CMPSS outputs.
    fn level(self: *const Xbar, j: usize) bool {
        var any = false;
        const enable = self.regs.values[3 * j + 2];
        const low_cfg = self.regs.values[3 * j];
        for (0..14) |mux| {
            if (enable >> @intCast(mux) & 1 == 0) continue;
            const module = mux / 2;
            if (module >= self.bank.count) continue;
            // The mux configuration registers hold 16 fields of 2 bits.
            const select = (low_cfg >> @intCast(2 * mux)) & 3;
            const high_trip = self.bank.modules[module].tripLevel(high);
            const low_trip = self.bank.modules[module].tripLevel(low);
            const source = if (mux % 2 == 0) switch (select) {
                0 => high_trip,
                1 => high_trip or low_trip,
                else => false,
            } else select == 0 and low_trip;
            any = any or source;
        }
        return any != (self.regs.get("TRIPOUTINV") >> @intCast(j) & 1 != 0);
    }

    pub fn read(self: *Xbar, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    pub fn write(self: *Xbar, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.regs.write(offset, value, width);
        self.bank.updateTrips();
    }

    pub fn reset(self: *Xbar, kind: mmio.ResetKind) void {
        _ = kind;
        self.regs = .init;
        self.bank.updateTrips();
    }
};

/// Sends the ePWM synchronisation pulses to the comparator modules.
pub const Router = struct {
    bank: *Bank,

    pub fn syncPeriod(self: *const Router, module: usize, t: u64) void {
        for (self.bank.modules[0..self.bank.count]) |*cmpss| cmpss.syncPeriod(module, t);
    }

    /// Whether a comparator takes the period pulse of ePWM `module`.
    pub fn wantsSyncPeriod(self: *const Router, module: usize) bool {
        return self.bank.ramp_sources >> @intCast(module) & 1 != 0;
    }

    /// `wantsSyncPeriod` of every module, a bit each.
    pub fn wantedModules(self: *const Router) u32 {
        return self.bank.ramp_sources;
    }
};

/// Register frame of the first module, as the device attached to memory that
/// advances every module of the bank: the other frames are attached as owned
/// by it (`Memory.setOwner`), so that a device sync visits the comparators
/// once, however many there are.
pub const Lead = struct {
    bank: *Bank,
    /// CPU cycles since reset the modules were advanced to.
    synced: u64 = 0,

    pub fn read(self: *Lead, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.bank.modules[0].read(offset, width);
    }

    pub fn write(self: *Lead, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.bank.modules[0].write(offset, value, width);
    }

    /// Modules are advanced in order, as if each were attached on its own.
    pub fn tick(self: *Lead, cycles: u64) void {
        self.synced += cycles;
        for (self.bank.active()) |*module| module.advanceTo(self.synced);
    }

    pub fn cyclesUntilChange(self: *const Lead) u64 {
        var best: u64 = never;
        for (self.bank.modules[0..self.bank.count]) |*module| best = @min(best, module.cyclesUntilChange());
        return best;
    }

    pub fn reset(self: *Lead, kind: mmio.ResetKind) void {
        self.synced = 0;
        self.bank.modules[0].reset(kind);
    }
};

/// Every comparator module of the device, the input mux and the ePWM X-BAR.
pub const Bank = struct {
    modules: [max_instances]Cmpss = undefined,
    count: u8 = 0,
    mux: Mux = undefined,
    xbar: Xbar = undefined,
    lead: Lead = undefined,
    inputs: []const Inputs = &.{},
    /// Input voltages, null for mid-scale everywhere.
    analog: ?*const analog.Analog = null,
    /// ePWM bank the X-BAR trips are sent to.
    epwm: ?*epwm.Bank = null,
    /// TRIP output levels last sent.
    trip_levels: u8 = 0,
    /// A CTRIPH / CTRIPL level changed since the X-BAR was last evaluated.
    trips_dirty: bool = false,
    /// ePWM modules (bit per module) whose period pulse a comparator takes.
    ramp_sources: u32 = 0,
    /// Reports EPWMSYNCPER pulses to memory, which then advances the modules
    /// in the same device sync.
    sink: ?memory.Sink = null,

    /// Finds out again which ePWM modules a comparator takes the period
    /// pulse of (`ramp_sources`).
    fn refreshRampSources(self: *Bank) void {
        var mask: u32 = 0;
        for (self.modules[0..self.count]) |*cmpss| {
            mask |= @as(u32, 1) << @intCast((cmpss.regs.get("COMPDACCTL") & dac_rampsource) >> 1);
        }
        self.ramp_sources = mask;
    }

    pub fn init(self: *Bank, clocks: *const clk.Clocks, inputs: []const Inputs) void {
        std.debug.assert(inputs.len <= max_instances);
        self.* = .{ .count = @intCast(inputs.len), .inputs = inputs };
        for (self.modules[0..self.count], 0..) |*module, i| {
            module.* = .{ .index = @intCast(i), .clocks = clocks, .bank = self };
        }
        self.mux = .{ .bank = self };
        self.xbar = .{ .bank = self };
        self.lead = .{ .bank = self };
        self.refreshRampSources();
    }

    pub fn active(self: *Bank) []Cmpss {
        return self.modules[0..self.count];
    }

    fn inputsOf(self: *const Bank, module: usize) ?*const Inputs {
        return if (module < self.inputs.len) &self.inputs[module] else null;
    }

    /// The input mux changed: every comparator looks at its inputs again.
    fn inputsChanged(self: *Bank) void {
        for (self.active()) |*module| {
            for (&module.halves) |*half| half.check_at = module.now;
        }
    }

    /// Recomputes the X-BAR outputs and sends the changes to the ePWM
    /// modules.
    pub fn updateTrips(self: *Bank) void {
        self.trips_dirty = false;
        const sink = self.epwm orelse return;
        for (0..trip_numbers.len) |j| {
            const level = self.xbar.level(j);
            const bit = @as(u8, 1) << @intCast(j);
            if ((self.trip_levels & bit != 0) == level) continue;
            self.trip_levels ^= bit;
            for (0..sink.count) |module| sink.setTripIn(module, @intCast(trip_numbers[j] - 1), level);
        }
    }
};

// Tests

const testing = std.testing;

const test_inputs = [_]Inputs{
    .{ .positive = .{ "A2", "C0", null, "A3", null }, .negative = .{ "A3", "C0" } },
    .{ .positive = .{ "A4", "C1", null, "A5", null }, .negative = .{ "A5", "C1" } },
};

const Fixture = struct {
    clocks: clk.Clocks,
    bank: Bank,
    stimuli: analog.Analog = .{},

    fn setUp(self: *Fixture) void {
        self.clocks = .init(@import("device/root.zig").all[0].peripherals.variants.clocks);
        self.clocks.sysclk_hz = 100_000_000;
        self.stimuli = .{};
        self.bank.init(&self.clocks, &test_inputs);
        self.bank.analog = &self.stimuli;
    }

    fn module(self: *Fixture, n: usize) *Cmpss {
        return &self.bank.modules[n];
    }

    fn poke(self: *Fixture, n: usize, comptime name: []const u8, value: u32) void {
        self.module(n).write(Regs.offsetOf(name), value, .w16);
    }

    fn peek(self: *Fixture, n: usize, comptime name: []const u8) u32 {
        return self.module(n).read(Regs.offsetOf(name), .w16);
    }

    fn run(self: *Fixture, n: usize, cycles: u64) void {
        self.module(n).tick(cycles);
    }
};

test "comparator follows a constant input against the DAC through the filter" {
    var f: Fixture = undefined;
    f.setUp();
    const entries = [_]analog.Entry{.{ .pin = "A2/B6", .source = .{ .constant = 2_000_000 } }};
    f.stimuli.entries = &entries;
    f.poke(0, "DACHVALS", 2000); // 1.61 V
    f.poke(0, "COMPCTL", com_dace);
    f.run(0, 20);
    try testing.expectEqual(0x3, f.peek(0, "COMPSTS") & 0x3);
    f.poke(0, "DACHVALS", 3000); // 2.42 V
    f.run(0, 20);
    try testing.expectEqual(0, f.peek(0, "COMPSTS") & 0x1);
    // The latch holds the trip until it is cleared.
    try testing.expectEqual(0x2, f.peek(0, "COMPSTS") & 0x2);
    f.poke(0, "COMPSTSCLR", clr_hlatch);
    f.run(0, 20);
    try testing.expectEqual(0, f.peek(0, "COMPSTS") & 0x3);
}

test "low comparator inverted trips below its DAC" {
    var f: Fixture = undefined;
    f.setUp();
    const entries = [_]analog.Entry{.{ .pin = "A2/B6", .source = .{ .constant = 500_000 } }};
    f.stimuli.entries = &entries;
    f.poke(0, "DACLVALS", 1000); // 0.8 V
    f.poke(0, "COMPCTL", com_dace | com_linv);
    f.run(0, 20);
    try testing.expectEqual(0x100, f.peek(0, "COMPSTS") & 0x100);
}

test "mux selects the pin of the positive input" {
    var f: Fixture = undefined;
    f.setUp();
    const entries = [_]analog.Entry{ .{ .pin = "A2/B6", .source = .{ .constant = 0 } }, .{ .pin = "C0", .source = .{ .constant = 3_000_000 } } };
    f.stimuli.entries = &entries;
    f.poke(0, "DACHVALS", 2000);
    f.poke(0, "COMPCTL", com_dace);
    f.run(0, 20);
    try testing.expectEqual(0, f.peek(0, "COMPSTS") & 1);
    f.bank.mux.write(0x2, 1, .w32);
    f.run(0, 20);
    try testing.expectEqual(1, f.peek(0, "COMPSTS") & 1);
}

test "a ramping input trips at the crossing time" {
    var f: Fixture = undefined;
    f.setUp();
    // 0 V to 3.3 V in 1 ms: crosses 1.65 V at 0.5 ms = 50000 cycles.
    const entries = [_]analog.Entry{.{ .pin = "A2/B6", .source = .{ .ramp = .{ .from_uv = 0, .to_uv = 3_300_000, .period_ps = 1_000_000_000 } } }};
    f.stimuli.entries = &entries;
    f.poke(0, "DACHVALS", 2048);
    f.poke(0, "COMPCTL", com_dace | (2 << 2));
    f.run(0, 49_000);
    try testing.expectEqual(0, f.peek(0, "COMPSTS") & 1);
    try testing.expect(f.module(0).cyclesUntilChange() < 2000);
    f.run(0, 1_100);
    try testing.expectEqual(1, f.peek(0, "COMPSTS") & 1);
}

/// First cycle (up to `limit`) at which the high comparator reads tripped.
fn firstTripCycle(f: *Fixture, limit: u64) ?u64 {
    for (1..limit + 1) |cycle| {
        f.run(0, 1);
        if (f.peek(0, "COMPSTS") & 1 != 0) return cycle;
    }
    return null;
}

test "a plugin ramp trips at the cycle of the scripted ramp, with or without slope" {
    const period_ps: u64 = 1_000_000_000;
    var scripted: Fixture = undefined;
    scripted.setUp();
    const entries = [_]analog.Entry{.{ .pin = "A2/B6", .source = .{ .ramp = .{ .from_uv = 0, .to_uv = 3_300_000, .period_ps = period_ps } } }};
    scripted.stimuli.entries = &entries;
    scripted.poke(0, "DACHVALS", 2048);
    scripted.poke(0, "COMPCTL", com_dace | (2 << 2));
    const expected = firstTripCycle(&scripted, 60_000).?;

    for ([_]bool{ true, false }) |with_slope| {
        var driver: analog.RampDriver = .{ .to_uv = 3_300_000, .period_ps = period_ps, .with_slope = with_slope };
        var f: Fixture = undefined;
        f.setUp();
        const plugin_entries = [_]analog.Entry{.{ .pin = "A2/B6", .source = .{ .plugin = .{ .driver = .of(analog.RampDriver, &driver), .pin = "A2/B6" } } }};
        f.stimuli.entries = &plugin_entries;
        f.poke(0, "DACHVALS", 2048);
        f.poke(0, "COMPCTL", com_dace | (2 << 2));
        try testing.expectEqual(expected, firstTripCycle(&f, 60_000).?);
    }
}

test "a plugin slope lets the comparator skip ahead, no slope forces cycle polling" {
    var f: Fixture = undefined;
    f.setUp();
    var predicted: analog.RampDriver = .{ .to_uv = 3_300_000, .period_ps = 1_000_000_000, .with_slope = true };
    const entries = [_]analog.Entry{.{ .pin = "A2/B6", .source = .{ .plugin = .{ .driver = .of(analog.RampDriver, &predicted), .pin = "A2/B6" } } }};
    f.stimuli.entries = &entries;
    f.poke(0, "DACHVALS", 2048);
    f.poke(0, "COMPCTL", com_dace | (2 << 2));
    f.run(0, 100);
    try testing.expect(f.module(0).cyclesUntilChange() > 1000);

    var blind: analog.RampDriver = .{ .to_uv = 3_300_000, .period_ps = 1_000_000_000, .with_slope = false };
    const blind_entries = [_]analog.Entry{.{ .pin = "A2/B6", .source = .{ .plugin = .{ .driver = .of(analog.RampDriver, &blind), .pin = "A2/B6" } } }};
    f.stimuli.entries = &blind_entries;
    f.poke(0, "DACHVALS", 2049);
    f.run(0, 100);
    try testing.expectEqual(1, f.module(0).cyclesUntilChange());
}

test "digital filter needs the threshold of samples" {
    var f: Fixture = undefined;
    f.setUp();
    const entries = [_]analog.Entry{.{ .pin = "A2/B6", .source = .{ .constant = 3_000_000 } }};
    f.stimuli.entries = &entries;
    f.poke(0, "DACHVALS", 2048);
    // Window 8, threshold 6, one sample every 4 cycles.
    f.poke(0, "CTRIPHFILCTL", (7 << 4) | (5 << 9));
    f.poke(0, "CTRIPHFILCLKCTL", 3);
    f.poke(0, "COMPCTL", com_dace);
    f.run(0, 8);
    try testing.expectEqual(0, f.peek(0, "COMPSTS") & 1);
    f.run(0, 40);
    try testing.expectEqual(1, f.peek(0, "COMPSTS") & 1);
}

test "ramp generator counts down after EPWMSYNCPER and stops when the comparator trips" {
    var f: Fixture = undefined;
    f.setUp();
    const entries = [_]analog.Entry{.{ .pin = "A2/B6", .source = .{ .constant = 1_650_000 } }};
    f.stimuli.entries = &entries;
    f.poke(0, "RAMPMAXREFS", 0xFFF0);
    f.poke(0, "RAMPDECVALS", 0x40);
    f.poke(0, "RAMPDLYS", 10);
    f.poke(0, "COMPDACCTL", dac_dacsource); // RAMPSOURCE 0: ePWM1
    f.poke(0, "COMPCTL", com_dace);
    f.run(0, 100);
    try testing.expectEqual(0xFFF0, f.peek(0, "RAMPSTS"));
    // Sync at cycle 100, countdown from cycle 110; 0x40 per cycle.
    f.module(0).syncPeriod(0, 100);
    f.run(0, 20);
    try testing.expectEqual(0xFFF0 - 10 * 0x40, f.peek(0, "RAMPSTS"));
    // 1.65 V is code 2048, RAMPSTS 0x8000: reached after (0xFFF0 - 0x8000) / 0x40 cycles.
    f.run(0, 600);
    // The latch kept the trip; the output fell back with the ramp.
    try testing.expectEqual(2, f.peek(0, "COMPSTS") & 3);
    // The trip loaded the maximum back.
    try testing.expectEqual(0xFFF0, f.peek(0, "RAMPSTS"));
}

test "X-BAR ORs enabled CMPSS trips into the ePWM digital compare inputs" {
    var f: Fixture = undefined;
    f.setUp();
    const entries = [_]analog.Entry{.{ .pin = "A2/B6", .source = .{ .constant = 3_000_000 } }};
    f.stimuli.entries = &entries;
    var pwm_bank = epwm.Bank.init(&f.clocks, .select, 1);
    pwm_bank.bind();
    f.bank.epwm = &pwm_bank;
    f.poke(0, "DACHVALS", 2048);
    f.poke(0, "COMPCTL", com_dace | (1 << 2)); // CTRIPH = synchronised output
    // TRIP7 (index 2): mux 0 = CMPSS1 CTRIPH, enabled.
    f.bank.xbar.write(4 * 2, 0, .w32);
    f.bank.xbar.write(0x20 + 2 * 2, 1, .w32);
    f.run(0, 20);
    try testing.expect(f.module(0).tripLevel(high));
    try testing.expectEqual(@as(u16, 1) << 6, pwm_bank.pwms[0].trip_in);
}
