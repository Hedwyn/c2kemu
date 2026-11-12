//! Watchdog control registers (WD frame of system control) and the watchdog
//! counter.
//!
//! The watchdog is enabled at reset and resets the device unless firmware either
//! services it or disables it, which is usually the first thing `main` does
//! (driverlib's `SysCtl_disableWatchdog`).
//!
//! The counter (WDCNTR) runs on WDCLK, INTOSC1 divided by the WDCR predivider and
//! prescaler, while the watchdog is enabled; writing 0x55 then 0xAA to WDKEY
//! clears it. Its changes are published on the trace bus as the 8-bit
//! `watchdog.WDCNTR` signal, stamped at the end of the instruction during which
//! the count happened.
//!
//! The watchdog trips on a counter overflow, on a service (0x55, 0xAA) while
//! WDCNTR is below the window minimum (WDWCR.MIN), and on a WDCR write with
//! wrong WDCHK bits while enabled. The first service after a reset is not
//! window-checked (WDWCR.FIRSTKEY), which lets firmware configure the window
//! then service before enabling. A trip requests a watchdog reset (WDRS) from
//! the reset controller; the reset is immediate, the 512 OSCCLK cycles reset
//! pulse is not emulated.
//!
//! With SCSR.WDENINT set, a trip pulses WDINTn low for 512 OSCCLK cycles instead
//! (SCSR.WDINTS reads 0 meanwhile) and interrupts through the PIE (WAKE, channel
//! 1.8) at the start of the pulse. Trips during the pulse are absorbed by it.
//! Clearing WDENINT while the pulse is active resets the device, as the TRM
//! warns. WDOVERRIDE is storage only.
//!
//! The register table differs between devices (`Variant`): SYNCBUSYWD only
//! exists on some.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");
const clk = @import("clocks.zig");
const trace = @import("trace.zig");
const reset_mod = @import("reset.zig");
const pie = @import("pie.zig");

pub const base: memory.Address = 0x007000;
pub const frame_words = 0x2C;

pub const wdcr_wdps = 0x7;
pub const wdcr_wdchk = 0x38;
/// Only valid WDCHK value: any other trips the watchdog.
pub const wdcr_wdchk_valid = 0x28;
pub const wdcr_wddis = 0x40;
pub const wdcr_wdpreclkdiv = 0xF00;
pub const scsr_wdenint = 0x2;
/// WDINTn level: 0 while the interrupt pulse is active.
pub const scsr_wdints = 0x4;
/// Length of the WDINTn pulse, in OSCCLK cycles.
pub const interrupt_pulse_oscclk = 512;
pub const wdwcr_min = 0xFF;
pub const wdwcr_firstkey = 0x100;
pub const wdkey_enable = 0x55;
pub const wdkey_reset = 0xAA;

/// Register tables, see `Watchdog.Regs`.
pub const Layout = enum {
    /// With SYNCBUSYWD.
    f28p65x,
    /// Without SYNCBUSYWD.
    f28004x,
};

/// Watchdog as implemented by a device.
pub const Variant = struct {
    layout: Layout,

    pub const f28p65x: Variant = .{ .layout = .f28p65x };
    pub const f28004x: Variant = .{ .layout = .f28004x };
};

pub const Watchdog = struct {
    /// Defaults to the F28P65x; set both with `.init(variant)`.
    variant: Variant = .f28p65x,
    regs: Regs = .init(.f28p65x),
    /// Source of SYSCLK, which converts CPU cycles into WDCLK counts.
    clocks: *const clk.Clocks,
    /// Progress towards the next count: each CPU cycle adds INTOSC1 Hz, a count
    /// is due every SYSCLK Hz times the WDCLK divider.
    phase: u64 = 0,
    /// 0x55 was written to WDKEY: the next 0xAA clears the counter.
    key_armed: bool = false,
    /// Receives watchdog reset requests. Without it, trips are ignored and the
    /// counter wraps around.
    reset_controller: ?*reset_mod.Controller = null,
    /// Interrupt output (WDINT, PIE WAKE channel), null when not wired.
    interrupt: ?pie.Line = null,
    /// CPU cycles left of the active WDINTn pulse, 0 when inactive.
    pulse_left: u64 = 0,
    /// Bus counter changes are published on, and the `WDCNTR` signal.
    trace: ?*trace.Bus = null,
    counter_signal: trace.SignalId = 0,

    pub const Regs = mmio.LayoutRegisterFile(Layout, .{
        .f28p65x = &.{
            // WDOVERRIDE (bit 0) set at reset, cleared by writing 1. WDINTS read-only,
            // 1 while WDINTn is inactive.
            .{ .name = "SCSR", .offset = 0x22, .reset = 0x5, .w1c = 0x1, .read_only = scsr_wdints },
            .{ .name = "WDCNTR", .offset = 0x23, .read_only = 0xFFFF },
            .{ .name = "WDKEY", .offset = 0x25 },
            .{ .name = "SYNCBUSYWD", .offset = 0x28, .read_only = 0xFFFF },
            // WDCHK must be written as 0b101 and always reads 0.
            .{ .name = "WDCR", .offset = 0x29, .write_only = wdcr_wdchk },
            // FIRSTKEY (bit 8) is read-only.
            .{ .name = "WDWCR", .offset = 0x2A, .read_only = 0x100 },
        },
        .f28004x = &.{
            .{ .name = "SCSR", .offset = 0x22, .reset = 0x5, .w1c = 0x1, .read_only = scsr_wdints },
            .{ .name = "WDCNTR", .offset = 0x23, .read_only = 0xFFFF },
            .{ .name = "WDKEY", .offset = 0x25 },
            .{ .name = "WDCR", .offset = 0x29, .write_only = wdcr_wdchk },
            .{ .name = "WDWCR", .offset = 0x2A, .read_only = 0x100 },
        },
    });

    comptime {
        for (std.enums.values(Layout)) |layout| std.debug.assert(Regs.frameWords(layout) <= frame_words);
    }

    /// Registers the counter as a signal of `bus` and publishes its changes there.
    pub fn connect(self: *Watchdog, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        self.counter_signal = try bus.register(gpa, .{
            .scope = "watchdog",
            .name = "WDCNTR",
            .width = 8,
            .initial = self.regs.get("WDCNTR"),
        });
        self.trace = bus;
    }

    pub fn read(self: *Watchdog, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    /// WDCNTR moves one count at a time, at the times `cyclesUntilChange`
    /// reports: no register is computed from elapsed time.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        _ = offset;
        return false;
    }

    pub fn write(self: *Watchdog, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        if (width == .w32) {
            self.write(offset, value & 0xFFFF, .w16);
            self.write(offset + 1, value >> 16, .w16);
            return;
        }
        if (offset == Regs.offsetOf("WDCR")) {
            const was_enabled = self.enabled();
            self.regs.write(offset, value, width);
            if (was_enabled and value & wdcr_wdchk != wdcr_wdchk_valid) self.trip();
            return;
        }
        if (offset == Regs.offsetOf("SCSR")) {
            self.regs.write(offset, value, width);
            // Leaving interrupt mode with WDINTn active resets the device.
            if (self.pulse_left != 0 and value & scsr_wdenint == 0) {
                self.endPulse();
                if (self.reset_controller) |ctl| ctl.requestReset(.wdrs);
            }
            return;
        }
        self.regs.write(offset, value, width);
        if (offset != Regs.offsetOf("WDKEY")) return;
        switch (value & 0xFF) {
            wdkey_enable => self.key_armed = true,
            wdkey_reset => if (self.key_armed) {
                self.key_armed = false;
                self.service();
            },
            else => {},
        }
    }

    /// Key sequence completed: trips if the window is still closed, then clears
    /// the counter.
    fn service(self: *Watchdog) void {
        const wdwcr = self.regs.get("WDWCR");
        self.regs.set("WDWCR", wdwcr | wdwcr_firstkey);
        const early = self.regs.get("WDCNTR") < wdwcr & wdwcr_min;
        if (early and wdwcr & wdwcr_firstkey != 0 and self.enabled()) self.trip();
        self.setCounter(0);
    }

    /// Watchdog output: reset request, or WDINTn pulse when SCSR.WDENINT is set.
    fn trip(self: *Watchdog) void {
        if (self.regs.get("SCSR") & scsr_wdenint != 0) {
            if (self.pulse_left != 0) return;
            const oscclk = self.clocks.oscclkHz();
            const sysclk = @max(self.clocks.sysclk_hz, 1);
            self.pulse_left = @max(1, std.math.divCeil(u64, interrupt_pulse_oscclk * sysclk, oscclk) catch unreachable);
            self.regs.set("SCSR", self.regs.get("SCSR") & ~@as(u32, scsr_wdints));
            if (self.interrupt) |line| line.raise();
        } else if (self.reset_controller) |ctl| {
            ctl.requestReset(.wdrs);
        }
    }

    fn endPulse(self: *Watchdog) void {
        self.pulse_left = 0;
        self.regs.set("SCSR", self.regs.get("SCSR") | scsr_wdints);
    }

    pub fn tick(self: *Watchdog, cycles: u64) void {
        if (self.pulse_left != 0) {
            if (cycles >= self.pulse_left) self.endPulse() else self.pulse_left -= cycles;
        }
        if (!self.enabled()) return;
        const sysclk = self.clocks.sysclk_hz;
        if (sysclk == 0) return;
        const period = sysclk << self.dividerLog2();
        self.phase += cycles * clk.intosc1_hz;
        if (self.phase < period) return;
        const counts = self.phase / period;
        self.phase %= period;
        const counter = self.regs.get("WDCNTR") + counts;
        self.setCounter(@truncate(counter));
        if (counter > 0xFF) self.trip();
    }

    /// Device reset hook: registers back to reset values (watchdog enabled, no
    /// window), counter cleared, WDINTn inactive.
    pub fn reset(self: *Watchdog, kind: mmio.ResetKind) void {
        _ = kind;
        self.setCounter(0);
        self.regs = .init(self.variant.layout);
        self.phase = 0;
        self.key_armed = false;
        self.pulse_left = 0;
    }

    /// Cycles until the next count or the end of the WDINTn pulse.
    pub fn cyclesUntilChange(self: *const Watchdog) u64 {
        const pulse_end = if (self.pulse_left != 0) self.pulse_left else std.math.maxInt(u64);
        const sysclk = self.clocks.sysclk_hz;
        if (!self.enabled() or sysclk == 0) return pulse_end;
        const period = sysclk << self.dividerLog2();
        return @min(pulse_end, std.math.divCeil(u64, period - self.phase, clk.intosc1_hz) catch unreachable);
    }

    pub fn enabled(self: *const Watchdog) bool {
        return self.regs.get("WDCR") & wdcr_wddis == 0;
    }

    /// WDCLK frequency, truncated to the Hz.
    pub fn wdclkHz(self: *const Watchdog) u64 {
        return clk.intosc1_hz >> self.dividerLog2();
    }

    /// INTOSC1 to WDCLK divider: predivider (WDPRECLKDIV: 0-3 for /512 to /4096,
    /// 8-15 for /2 to /256) times prescaler (WDPS: 0 and 1 for /1, then /2 to /64).
    fn dividerLog2(self: *const Watchdog) u6 {
        const wdcr = self.regs.get("WDCR");
        const prediv: u6 = @intCast((wdcr & wdcr_wdpreclkdiv) >> 8);
        // 4 to 7 are reserved, taken as /512.
        const prediv_log2: u6 = if (prediv >= 8) prediv - 7 else if (prediv <= 3) 9 + prediv else 9;
        const wdps: u6 = @intCast(wdcr & wdcr_wdps);
        const prescale_log2: u6 = if (wdps == 0) 0 else wdps - 1;
        return prediv_log2 + prescale_log2;
    }

    fn setCounter(self: *Watchdog, value: u8) void {
        if (value == self.regs.get("WDCNTR")) return;
        self.regs.set("WDCNTR", value);
        if (self.trace) |bus| bus.publish(self.counter_signal, value);
    }
};

const testing = std.testing;

test "SysCtl_disableWatchdog sequence" {
    const clocks: clk.Clocks = .{};
    var wd: Watchdog = .{ .clocks = &clocks };
    const wdcr = Watchdog.Regs.offsetOf("WDCR");
    try testing.expect(wd.enabled());
    wd.write(wdcr, wd.read(wdcr, .w16) | 0x28 | wdcr_wddis, .w16);
    try testing.expect(!wd.enabled());
    try testing.expectEqual(wdcr_wddis, wd.read(wdcr, .w16));
}

test "WDCLK dividers" {
    const clocks: clk.Clocks = .{};
    var wd: Watchdog = .{ .clocks = &clocks };
    const wdcr = Watchdog.Regs.offsetOf("WDCR");
    // Reset: INTOSC1 / 512.
    try testing.expectEqual(19_531, wd.wdclkHz());
    wd.write(wdcr, 0x0328, .w16);
    try testing.expectEqual(2_441, wd.wdclkHz());
    wd.write(wdcr, 0x0828 | 7, .w16);
    try testing.expectEqual(78_125, wd.wdclkHz());
}

test "counter runs on WDCLK, is cleared by the key sequence, stops when disabled" {
    const TimeBase = @import("timebase.zig").TimeBase;
    var clocks: clk.Clocks = .{};
    var wd: Watchdog = .{ .clocks = &clocks };
    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, clocks.sysclk_hz);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    try wd.connect(testing.allocator, &bus);
    var buffer: [8]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(testing.allocator, .{ .ring = &ring });
    try bus.begin(testing.allocator);

    const wdcntr = Watchdog.Regs.offsetOf("WDCNTR");
    const wdkey = Watchdog.Regs.offsetOf("WDKEY");
    // 2.5 MHz SYSCLK, 10 MHz / 512 WDCLK: 128 cycles per count.
    for (0..127) |_| wd.tick(1);
    try testing.expectEqual(0, wd.read(wdcntr, .w16));
    wd.tick(1);
    try testing.expectEqual(1, wd.read(wdcntr, .w16));
    wd.tick(3 * 128);
    try testing.expectEqual(4, wd.read(wdcntr, .w16));
    // 0xAA alone does nothing.
    wd.write(wdkey, wdkey_reset, .w16);
    try testing.expectEqual(4, wd.read(wdcntr, .w16));
    wd.write(wdkey, wdkey_enable, .w16);
    wd.write(wdkey, wdkey_reset, .w16);
    try testing.expectEqual(0, wd.read(wdcntr, .w16));
    // No reset controller: wraps around.
    wd.tick(257 * 128);
    try testing.expectEqual(1, wd.read(wdcntr, .w16));
    wd.write(Watchdog.Regs.offsetOf("WDCR"), 0x28 | wdcr_wddis, .w16);
    wd.tick(1_000);
    try testing.expectEqual(1, wd.read(wdcntr, .w16));

    const values = [_]u64{ 1, 4, 0, 1 };
    const events = ring.readable();
    try testing.expectEqual(values.len, events.len);
    for (values, events) |value, event| {
        try testing.expectEqual(wd.counter_signal, event.signal);
        try testing.expectEqual(value, event.value);
    }
}

test "counter overflow requests a watchdog reset unless WDENINT is set" {
    const clocks: clk.Clocks = .{};
    var ctl: reset_mod.Controller = .{};
    var wd: Watchdog = .{ .clocks = &clocks, .reset_controller = &ctl };
    // 128 cycles per count at reset.
    wd.tick(255 * 128);
    try testing.expectEqual(255, wd.regs.get("WDCNTR"));
    try testing.expectEqual(null, ctl.request);
    wd.tick(128);
    try testing.expectEqual(.wdrs, ctl.request);

    ctl.request = null;
    wd.reset(.warm);
    try testing.expectEqual(0, wd.regs.get("WDCNTR"));
    try testing.expect(wd.enabled());
    wd.write(Watchdog.Regs.offsetOf("SCSR"), scsr_wdenint, .w16);
    wd.tick(256 * 128);
    try testing.expectEqual(0, wd.regs.get("WDCNTR"));
    try testing.expectEqual(null, ctl.request);
    try testing.expect(wd.pulse_left != 0);
    wd.reset(.warm);
    try testing.expectEqual(0, wd.pulse_left);
}

test "interrupt mode: WDINTn pulse of 512 OSCCLK cycles, PIE raised at its start" {
    // SYSCLK = INTOSC2 / 4 = OSCCLK / 4: 128 CPU cycles per pulse.
    const clocks: clk.Clocks = .{};
    var ctl: reset_mod.Controller = .{};
    var p: pie.Pie = .{};
    p.channel_enables[0] = 1 << 7;
    var wd: Watchdog = .{
        .clocks = &clocks,
        .reset_controller = &ctl,
        .interrupt = .ofRoute(&p, .{ .source = .wake, .group = 1, .channel = 8 }),
    };
    const scsr = Watchdog.Regs.offsetOf("SCSR");
    try testing.expectEqual(scsr_wdints, wd.read(scsr, .w16) & scsr_wdints);
    wd.write(scsr, scsr_wdenint, .w16);
    wd.tick(256 * 128);
    try testing.expectEqual(1, p.takeRequests());
    try testing.expectEqual(1 << 7, p.flags[0]);
    try testing.expectEqual(0, wd.read(scsr, .w16) & scsr_wdints);
    try testing.expectEqual(128, wd.cyclesUntilChange());
    wd.tick(127);
    try testing.expectEqual(0, wd.read(scsr, .w16) & scsr_wdints);
    wd.tick(1);
    try testing.expectEqual(scsr_wdints, wd.read(scsr, .w16) & scsr_wdints);
    try testing.expectEqual(null, ctl.request);
    // Counter wrapped: next trip one full count range later.
    try testing.expectEqual(1, wd.regs.get("WDCNTR"));
    wd.tick(255 * 128);
    try testing.expect(wd.pulse_left != 0);
    // Back to reset mode while WDINTn is active: device reset.
    wd.write(scsr, 0, .w16);
    try testing.expectEqual(.wdrs, ctl.request);
}

test "expiry time follows the predivider and prescaler" {
    const clocks: clk.Clocks = .{ .sysclk_hz = 200_000_000 };
    var ctl: reset_mod.Controller = .{};
    var wd: Watchdog = .{ .clocks = &clocks, .reset_controller = &ctl };
    const wdcr = Watchdog.Regs.offsetOf("WDCR");
    // (WDCR, cycles to overflow at 200 MHz): 256 counts of 20 * divider cycles.
    const cases = [_]struct { u32, u64 }{
        .{ 0x0028, 256 * 20 * 512 },
        // /4096 predivider, /8 prescaler: 839 ms.
        .{ 0x0328 | 4, 256 * 20 * 4096 * 8 },
        // /2 predivider, /1 prescaler.
        .{ 0x0828 | 1, 256 * 20 * 2 },
    };
    for (cases) |case| {
        wd.reset(.warm);
        ctl.request = null;
        wd.write(wdcr, case[0], .w16);
        try testing.expectEqual(case[1], 256 * wd.cyclesUntilChange());
        wd.tick(case[1] - 1);
        try testing.expectEqual(null, ctl.request);
        wd.tick(1);
        try testing.expectEqual(.wdrs, ctl.request);
    }
}

test "service before the window opens resets, the first one excepted" {
    const clocks: clk.Clocks = .{};
    var ctl: reset_mod.Controller = .{};
    var wd: Watchdog = .{ .clocks = &clocks, .reset_controller = &ctl };
    const wdkey = Watchdog.Regs.offsetOf("WDKEY");
    const wdwcr = Watchdog.Regs.offsetOf("WDWCR");
    wd.write(wdwcr, 0x10, .w16);
    try testing.expectEqual(0x10, wd.read(wdwcr, .w16));
    // First service: not checked, sets FIRSTKEY.
    wd.write(wdkey, wdkey_enable, .w16);
    wd.write(wdkey, wdkey_reset, .w16);
    try testing.expectEqual(null, ctl.request);
    try testing.expectEqual(wdwcr_firstkey | 0x10, wd.read(wdwcr, .w16));
    // FIRSTKEY is read-only.
    wd.write(wdwcr, 0x10, .w16);
    try testing.expectEqual(wdwcr_firstkey | 0x10, wd.read(wdwcr, .w16));
    // 128 cycles per count: in window at WDCNTR = 0x10.
    wd.tick(0x10 * 128);
    wd.write(wdkey, wdkey_enable, .w16);
    wd.write(wdkey, wdkey_reset, .w16);
    try testing.expectEqual(null, ctl.request);
    try testing.expectEqual(0, wd.regs.get("WDCNTR"));
    // Out of window: immediate reset.
    wd.tick(0xF * 128);
    wd.write(wdkey, wdkey_enable, .w16);
    try testing.expectEqual(null, ctl.request);
    wd.write(wdkey, wdkey_reset, .w16);
    try testing.expectEqual(.wdrs, ctl.request);

    // Window disabled by a reset.
    ctl.request = null;
    wd.reset(.warm);
    try testing.expectEqual(0, wd.read(wdwcr, .w16));
    for (0..2) |_| {
        wd.write(wdkey, wdkey_enable, .w16);
        wd.write(wdkey, wdkey_reset, .w16);
    }
    try testing.expectEqual(null, ctl.request);
}

test "wrong WDCHK resets while enabled" {
    const clocks: clk.Clocks = .{};
    var ctl: reset_mod.Controller = .{};
    var wd: Watchdog = .{ .clocks = &clocks, .reset_controller = &ctl };
    const wdcr = Watchdog.Regs.offsetOf("WDCR");
    wd.write(wdcr, 0x28 | 2, .w16);
    try testing.expectEqual(null, ctl.request);
    wd.write(wdcr, 0x30 | 2, .w16);
    try testing.expectEqual(.wdrs, ctl.request);

    // Disabled: no reset.
    ctl.request = null;
    wd.reset(.warm);
    wd.write(wdcr, 0x28 | wdcr_wddis, .w16);
    wd.write(wdcr, wdcr_wddis, .w16);
    try testing.expectEqual(null, ctl.request);
    // Re-enabling with wrong bits: was disabled, no reset.
    wd.write(wdcr, 0, .w16);
    try testing.expect(wd.enabled());
    try testing.expectEqual(null, ctl.request);
}
