//! Emulated devices: what differs from one C2000 part to another, gathered in
//! one descriptor per device (optional CPU instruction set extensions, memory
//! map, flash geometry and timings, flash entry point, peripheral instances and
//! model variants, Flash API library, default board preset).
//!
//! The device is selected once at start (board file `device` key) and its
//! descriptor handed to the parts built from it: memory, loader, peripherals,
//! board buses, Flash API model.
//!
//! @date: 11.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const memory = @import("../memory.zig");
const clocks = @import("../clocks.zig");
const reset = @import("../reset.zig");
const watchdog = @import("../watchdog.zig");
const dcc = @import("../dcc.zig");
const flash = @import("../flash.zig");
const gpio = @import("../gpio.zig");
const pie = @import("../pie.zig");
const epwm = @import("../epwm.zig");
const adc = @import("../adc.zig");
const cmpss = @import("../cmpss.zig");
const dac = @import("../dac.zig");
const decode = @import("../decode.zig");
const devid = @import("../devid.zig");
const ti_otp = @import("../ti_otp.zig");

const Address = memory.Address;

pub const f28p65x = @import("f28p65x.zig").device;
pub const f280049 = @import("f28004x.zig").f280049;
pub const f280041 = @import("f28004x.zig").f280041;

/// Main flash array layout, as seen by the flash programming model: `bank_count`
/// banks of `sectors_per_bank` sectors, contiguous from `start`.
pub const FlashGeometry = struct {
    start: Address,
    bank_count: u16,
    sectors_per_bank: u32,
    sector_words: Address,

    pub fn bankWords(self: FlashGeometry) Address {
        return @intCast(self.sectors_per_bank * self.sector_words);
    }

    /// Exclusive end address.
    pub fn end(self: FlashGeometry) u23 {
        return @as(u23, self.start) + @as(u23, self.bank_count) * self.bankWords();
    }

    pub fn contains(self: FlashGeometry, addr: Address) bool {
        return addr >= self.start and addr < self.end();
    }

    /// Index of the sector holding `addr` within its bank; `addr` in flash.
    pub fn sectorInBank(self: FlashGeometry, addr: Address) u32 {
        return (addr - self.start) % self.bankWords() / self.sector_words;
    }

    /// First address of the sector holding `addr`; `addr` in flash.
    pub fn sectorStart(self: FlashGeometry, addr: Address) Address {
        return addr - (addr - self.start) % self.sector_words;
    }
};

/// Typical flash command durations (datasheet flash parameters), during which
/// the flash state machine stays busy.
pub const FlashTiming = struct {
    /// Data programmed per `program_granule_ps`.
    program_granule_words: u16,
    program_granule_ps: u64,
    erase_sector_ps: u64,
};

/// TI Flash API library linked by firmware for the device, modelled by a
/// front-end of the flash state machine model.
pub const FlashApi = enum {
    /// `FAPI_F28P65x_EABI_v3` (`flash_api.zig`).
    f28p65x_v3,
    /// `F021_API_F28004x_FPU32[_EABI]` (`flash_api_f021.zig`).
    f28004x_f021,
};

/// On-chip module instance: name in board files and on the command line
/// (`I2CA`, `MCANA`), signal scope (`mcana`) and register frame base.
pub const Instance = struct {
    name: []const u8,
    scope: []const u8,
    base: Address,
};

/// Instance `name` at `base`; its signal scope is `name` in lower case.
pub fn instance(comptime name: []const u8, base: Address) Instance {
    const scope = comptime blk: {
        var lower: [name.len]u8 = undefined;
        _ = std.ascii.lowerString(&lower, name);
        const final = lower;
        break :blk &final;
    };
    return .{ .name = name, .scope = scope, .base = base };
}

/// Peripheral instances emulated on the device, with their register frame
/// bases. Modules absent from a list are absent from the device; their frames
/// stay plain storage (or unmapped) as in the memory map.
pub const PeripheralSet = struct {
    /// CPU timers 0, 1 and 2, present on every C28x device.
    cpu_timers: [3]Address,
    dccs: []const Address,
    i2c: []const Instance,
    mcan: []const Instance,
    /// DCAN modules (initialization stub only).
    dcan: []const Instance,
    gpio: Gpio,
    /// ePWM modules, in module order (EPWM1 first).
    epwm: Epwm,
    /// ADC modules, in module order (ADCA first).
    adc: Adc,
    /// Comparator subsystem; empty where not modelled.
    cmpss: Cmpss = .{},
    /// Buffered DACs; empty where not modelled.
    dac: Dac = .{},
    /// SPI modules (controller mode), in module order (SPIA first).
    spi: []const Instance = &.{},
    /// FSI transmitters and receivers. Receiver n is in loopback with
    /// transmitter n.
    fsi_tx: []const Instance = &.{},
    fsi_rx: []const Instance = &.{},
    /// Device identification registers and unique ID.
    identity: devid.Identity,
    flash_ctrl: Address,
    flash_ecc: Address,
    /// FLASHCTLSEM, on multi-core devices only.
    flash_semaphore: ?Address,
    /// LPMCR (CPU system registers): low-power mode entered by IDLE.
    lpmcr: Address,
    /// PIE channels of the interrupt sources with a model. Instance sources
    /// index the instance lists above.
    pie_routes: []const pie.Route,
    variants: Variants,

    /// Instance capacities of `Peripherals`.
    pub const max_dccs = 3;
    pub const max_adc = adc.max_instances;
    pub const max_i2c = 2;
    pub const max_mcan = 2;
    pub const max_dcan = 2;
    pub const max_spi = 4;
    pub const max_fsi_tx = 2;
    pub const max_fsi_rx = 4;

    /// Device-specific parameters of the system control and flash wrapper
    /// models (register tables, encodings, limits).
    pub const Variants = struct {
        clocks: clocks.Variant,
        reset: reset.Variant,
        watchdog: watchdog.Variant,
        dcc: dcc.Variant,
        flash: flash.Variant,
    };

    pub const Epwm = struct {
        modules: []const Instance,
        /// PCLKCR0 (CPU system registers), holding TBCLKSYNC.
        pclkcr0: Address,
        sync: epwm.SyncModel,
        /// Pins the module outputs can be muxed to.
        pins: []const epwm.PinRoute = &.{},
    };

    pub const Adc = struct {
        /// `base` is the control frame.
        modules: []const Instance,
        /// Result frames (ADCxRESULT), one per module.
        result_bases: []const Address,
        variant: adc.Variant,
        /// Analog pins shared between ADC channels, as `/`-separated channel
        /// names (`A2/B6`). Any other channel has a pin of its own.
        pin_groups: []const []const u8 = &.{},
    };

    pub const Cmpss = struct {
        /// `base` is the register frame of each module.
        modules: []const Instance = &.{},
        /// Pins the inputs of each module can be wired to, per module.
        inputs: []const cmpss.Inputs = &.{},
        /// Comparator input mux registers (tail of the analog subsystem frame).
        mux: Address = 0,
        /// ePWM X-BAR frame.
        xbar: Address = 0,
    };

    pub const Dac = struct {
        /// Register frame of the module at position 0 (DACA); the others
        /// follow `dac.module_words` apart.
        base: Address = 0,
        modules: []const dac.Module = &.{},
        variant: dac.Variant = .{ .syncsel_mask = 0, .vdac_pin = null },
    };

    pub const Gpio = struct {
        /// Control frame (GPIOCTRL); the data frames follow at fixed offsets.
        base: Address,
        /// Ports present, bit n for port n (A = bit 0).
        ports: u8,
        /// Pins also muxed to GPIO at a position other than 0.
        extra_gpio_mux: []const gpio.ExtraGpioMux = &.{},
    };

    /// Comptime checks: instance counts within capacity, names unique per kind.
    pub fn assertValid(comptime self: PeripheralSet) void {
        std.debug.assert(self.dccs.len <= max_dccs);
        std.debug.assert(self.i2c.len <= max_i2c);
        std.debug.assert(self.mcan.len <= max_mcan);
        std.debug.assert(self.dcan.len <= max_dcan);
        std.debug.assert(self.spi.len <= max_spi);
        std.debug.assert(self.fsi_tx.len <= max_fsi_tx);
        std.debug.assert(self.fsi_rx.len <= max_fsi_rx);
        std.debug.assert(self.epwm.modules.len <= epwm.max_instances);
        std.debug.assert(self.adc.modules.len <= adc.max_instances);
        std.debug.assert(self.adc.modules.len == self.adc.result_bases.len);
        std.debug.assert(self.cmpss.modules.len <= cmpss.max_instances);
        std.debug.assert(self.cmpss.modules.len == self.cmpss.inputs.len);
        std.debug.assert(self.dac.modules.len <= dac.max_instances);
        pie.assertValidRoutes(self.pie_routes);
        for (self.pie_routes) |route| switch (route.source) {
            .timer0, .wake => {},
            .i2c, .i2c_fifo => |i| std.debug.assert(i < self.i2c.len),
            .mcan0, .mcan1 => |i| std.debug.assert(i < self.mcan.len),
            .dcan0, .dcan1 => |i| std.debug.assert(i < self.dcan.len),
            .epwm, .epwm_tz => |i| std.debug.assert(i < self.epwm.modules.len),
            .adc => |a| std.debug.assert(a.module < self.adc.modules.len),
        };
        // Board files name buses `can.<name>` for MCAN and DCAN alike.
        inline for (.{ self.i2c, self.mcan ++ self.dcan }) |list| {
            for (list, 0..) |a, i| for (list[0..i]) |b| std.debug.assert(!std.mem.eql(u8, a.name, b.name));
        }
    }
};

/// Comparator modules named `CMPSS1`, `CMPSS2`... `stride` words apart from
/// `base`.
pub fn cmpssModules(comptime count: usize, base: Address, stride: Address) [count]Instance {
    var modules: [count]Instance = undefined;
    for (&modules, 0..) |*module, i| {
        module.* = instance(std.fmt.comptimePrint("CMPSS{d}", .{i + 1}), base + @as(Address, @intCast(i)) * stride);
    }
    return modules;
}

/// ePWM modules named `EPWM1`, `EPWM2`... at `bases`.
pub fn epwmModules(comptime bases: []const Address) [bases.len]Instance {
    var modules: [bases.len]Instance = undefined;
    for (bases, 0..) |base, i| {
        modules[i] = instance(std.fmt.comptimePrint("EPWM{d}", .{i + 1}), base);
    }
    return modules;
}

/// PIE channel of the interrupt of ePWM modules 1 to `count` (at most 16):
/// group 3, channel n.
pub fn epwmRoutes(comptime count: usize) [count]pie.Route {
    var routes: [count]pie.Route = undefined;
    for (&routes, 0..) |*route, i| {
        route.* = .{ .source = .{ .epwm = @intCast(i) }, .group = 3, .channel = @intCast(i + 1) };
    }
    return routes;
}

/// PIE channels of ADCINT1 to ADCINT4 of the first `count` ADC modules (at
/// most 3): ADCINT1 in group 1 (channel 1 to 3), ADCINT2 to ADCINT4 in group 10
/// (channels 2 to 4 for ADCA, 6 to 8 for ADCB, 10 to 12 for ADCC).
pub fn adcRoutes(comptime count: usize) [4 * count]pie.Route {
    var routes: [4 * count]pie.Route = undefined;
    for (0..count) |module| {
        routes[4 * module] = .{ .source = .{ .adc = .{ .module = module, .int = 0 } }, .group = 1, .channel = module + 1 };
        for (1..4) |int| {
            routes[4 * module + int] = .{
                .source = .{ .adc = .{ .module = module, .int = int } },
                .group = 10,
                .channel = 4 * module + int + 1,
            };
        }
    }
    return routes;
}

/// ePWM trip zone interrupts of the first `count` modules, in group 2.
pub fn epwmTzRoutes(comptime count: usize) [count]pie.Route {
    var routes: [count]pie.Route = undefined;
    for (&routes, 0..) |*route, i| {
        route.* = .{ .source = .{ .epwm_tz = @intCast(i) }, .group = 2, .channel = @intCast(i + 1) };
    }
    return routes;
}

/// Instance of `list` named `name`, ignoring case.
pub fn findInstance(list: []const Instance, name: []const u8) ?usize {
    for (list, 0..) |entry, i| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return i;
    }
    return null;
}

/// Instance names of a list, `<prefix><name>` comma-separated, for diagnostics.
pub const InstanceList = struct {
    instances: []const Instance,
    prefix: []const u8 = "",

    pub fn format(self: InstanceList, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.instances.len == 0) return writer.writeAll("none");
        for (self.instances, 0..) |entry, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.print("{s}{s}", .{ self.prefix, entry.name });
        }
    }
};

pub const Device = struct {
    /// Name used in board files (`device = "F28P65x"`) and reports.
    name: []const u8,
    /// Optional instruction set extensions of the CPU; instructions of the
    /// others trap as illegal instructions.
    cpu_extensions: decode.Extensions,
    /// Memory map of the emulated CPU, sorted by address.
    regions: []const memory.Region,
    flash: FlashGeometry,
    flash_timing: FlashTiming,
    /// Flash API library modelled for the device, null when none is.
    flash_api: ?FlashApi,
    /// Where the boot ROM branches to in "boot to flash" mode.
    flash_entry: Address,
    /// Entry point of `Device_cal`, TI's analog trim routine in OTP or boot ROM
    /// (no ELF symbol: driverlib calls it by address). Calls return at once,
    /// unless `ti_otp` models the trims.
    device_cal: Address,
    /// Trims held by the TI OTP, null when not modelled.
    ti_otp: ?ti_otp.Layout = null,
    peripherals: PeripheralSet,
    /// Board preset (`board.presets`) applied when no board file is given.
    default_preset: []const u8,
};

/// Devices selectable by name.
pub const all = [_]*const Device{ &f28p65x, &f280049, &f280041 };

comptime {
    for (all) |device| device.peripherals.assertValid();
}

/// Device used when the board file does not name one.
pub const default: *const Device = &f28p65x;

/// Device named `name`, ignoring case.
pub fn byName(name: []const u8) ?*const Device {
    for (all) |device| {
        if (std.ascii.eqlIgnoreCase(device.name, name)) return device;
    }
    return null;
}

/// Comma-separated device names, for diagnostics.
pub const NameList = struct {
    pub fn format(_: NameList, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (all, 0..) |device, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.writeAll(device.name);
        }
    }
};

const testing = std.testing;

test "instance scope is its name in lower case" {
    const mcan = instance("MCANA", 0x059000);
    try testing.expectEqualStrings("MCANA", mcan.name);
    try testing.expectEqualStrings("mcana", mcan.scope);
    try testing.expectEqual(1, findInstance(f28p65x.peripherals.mcan, "mcanb"));
    try testing.expectEqual(null, findInstance(f28p65x.peripherals.mcan, "MCANC"));
}

test "lookup by name" {
    try testing.expectEqual(&f28p65x, byName("F28P65x").?);
    try testing.expectEqual(&f28p65x, byName("f28p65X").?);
    try testing.expectEqual(&f280049, byName("f280049").?);
    try testing.expectEqual(&f280041, byName("F280041").?);
    try testing.expectEqual(null, byName("F28004x"));
}

test "flash geometry matches the memory map" {
    for (all) |device| {
        const geometry = device.flash;
        try testing.expectEqual(device.flash_entry, geometry.start);
        var flash_words: u32 = 0;
        for (device.regions) |entry| {
            if (entry.kind != .flash) continue;
            try testing.expect(geometry.contains(entry.start));
            flash_words += entry.len;
        }
        try testing.expectEqual(geometry.end() - geometry.start, flash_words);
    }
}

test "every device's peripheral frames and Device_cal are mapped" {
    for (all) |device| {
        const set = device.peripherals;
        var bases: std.ArrayList(Address) = .empty;
        defer bases.deinit(testing.allocator);
        try bases.appendSlice(testing.allocator, &set.cpu_timers);
        try bases.appendSlice(testing.allocator, set.dccs);
        for ([_][]const Instance{ set.i2c, set.mcan, set.dcan, set.spi, set.fsi_tx, set.fsi_rx }) |list| {
            for (list) |entry| try bases.append(testing.allocator, entry.base);
        }
        for (set.adc.modules) |entry| try bases.append(testing.allocator, entry.base);
        try bases.appendSlice(testing.allocator, set.adc.result_bases);
        try bases.appendSlice(testing.allocator, &.{ set.gpio.base, set.flash_ctrl, set.flash_ecc, set.variants.reset.base() });
        if (set.flash_semaphore) |sem| try bases.append(testing.allocator, sem);
        for (bases.items) |base| {
            const region = for (device.regions) |entry| {
                if (entry.contains(base)) break entry;
            } else return error.Unmapped;
            try testing.expectEqual(.peripheral, region.kind);
        }
        const cal = for (device.regions) |entry| {
            if (entry.contains(device.device_cal)) break entry;
        } else return error.Unmapped;
        try testing.expect(cal.kind == .otp or cal.kind == .rom);
    }
}

test "F28004x flash sizes" {
    try testing.expectEqual(0x0A0000, f280049.flash.end());
    try testing.expectEqual(0x090000, f280041.flash.end());
    try testing.expectEqual(15, f280041.flash.sectorInBank(0x08F000));
    try testing.expectEqual(1, f280049.flash.sectorInBank(0x091FFF));
}

test "F28P65x flash geometry matches its memory map" {
    const geometry = f28p65x.flash;
    try testing.expectEqual(0x080000, geometry.start);
    try testing.expectEqual(0x20000, geometry.bankWords());
    try testing.expectEqual(0x120000, geometry.end());
    try testing.expectEqual(f28p65x.flash_entry, geometry.start);
    var flash_words: u32 = 0;
    for (f28p65x.regions) |entry| {
        if (entry.kind != .flash) continue;
        try testing.expect(geometry.contains(entry.start));
        flash_words += entry.len;
    }
    try testing.expectEqual(geometry.end() - geometry.start, flash_words);
    try testing.expectEqual(32, geometry.sectorInBank(0x0A0000 + 32 * 0x400 + 5));
    try testing.expectEqual(0x0A8000, geometry.sectorStart(0x0A83FF));
}
