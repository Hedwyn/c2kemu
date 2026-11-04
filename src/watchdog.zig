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
//! A counter overflow requests a watchdog reset (WDRS) from the reset controller,
//! unless SCSR.WDENINT selects the interrupt instead (no interrupt is raised,
//! the counter wraps around). The reset is immediate, the 512 OSCCLK cycles
//! reset pulse is not emulated. Writing wrong WDCHK bits to WDCR does not reset
//! the device. The window (WDWCR), WDOVERRIDE and the watchdog interrupt are
//! storage only.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");
const clk = @import("clocks.zig");
const trace = @import("trace.zig");
const reset_mod = @import("reset.zig");

pub const base: memory.Address = 0x007000;
pub const frame_words = 0x2C;

pub const wdcr_wdps = 0x7;
pub const wdcr_wdchk = 0x38;
pub const wdcr_wddis = 0x40;
pub const wdcr_wdpreclkdiv = 0xF00;
pub const scsr_wdenint = 0x2;
pub const wdkey_enable = 0x55;
pub const wdkey_reset = 0xAA;

pub const Watchdog = struct {
    regs: Regs = .init,
    /// Source of SYSCLK, which converts CPU cycles into WDCLK counts.
    clocks: *const clk.Clocks,
    /// Progress towards the next count: each CPU cycle adds INTOSC1 Hz, a count
    /// is due every SYSCLK Hz times the WDCLK divider.
    phase: u64 = 0,
    /// 0x55 was written to WDKEY: the next 0xAA clears the counter.
    key_armed: bool = false,
    /// Receives watchdog reset requests. Without it, the counter wraps around.
    reset_controller: ?*reset_mod.Controller = null,
    /// Bus counter changes are published on, and the `WDCNTR` signal.
    trace: ?*trace.Bus = null,
    counter_signal: trace.SignalId = 0,

    pub const Regs = mmio.RegisterFile(&.{
        // WDOVERRIDE (bit 0) set at reset, cleared by writing 1. WDINTS read-only.
        .{ .name = "SCSR", .offset = 0x22, .reset = 0x1, .w1c = 0x1, .read_only = 0x4 },
        .{ .name = "WDCNTR", .offset = 0x23, .read_only = 0xFFFF },
        .{ .name = "WDKEY", .offset = 0x25 },
        .{ .name = "SYNCBUSYWD", .offset = 0x28, .read_only = 0xFFFF },
        // WDCHK must be written as 0b101 and always reads 0.
        .{ .name = "WDCR", .offset = 0x29, .write_only = wdcr_wdchk },
        // FIRSTKEY (bit 8) is read-only.
        .{ .name = "WDWCR", .offset = 0x2A, .read_only = 0x100 },
    });

    comptime {
        std.debug.assert(Regs.len <= frame_words);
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

    pub fn write(self: *Watchdog, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.regs.write(offset, value, width);
        if (offset != Regs.offsetOf("WDKEY")) return;
        switch (value & 0xFF) {
            wdkey_enable => self.key_armed = true,
            wdkey_reset => if (self.key_armed) {
                self.key_armed = false;
                self.setCounter(0);
            },
            else => {},
        }
    }

    pub fn tick(self: *Watchdog, cycles: u64) void {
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
        if (counter > 0xFF and self.regs.get("SCSR") & scsr_wdenint == 0) {
            if (self.reset_controller) |ctl| ctl.requestReset(.wdrs);
        }
    }

    /// Device reset hook: registers back to reset values (watchdog enabled),
    /// counter cleared.
    pub fn reset(self: *Watchdog, kind: mmio.ResetKind) void {
        _ = kind;
        self.setCounter(0);
        self.regs = .init;
        self.phase = 0;
        self.key_armed = false;
    }

    pub fn cyclesUntilChange(self: *const Watchdog) u64 {
        const sysclk = self.clocks.sysclk_hz;
        if (!self.enabled() or sysclk == 0) return std.math.maxInt(u64);
        const period = sysclk << self.dividerLog2();
        return std.math.divCeil(u64, period - self.phase, clk.intosc1_hz) catch unreachable;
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
}
