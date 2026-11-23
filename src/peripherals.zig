//! Device models of the C28x peripherals, and their attachment to the CPU
//! address space as listed by the device's peripheral set. Peripherals without
//! a model stay plain storage.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");
const dcc = @import("dcc.zig");
const devid = @import("devid.zig");
const clocks = @import("clocks.zig");
const watchdog = @import("watchdog.zig");
const timers = @import("cpu_timers.zig");
const pie = @import("pie.zig");
const epwm = @import("epwm.zig");
const adc = @import("adc.zig");
const cmpss = @import("cmpss.zig");
const dac = @import("dac.zig");
const analog = @import("analog.zig");
const nmi = @import("nmi.zig");
const gpio = @import("gpio.zig");
const flash = @import("flash.zig");
const reset = @import("reset.zig");
const i2c_controller = @import("vbus/i2c/controller.zig");
const can_controller = @import("vbus/can/controller.zig");
const can_bus = @import("vbus/can/bus.zig");
const dcan = @import("vbus/can/dcan.zig");
const spi = @import("spi.zig");
const fsi = @import("fsi.zig");
const trace = @import("trace.zig");
const device = @import("device/root.zig");
const TimeBase = @import("timebase.zig").TimeBase;

const PeripheralSet = device.PeripheralSet;

/// Signal scopes of CPU timers 0 to 2.
const cpu_timer_scopes = [_][]const u8{ "cpu_timer0", "cpu_timer1", "cpu_timer2" };

/// Devices are referenced by address once attached: a `Peripherals` must not
/// move or be freed while its `Memory` is in use.
///
/// Instance arrays are sized for the largest set; only the instances of the
/// attached set are valid (`dccs()`, `i2cs()`, `mcans()`, `dcans()`).
pub const Peripherals = struct {
    clocks: clocks.Clocks = .{},
    gpio: gpio.Gpio = .{},
    flash_ctrl: flash.Ctrl = .{},
    flash_ecc: flash.Ecc = .{},
    identity_registers: devid.Registers = .{},
    /// Attached only when the set has one, see `flashSemaphore`.
    flash_semaphore: flash.FlashSemaphore = .{},
    reset_controller: reset.Controller = .{},
    pie: pie.Pie = .{},
    nmi: nmi.Nmi = .{},
    /// Set by `attach`.
    set: *const PeripheralSet = undefined,
    // The watchdog, CPU timers, DCCs and controllers reference `clocks`, they
    // are created by `attach`.
    watchdog: watchdog.Watchdog = undefined,
    cpu_timers: [3]timers.CpuTimer = undefined,
    timer2_clock_ctl: timers.Timer2ClockCtl = undefined,
    /// ePWM modules, advanced together; `epwm_gate` holds TBCLKSYNC.
    epwm_bank: epwm.Bank = undefined,
    epwm_gate: epwm.ClockGate = undefined,
    /// ADC modules with their frames, and what triggers them from outside.
    adc_instances: [PeripheralSet.max_adc]adc.Adc = undefined,
    adc_controls: [PeripheralSet.max_adc]adc.Control = undefined,
    adc_results: [PeripheralSet.max_adc]adc.Results = undefined,
    adc_router: adc.Router = .{},
    /// Comparator subsystem, input mux and ePWM X-BAR.
    cmpss_bank: cmpss.Bank = undefined,
    cmpss_router: cmpss.Router = undefined,
    /// Buffered DACs, attached as one device.
    dac_bank: dac.Bank = undefined,
    dac_router: dac.Bank.Router = undefined,
    /// Analog input stimuli (board file `[analog]`); mid-scale when empty.
    analog_inputs: analog.Analog = .{},
    dcc_instances: [PeripheralSet.max_dccs]dcc.Dcc = undefined,
    /// Not connected to any bus until `bus` is set.
    i2c_instances: [PeripheralSet.max_i2c]i2c_controller.Controller = undefined,
    /// Not connected to any bus until `attachBus`.
    mcan_instances: [PeripheralSet.max_mcan]can_controller.Controller = undefined,
    /// Not connected to any bus until `attachBus`.
    dcan_instances: [PeripheralSet.max_dcan]dcan.Controller = undefined,
    spi_instances: [PeripheralSet.max_spi]spi.Spi = undefined,
    /// Receiver n is in loopback with transmitter n (see `PeripheralSet.fsi_tx`).
    fsi_tx_instances: [PeripheralSet.max_fsi_tx]fsi.Tx = undefined,
    fsi_rx_instances: [PeripheralSet.max_fsi_rx]fsi.Rx = undefined,

    pub fn attach(self: *Peripherals, mem: *memory.Memory, gpa: std.mem.Allocator, set: *const PeripheralSet) memory.AttachError!void {
        self.set = set;
        const variants = set.variants;
        self.clocks = .init(variants.clocks);
        self.reset_controller = .init(variants.reset);
        self.flash_ctrl = .init(variants.flash);
        self.flash_ecc = .init(variants.flash);
        self.gpio.ports = set.gpio.ports;
        self.gpio.extra_gpio_mux = set.gpio.extra_gpio_mux;
        self.watchdog = .{
            .variant = variants.watchdog,
            .regs = .init(variants.watchdog.layout),
            .clocks = &self.clocks,
            .reset_controller = &self.reset_controller,
        };
        self.cpu_timers = .{
            .{ .clocks = &self.clocks },
            .{ .clocks = &self.clocks },
            .{ .clocks = &self.clocks, .clock_ctl = &self.timer2_clock_ctl },
        };
        self.watchdog.interrupt = pie.lineOf(&self.pie, set.pie_routes, .wake);
        // TINT1 and TINT2 bypass the PIE groups (INT13, INT14) on every device.
        self.cpu_timers[0].interrupt = pie.lineOf(&self.pie, set.pie_routes, .timer0);
        self.cpu_timers[1].interrupt = .ofCpu(&self.pie, .int13);
        self.cpu_timers[2].interrupt = .ofCpu(&self.pie, .int14);
        self.timer2_clock_ctl = .{ .timer2 = &self.cpu_timers[2] };
        self.reset_controller.timer2_clock_ctl = mmio.Device.of(timers.Timer2ClockCtl, &self.timer2_clock_ctl);
        self.epwm_bank = .init(&self.clocks, set.epwm.sync, @intCast(set.epwm.modules.len));
        self.epwm_bank.bind();
        self.epwm_bank.routeOutputs(&self.gpio, set.epwm.pins);
        for (self.epwms(), 0..) |*module, i| {
            module.interrupt = pie.lineOf(&self.pie, set.pie_routes, .{ .epwm = @intCast(i) });
            module.tz_interrupt = pie.lineOf(&self.pie, set.pie_routes, .{ .epwm_tz = @intCast(i) });
        }
        self.epwm_gate = .{ .bank = &self.epwm_bank };
        for (self.adcs(), 0..) |*module, i| {
            module.* = .init(set.adc.variant, @intCast(i), &self.clocks);
            module.analog = &self.analog_inputs;
            for (&module.interrupts, 0..) |*line, int| {
                line.* = pie.lineOf(&self.pie, set.pie_routes, .{ .adc = .{ .module = @intCast(i), .int = @intCast(int) } });
            }
            self.adc_controls[i] = .{ .adc = module };
            self.adc_results[i] = .{ .adc = module };
        }
        self.adc_router = .{ .adcs = self.adcs() };
        self.epwm_bank.adc_router = &self.adc_router;
        self.cmpss_bank.init(&self.clocks, set.cmpss.inputs);
        self.cmpss_bank.analog = &self.analog_inputs;
        self.cmpss_bank.epwm = &self.epwm_bank;
        self.cmpss_router = .{ .bank = &self.cmpss_bank };
        if (set.cmpss.modules.len != 0) self.epwm_bank.cmpss_router = &self.cmpss_router;
        self.dac_bank.init(&self.clocks, set.dac.variant, set.dac.modules);
        self.dac_bank.analog = &self.analog_inputs;
        self.dac_router = .{ .bank = &self.dac_bank };
        if (set.dac.modules.len != 0) self.epwm_bank.dac_router = &self.dac_router;
        for (&self.cpu_timers, 0..) |*timer, i| {
            timer.index = @intCast(i);
            timer.adc_router = &self.adc_router;
        }
        for (self.dccs()) |*module| module.* = .{ .clocks = &self.clocks, .variant = variants.dcc };
        for (self.i2cs(), 0..) |*module, i| module.* = .{ .clocks = &self.clocks, .interrupts = .{
            pie.lineOf(&self.pie, set.pie_routes, .{ .i2c = @intCast(i) }),
            pie.lineOf(&self.pie, set.pie_routes, .{ .i2c_fifo = @intCast(i) }),
        } };
        // The MCAN clock select fields (CLKSRCCTL2, AUXCLKDIVSEL) follow the
        // instance order: MCANA, then MCANB.
        for (self.mcans(), 0..) |*module, i| module.* = .{ .clocks = &self.clocks, .instance = @enumFromInt(i) };
        for (self.mcans(), 0..) |*module, i| module.interrupts = .{
            pie.lineOf(&self.pie, set.pie_routes, .{ .mcan0 = @intCast(i) }),
            pie.lineOf(&self.pie, set.pie_routes, .{ .mcan1 = @intCast(i) }),
        };
        // CLKSRCCTL2 clock select fields: CANA, then CANB.
        for (self.dcans(), 0..) |*module, i| module.* = .{ .clocks = &self.clocks, .instance = @enumFromInt(i), .interrupts = .{
            pie.lineOf(&self.pie, set.pie_routes, .{ .dcan0 = @intCast(i) }),
            pie.lineOf(&self.pie, set.pie_routes, .{ .dcan1 = @intCast(i) }),
        } };

        for (self.spis()) |*module| module.* = .{ .clocks = &self.clocks };
        for (self.fsiRxs()) |*module| module.* = .{};
        for (self.fsiTxs(), 0..) |*module, i| {
            module.* = .{};
            if (i < self.fsiRxs().len) module.loopback_rx = &self.fsiRxs()[i];
        }

        try mem.attach(gpa, clocks.base, self.clocks.frameWords(), mmio.Device.of(clocks.Clocks, &self.clocks));
        try mem.attach(gpa, pie.base, pie.frame_words, mmio.Device.of(pie.Pie, &self.pie));
        self.pie.mem = mem;
        try mem.attach(gpa, watchdog.base, watchdog.frame_words, mmio.Device.of(watchdog.Watchdog, &self.watchdog));
        self.nmi = .{ .pie = &self.pie, .reset_controller = &self.reset_controller };
        try mem.attach(gpa, nmi.base, nmi.frame_words, mmio.Device.of(nmi.Nmi, &self.nmi));
        for (&self.cpu_timers, set.cpu_timers) |*timer, base| {
            try mem.attach(gpa, base, timers.frame_words, mmio.Device.of(timers.CpuTimer, timer));
        }
        for (self.dccs(), set.dccs) |*module, base| {
            try mem.attach(gpa, base, dcc.frame_words, mmio.Device.of(dcc.Dcc, module));
        }
        for (set.epwm.modules, 0..) |entry, i| {
            try mem.attach(gpa, entry.base, epwm.frame_words, mmio.Device.of(epwm.Port, &self.epwm_bank.ports[i]));
        }
        for (self.adcs(), set.adc.modules, set.adc.result_bases, 0..) |*module, entry, result_base, i| {
            _ = module;
            try mem.attach(gpa, entry.base, adc.controlWords(), mmio.Device.of(adc.Control, &self.adc_controls[i]));
            try mem.attach(gpa, result_base, adc.resultWords(set.adc.variant), mmio.Device.of(adc.Results, &self.adc_results[i]));
        }
        // After the ePWM modules: a trip reaches an ePWM that is already advanced.
        for (self.cmpss_bank.active(), set.cmpss.modules, 0..) |*module, entry, i| {
            const frame = if (i == 0) mmio.Device.of(cmpss.Lead, &self.cmpss_bank.lead) else mmio.Device.of(cmpss.Cmpss, module);
            try mem.attach(gpa, entry.base, cmpss.frame_words, frame);
        }
        if (set.cmpss.modules.len != 0) {
            try mem.attach(gpa, set.cmpss.mux, cmpss.Mux.frame_words, mmio.Device.of(cmpss.Mux, &self.cmpss_bank.mux));
            try mem.attach(gpa, set.cmpss.xbar, cmpss.Xbar.frame_words, mmio.Device.of(cmpss.Xbar, &self.cmpss_bank.xbar));
        }
        if (set.dac.modules.len != 0) {
            try mem.attach(gpa, set.dac.base, self.dac_bank.frameWords(), mmio.Device.of(dac.Bank, &self.dac_bank));
        }
        try mem.attach(gpa, set.epwm.pclkcr0, 2, mmio.Device.of(epwm.ClockGate, &self.epwm_gate));
        try mem.attach(gpa, set.gpio.base, gpio.frame_words, mmio.Device.of(gpio.Gpio, &self.gpio));
        self.identity_registers = .init(set.identity, .{});
        try self.identity_registers.attach(mem, gpa, set.identity);
        try mem.attach(gpa, set.flash_ctrl, self.flash_ctrl.frameWords(), mmio.Device.of(flash.Ctrl, &self.flash_ctrl));
        try mem.attach(gpa, set.flash_ecc, self.flash_ecc.frameWords(), mmio.Device.of(flash.Ecc, &self.flash_ecc));
        if (set.flash_semaphore) |base| {
            try mem.attach(gpa, base, flash.FlashSemaphore.frame_words, mmio.Device.of(flash.FlashSemaphore, &self.flash_semaphore));
        }
        try mem.attach(gpa, variants.reset.base(), variants.reset.frameWords(), mmio.Device.of(reset.Controller, &self.reset_controller));
        for (self.i2cs(), set.i2c) |*module, entry| {
            try mem.attach(gpa, entry.base, i2c_controller.frame_words, mmio.Device.of(i2c_controller.Controller, module));
        }
        for (self.mcans(), set.mcan) |*module, entry| {
            try mem.attach(gpa, entry.base, can_controller.frame_words, mmio.Device.of(can_controller.Controller, module));
        }
        for (self.dcans(), set.dcan) |*module, entry| {
            try mem.attach(gpa, entry.base, dcan.frame_words, mmio.Device.of(dcan.Controller, module));
        }
        for (self.spis(), set.spi) |*module, entry| {
            try mem.attach(gpa, entry.base, spi.frame_words, mmio.Device.of(spi.Spi, module));
        }
        for (self.fsiTxs(), set.fsi_tx) |*module, entry| {
            try mem.attach(gpa, entry.base, fsi.frame_words, mmio.Device.of(fsi.Tx, module));
        }
        for (self.fsiRxs(), set.fsi_rx) |*module, entry| {
            try mem.attach(gpa, entry.base, fsi.frame_words, mmio.Device.of(fsi.Rx, module));
        }
        declareLinks(mem, set);
        for (self.adcs(), set.adc.modules) |*module, entry| module.sink = mem.sink(entry.base);
        if (set.cmpss.modules.len != 0) self.cmpss_bank.sink = mem.sink(set.cmpss.modules[0].base);
        if (set.dac.modules.len != 0) self.dac_bank.sink = mem.sink(set.dac.base);
    }

    /// Tells `mem` which devices exchange state with others while they run,
    /// so that it advances only those (`Memory.setLinks`). Devices left out
    /// are advanced along with all the others.
    fn declareLinks(mem: *memory.Memory, set: *const PeripheralSet) void {
        var epwm_bases: [epwm.max_instances]memory.Address = undefined;
        for (set.epwm.modules, 0..) |entry, i| epwm_bases[i] = entry.base;
        var adc_bases: [adc.max_instances]memory.Address = undefined;
        for (set.adc.modules, 0..) |entry, i| adc_bases[i] = entry.base;
        var cmpss_bases: [cmpss.max_instances]memory.Address = undefined;
        for (set.cmpss.modules, 0..) |entry, i| cmpss_bases[i] = entry.base;
        const epwm_list = epwm_bases[0..set.epwm.modules.len];
        const adcs_ = adc_bases[0..set.adc.modules.len];
        const comparators = cmpss_bases[0..set.cmpss.modules.len];

        // ePWM modules advance together, through the frame of the first one
        // (`epwm.Port.tick`), and pulse the ADCs and comparators.
        var epwm_links: [adc.max_instances + cmpss.max_instances + 1]memory.Address = undefined;
        @memcpy(epwm_links[0..adcs_.len], adcs_);
        @memcpy(epwm_links[adcs_.len..][0..comparators.len], comparators);
        var epwm_link_count = adcs_.len + comparators.len;
        if (set.dac.modules.len != 0) {
            epwm_links[epwm_link_count] = set.dac.base;
            epwm_link_count += 1;
        }
        if (epwm_list.len != 0) {
            mem.setLinks(epwm_list[0], epwm_links[0..epwm_link_count]);
            for (epwm_list[1..]) |base| mem.setOwner(base, epwm_list[0]);
        }
        mem.setLinks(set.epwm.pclkcr0, epwm_list);

        // Comparators trip the ePWM modules and share their inputs.
        var cmpss_links: [cmpss.max_instances + epwm.max_instances]memory.Address = undefined;
        @memcpy(cmpss_links[0..comparators.len], comparators);
        @memcpy(cmpss_links[comparators.len..][0..epwm_list.len], epwm_list);
        if (comparators.len != 0) {
            // Advanced together, through the frame of the first one (`cmpss.Lead`).
            mem.setLinks(comparators[0], cmpss_links[0 .. comparators.len + epwm_list.len]);
            for (comparators[1..]) |base| mem.setOwner(base, comparators[0]);
            mem.setLinks(set.cmpss.mux, cmpss_links[0 .. comparators.len + epwm_list.len]);
            mem.setLinks(set.cmpss.xbar, cmpss_links[0 .. comparators.len + epwm_list.len]);
        }

        // The DACs take the period pulses of the ePWM modules: a write can
        // change which pulses reach outside, a read needs them delivered.
        if (set.dac.modules.len != 0 and epwm_list.len != 0) {
            var frame: mmio.Offset = 0;
            for (set.dac.modules) |module| frame = @max(frame, (@as(mmio.Offset, module.index) + 1) * dac.module_words);
            mem.setLinks(set.dac.base, epwm_list);
            mem.setSources(set.dac.base, epwm_list[0..1], .{ .read_from = 0, .write_below = frame });
        }

        // ADC pulses only reach the PIE, which has no time-dependent state.
        for (set.adc.modules, set.adc.result_bases) |entry, result_base| {
            mem.setLinks(entry.base, &.{});
            mem.setLinks(result_base, &.{});
            // Results latch while the module is left behind (`adc.Adc.cyclesUntilObservable`).
            mem.setSources(result_base, &.{entry.base}, .{});
        }
        for (set.cpu_timers) |base| mem.setLinks(base, adcs_);
        mem.setLinks(pie.base, &.{});
        // Pins show the ePWM outputs, which are only brought up to date when
        // an event reaches beyond the modules (`epwm.Port.cyclesUntilObservable`).
        // Reading a pin, or changing what drives it (mux, direction), needs
        // them up to date; the data registers only set the latches.
        mem.setLinks(set.gpio.base, &.{});
        if (epwm_list.len != 0) {
            mem.setSources(set.gpio.base, epwm_list[0..1], .{ .read_from = gpio.data_offset, .write_below = gpio.data_offset });
        }
    }

    /// Registers the signals of every device on `bus`: GPIO pins first, then
    /// SYSCLK, the watchdog counter, CPU timer flags, `cpu.reset`, the PIE group
    /// requests and the MCAN and DCAN interrupt lines.
    pub fn connect(self: *Peripherals, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        try self.gpio.connect(gpa, bus);
        try self.clocks.connect(gpa, bus);
        try self.watchdog.connect(gpa, bus);
        for (&self.cpu_timers, cpu_timer_scopes) |*timer, scope| try timer.connect(gpa, bus, scope);
        try self.reset_controller.connect(gpa, bus);
        try self.pie.connect(gpa, bus);
        var scopes: [epwm.max_instances][]const u8 = undefined;
        for (self.set.epwm.modules, 0..) |entry, i| scopes[i] = entry.scope;
        try self.epwm_bank.connect(gpa, bus, scopes[0..self.set.epwm.modules.len]);
        for (self.adcs(), self.set.adc.modules) |*module, entry| try module.connect(gpa, bus, entry.scope);
        for (self.cmpss_bank.active(), self.set.cmpss.modules) |*module, entry| try module.connect(gpa, bus, entry.scope);
        try self.dac_bank.connect(gpa, bus);
        for (self.mcans(), self.set.mcan) |*module, entry| try module.connect(gpa, bus, entry.scope);
        for (self.dcans(), self.set.dcan) |*module, entry| try module.connect(gpa, bus, entry.scope);
    }

    pub fn epwms(self: *Peripherals) []epwm.Pwm {
        return self.epwm_bank.pwms[0..self.set.epwm.modules.len];
    }

    pub fn adcs(self: *Peripherals) []adc.Adc {
        return self.adc_instances[0..self.set.adc.modules.len];
    }

    /// Identification registers of the board: the device defaults with `overrides`.
    pub fn setIdentity(self: *Peripherals, overrides: devid.Overrides) void {
        self.identity_registers = .init(self.set.identity, overrides);
    }

    pub fn dccs(self: *Peripherals) []dcc.Dcc {
        return self.dcc_instances[0..self.set.dccs.len];
    }

    pub fn i2cs(self: *Peripherals) []i2c_controller.Controller {
        return self.i2c_instances[0..self.set.i2c.len];
    }

    pub fn mcans(self: *Peripherals) []can_controller.Controller {
        return self.mcan_instances[0..self.set.mcan.len];
    }

    pub fn dcans(self: *Peripherals) []dcan.Controller {
        return self.dcan_instances[0..self.set.dcan.len];
    }

    pub fn spis(self: *Peripherals) []spi.Spi {
        return self.spi_instances[0..self.set.spi.len];
    }

    pub fn fsiTxs(self: *Peripherals) []fsi.Tx {
        return self.fsi_tx_instances[0..self.set.fsi_tx.len];
    }

    pub fn fsiRxs(self: *Peripherals) []fsi.Rx {
        return self.fsi_rx_instances[0..self.set.fsi_rx.len];
    }

    /// SPI module named `name` (`SPIA`), ignoring case.
    pub fn spiByName(self: *Peripherals, name: []const u8) ?*spi.Spi {
        return &self.spis()[device.findInstance(self.set.spi, name) orelse return null];
    }

    /// I2C controller named `name` (`I2CA`), ignoring case.
    pub fn i2cByName(self: *Peripherals, name: []const u8) ?*i2c_controller.Controller {
        return &self.i2cs()[device.findInstance(self.set.i2c, name) orelse return null];
    }

    /// MCAN controller named `name` (`MCANA`), ignoring case.
    pub fn mcanByName(self: *Peripherals, name: []const u8) ?*can_controller.Controller {
        return &self.mcans()[device.findInstance(self.set.mcan, name) orelse return null];
    }

    /// CAN module (MCAN or DCAN) named `name` (`MCANA`, `CANA`), ignoring case.
    pub fn canModule(self: *Peripherals, name: []const u8) ?CanModule {
        if (device.findInstance(self.set.mcan, name)) |i| return .{ .name = self.set.mcan[i].name, .controller = .{ .mcan = &self.mcans()[i] } };
        if (device.findInstance(self.set.dcan, name)) |i| return .{ .name = self.set.dcan[i].name, .controller = .{ .dcan = &self.dcans()[i] } };
        return null;
    }

    /// Flash pump semaphore, null on devices without one.
    pub fn flashSemaphore(self: *Peripherals) ?*flash.FlashSemaphore {
        return if (self.set.flash_semaphore != null) &self.flash_semaphore else null;
    }
};

/// CAN module of either kind, as a node of a virtual CAN bus.
pub const CanModule = struct {
    /// Instance name (`MCANA`, `CANA`), also the name of its bus.
    name: []const u8,
    controller: union(enum) {
        mcan: *can_controller.Controller,
        dcan: *dcan.Controller,
    },

    /// Whether the module is already on a bus.
    pub fn attached(self: CanModule) bool {
        return switch (self.controller) {
            inline else => |module| module.bus != null,
        };
    }

    /// Connects the module to `bus`.
    pub fn attachBus(self: CanModule, gpa: std.mem.Allocator, bus: *can_bus.Bus) !void {
        switch (self.controller) {
            inline else => |module| try module.attachBus(gpa, bus),
        }
    }
};

const test_device = &device.f28p65x;

test "led_blink: DCC0 status reads 0 after clearing its flags" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var elf = try elf_mod.Elf.parse(t.allocator, @embedFile("led_blink_elf"));
    defer elf.deinit(t.allocator);
    var mem = try memory.Memory.init(t.allocator, test_device.regions);
    defer mem.deinit(t.allocator);
    var periph: Peripherals = .{};
    try periph.attach(&mem, t.allocator, &test_device.peripherals);

    var cpu = Cpu.init(&mem, try loader.load(&mem, &elf));
    // SysCtl_isPLLValid disables DCC0 right after DCC_clearErrorFlag and
    // DCC_clearDoneFlag, which OR-in each flag.
    const stop: memory.Address = @intCast(elf.findSymbol("DCC_disableModule").?.value);
    try t.expectEqual(.none, try cpu.runUntil(stop, 1_000_000));
    try t.expectEqual(stop, cpu.pc);
    try t.expectEqual(0, try mem.read16(test_device.peripherals.dccs[0] + dcc.Dcc.Regs.offsetOf("STATUS")));
}

test "led_blink: reaches its main loop at 200 MHz with the watchdog disabled" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var elf = try elf_mod.Elf.parse(t.allocator, @embedFile("led_blink_elf"));
    defer elf.deinit(t.allocator);
    var mem = try memory.Memory.init(t.allocator, test_device.regions);
    defer mem.deinit(t.allocator);
    var periph: Peripherals = .{};
    try periph.attach(&mem, t.allocator, &test_device.peripherals);

    var cpu = Cpu.init(&mem, try loader.load(&mem, &elf));
    // GPIO_togglePin is only called from the main loop. An ESTOP0 in
    // SysCtl_setClock (PLL check failed) would stop the run early.
    const stop: memory.Address = @intCast(elf.findSymbol("GPIO_togglePin").?.value);
    try t.expectEqual(.none, try cpu.runUntil(stop, 1_000_000));
    try t.expectEqual(stop, cpu.pc);
    try t.expectEqual(200_000_000, periph.clocks.sysclkHz());
    try t.expect(!periph.watchdog.enabled());
}

test "led_blink: GPIO12 toggles with cycle timestamps" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var elf = try elf_mod.Elf.parse(t.allocator, @embedFile("led_blink_elf"));
    defer elf.deinit(t.allocator);
    var mem = try memory.Memory.init(t.allocator, test_device.regions);
    defer mem.deinit(t.allocator);
    var periph: Peripherals = .{};
    try periph.attach(&mem, t.allocator, &test_device.peripherals);

    var cpu = Cpu.init(&mem, try loader.load(&mem, &elf));
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(t.allocator);
    try periph.gpio.connect(t.allocator, &bus);
    var buffer: [8]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(t.allocator, .{ .ring = &ring, .patterns = &.{"GPIO12"} });
    try bus.begin(t.allocator);

    const toggle: memory.Address = @intCast(elf.findSymbol("GPIO_togglePin").?.value);
    const delay: memory.Address = @intCast(elf.findSymbol("SysCtl_delay").?.value);
    const gpadat = test_device.peripherals.gpio.base + gpio.data_offset + gpio.data_dat;
    for (0..3) |i| {
        try t.expectEqual(.none, try cpu.runUntil(toggle, cpu.cycles + 1_000_000));
        try t.expectEqual(.none, try cpu.runUntil(delay, cpu.cycles + 1_000));
        try t.expectEqual(delay, cpu.pc);
        try t.expectEqual(i + 1, ring.readable().len);
        try t.expectEqual(i % 2 == 0, try mem.read32(gpadat) & 0x1000 != 0);
        // Shortens the main loop delay (loop count in ACC) to keep the test fast.
        cpu.acc = 10;
    }
    const events = ring.readable();
    for (events, 0..) |event, i| {
        try t.expectEqual(periph.gpio.pinSignal(12).?, event.signal);
        try t.expectEqual(@intFromBool(i % 2 == 0), event.value);
        if (i > 0) try t.expect(event.cycle > events[i - 1].cycle);
    }
}

test "led_blink COFF build (F28004x): runs to main by its C name, toggles its LED" {
    const t = std.testing;
    const coff = @import("coff.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;
    const f28004x = &device.f280049;

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try coff.parse(arena, @embedFile("led_blink_coff"));
    var mem = try memory.Memory.init(arena, f28004x.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &f28004x.peripherals);
    // LAUNCHXL-F280049C crystal.
    periph.clocks.xtal_hz = 20_000_000;
    var cpu = Cpu.init(&mem, try loader.load(&mem, &elf));
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;

    // As `--stop_at main`: `_main` in the symbol table.
    const main_fn: memory.Address = @intCast(elf.findSymbol("main").?.value);
    try t.expectEqual(.none, try cpu.runUntil(main_fn, 1_000_000));
    try t.expectEqual(main_fn, cpu.pc);

    // LED1 of the LaunchPad: GPIO23.
    const toggle: memory.Address = @intCast(elf.findSymbol("GPIO_togglePin").?.value);
    const delay: memory.Address = @intCast(elf.findSymbol("SysCtl_delay").?.value);
    const gpadat = f28004x.peripherals.gpio.base + gpio.data_offset + gpio.data_dat;
    for (0..2) |i| {
        try t.expectEqual(.none, try cpu.runUntil(toggle, cpu.cycles + 1_000_000));
        try t.expectEqual(.none, try cpu.runUntil(delay, cpu.cycles + 1_000));
        try t.expectEqual(i % 2 == 0, try mem.read32(gpadat) & (1 << 23) != 0);
        // Shortens the main loop delay (loop count in ACC) to keep the test fast.
        cpu.acc = 10;
    }
    try t.expectEqual(0, mem.ignored_writes);
}

test "led_blink: SysCtl_delay costs 5 cycles per count between GPIO12 toggles" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var elf = try elf_mod.Elf.parse(t.allocator, @embedFile("led_blink_elf"));
    defer elf.deinit(t.allocator);
    var mem = try memory.Memory.init(t.allocator, test_device.regions);
    defer mem.deinit(t.allocator);
    var periph: Peripherals = .{};
    try periph.attach(&mem, t.allocator, &test_device.peripherals);

    var cpu = Cpu.init(&mem, try loader.load(&mem, &elf));
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(t.allocator);
    try periph.gpio.connect(t.allocator, &bus);
    var buffer: [4]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(t.allocator, .{ .ring = &ring, .patterns = &.{"GPIO12"} });
    try bus.begin(t.allocator);

    // led_blink is linked to RAM (SysCtl_delay in RAMM0): all fetches are zero wait state.
    // The first GPIO12 event is Board_initLed driving the LED off, then toggles.
    const half_period_counts = 20_000_000;
    while (ring.readable().len < 3) {
        try t.expectEqual(.none, try cpu.run(cpu.cycles + 1_000_000));
        try t.expect(cpu.cycles < 3 * 5 * half_period_counts);
    }
    // Loop overhead between the two GPATOGGLE stores:
    // * SysCtl_delay exit: last SUBB (1) + BF not taken (4) + LRETR (4)
    // * main loop: SB (4), MOVB (1), LCR GPIO_togglePin (4), then MOV AL/AH (2), LCR SysCtl_delay (4)
    // * GPIO_togglePin: 16 single-cycle instructions before the store, store + SUBB SP (2) + LRETR (4)
    const events = ring.readable();
    try t.expectEqual(5 * half_period_counts + 46, events[1].cycle - events[0].cycle);
    // Both toggles at 200 MHz: 5 ns per cycle, half period ~0.5 s.
    try t.expectEqual(200_000_000, time.hz);
    try t.expectEqual((5 * half_period_counts + 46) * 5_000, events[1].time_ps - events[0].time_ps);
}

test "flash_blink: boots from flash, copies its RAM functions, blinks like led_blink" {
    try runFlashBlink(@embedFile("flash_blink_elf"), test_device.flash_entry);
}

test "flash_blink linked for an application slot: runs from its entry point without bootloader" {
    try runFlashBlink(@embedFile("flash_blink_slot_elf"), 0x88000);
}

/// Runs `flash_blink` (ELF `.out`) from the start address `--boot auto` picks,
/// expected to be `entry`, up to its third LED change.
fn runFlashBlink(bytes: []const u8, entry: memory.Address) !void {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, bytes);
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    _ = try loader.load(&mem, &elf);
    try t.expectEqual(entry, try loader.entryPoint(&elf, .auto, test_device.flash_entry));

    // .TI.ramfunc: loaded in flash, run from RAMD0, copied by _c_int00 (BINIT).
    const ramfunc = for (elf.segments) |segment| {
        if (segment.kind == elf_mod.pt_load and segment.data.len != 0 and segment.vaddr != segment.paddr) break segment;
    } else return error.TestMissingRamfunc;
    const words = ramfunc.data.len / 2;
    try t.expectEqual(0, try mem.read16(@intCast(ramfunc.vaddr)));

    var cpu = Cpu.init(&mem, entry);
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    try periph.gpio.connect(arena, &bus);
    try mem.connect(arena, &bus);
    var buffer: [4]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(arena, .{ .ring = &ring, .patterns = &.{ "GPIO12", "memory.*" } });
    try bus.begin(arena);

    const main: memory.Address = @intCast(elf.findSymbol("main").?.value);
    try t.expectEqual(.none, try cpu.runUntil(main, 1_000_000));
    try t.expectEqual(main, cpu.pc);
    for (0..words) |k| {
        const offset: memory.Address = @intCast(k);
        try t.expectEqual(try mem.read16(@intCast(ramfunc.paddr + offset)), try mem.read16(@intCast(ramfunc.vaddr + offset)));
    }

    // Same SysCtl_delay(20,000,000) half period as led_blink (5 * counts + 46
    // cycles there); only the loop overhead around it differs.
    // The first GPIO12 event is Board_initLed driving the LED off, then toggles.
    const half_period_counts = 20_000_000;
    while (ring.readable().len < 3) {
        try t.expectEqual(.none, try cpu.run(cpu.cycles + 1_000_000));
        try t.expect(cpu.cycles < 3 * 5 * half_period_counts);
    }
    // Board_init: 4 wait states, prefetch and cache on, 200 MHz.
    try t.expectEqual(4, periph.flash_ctrl.waitStates());
    try t.expect(periph.flash_ctrl.prefetchEnabled() and periph.flash_ctrl.cacheEnabled());
    try t.expect(periph.flash_ecc.enabled());
    try t.expectEqual(200_000_000, periph.clocks.sysclkHz());

    const events = ring.readable();
    for (events) |event| try t.expectEqual(periph.gpio.pinSignal(12).?, event.signal);
    // Loop overhead: 22 cycles at -O4 (GPIO_togglePin inlined), 46 for led_blink.
    try t.expectEqual(5 * half_period_counts + 22, events[2].cycle - events[1].cycle);
    // No CPU write hit flash.
    try t.expectEqual(0, mem.ignored_writes);
}

test "device reset: RAM kept by a warm reset, cleared by POR, RESC shows the cause" {
    const t = std.testing;
    const Cpu = @import("cpu.zig").Cpu;

    var mem = try memory.Memory.init(t.allocator, test_device.regions);
    defer mem.deinit(t.allocator);
    var periph: Peripherals = .{};
    try periph.attach(&mem, t.allocator, &test_device.peripherals);
    const ram: memory.Address = 0xB000;
    const ctl = &periph.reset_controller;
    const reset_base = test_device.peripherals.variants.reset.base();
    const resc = reset_base + ctl.regs.find("RESC").?;
    const flags = test_device.peripherals.variants.reset.simreset_flags.?;
    var cpu = Cpu.init(&mem, 0x8000);
    cpu.reset_controller = &periph.reset_controller;
    try t.expectEqual(reset.resc_por | reset.resc_xrsn_pin_status, try mem.read32(resc));

    for (0..4) |i| try mem.write16(ram + @as(memory.Address, @intCast(i)), 0xA5A5);
    try mem.write16(clocks.base + clocks.Clocks.Regs.offsetOf("SYSCLKDIVSEL"), 0);
    try mem.write16(watchdog.base + watchdog.Watchdog.Regs.offsetOf("WDCR"), 0x28 | watchdog.wdcr_wddis);
    try mem.write32(reset_base + ctl.regs.find("RESCCLR").?, reset.resc_por);
    cpu.acc = 0x1234;
    cpu.pc = 0x8100;
    try mem.write16(cpu.pc, 0x7700); // NOP

    // SIMRESET.CPU1RSn: applied at the end of the next instruction.
    try mem.write32(reset_base + ctl.regs.find("SIMRESET").?, reset.simreset_key.value | reset.simreset_cpu1rsn);
    _ = try cpu.step();
    try t.expectEqual(0x8000, cpu.pc);
    try t.expectEqual(0, cpu.acc);
    try t.expectEqual(0xA5A5, try mem.read16(ram + 3));
    try t.expectEqual(flags.cpu1rsn | reset.resc_xrsn_pin_status, try mem.read32(resc));
    try t.expect(periph.watchdog.enabled());
    try t.expectEqual(2_500_000, periph.clocks.sysclkHz());

    cpu.reset(.wdrs);
    try t.expectEqual(0xA5A5, try mem.read16(ram));
    try t.expectEqual(flags.cpu1rsn | reset.resc_wdrsn | reset.resc_xrsn_pin_status, try mem.read32(resc));

    cpu.reset(.por);
    try t.expectEqual(0, try mem.read16(ram));
    try t.expectEqual(reset.resc_por | reset.resc_xrsn_pin_status, try mem.read32(resc));
    try t.expectEqual(3, ctl.reset_count);
}

test "watchdog_reset: boot record kept across watchdog resets, reset by POR" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, @embedFile("watchdog_reset_elf"));
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    _ = try loader.load(&mem, &elf);
    var cpu = Cpu.init(&mem, try loader.entryPoint(&elf, .auto, test_device.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    try periph.connect(arena, &bus);
    var buffer: [16]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(arena, .{ .ring = &ring, .patterns = &.{"cpu.reset"} });
    try bus.begin(arena);

    // BootRecord: magic, boot_count, wd_reset_count, reset_cause, resc (32-bit), reset_mode.
    const record: memory.Address = @intCast(elf.findSymbol("boot_record").?.value);
    const ctl = &periph.reset_controller;
    const resc = test_device.peripherals.variants.reset.base() + ctl.regs.find("RESC").?;
    // Boot n records itself, flashes the LED n times (200 ms each), then the
    // watchdog resets the device: odd boots on expiry (839 ms), even boots on a
    // service 200 ms after enabling, before the window opens. Boot 1 follows
    // POR, boot 2 a watchdog reset. Reset times, to the ms.
    const reset_ms = [_]u64{ 1040, 1641 };
    for (1..3) |boot| {
        // Stops at the first instruction after the reset.
        while (ctl.reset_count < boot) {
            _ = try cpu.step();
            try t.expectEqual(.none, try cpu.runUntil(test_device.flash_entry, cpu.cycles + 10_000_000));
            try t.expect(cpu.cycles < boot * 2 * 200_000_000);
        }
        try t.expectEqual(reset_ms[boot - 1], time.nowPs() / 1_000_000_000);
        try t.expectEqual(0x57444F47, try mem.read32(record));
        try t.expectEqual(boot, try mem.read32(record + 2));
        try t.expectEqual(boot - 1, try mem.read32(record + 4));
        const cause: u32 = if (boot == 1) reset.resc_por else reset.resc_wdrsn;
        try t.expectEqual(cause, try mem.read32(record + 6));
        try t.expectEqual(cause | reset.resc_xrsn_pin_status, try mem.read32(record + 8));
        // Cleared by the firmware, then set by this reset.
        try t.expectEqual(reset.resc_wdrsn | reset.resc_xrsn_pin_status, try mem.read32(resc));
        try t.expectEqual(test_device.flash_entry, cpu.pc);
    }
    // Pulses: WDRS code during the first instruction after each reset, the last
    // one still high.
    const events = ring.readable();
    try t.expectEqual(3, events.len);
    for (events, 0..) |event, i| {
        try t.expectEqual(if (i % 2 == 0) @intFromEnum(reset.Cause.wdrs) else 0, event.value);
    }

    // POR: the record is cleared with RAM, then restarts from 1, written before
    // the first LED flash delay.
    cpu.reset(.por);
    try t.expectEqual(0, try mem.read32(record + 2));
    const delay: memory.Address = @intCast(elf.findSymbol("SysCtl_delay").?.value);
    const por_cycles = cpu.cycles;
    while (try mem.read32(record + 2) == 0) {
        _ = try cpu.step();
        try t.expectEqual(.none, try cpu.runUntil(delay, cpu.cycles + 10_000_000));
        try t.expect(cpu.cycles - por_cycles < 200_000_000);
    }
    try t.expectEqual(1, try mem.read32(record + 2));
    try t.expectEqual(0, try mem.read32(record + 4));
    try t.expectEqual(reset.resc_por, try mem.read32(record + 6));
}

test "timer_poll: GPIO12 toggles every 500 ms of Timer2 overflows" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, @embedFile("timer_poll_elf"));
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    _ = try loader.load(&mem, &elf);
    var cpu = Cpu.init(&mem, try loader.entryPoint(&elf, .auto, test_device.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    try periph.connect(arena, &bus);
    var buffer: [8]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(arena, .{ .ring = &ring, .patterns = &.{"GPIO12"} });
    try bus.begin(arena);

    // The first GPIO12 event is Board_initLed driving the LED off, then toggles.
    while (ring.readable().len < 4) {
        try t.expectEqual(.none, try cpu.run(cpu.cycles + 1_000_000));
        try t.expect(cpu.cycles < 2 * 200_000_000);
    }
    // Timer2: SYSCLK / 1, PRD = 199,999, 1 ms per overflow.
    try t.expectEqual(200_000_000, periph.clocks.sysclkHz());
    try t.expectEqual(199_999, periph.cpu_timers[2].regs.get("PRD"));
    const millis: memory.Address = @intCast(elf.findSymbol("millis").?.value);
    // Runs stop at most 1,000,000 cycles (5 ms) after the third toggle.
    const millis_value = try mem.read32(millis);
    try t.expect(millis_value >= 1500 and millis_value <= 1505);

    // Toggles every 500 overflows. The polling loop adds jitter, well below a
    // timer period.
    const half_period_ps = 500 * 1_000_000_000;
    const events = ring.readable();
    for (events[2..], events[1 .. events.len - 1]) |event, previous| {
        const elapsed = event.time_ps - previous.time_ps;
        try t.expect(elapsed > half_period_ps - 100_000 and elapsed < half_period_ps + 100_000);
    }
    // Period starts at the timer start, before the first toggle.
    try t.expect(events[1].time_ps > half_period_ps and events[1].time_ps < half_period_ps + 50 * 1_000_000_000);
}

/// timer_isr run until the third LED toggle: cycles of the toggles and the
/// interrupt vectors taken, in order of first occurrence.
const TimerIsrRun = struct { toggles: [3]u64, vectors: [2]u64 };

fn runTimerIsr(use_idle: bool) !TimerIsrRun {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, @embedFile("timer_isr_elf"));
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    _ = try loader.load(&mem, &elf);
    var cpu = Cpu.init(&mem, try loader.entryPoint(&elf, .auto, test_device.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    cpu.lpmcr = test_device.peripherals.lpmcr;
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    try periph.connect(arena, &bus);
    try cpu.connect(arena, &bus);
    var buffer: [64]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(arena, .{ .ring = &ring, .patterns = &.{ "GPIO12", "cpu.int_vector" } });
    try bus.begin(arena);

    // `use_idle` is initialized by the RTS boot: patched once in main.
    const main_fn: memory.Address = @intCast(elf.findSymbol("main").?.value);
    try t.expectEqual(.none, try cpu.runUntil(main_fn, 10_000_000));
    try mem.write16(@intCast(elf.findSymbol("use_idle").?.value), @intFromBool(use_idle));

    var run: TimerIsrRun = .{ .toggles = undefined, .vectors = @splat(0) };
    var toggles: usize = 0;
    var vectors: usize = 0;
    // The first GPIO12 event is Board_initLed driving the LED off.
    var gpio_events: usize = 0;
    while (toggles < run.toggles.len) {
        try t.expectEqual(.none, try cpu.run(cpu.cycles + 1_000_000));
        try t.expect(cpu.cycles < 100_000_000);
        while (ring.pop()) |event| {
            if (event.signal == cpu.int_vector_signal) {
                if (vectors < run.vectors.len and std.mem.indexOfScalar(u64, run.vectors[0..vectors], event.value) == null) {
                    run.vectors[vectors] = event.value;
                    vectors += 1;
                }
            } else {
                gpio_events += 1;
                if (gpio_events > 1 and toggles < run.toggles.len) {
                    run.toggles[toggles] = event.cycle;
                    toggles += 1;
                }
            }
        }
    }
    // Timer 1 counts milliseconds: 300 at the third toggle, plus at most 5 ms
    // of the last run slice.
    const millis = try mem.read32(@intCast(elf.findSymbol("millis").?.value));
    try t.expect(millis >= 300 and millis <= 305);
    return run;
}

test "timer_isr: Timer 0 ISR toggles GPIO12 every period, same timing with and without IDLE" {
    const t = std.testing;
    const idle = try runTimerIsr(true);
    const spin = try runTimerIsr(false);
    // INT1 (TINT0 through PIE group 1) and INT13 (TINT1).
    for ([_]TimerIsrRun{ idle, spin }) |run| {
        try t.expect(std.mem.indexOfScalar(u64, &run.vectors, 1) != null);
        try t.expect(std.mem.indexOfScalar(u64, &run.vectors, 13) != null);
        // 100 ms at 200 MHz between toggles. The interrupt is taken once the
        // current instruction completes: a spinning loop adds up to its
        // longest instruction of jitter, IDLE none.
        for (run.toggles[1..], run.toggles[0 .. run.toggles.len - 1]) |toggle, previous| {
            const period = toggle - previous;
            try t.expect(period >= 20_000_000 - 8 and period <= 20_000_000 + 8);
        }
    }
    try t.expectEqual(20_000_000, idle.toggles[1] - idle.toggles[0]);
    // A spinning loop delays the entry by at most its longest instruction.
    for (idle.toggles, spin.toggles) |a, b| try t.expect(@max(a, b) - @min(a, b) <= 8);
}

test "epwm_soc: SOCA pulses every second period, phase shifts and dead band appear on the pins" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, @embedFile("epwm_soc_elf"));
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    _ = try loader.load(&mem, &elf);
    var cpu = Cpu.init(&mem, try loader.entryPoint(&elf, .auto, test_device.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    cpu.lpmcr = test_device.peripherals.lpmcr;
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    try periph.connect(arena, &bus);
    try cpu.connect(arena, &bus);
    var buffer: [64]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(arena, .{ .ring = &ring, .patterns = &.{ "epwm*.SOCA", "gpio.GPIO0", "gpio.GPIO2" } });
    try bus.begin(arena);

    const pwms = periph.epwms();
    const soc = [3]trace.SignalId{ pwms[0].signals.soca, pwms[1].signals.soca, pwms[2].signals.soca };
    const pin_a1 = periph.gpio.pinSignal(0).?;
    const pin_a2 = periph.gpio.pinSignal(2).?;
    // Cycles of the SOCA edges of each module, and of the rising edges of the
    // outputs of ePWM1 (GPIO0, with dead band) and ePWM2 (GPIO2).
    var soc_edges: [3][4]u64 = undefined;
    var soc_count: [3]usize = @splat(0);
    var rise_a1: [4]u64 = undefined;
    var rise_a2: [4]u64 = undefined;
    var rises: [2]usize = @splat(0);
    while (soc_count[0] < 4 or rises[0] < 4) {
        try t.expectEqual(.none, try cpu.run(cpu.cycles + 5_000));
        try t.expect(cpu.cycles < 100_000_000);
        while (ring.pop()) |event| {
            if (event.signal == pin_a1 and event.value == 1 and rises[0] < 4) {
                rise_a1[rises[0]] = event.cycle;
                rises[0] += 1;
            } else if (event.signal == pin_a2 and event.value == 1 and rises[1] < 4) {
                rise_a2[rises[1]] = event.cycle;
                rises[1] += 1;
            }
            for (soc, 0..) |signal, i| {
                if (event.signal == signal and soc_count[i] < 4) {
                    soc_edges[i][soc_count[i]] = event.cycle;
                    soc_count[i] += 1;
                }
            }
        }
    }
    // Up-down, TBPRD = 1000: a period is 2000 cycles at TBCLK = SYSCLK, and
    // SOCA toggles every second one. ePWM2 and ePWM3 lead ePWM1 by their
    // phase shift (100 and 200), the start of the first period apart.
    for (soc_edges, 0..) |edges, i| {
        for (edges[1..], edges[0 .. edges.len - 1]) |edge, previous| try t.expectEqual(4000, edge - previous);
        for (edges, soc_edges[0]) |edge, master| try t.expectEqual(100 * i, master - edge);
    }
    // Output A rises 10 cycles late with the dead band, and 100 later than
    // ePWM2's, which leads by its phase shift.
    for (rise_a1[1..], rise_a2[1..]) |rise1, rise2| try t.expectEqual(110, rise1 - rise2);
    for (rise_a1[1..], rise_a1[0 .. rise_a1.len - 1]) |rise, previous| try t.expectEqual(2000, rise - previous);
}

test "adc_isr: ePWM-triggered ADC interrupt at the PWM cadence, offset calibration passes" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, @embedFile("adc_isr_elf"));
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    // ADCIN0 at 2.475 V (code 3071), ADCIN1 at 0.825 V (code 1024).
    periph.analog_inputs = .{ .entries = &.{
        .{ .pin = "A0", .source = .{ .constant = 2_475_000 } },
        .{ .pin = "A1", .source = .{ .constant = 825_000 } },
    } };
    _ = try loader.load(&mem, &elf);
    var cpu = Cpu.init(&mem, try loader.entryPoint(&elf, .auto, test_device.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    cpu.lpmcr = test_device.peripherals.lpmcr;
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    try periph.connect(arena, &bus);
    try cpu.connect(arena, &bus);
    var buffer: [64]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(arena, .{ .ring = &ring, .patterns = &.{ "GPIO12", "epwm1.SOCA" } });
    try bus.begin(arena);

    const led_signal = periph.gpio.pinSignal(12).?;
    const soca_signal = periph.epwms()[0].signals.soca;
    var toggles: [6]u64 = undefined;
    var toggle_count: usize = 0;
    var soca: [6]u64 = undefined;
    var soca_count: usize = 0;
    // The first GPIO12 event is Board_initLed driving the LED off.
    var gpio_events: usize = 0;
    while (toggle_count < toggles.len) {
        try t.expectEqual(.none, try cpu.run(cpu.cycles + 100_000));
        try t.expect(cpu.cycles < 50_000_000);
        while (ring.pop()) |event| {
            if (event.signal == soca_signal) {
                if (soca_count < soca.len) soca[soca_count] = event.cycle;
                soca_count += 1;
            } else if (event.signal == led_signal) {
                gpio_events += 1;
                if (gpio_events > 1 and toggle_count < toggles.len) {
                    toggles[toggle_count] = event.cycle;
                    toggle_count += 1;
                }
            }
        }
    }
    const symbol = struct {
        fn address(file: *const elf_mod.Elf, name: []const u8) memory.Address {
            return @intCast(file.findSymbol(name).?.value);
        }
    };
    // The calibration averaged 32 conversions of ADCIN1 before the PWM started.
    try t.expectEqual(0, try mem.read16(symbol.address(&elf, "calibration_status")));
    try t.expectEqual(1024, try mem.read16(symbol.address(&elf, "calibration_offset")));
    try t.expectEqual(3071, try mem.read16(symbol.address(&elf, "adc_result")));
    try t.expect(try mem.read32(symbol.address(&elf, "adc_count")) >= toggles.len);
    // One interrupt per PWM period (2000 cycles), at a constant delay after the SOCA edge:
    // trigger latency, sampling, conversion and the interrupt entry.
    for (toggles[1..], toggles[0 .. toggles.len - 1]) |toggle, previous| try t.expectEqual(2000, toggle - previous);
    const entry_delay = toggles[0] - soca[0];
    try t.expect(entry_delay > 0 and entry_delay < 400);
    for (toggles, soca[0..toggles.len]) |toggle, edge| try t.expectEqual(entry_delay, toggle - edge - 0);
}

test "watchdog_isr: watchdog timeouts interrupt through PIE 1.8, no reset" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, @embedFile("watchdog_isr_elf"));
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    _ = try loader.load(&mem, &elf);
    var cpu = Cpu.init(&mem, try loader.entryPoint(&elf, .auto, test_device.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    cpu.lpmcr = test_device.peripherals.lpmcr;
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    try periph.connect(arena, &bus);
    try cpu.connect(arena, &bus);
    var buffer: [16]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(arena, .{ .ring = &ring, .patterns = &.{ "GPIO12", "cpu.int_vector", "cpu.reset" } });
    try bus.begin(arena);

    // Board_initLed, then 3 toggles from the ISR.
    var toggles: [4]u64 = undefined;
    var count: usize = 0;
    while (count < toggles.len) {
        try t.expectEqual(.none, try cpu.run(cpu.cycles + 1_000_000));
        try t.expect(cpu.cycles < 100_000_000);
        while (ring.pop()) |event| {
            if (event.signal == cpu.int_vector_signal) {
                try t.expectEqual(1, event.value);
            } else {
                try t.expectEqual(periph.gpio.pinSignal(12).?, event.signal);
                toggles[count] = event.cycle;
                count += 1;
            }
        }
    }
    // WDCLK = INTOSC1 / 4096: 256 counts of 81,920 cycles at 200 MHz. The ISR
    // services the counter at the start of a count, the period stays 256 counts.
    for (toggles[2..], toggles[1..3]) |toggle, previous| try t.expectEqual(256 * 81_920, toggle - previous);
    try t.expectEqual(3, try mem.read32(@intCast(elf.findSymbol("wd_interrupt_count").?.value)));
    try t.expectEqual(null, periph.reset_controller.request);
}

test "nmi_watchdog: forced NMI handled, then left set until the NMI watchdog resets the device" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, @embedFile("nmi_watchdog_elf"));
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    _ = try loader.load(&mem, &elf);
    var cpu = Cpu.init(&mem, try loader.entryPoint(&elf, .auto, test_device.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    try periph.connect(arena, &bus);
    try cpu.connect(arena, &bus);
    var buffer: [16]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(arena, .{ .ring = &ring, .patterns = &.{ "cpu.int_vector", "cpu.int_depth", "cpu.reset" } });
    try bus.begin(arena);

    // Entries (depth 0 -> 1) of both NMIs, then the reset.
    var entries: [2]u64 = undefined;
    var entry_count: usize = 0;
    var reset_cycle: ?u64 = null;
    while (reset_cycle == null) {
        try t.expectEqual(.none, try cpu.run(cpu.cycles + 100_000));
        try t.expect(cpu.cycles < 2_000_000);
        while (ring.pop()) |event| {
            if (event.signal == cpu.int_vector_signal) {
                try t.expectEqual(18, event.value);
            } else if (event.signal == cpu.int_depth_signal) {
                if (event.value == 1) {
                    entries[entry_count] = event.cycle;
                    entry_count += 1;
                }
            } else if (event.value != 0 and reset_cycle == null) {
                try t.expectEqual(@intFromEnum(reset.Cause.nmiwdrs), event.value);
                reset_cycle = event.cycle;
            }
        }
    }
    try t.expectEqual(2, entry_count);
    // NMIWDPRD = 20,000 cycles from the forced flag, the NMI entry following
    // it by the entry latency.
    const after_entry = reset_cycle.? - entries[1];
    try t.expect(after_entry <= 20_000 and after_entry > 20_000 - 50);

    // Second boot: records the reset and stops with the LED on.
    try t.expectEqual(.none, try cpu.run(cpu.cycles + 1_000_000));
    const record: memory.Address = @intCast(elf.findSymbol("boot_record").?.value);
    // magic, boot_count, nmi_count, nmiwd_reset_count, resc, shadow_flags.
    try t.expectEqual(2, try mem.read32(record + 2));
    try t.expectEqual(2, try mem.read32(record + 4));
    try t.expectEqual(1, try mem.read32(record + 6));
    try t.expect(try mem.read32(record + 8) & reset.resc_nmiwdrsn != 0);
    try t.expectEqual(@import("nmi.zig").flg_clockfail, try mem.read16(record + 10));
    try t.expect(!periph.gpio.pinLevel(12));
}

test "reduced set: absent modules are not attached, have no instance and no signal" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // F28P65x frames without I2CB, MCAN and the flash semaphore, GPIO ports A and B only.
    var set = test_device.peripherals;
    set.i2c = set.i2c[0..1];
    set.mcan = &.{};
    set.flash_semaphore = null;
    set.gpio.ports = 0b11;

    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &set);
    try t.expectEqual(1, periph.i2cs().len);
    try t.expect(periph.i2cByName("I2CA") != null);
    try t.expectEqual(null, periph.i2cByName("I2CB"));
    try t.expectEqual(null, periph.mcanByName("MCANA"));
    try t.expectEqual(null, periph.canModule("MCANA"));
    try t.expectEqualStrings("CANA", periph.canModule("cana").?.name);
    try t.expectEqual(null, periph.flashSemaphore());
    // Plain storage where the modules were: written values read back.
    const full = &test_device.peripherals;
    for ([_]memory.Address{ full.i2c[1].base, full.mcan[0].base, full.mcan[1].base, full.flash_semaphore.? }) |base| {
        try mem.write16(base, 0x1234);
        try t.expectEqual(0x1234, try mem.read16(base));
    }

    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    try periph.connect(arena, &bus);
    for (bus.signals.items) |signal| try t.expect(!std.mem.startsWith(u8, signal.scope, "mcan"));
    try t.expectEqual(null, periph.gpio.pinSignal(64));
    try t.expect(periph.gpio.pinSignal(63) != null);
}

test "cmpss_trip: comparator self-test terminates, an analog ramp trips ePWM1 through the X-BAR" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;
    const f28004x = &device.f280049;

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, @embedFile("cmpss_trip_f28004x_elf"));
    var mem = try memory.Memory.init(arena, f28004x.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &f28004x.peripherals);
    // Pins of CMPSS1 to CMPSS3 (positive input HP0): A2, A4 and B2, held at
    // 1.0, 1.5 and 2.0 V. B4, the input of CMPSS4, stays at 0 V until 60 ms,
    // then rises to 3.3 V in 1 ms: it passes the mid-scale DAC at 60.5 ms.
    const ms: u64 = 1_000_000_000;
    periph.analog_inputs = .{ .entries = &.{
        .{ .pin = "A2", .source = .{ .constant = 1_000_000 } },
        .{ .pin = "A4", .source = .{ .constant = 1_500_000 } },
        .{ .pin = "B2", .source = .{ .constant = 2_000_000 } },
        .{ .pin = "B4", .source = .{ .table = &.{
            .{ .time_ps = 0, .uv = 0 },
            .{ .time_ps = 60 * ms, .uv = 0 },
            .{ .time_ps = 61 * ms, .uv = 3_300_000 },
        } } },
    } };
    _ = try loader.load(&mem, &elf);
    var cpu = Cpu.init(&mem, try loader.entryPoint(&elf, .auto, f28004x.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    cpu.lpmcr = f28004x.peripherals.lpmcr;
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    try periph.connect(arena, &bus);
    try cpu.connect(arena, &bus);
    var buffer: [4096]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(arena, .{ .ring = &ring, .patterns = &.{ "epwm1.A", "cmpss4.CTRIPH" } });
    try bus.begin(arena);

    const symbol = struct {
        fn address(file: *const elf_mod.Elf, name: []const u8) memory.Address {
            return @intCast(file.findSymbol(name).?.value);
        }
    };
    const trip_signal = periph.cmpss_bank.modules[3].trip_signals[0];
    const output_signal = periph.epwms()[0].signals.a;
    var last_edge: ?trace.Event = null;
    var trip_rise: ?trace.Event = null;
    var edges: usize = 0;
    while (try mem.read16(symbol.address(&elf, "trip_seen")) == 0) {
        try t.expectEqual(.none, try cpu.run(cpu.cycles + 50_000));
        try t.expect(cpu.cycles < 30_000_000);
        while (ring.pop()) |event| {
            if (event.signal == trip_signal) {
                if (event.value == 1 and trip_rise == null) trip_rise = event;
            } else if (event.signal == output_signal) {
                last_edge = event;
                edges += 1;
            }
        }
    }
    // The sweeps stopped at the first code where the DAC passes the pin.
    try t.expectEqual(0, try mem.read16(symbol.address(&elf, "selftest_status")));
    const pins_uv = [3]i64{ 1_000_000, 1_500_000, 2_000_000 };
    const high_base = symbol.address(&elf, "high_trip_code");
    const low_base = symbol.address(&elf, "low_trip_code");
    for (pins_uv, 0..) |uv, module| {
        var first_below: u16 = 0;
        while (@divFloor((@as(i64, first_below) + 1) * 3_300_000, 4096) < uv) first_below += 1;
        // Highest code whose DAC voltage is below the pin, and the next one.
        try t.expectEqual(first_below, try mem.read16(@intCast(high_base + module)));
        try t.expectEqual(first_below + 1, try mem.read16(@intCast(low_base + module)));
    }
    // CTRIPH rose within a few cycles of the input crossing the DAC (60.5 ms
    // into the run). ePWM1A toggled until then, and the one-shot trip held it
    // low for the cycles that followed: no edge came after the trip.
    const crossing_ps = 60 * ms + ms / 2;
    const rise = trip_rise.?;
    try t.expect(rise.time_ps >= crossing_ps and rise.time_ps < crossing_ps + 1_000_000);
    try t.expect(edges > 100);
    const edge = last_edge.?;
    try t.expectEqual(0, edge.value);
    try t.expect(edge.time_ps <= rise.time_ps);
}

test "fsi_spi_loopback: SPI and FSI initialise and complete a loopback exchange without timing out" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;
    const f28004x = &device.f280049;

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, @embedFile("fsi_spi_loopback_f28004x_elf"));
    var mem = try memory.Memory.init(arena, f28004x.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &f28004x.peripherals);
    _ = try loader.load(&mem, &elf);
    var cpu = Cpu.init(&mem, try loader.entryPoint(&elf, .auto, f28004x.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    cpu.lpmcr = f28004x.peripherals.lpmcr;
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    try periph.connect(arena, &bus);
    try cpu.connect(arena, &bus);
    try bus.begin(arena);

    const symbol = struct {
        fn address(file: *const elf_mod.Elf, name: []const u8) memory.Address {
            return @intCast(file.findSymbol(name).?.value);
        }
    };
    const finished = symbol.address(&elf, "finished");
    while (try mem.read16(finished) == 0) {
        try t.expectEqual(.none, try cpu.run(cpu.cycles + 50_000));
        try t.expect(cpu.cycles < 20_000_000);
    }
    try t.expectEqual(0, try mem.read16(symbol.address(&elf, "spi_status")));
    try t.expectEqual(0, try mem.read16(symbol.address(&elf, "fsi_status")));
}

test "device identification: F28004x and F28P65x parametrics, overrides, read-only" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // F280049: 256 KB, 100-pin, TMS, revision B, no InstaSPIN; UID_UNIQUE at 0x703CC.
    const f280049 = &device.f280049;
    var mem4 = try memory.Memory.init(arena, f280049.regions);
    var periph4: Peripherals = .{};
    try periph4.attach(&mem4, arena, &f280049.peripherals);
    try t.expectEqual(0x0006_4580, try mem4.peek32(0x5D008));
    try t.expectEqual(0x01FF_0500, try mem4.peek32(0x5D00A));
    try t.expectEqual(2, try mem4.peek32(0x5D00C));
    try t.expectEqual(0, try mem4.peek32(0x5D03A));
    const uid = try mem4.peek32(0x703CC);
    try t.expect(uid != 0 and uid != 0xFFFF_FFFF);
    try mem4.write16(0x5D008, 0);
    try t.expectEqual(0x0006_4580, try mem4.peek32(0x5D008));
    // Survives a reset.
    mem4.reset(.power_on);
    try t.expectEqual(0x01FF_0500, try mem4.peek32(0x5D00A));
    periph4.setIdentity(.{ .package = 2, .qualification = .tmx, .revid = 1, .uid = 0xCAFE_F00D });
    try t.expectEqual(0x0006_4200, try mem4.peek32(0x5D008));
    try t.expectEqual(1, try mem4.peek32(0x5D00C));
    try t.expectEqual(0xCAFE_F00D, try mem4.peek32(0x703CC));

    // F280041: 128 KB, other part number.
    const f280041 = &device.f280041;
    var mem1 = try memory.Memory.init(arena, f280041.regions);
    var periph1: Peripherals = .{};
    try periph1.attach(&mem1, arena, &f280041.peripherals);
    try t.expectEqual(0x01F7_0500, try mem1.peek32(0x5D00A));
    try t.expectEqual(5, try mem1.peek32(0x5D008) >> 16);

    // F28P65x: 176-pin QFP, 1280 KB; 64-bit UID in the DCSM common frame.
    const p65 = &device.f28p65x;
    var memp = try memory.Memory.init(arena, p65.regions);
    var periphp: Peripherals = .{};
    try periphp.attach(&memp, arena, &p65.peripherals);
    try t.expectEqual(0x0007_0180, try memp.peek32(0x5D008));
    try t.expectEqual(0x08FF_0500, try memp.peek32(0x5D00A));
    periphp.setIdentity(.{ .package = 3, .uid = 0x1122_3344_5566_7788 });
    try t.expectEqual(0x0007_0380, try memp.peek32(0x5D008));
    try t.expectEqual(0x5566_7788, try memp.peek32(0x5F0E8));
    try t.expectEqual(0x1122_3344, try memp.peek32(0x5F0EA));
}
