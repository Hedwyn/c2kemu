//! GPIO module: pin configuration and data registers, and the output pin levels
//! they produce.
//!
//! Firmware drives pins through the data registers (GPxDAT and the
//! GPxSET/GPxCLEAR/GPxTOGGLE shortcuts); each change of a pin level is published
//! on the trace bus, which is how the outside world observes the emulated board
//! (an LED blinking, a chip select toggling). Pins are the `gpio` scope signals
//! `GPIO0` to `GPIO255`.
//!
//! A pin is driven by its output latch when it is configured as an output (GPxDIR)
//! and muxed to GPIO (GPxMUX and GPxGMUX fields both 0, or a device-specific
//! mux position, `Gpio.extra_gpio_mux`). A pin muxed to a peripheral output
//! follows the level the peripheral drives there (`setPeripheralLevel`),
//! whatever GPxDIR says. Every other pin reads 0: inputs are not connected to
//! anything, pull-ups and open-drain outputs are not emulated. Control registers (qualification,
//! pad, core select, lock) are plain storage: GPxLOCK does not lock anything and
//! the core selection is ignored, CPU1 owns every pin.
//!
//! @date: 27.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const trace = @import("trace.zig");

/// Ports A to H, 32 pins each. Devices may implement a subset (`Gpio.ports`).
pub const port_count = 8;

/// The control (GPIOCTRL), data (GPIODATA) and data read (GPIODATAREAD) frames
/// are attached as a single device, with nothing else in between.
pub const ctrl_offset: mmio.Offset = 0x000;
pub const data_offset: mmio.Offset = 0x300;
pub const data_read_offset: mmio.Offset = 0x380;
pub const frame_words = data_read_offset + port_words_data_read * port_count;

const port_words_ctrl = 0x40;
const port_words_data = 0x8;
const port_words_data_read = 0x2;

// 32-bit register offsets within a port, in each frame.
pub const ctrl_mux1 = 0x06;
pub const ctrl_mux2 = 0x08;
pub const ctrl_dir = 0x0A;
pub const ctrl_gmux1 = 0x20;
pub const ctrl_gmux2 = 0x22;
pub const data_dat = 0x0;
pub const data_set = 0x2;
pub const data_clear = 0x4;
pub const data_toggle = 0x6;

pub const pin_count = port_count * 32;

/// Mux position other than 0 selecting plain GPIO on a pin (F28004x GPIO23:
/// position 0 is GPIO23_VSW, the DC-DC switch, and driverlib's `GPIO_23_GPIO23`
/// is position 4).
pub const ExtraGpioMux = struct {
    pin: u8,
    /// GPxGMUX field << 2 | GPxMUX field.
    position: u4,
};

/// Trace signal names, by pin number.
const pin_names = blk: {
    @setEvalBranchQuota(100_000);
    var names: [pin_count][]const u8 = undefined;
    for (&names, 0..) |*name, pin| name.* = std.fmt.comptimePrint("GPIO{d}", .{pin});
    break :blk names;
};

pub const Gpio = struct {
    ctrl: [port_words_ctrl * port_count]u16 = @splat(0),
    latch: [port_count]u32 = @splat(0),
    /// Pin levels, as read back from GPxDAT and GPxDAT_R.
    level: [port_count]u32 = @splat(0),
    /// Levels applied from outside the device (pull-ups, switches, signal
    /// generators), seen by pins the device does not drive.
    external: [port_count]u32 = @splat(0),
    /// Ports present on the device, bit n for port n (A = bit 0). Absent ports
    /// ignore writes and read 0; their pins are not signals.
    ports: u8 = 0xFF,
    /// Pins also driven as GPIO at another mux position.
    extra_gpio_mux: []const ExtraGpioMux = &.{},
    /// Bus pin changes are published on.
    trace: ?*trace.Bus = null,
    /// Signal of pin 0 of each present port; the 32 pins of a port have
    /// consecutive signal ids.
    port_signals: [port_count]trace.SignalId = @splat(0),
    /// Per pin, bit n for mux position n (GMUX << 2 | MUX): a peripheral
    /// output is attached there, and the level it drives.
    peripheral_claim: [pin_count]u16 = @splat(0),
    peripheral_level: [pin_count]u16 = @splat(0),

    /// Registers the pins of the present ports as signals of `bus` and
    /// publishes their changes there.
    pub fn connect(self: *Gpio, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        for (0..port_count) |port| {
            if (!self.hasPort(port)) continue;
            for (0..32) |bit| {
                const pin = port * 32 + bit;
                const id = try bus.register(gpa, .{ .scope = "gpio", .name = pin_names[pin], .initial = @intFromBool(self.pinLevel(@intCast(pin))) });
                if (bit == 0) self.port_signals[port] = id;
            }
        }
        self.trace = bus;
    }

    /// Signal of GPIO `pin`, null when its port is absent.
    pub fn pinSignal(self: *const Gpio, pin: u8) ?trace.SignalId {
        const port = pin / 32;
        if (!self.hasPort(port)) return null;
        return self.port_signals[port] + pin % 32;
    }

    /// Attaches a peripheral output (low) to `pin` at mux position `position`.
    pub fn claimPeripheral(self: *Gpio, pin: u8, position: u4) void {
        if (!self.hasPort(pin / 32)) return;
        self.peripheral_claim[pin] |= @as(u16, 1) << position;
    }

    /// The peripheral output attached to `pin` at `position` drives `level`
    /// from CPU cycle `cycle` (the current one when null); the pin follows it
    /// while muxed there.
    pub fn setPeripheralLevel(self: *Gpio, pin: u8, position: u4, level: bool, cycle: ?u64) void {
        if (!self.hasPort(pin / 32)) return;
        const bit = @as(u16, 1) << position;
        self.peripheral_claim[pin] |= bit;
        self.peripheral_level[pin] = (self.peripheral_level[pin] & ~bit) | if (level) bit else 0;
        self.updateAt(pin / 32, cycle);
    }

    /// The outside world applies `level` to `pin` from CPU cycle `cycle` (the
    /// current one when null). The device reads it on pins it does not drive.
    pub fn setExternalLevel(self: *Gpio, pin: u8, level: bool, cycle: ?u64) void {
        const port = pin / 32;
        if (!self.hasPort(port)) return;
        const bit = @as(u32, 1) << @intCast(pin % 32);
        self.external[port] = (self.external[port] & ~bit) | if (level) bit else 0;
        self.updateAt(port, cycle);
    }

    fn hasPort(self: *const Gpio, port: usize) bool {
        return self.ports >> @intCast(port) & 1 != 0;
    }

    pub fn read(self: *Gpio, offset: mmio.Offset, width: mmio.Width) u32 {
        return switch (width) {
            .w16 => self.readWord(offset),
            .w32 => self.readWord(offset & ~@as(mmio.Offset, 1)) | @as(u32, self.readWord(offset | 1)) << 16,
        };
    }

    pub fn write(self: *Gpio, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        switch (width) {
            .w16 => self.writeWord(offset, @truncate(value)),
            .w32 => {
                const even = offset & ~@as(mmio.Offset, 1);
                if (even >= data_offset and even < data_read_offset) {
                    // Applied at once, so a 32-bit toggle emits its events once.
                    self.writeData(even - data_offset, value, 0xFFFF_FFFF);
                } else {
                    self.writeWord(even, @truncate(value));
                    self.writeWord(even + 1, @truncate(value >> 16));
                }
            },
        }
    }

    /// Device reset hook: every pin back to an undriven input, level changes
    /// reported.
    pub fn reset(self: *Gpio, kind: mmio.ResetKind) void {
        _ = kind;
        self.ctrl = @splat(0);
        self.latch = @splat(0);
        for (0..port_count) |port| self.update(port);
    }

    /// Level of GPIO `pin`.
    pub fn pinLevel(self: *const Gpio, pin: u8) bool {
        return self.level[pin / 32] >> @intCast(pin % 32) & 1 != 0;
    }

    fn readWord(self: *Gpio, offset: mmio.Offset) u16 {
        if (offset < data_offset) {
            return if (offset < self.ctrl.len) self.ctrl[offset] else 0;
        }
        if (offset < data_read_offset) {
            const rel = offset - data_offset;
            if (rel >= port_words_data * port_count) return 0;
            // SET/CLEAR/TOGGLE read as 0.
            if (rel % port_words_data >= 2) return 0;
            return half(self.level[rel / port_words_data], rel);
        }
        const rel = offset - data_read_offset;
        if (rel >= port_words_data_read * port_count) return 0;
        return half(self.level[rel / port_words_data_read], rel);
    }

    fn writeWord(self: *Gpio, offset: mmio.Offset, value: u16) void {
        if (offset < data_offset) {
            if (offset >= self.ctrl.len or !self.hasPort(offset / port_words_ctrl)) return;
            self.ctrl[offset] = value;
            self.update(offset / port_words_ctrl);
        } else if (offset < data_read_offset) {
            const high = offset % 2 != 0;
            const v: u32 = value;
            self.writeData((offset - data_offset) & ~@as(mmio.Offset, 1), if (high) v << 16 else v, if (high) 0xFFFF_0000 else 0x0000_FFFF);
        }
        // GPxDAT_R is read-only.
    }

    /// Applies a write of `value` to the bits selected by `lanes` of the data
    /// register at even offset `rel` from the data frame.
    fn writeData(self: *Gpio, rel: mmio.Offset, value: u32, lanes: u32) void {
        if (rel >= port_words_data * port_count) return;
        const port = rel / port_words_data;
        if (!self.hasPort(port)) return;
        const bits = value & lanes;
        const latch = &self.latch[port];
        switch (rel % port_words_data) {
            data_dat => latch.* = (latch.* & ~lanes) | bits,
            data_set => latch.* |= bits,
            data_clear => latch.* &= ~bits,
            data_toggle => latch.* ^= bits,
            else => unreachable,
        }
        self.update(port);
    }

    fn ctrl32(self: *const Gpio, port: usize, reg: usize) u32 {
        const i = port * port_words_ctrl + reg;
        return self.ctrl[i] | @as(u32, self.ctrl[i + 1]) << 16;
    }

    /// Pins of `port` whose MUX and GMUX fields select GPIO.
    fn gpioMuxed(self: *const Gpio, port: usize) u32 {
        // Two bits per pin, pins 0-15 in MUX1/GMUX1 and 16-31 in MUX2/GMUX2.
        const lo = self.ctrl32(port, ctrl_mux1) | self.ctrl32(port, ctrl_gmux1);
        const hi = self.ctrl32(port, ctrl_mux2) | self.ctrl32(port, ctrl_gmux2);
        var mask: u32 = 0;
        for (0..16) |i| {
            const shift: u5 = @intCast(2 * i);
            if (lo >> shift & 3 == 0) mask |= @as(u32, 1) << @intCast(i);
            if (hi >> shift & 3 == 0) mask |= @as(u32, 1) << @intCast(i + 16);
        }
        for (self.extra_gpio_mux) |extra| {
            if (extra.pin / 32 != port) continue;
            const bit = extra.pin % 32;
            const mux_reg: usize = if (bit < 16) ctrl_mux1 else ctrl_mux2;
            const gmux_reg: usize = if (bit < 16) ctrl_gmux1 else ctrl_gmux2;
            const shift: u5 = @intCast(2 * (bit % 16));
            const position = (self.ctrl32(port, gmux_reg) >> shift & 3) << 2 | (self.ctrl32(port, mux_reg) >> shift & 3);
            if (position == extra.position) mask |= @as(u32, 1) << @intCast(bit);
        }
        return mask;
    }

    /// Mux position (GMUX << 2 | MUX) of pin `bit` of `port`.
    fn muxPosition(self: *const Gpio, port: usize, bit: usize) u4 {
        const mux_reg: usize = if (bit < 16) ctrl_mux1 else ctrl_mux2;
        const gmux_reg: usize = if (bit < 16) ctrl_gmux1 else ctrl_gmux2;
        const shift: u5 = @intCast(2 * (bit % 16));
        return @intCast((self.ctrl32(port, gmux_reg) >> shift & 3) << 2 | (self.ctrl32(port, mux_reg) >> shift & 3));
    }

    /// Pins of `port` whose peripheral output is attached at their current
    /// mux position, and the levels these drive.
    fn peripheralDriven(self: *const Gpio, port: usize) struct { mask: u32, level: u32 } {
        var mask: u32 = 0;
        var level: u32 = 0;
        for (0..32) |bit| {
            const pin = port * 32 + bit;
            if (self.peripheral_claim[pin] == 0) continue;
            const position: u4 = self.muxPosition(port, bit);
            if (self.peripheral_claim[pin] >> position & 1 == 0) continue;
            mask |= @as(u32, 1) << @intCast(bit);
            if (self.peripheral_level[pin] >> position & 1 != 0) level |= @as(u32, 1) << @intCast(bit);
        }
        return .{ .mask = mask, .level = level };
    }

    /// Recomputes the pin levels of `port` and reports those that changed.
    fn update(self: *Gpio, port: usize) void {
        self.updateAt(port, null);
    }

    /// `update` for changes dated `cycle` (the current cycle when null).
    fn updateAt(self: *Gpio, port: usize, cycle: ?u64) void {
        const driven = self.ctrl32(port, ctrl_dir) & self.gpioMuxed(port);
        const peripheral = self.peripheralDriven(port);
        // Pins the device drives show its latch, the others the outside world.
        const pad = (self.latch[port] & driven) | (self.external[port] & ~driven);
        const level = (pad & ~peripheral.mask) | peripheral.level;
        var changed = level ^ self.level[port];
        self.level[port] = level;
        const bus = self.trace orelse return;
        if (!bus.started) return;
        const at = cycle orelse bus.time_base.cycles.*;
        while (changed != 0) : (changed &= changed - 1) {
            const bit: u5 = @intCast(@ctz(changed));
            bus.publishAt(self.port_signals[port] + bit, level >> bit & 1, at, bus.time_base.psAt(at));
        }
    }

    fn half(v: u32, rel: mmio.Offset) u16 {
        return @truncate(if (rel % 2 != 0) v >> 16 else v);
    }
};

// Tests.

const testing = std.testing;
const TimeBase = @import("timebase.zig").TimeBase;

/// GPIO connected to a trace bus, recording pin changes in a ring.
const Bench = struct {
    cycles: u64 = 0,
    time: TimeBase = undefined,
    bus: trace.Bus = undefined,
    gpio: Gpio = .{},
    buffer: [16]trace.Event = undefined,
    ring: trace.Ring = undefined,

    fn init(self: *Bench) !void {
        self.time = .init(&self.cycles, 100_000_000);
        self.bus = .init(&self.time);
        self.ring = .init(&self.buffer);
        try self.gpio.connect(testing.allocator, &self.bus);
        try self.bus.subscribe(testing.allocator, .{ .ring = &self.ring });
        try self.bus.begin(testing.allocator);
    }

    fn deinit(self: *Bench) void {
        self.bus.deinit(testing.allocator);
    }

    /// Never wraps: the tests publish fewer events than the ring holds.
    fn events(self: *const Bench) []const trace.Event {
        return self.ring.readable();
    }

    fn expectEvents(self: *const Bench, expected: []const struct { u64, u8, u1 }) !void {
        const actual = self.events();
        try testing.expectEqual(expected.len, actual.len);
        for (expected, actual) |e, ev| {
            try testing.expectEqual(e[0], ev.cycle);
            try testing.expectEqual(self.gpio.pinSignal(e[1]).?, ev.signal);
            try testing.expectEqual(e[2], ev.value);
        }
    }
};

const gpadat = data_offset + data_dat;
const gpaset = data_offset + data_set;
const gpaclear = data_offset + data_clear;
const gpatoggle = data_offset + data_toggle;
const gpadat_r = data_read_offset;

test "output latch drives GPIO-muxed output pins only" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const gpio = &bench.gpio;

    // Latch set while the pin is still an input: no change on the pin.
    gpio.write(gpaset, 0x1000, .w32);
    try testing.expectEqual(0, gpio.read(gpadat, .w32));
    bench.cycles = 10;
    gpio.write(ctrl_offset + ctrl_dir, 0x1000, .w32);
    try testing.expectEqual(0x1000, gpio.read(gpadat, .w32));
    try testing.expectEqual(0x1000, gpio.read(gpadat_r, .w32));
    // Muxed to a peripheral.
    bench.cycles = 15;
    gpio.write(ctrl_offset + ctrl_gmux1, 0x1 << 24, .w32);
    try testing.expectEqual(0, gpio.read(gpadat, .w32));

    try bench.expectEvents(&.{ .{ 10, 12, 1 }, .{ 15, 12, 0 } });
}

test "extra GPIO mux position (F28004x GPIO23)" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const gpio = &bench.gpio;
    gpio.extra_gpio_mux = &.{.{ .pin = 23, .position = 4 }};
    gpio.write(gpaset, 1 << 23, .w32);
    gpio.write(ctrl_offset + ctrl_dir, 1 << 23, .w32);
    try testing.expectEqual(1 << 23, gpio.read(gpadat, .w32));
    // GPIO_setPinConfig(GPIO_23_GPIO23): GMUX 1, MUX 0.
    gpio.write(ctrl_offset + ctrl_gmux2, 1 << 14, .w32);
    try testing.expectEqual(1 << 23, gpio.read(gpadat, .w32));
    // Other positions select peripherals.
    gpio.write(ctrl_offset + ctrl_mux2, 1 << 14, .w32);
    try testing.expectEqual(0, gpio.read(gpadat, .w32));
}

test "set, clear and toggle registers" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const gpio = &bench.gpio;
    gpio.write(ctrl_offset + ctrl_dir, 0xFFFF_FFFF, .w32);

    gpio.write(gpaset, 0x0001_0003, .w32);
    try testing.expectEqual(0x0001_0003, gpio.read(gpadat, .w32));
    gpio.write(gpaclear, 0x0000_0001, .w32);
    try testing.expectEqual(0x0001_0002, gpio.read(gpadat, .w32));
    gpio.write(gpatoggle, 0x0001_0001, .w32);
    try testing.expectEqual(0x0000_0003, gpio.read(gpadat, .w32));
    // 16-bit write to the high half only affects pins 16-31.
    gpio.write(gpatoggle + 1, 0x0001, .w16);
    try testing.expectEqual(0x0001_0003, gpio.read(gpadat, .w32));
    gpio.write(gpadat, 0x8000_0000, .w32);
    try testing.expectEqual(0x8000_0000, gpio.read(gpadat, .w32));
    try testing.expectEqual(0, gpio.read(gpaset, .w32) | gpio.read(gpaclear, .w32) | gpio.read(gpatoggle, .w32));
    // GPADAT_R is read-only.
    gpio.write(gpadat_r, 0x1, .w32);
    try testing.expectEqual(0x8000_0000, gpio.read(gpadat_r, .w32));
    try testing.expectEqual(11, bench.events().len);
}

test "ports are independent" {
    var gpio: Gpio = .{};
    // GPIO40: port B, pin 8.
    gpio.write(ctrl_offset + port_words_ctrl + ctrl_dir, 0x100, .w32);
    gpio.write(data_offset + port_words_data + data_set, 0x100, .w32);
    try testing.expect(gpio.pinLevel(40));
    try testing.expectEqual(0, gpio.read(gpadat, .w32));
    try testing.expectEqual(0x100, gpio.read(data_read_offset + port_words_data_read, .w32));
}

test "absent ports ignore writes and have no signals" {
    var bench: Bench = .{ .gpio = .{ .ports = 0b1000_0001 } };
    try bench.init();
    defer bench.deinit();
    const gpio = &bench.gpio;
    // Port A, then port H: consecutive signals.
    try testing.expectEqual(gpio.pinSignal(31).? + 1, gpio.pinSignal(224).?);
    try testing.expectEqual(null, gpio.pinSignal(40));
    try testing.expectEqual(64, bench.bus.signals.items.len);
    // GPIO40: port B, absent.
    gpio.write(ctrl_offset + port_words_ctrl + ctrl_dir, 0x100, .w32);
    gpio.write(data_offset + port_words_data + data_set, 0x100, .w32);
    try testing.expect(!gpio.pinLevel(40));
    try testing.expectEqual(0, gpio.read(ctrl_offset + port_words_ctrl + ctrl_dir, .w32));
    // GPIO224: port H, present.
    gpio.write(ctrl_offset + 7 * port_words_ctrl + ctrl_dir, 0x1, .w32);
    gpio.write(data_offset + 7 * port_words_data + data_set, 0x1, .w32);
    try testing.expect(gpio.pinLevel(224));
    try bench.expectEvents(&.{.{ 0, 224, 1 }});
}

test "external levels: read on inputs, overridden by driven pins and peripherals" {
    var bench: Bench = .{};
    try bench.init();
    defer bench.deinit();
    const gpio = &bench.gpio;

    // An input reads the outside world, in both data registers.
    gpio.setExternalLevel(7, true, 4);
    try testing.expectEqual(0x80, gpio.read(gpadat, .w32));
    try testing.expectEqual(0x80, gpio.read(gpadat_r, .w32));
    // A driven pin shows its latch; released, it shows the outside world again.
    gpio.write(ctrl_offset + ctrl_dir, 0x80, .w32);
    try testing.expectEqual(0, gpio.read(gpadat, .w32));
    gpio.write(ctrl_offset + ctrl_dir, 0, .w32);
    try testing.expectEqual(0x80, gpio.read(gpadat, .w32));
    // A peripheral input pin still sees it.
    gpio.write(ctrl_offset + ctrl_mux1, 0x1 << 14, .w32);
    try testing.expectEqual(0x80, gpio.read(gpadat, .w32));
    gpio.write(ctrl_offset + ctrl_mux1, 0, .w32);
    // A device reset keeps the outside world.
    gpio.reset(.power_on);
    try testing.expectEqual(0x80, gpio.read(gpadat, .w32));
    gpio.setExternalLevel(7, false, 9);
    try testing.expectEqual(0, gpio.read(gpadat, .w32));
    // Absent ports ignore it.
    gpio.ports = 0b1;
    gpio.setExternalLevel(40, true, 9);
    try testing.expect(!gpio.pinLevel(40));
    try bench.expectEvents(&.{ .{ 4, 7, 1 }, .{ 0, 7, 0 }, .{ 0, 7, 1 }, .{ 9, 7, 0 } });
}
