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
