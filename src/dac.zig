//! Buffered DAC: the general-purpose 12-bit converters driving analog output
//! pins (DACOUTA, DACOUTB / DACOUTC), as opposed to the comparator DACs of the
//! CMPSS modules.
//!
//! A board whose analog side reacts to what the firmware outputs (a filter on
//! a DAC pin, a plant fed by a reference level) needs the voltage the device
//! drives, not the register values. Each module has an active value
//! (`DACVALA`) loaded from the shadow value (`DACVALS`) either at once or on
//! the period pulse (EPWMSYNCPER) of the ePWM module selected by
//! `DACCTL.SYNCSEL`, so that waveforms update in step with a PWM. The output
//! is `DACVALA * DACREF / 4096` while `DACOUTEN` is set, 0 otherwise, and is
//! published as the real signal `dac.<name>` in microvolts, which plugins tap
//! (`pin_tap.zig`).
//!
//! Modelled: both load modes, the register locks, the reference selection
//! (`DACREFSEL` 1: the ADC reference, 3.3 V; 0: the voltage of the VDAC pin,
//! read from the board's analog stimuli when the output is recomputed, so a
//! VDAC that moves between two loads is not followed). Not modelled: the
//! gain mode (only meaningful with the internal ADC reference), offset trim,
//! power-up and settling times, the one-cycle delay of the immediate load,
//! the level-triggered load when the ePWM counter and period are both zero,
//! and the DAC output feeding the ADC channel sharing its pin.
//!
//! @date: 20.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const trace = @import("trace.zig");
const memory = @import("memory.zig");
const analog = @import("analog.zig");
const clocks = @import("clocks.zig");

pub const max_instances = 3;

/// Words between the register frames of consecutive modules.
pub const module_words: mmio.Offset = 0x10;

const never = std.math.maxInt(u64);

const reg_ctl = 1;
const reg_vala = 2;
const reg_vals = 3;
const reg_outen = 4;
const reg_lock = 5;
const reg_trim = 6;
const reg_count = 7;

const ctl_refsel: u16 = 0x1;
const ctl_loadmode: u16 = 0x4;
const ctl_syncsel_shift = 4;

const lock_key: u16 = 0xA;
const lock_ctl: u16 = 0x1;
const lock_val: u16 = 0x2;
const lock_outen: u16 = 0x4;

const dac_codes: u64 = 4096;

/// A module of a device.
pub const Module = struct {
    /// Pin name in board files (`DACA`), also the signal name.
    name: []const u8,
    /// Position of its frame: `index * module_words` words from the first.
    index: u8,
};

/// Device-specific parameters.
pub const Variant = struct {
    /// Bits of `DACCTL` holding SYNCSEL (4 bits from bit 4 on the F28004x, 5
    /// on the F28P65x).
    syncsel_mask: u16,
    /// ADC channel (`B3`) sharing the VDAC pin, null when there is none.
    vdac_pin: ?[]const u8,
};

const Dac = struct {
    values: [reg_count]u16 = @splat(0),
    /// EPWMSYNCPER received and not processed yet.
    syncper_at: u64 = never,
    /// Voltage last published, in microvolts.
    out_uv: u64 = 0,
    signal: trace.SignalId = 0,

    fn syncsel(self: *const Dac, variant: Variant) u8 {
        return @intCast((self.values[reg_ctl] & variant.syncsel_mask) >> ctl_syncsel_shift);
    }

    fn loadsOnSync(self: *const Dac) bool {
        return self.values[reg_ctl] & ctl_loadmode != 0;
    }
};

/// Every buffered DAC of the device, attached as one device spanning the
/// frames of its modules (absent positions read 0 and ignore writes).
pub const Bank = struct {
    modules: [max_instances]Dac = @splat(.{}),
    /// Frame position of each module.
    positions: [max_instances]u8 = @splat(0),
    names: [max_instances][]const u8 = @splat(""),
    count: u8 = 0,
    variant: Variant = .{ .syncsel_mask = 0xF0, .vdac_pin = null },
    /// Board analog stimuli, for the VDAC pin; mid-scale when null.
    analog: ?*const analog.Analog = null,
    clocks: *const clocks.Clocks = undefined,
    trace: ?*trace.Bus = null,
    /// Time the modules have been advanced to, in CPU cycles since reset, and
    /// the instant being processed (for the conversion to picoseconds).
    now: u64 = 0,
    horizon: u64 = 0,
    /// ePWM modules (bit per module) whose period pulse a module takes.
    sync_sources: u32 = 0,
    /// Reports EPWMSYNCPER pulses to memory, which then advances the modules
    /// in the same device sync.
    sink: ?memory.Sink = null,

    pub fn init(self: *Bank, clock: *const clocks.Clocks, variant: Variant, modules: []const Module) void {
        std.debug.assert(modules.len <= max_instances);
        self.* = .{ .count = @intCast(modules.len), .variant = variant, .clocks = clock };
        for (modules, 0..) |module, i| {
            self.positions[i] = module.index;
            self.names[i] = module.name;
        }
    }

    /// Words from the first frame to the end of the last.
    pub fn frameWords(self: *const Bank) mmio.Offset {
        var last: u8 = 0;
        for (self.positions[0..self.count]) |position| last = @max(last, position);
        return (@as(mmio.Offset, last) + 1) * module_words;
    }

    /// Registers `dac.<name>` signals on `bus`.
    pub fn connect(self: *Bank, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        for (self.modules[0..self.count], self.names[0..self.count]) |*module, name| {
            module.signal = try bus.register(gpa, .{ .scope = "dac", .name = name, .width = 64, .kind = .real });
        }
        self.trace = bus;
    }

    fn find(self: *const Bank, offset: mmio.Offset) ?struct { module: *Dac, reg: mmio.Offset } {
        const position = offset / module_words;
        for (self.positions[0..self.count], 0..) |p, i| {
            if (p == position) return .{ .module = @constCast(&self.modules[i]), .reg = offset % module_words };
        }
        return null;
    }

    pub fn read(self: *Bank, offset: mmio.Offset, width: mmio.Width) u32 {
        switch (width) {
            .w16 => return self.readWord(offset),
            .w32 => {
                const even = offset & ~@as(mmio.Offset, 1);
                return self.readWord(even) | @as(u32, self.readWord(even + 1)) << 16;
            },
        }
    }

    fn readWord(self: *const Bank, offset: mmio.Offset) u16 {
        const found = self.find(offset) orelse return 0;
        if (found.reg >= reg_count) return 0;
        // The key of DACLOCK reads 0.
        if (found.reg == reg_lock) return found.module.values[reg_lock] & 0x7;
        return found.module.values[found.reg];
    }

    pub fn write(self: *Bank, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        switch (width) {
            .w16 => self.writeWord(offset, @truncate(value), true),
            .w32 => {
                const even = offset & ~@as(mmio.Offset, 1);
                self.writeWord(even, @truncate(value), false);
                self.writeWord(even + 1, @truncate(value >> 16), false);
            },
        }
    }

    /// `exact`: a 16-bit access, the only one DACLOCK takes.
    fn writeWord(self: *Bank, offset: mmio.Offset, value: u16, exact: bool) void {
        const found = self.find(offset) orelse return;
        const module = found.module;
        const locks = module.values[reg_lock];
        switch (found.reg) {
            reg_ctl => if (locks & lock_ctl == 0) {
                module.values[reg_ctl] = value & (self.variant.syncsel_mask | ctl_loadmode | 0x2 | ctl_refsel);
            },
            reg_vals => if (locks & lock_val == 0) {
                module.values[reg_vals] = value & 0xFFF;
            },
            reg_outen => if (locks & lock_outen == 0) {
                module.values[reg_outen] = value & 1;
            },
            reg_lock => if (exact and value >> 12 == lock_key) {
                // Set once: only a reset clears the bits.
                module.values[reg_lock] |= value & (lock_ctl | lock_val | lock_outen);
            },
            reg_trim => module.values[reg_trim] = value,
            else => return,
        }
        self.refreshSyncSources();
        // Load on the next SYSCLK, unless an EPWMSYNCPER is waited for.
        if (!module.loadsOnSync()) module.values[reg_vala] = module.values[reg_vals];
        self.update(module, self.now);
    }

    pub fn tick(self: *Bank, cycles: u64) void {
        self.advanceTo(self.now + cycles);
    }

    /// Cycles until a module loads its active value on a period pulse, at
    /// least 1; never when none is waiting.
    pub fn cyclesUntilChange(self: *const Bank) u64 {
        const at = self.nextEvent();
        if (at == never) return never;
        return @max(at, self.now + 1) - self.now;
    }

    /// The load changes nothing outside the module except the published
    /// voltage: it only bounds the CPU block when something receives it.
    pub fn cyclesUntilObservable(self: *const Bank) u64 {
        const bus = self.trace orelse return never;
        var best: u64 = never;
        for (self.modules[0..self.count]) |module| {
            if (module.syncper_at == never or !bus.isSelected(module.signal)) continue;
            best = @min(best, @max(module.syncper_at, self.now + 1) - self.now);
        }
        return best;
    }

    pub fn reset(self: *Bank, kind: mmio.ResetKind) void {
        _ = kind;
        // Device time counts from the reset, as the ePWM modules do.
        self.now = 0;
        self.horizon = 0;
        for (self.modules[0..self.count]) |*module| {
            module.values = @splat(0);
            module.syncper_at = never;
            self.update(module, self.now);
        }
        self.sync_sources = 0;
    }

    // Period pulses.

    pub const Router = struct {
        bank: *Bank,

        /// EPWMSYNCPER of ePWM module `module` at time `t`.
        pub fn syncPeriod(self: *const Router, module: usize, t: u64) void {
            self.bank.syncPeriod(module, t);
        }

        /// Whether any DAC waits for period pulses: when not, the ePWM
        /// modules skip it altogether.
        pub fn active(self: *const Router) bool {
            return self.bank.sync_sources != 0;
        }

        /// Whether a DAC takes the period pulse of ePWM `module` and something
        /// observes its output.
        pub fn wantsSyncPeriod(self: *const Router, module: usize) bool {
            return self.wantedModules() >> @intCast(module) & 1 != 0;
        }

        /// `wantsSyncPeriod` of every module, a bit each.
        pub fn wantedModules(self: *const Router) u32 {
            const bank = self.bank;
            if (bank.sync_sources == 0) return 0;
            const bus = bank.trace orelse return 0;
            for (bank.modules[0..bank.count]) |module| {
                if (bus.isSelected(module.signal)) return bank.sync_sources;
            }
            return 0;
        }
    };

    fn syncPeriod(self: *Bank, epwm_module: usize, t: u64) void {
        var pushed = false;
        for (self.modules[0..self.count]) |*module| {
            if (!module.loadsOnSync() or module.syncsel(self.variant) != epwm_module) continue;
            if (module.syncper_at != never) continue;
            module.syncper_at = @max(t, self.now);
            pushed = true;
        }
        if (pushed) if (self.sink) |target| target.pushed();
    }

    fn refreshSyncSources(self: *Bank) void {
        var mask: u32 = 0;
        for (self.modules[0..self.count]) |*module| {
            if (module.loadsOnSync()) mask |= @as(u32, 1) << @intCast(module.syncsel(self.variant));
        }
        self.sync_sources = mask;
    }

    fn nextEvent(self: *const Bank) u64 {
        var best: u64 = never;
        for (self.modules[0..self.count]) |module| best = @min(best, module.syncper_at);
        return best;
    }

    fn advanceTo(self: *Bank, target: u64) void {
        self.horizon = target;
        while (true) {
            const t = self.nextEvent();
            if (t > target) break;
            self.step(@max(t, self.now));
        }
        self.now = target;
    }

    /// Handles the period pulses due at instant `t`.
    fn step(self: *Bank, t: u64) void {
        self.now = t;
        for (self.modules[0..self.count]) |*module| {
            if (module.syncper_at > t) continue;
            module.syncper_at = never;
            if (module.loadsOnSync()) module.values[reg_vala] = module.values[reg_vals];
            self.update(module, t);
        }
    }

    // Output.

    /// Voltage driven by `module` at CPU cycle `cycle`, in microvolts.
    fn outputUv(self: *const Bank, module: *const Dac, cycle: u64) u64 {
        if (module.values[reg_outen] == 0) return 0;
        const reference: u64 = if (module.values[reg_ctl] & ctl_refsel != 0)
            @intCast(analog.full_scale_uv)
        else blk: {
            const pin = self.variant.vdac_pin orelse break :blk @intCast(analog.idle_uv);
            const stimuli = self.analog orelse break :blk @intCast(analog.idle_uv);
            const uv = stimuli.pinMicrovolts(pin, self.timePs(cycle));
            break :blk @intCast(@max(uv, 0));
        };
        return @min(module.values[reg_vala] * reference / dac_codes, @as(u64, @intCast(analog.full_scale_uv)));
    }

    /// Publishes the output of `module` if it differs from the last one.
    fn update(self: *Bank, module: *Dac, cycle: u64) void {
        const uv = self.outputUv(module, cycle);
        if (uv == module.out_uv) return;
        module.out_uv = uv;
        const bus = self.trace orelse return;
        bus.publishAt(module.signal, uv, self.absoluteCycle(bus, cycle), self.timePs(cycle));
    }

    fn absoluteCycle(self: *const Bank, bus: *const trace.Bus, cycle: u64) u64 {
        const absolute = bus.time_base.cycles.* -| (self.horizon -| cycle);
        return @max(absolute, bus.time_base.start_cycle);
    }

    fn timePs(self: *const Bank, cycle: u64) u64 {
        if (self.trace) |bus| return bus.time_base.psAt(self.absoluteCycle(bus, cycle));
        const hz = self.clocks.sysclk_hz;
        if (hz == 0) return 0;
        return @intCast(@as(u128, cycle) * 1_000_000_000_000 / hz);
    }
};

// Tests.

const testing = std.testing;
const TimeBase = @import("timebase.zig").TimeBase;

/// Two modules (DACA at position 0, DACC at position 2) at 100 MHz, a bus
/// with a ring recording the outputs.
const Fixture = struct {
    clock: clocks.Clocks,
    bank: Bank,
    cycles: u64 = 0,
    time: TimeBase,
    bus: trace.Bus,
    ring: trace.Ring,
    buffer: [32]trace.Event = undefined,
    stimuli: analog.Analog = .{},

    const modules = [_]Module{ .{ .name = "DACA", .index = 0 }, .{ .name = "DACC", .index = 2 } };
    const a = 0;
    const c = 2 * module_words;

    fn setUp(self: *Fixture, variant: Variant) !void {
        self.clock = .init(.f28004x);
        self.cycles = 0;
        self.stimuli = .{};
        self.bank.init(&self.clock, variant, &modules);
        self.bank.analog = &self.stimuli;
        self.time = .init(&self.cycles, 100_000_000);
        self.bus = .init(&self.time);
        self.ring = .init(&self.buffer);
        try self.bank.connect(testing.allocator, &self.bus);
        try self.bus.subscribe(testing.allocator, .{ .ring = &self.ring });
        try self.bus.begin(testing.allocator);
    }

    fn tearDown(self: *Fixture) void {
        self.bus.deinit(testing.allocator);
    }

    fn poke(self: *Fixture, offset: mmio.Offset, value: u32) void {
        self.bank.write(offset, value, .w16);
    }

    fn peek(self: *Fixture, offset: mmio.Offset) u32 {
        return self.bank.read(offset, .w16);
    }

    fn run(self: *Fixture, cycles: u64) void {
        self.cycles += cycles;
        self.bank.tick(cycles);
    }

    /// Cycle, picoseconds and microvolts of the published outputs of the
    /// module at signal `id`.
    fn published(self: *Fixture, id: trace.SignalId, out: *[8][3]u64) usize {
        var n: usize = 0;
        for (self.ring.readable()) |event| {
            if (event.signal != id) continue;
            out[n] = .{ event.cycle, event.time_ps, event.value };
            n += 1;
        }
        return n;
    }
};

const f28004x: Variant = .{ .syncsel_mask = 0xF0, .vdac_pin = "B3" };
const f28p65x: Variant = .{ .syncsel_mask = 0x1F0, .vdac_pin = "B0" };

test "registers: reset values, masks, read-only active value, modules at their positions" {
    var f: Fixture = undefined;
    try f.setUp(f28004x);
    defer f.tearDown();
    for ([_]mmio.Offset{ Fixture.a, Fixture.c }) |base| {
        for (0..reg_count) |reg| try testing.expectEqual(0, f.peek(base + @as(mmio.Offset, @intCast(reg))));
    }
    f.poke(Fixture.a + reg_ctl, 0xFFFF);
    try testing.expectEqual(0xF7, f.peek(Fixture.a + reg_ctl));
    f.poke(Fixture.a + reg_ctl, 0);
    f.poke(Fixture.a + reg_vals, 0xFFFF);
    try testing.expectEqual(0xFFF, f.peek(Fixture.a + reg_vals));
    // Loaded on the next SYSCLK by default; DACVALA is not writable.
    try testing.expectEqual(0xFFF, f.peek(Fixture.a + reg_vala));
    f.poke(Fixture.a + reg_vala, 0x123);
    try testing.expectEqual(0xFFF, f.peek(Fixture.a + reg_vala));
    f.poke(Fixture.a + reg_outen, 0xFFFE);
    try testing.expectEqual(0, f.peek(Fixture.a + reg_outen));
    f.poke(Fixture.a + reg_outen, 3);
    try testing.expectEqual(1, f.peek(Fixture.a + reg_outen));
    // The other module is untouched, absent positions read 0.
    try testing.expectEqual(0, f.peek(Fixture.c + reg_vals));
    f.poke(module_words + reg_vals, 5);
    try testing.expectEqual(0, f.peek(module_words + reg_vals));
    // 32-bit access: DACVALA low, DACVALS high.
    try testing.expectEqual(0x0FFF_0FFF, f.bank.read(Fixture.a + reg_vala, .w32));
    try testing.expectEqual(module_words * 3, f.bank.frameWords());
}

test "F28P65x: SYNCSEL takes 5 bits" {
    var f: Fixture = undefined;
    try f.setUp(f28p65x);
    defer f.tearDown();
    f.poke(Fixture.a + reg_ctl, 17 << ctl_syncsel_shift);
    try testing.expectEqual(17 << ctl_syncsel_shift, f.peek(Fixture.a + reg_ctl));
    f.tearDown();
    try f.setUp(f28004x);
    f.poke(Fixture.a + reg_ctl, 17 << ctl_syncsel_shift);
    try testing.expectEqual(1 << ctl_syncsel_shift, f.peek(Fixture.a + reg_ctl));
}

test "locks: set once with the key and a 16-bit write, cleared by reset" {
    var f: Fixture = undefined;
    try f.setUp(f28004x);
    defer f.tearDown();
    // Wrong key, and 32-bit access: nothing.
    f.poke(Fixture.a + reg_lock, 0x7);
    try testing.expectEqual(0, f.peek(Fixture.a + reg_lock));
    f.bank.write(Fixture.a + reg_lock - 1, 0x0007_0000 | 0xA000_0000, .w32);
    try testing.expectEqual(0, f.peek(Fixture.a + reg_lock));
    f.poke(Fixture.a + reg_vals, 100);
    f.poke(Fixture.a + reg_lock, 0xA000 | lock_val | lock_outen);
    try testing.expectEqual(lock_val | lock_outen, f.peek(Fixture.a + reg_lock));
    f.poke(Fixture.a + reg_vals, 200);
    f.poke(Fixture.a + reg_outen, 1);
    try testing.expectEqual(100, f.peek(Fixture.a + reg_vals));
    try testing.expectEqual(0, f.peek(Fixture.a + reg_outen));
    // DACCTL is not locked, and a lock cannot be cleared by writing 0.
    f.poke(Fixture.a + reg_ctl, 1);
    try testing.expectEqual(1, f.peek(Fixture.a + reg_ctl));
    f.poke(Fixture.a + reg_lock, 0xA000);
    try testing.expectEqual(lock_val | lock_outen, f.peek(Fixture.a + reg_lock));
    f.poke(Fixture.a + reg_lock, 0xA000 | lock_ctl);
    f.poke(Fixture.a + reg_ctl, 0);
    try testing.expectEqual(1, f.peek(Fixture.a + reg_ctl));
    f.bank.reset(.warm);
    try testing.expectEqual(0, f.peek(Fixture.a + reg_lock));
    try testing.expectEqual(0, f.peek(Fixture.a + reg_vals));
}

test "output: reference selection and enable, published with the time of the write" {
    var f: Fixture = undefined;
    try f.setUp(f28004x);
    defer f.tearDown();
    f.stimuli = .{ .entries = &.{.{ .pin = "B3", .source = .{ .constant = 2_500_000 } }} };
    f.poke(Fixture.a + reg_vals, 2048);
    var out: [8][3]u64 = undefined;
    // Not enabled: nothing is driven.
    try testing.expectEqual(0, f.published(f.bank.modules[0].signal, &out));
    f.run(10);
    // VDAC reference: half of 2.5 V.
    f.poke(Fixture.a + reg_outen, 1);
    try testing.expectEqual(1, f.published(f.bank.modules[0].signal, &out));
    try testing.expectEqual([3]u64{ 10, 100_000, 1_250_000 }, out[0]);
    f.run(5);
    // VREFHI reference: half of 3.3 V.
    f.poke(Fixture.a + reg_ctl, ctl_refsel);
    _ = f.published(f.bank.modules[0].signal, &out);
    try testing.expectEqual(2, f.published(f.bank.modules[0].signal, &out));
    try testing.expectEqual([3]u64{ 15, 150_000, 1_650_000 }, out[1]);
    // Full code stays below the reference.
    f.poke(Fixture.a + reg_vals, 4095);
    try testing.expectEqual(3_299_194, f.bank.modules[0].out_uv);
    f.poke(Fixture.a + reg_outen, 0);
    try testing.expectEqual(0, f.bank.modules[0].out_uv);
    // The other module has its own signal.
    try testing.expectEqual(0, f.published(f.bank.modules[1].signal, &out));
}

test "VDAC pin: mid-scale when unconnected" {
    var f: Fixture = undefined;
    try f.setUp(f28p65x);
    defer f.tearDown();
    f.poke(Fixture.a + reg_vals, 4095);
    f.poke(Fixture.a + reg_outen, 1);
    try testing.expectEqual(1_649_597, f.bank.modules[0].out_uv);
}

test "load on EPWMSYNCPER: the shadow value waits for the pulse of the selected module" {
    var f: Fixture = undefined;
    try f.setUp(f28004x);
    defer f.tearDown();
    f.poke(Fixture.c + reg_ctl, ctl_refsel | ctl_loadmode | 2 << ctl_syncsel_shift);
    f.poke(Fixture.c + reg_outen, 1);
    f.poke(Fixture.c + reg_vals, 1024);
    var out: [8][3]u64 = undefined;
    f.run(20);
    try testing.expectEqual(0, f.peek(Fixture.c + reg_vala));
    try testing.expectEqual(0, f.published(f.bank.modules[1].signal, &out));
    const router: Bank.Router = .{ .bank = &f.bank };
    try testing.expectEqual(never, f.bank.cyclesUntilChange());
    // ePWM3 (index 2) pulses 5 cycles into the next run.
    try testing.expect(router.wantsSyncPeriod(2));
    try testing.expect(!router.wantsSyncPeriod(0));
    router.syncPeriod(0, 22);
    try testing.expectEqual(never, f.bank.cyclesUntilChange());
    router.syncPeriod(2, 25);
    try testing.expectEqual(5, f.bank.cyclesUntilChange());
    // Observable: the output is recorded.
    try testing.expectEqual(5, f.bank.cyclesUntilObservable());
    f.run(10);
    try testing.expectEqual(1024, f.peek(Fixture.c + reg_vala));
    try testing.expectEqual(1, f.published(f.bank.modules[1].signal, &out));
    // Stamped with the pulse, not with the end of the run.
    try testing.expectEqual([3]u64{ 25, 250_000, 825_000 }, out[0]);
    try testing.expectEqual(never, f.bank.cyclesUntilChange());
    // Writes of the shadow value keep waiting; going back to immediate loads at once.
    f.poke(Fixture.c + reg_vals, 2048);
    try testing.expectEqual(1024, f.peek(Fixture.c + reg_vala));
    f.poke(Fixture.c + reg_ctl, ctl_refsel);
    try testing.expectEqual(2048, f.peek(Fixture.c + reg_vala));
    try testing.expect(!router.wantsSyncPeriod(2));
}

test "load on EPWMSYNCPER: unobserved pulses do not bound the CPU block" {
    var f: Fixture = undefined;
    try f.setUp(f28004x);
    defer f.tearDown();
    f.poke(Fixture.a + reg_ctl, ctl_loadmode);
    f.poke(Fixture.a + reg_vals, 7);
    const router: Bank.Router = .{ .bank = &f.bank };
    try testing.expect(router.wantsSyncPeriod(0));
    router.syncPeriod(0, 3);
    // A subscriber that receives nothing from the DACs.
    f.bank.trace = null;
    try testing.expectEqual(never, f.bank.cyclesUntilObservable());
    try testing.expect(!router.wantsSyncPeriod(0));
    // Still loaded when the CPU reads it.
    f.bank.trace = &f.bus;
    f.run(4);
    try testing.expectEqual(7, f.peek(Fixture.a + reg_vala));
}

test "reset restarts device time: a pulse after it is stamped with its own time" {
    var f: Fixture = undefined;
    try f.setUp(f28004x);
    defer f.tearDown();
    f.poke(Fixture.a + reg_ctl, ctl_refsel | ctl_loadmode);
    f.poke(Fixture.a + reg_outen, 1);
    f.run(1000);
    f.bank.reset(.warm);
    // The CPU cycle counter goes on, the modules count from the reset.
    var out: [8][3]u64 = undefined;
    f.poke(Fixture.a + reg_ctl, ctl_refsel | ctl_loadmode);
    f.poke(Fixture.a + reg_outen, 1);
    f.poke(Fixture.a + reg_vals, 4096 / 2);
    const router: Bank.Router = .{ .bank = &f.bank };
    router.syncPeriod(0, 7);
    f.run(10);
    _ = f.published(f.bank.modules[0].signal, &out);
    const n = f.published(f.bank.modules[0].signal, &out);
    try testing.expectEqual(1, n);
    // 1000 cycles before the reset, then the pulse at cycle 7 of the new time.
    try testing.expectEqual(1_650_000, out[0][2]);
    try testing.expectEqual(1007, out[0][0]);
}
