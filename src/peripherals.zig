//! Device models of the F28P65x CPU1 peripherals, and their attachment to the
//! CPU1 address space. Peripherals without a model stay plain storage.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");
const dcc = @import("dcc.zig");
const clocks = @import("clocks.zig");
const watchdog = @import("watchdog.zig");
const cpu_timers = @import("cpu_timers.zig");
const gpio = @import("gpio.zig");
const flash = @import("flash.zig");
const reset = @import("reset.zig");
const i2c_controller = @import("vbus/i2c/controller.zig");
const can_controller = @import("vbus/can/controller.zig");
const dcan = @import("dcan.zig");
const trace = @import("trace.zig");
const TimeBase = @import("timebase.zig").TimeBase;

/// Devices are referenced by address once attached: a `Peripherals` must not
/// move or be freed while its `Memory` is in use.
pub const Peripherals = struct {
    clocks: clocks.Clocks = .{},
    gpio: gpio.Gpio = .{},
    flash_ctrl: flash.Ctrl = .{},
    flash_ecc: flash.Ecc = .{},
    flash_semaphore: flash.FlashSemaphore = .{},
    reset_controller: reset.Controller = .{},
    // The watchdog, CPU timers and DCCs reference `clocks`, they are created by `attach`.
    watchdog: watchdog.Watchdog = undefined,
    cpu_timer0: cpu_timers.CpuTimer = undefined,
    cpu_timer1: cpu_timers.CpuTimer = undefined,
    cpu_timer2: cpu_timers.CpuTimer = undefined,
    timer2_clock_ctl: cpu_timers.Timer2ClockCtl = undefined,
    dcc0: dcc.Dcc = undefined,
    dcc1: dcc.Dcc = undefined,
    dcc2: dcc.Dcc = undefined,
    /// Not connected to any bus until `bus` is set.
    i2ca: i2c_controller.Controller = undefined,
    i2cb: i2c_controller.Controller = undefined,
    /// Not connected to any bus until `attachBus`.
    mcana: can_controller.Controller = undefined,
    mcanb: can_controller.Controller = undefined,
    /// Initialization stub only, never on a bus.
    cana: dcan.Dcan = .{},

    pub fn attach(self: *Peripherals, mem: *memory.Memory, gpa: std.mem.Allocator) memory.AttachError!void {
        self.watchdog = .{ .clocks = &self.clocks, .reset_controller = &self.reset_controller };
        self.cpu_timer0 = .{ .clocks = &self.clocks };
        self.cpu_timer1 = .{ .clocks = &self.clocks };
        self.cpu_timer2 = .{ .clocks = &self.clocks, .clock_ctl = &self.timer2_clock_ctl };
        self.timer2_clock_ctl = .{ .timer2 = &self.cpu_timer2 };
        self.reset_controller.timer2_clock_ctl = mmio.Device.of(cpu_timers.Timer2ClockCtl, &self.timer2_clock_ctl);
        self.dcc0 = .{ .clocks = &self.clocks };
        self.dcc1 = .{ .clocks = &self.clocks };
        self.dcc2 = .{ .clocks = &self.clocks };
        self.i2ca = .{ .clocks = &self.clocks };
        self.i2cb = .{ .clocks = &self.clocks };
        self.mcana = .{ .clocks = &self.clocks, .instance = .a };
        self.mcanb = .{ .clocks = &self.clocks, .instance = .b };
        try mem.attach(gpa, clocks.base, clocks.frame_words, mmio.Device.of(clocks.Clocks, &self.clocks));
        try mem.attach(gpa, watchdog.base, watchdog.frame_words, mmio.Device.of(watchdog.Watchdog, &self.watchdog));
        try mem.attach(gpa, cpu_timers.base_timer0, cpu_timers.frame_words, mmio.Device.of(cpu_timers.CpuTimer, &self.cpu_timer0));
        try mem.attach(gpa, cpu_timers.base_timer1, cpu_timers.frame_words, mmio.Device.of(cpu_timers.CpuTimer, &self.cpu_timer1));
        try mem.attach(gpa, cpu_timers.base_timer2, cpu_timers.frame_words, mmio.Device.of(cpu_timers.CpuTimer, &self.cpu_timer2));
        try mem.attach(gpa, dcc.base_dcc0, dcc.frame_words, mmio.Device.of(dcc.Dcc, &self.dcc0));
        try mem.attach(gpa, dcc.base_dcc1, dcc.frame_words, mmio.Device.of(dcc.Dcc, &self.dcc1));
        try mem.attach(gpa, dcc.base_dcc2, dcc.frame_words, mmio.Device.of(dcc.Dcc, &self.dcc2));
        try mem.attach(gpa, gpio.base, gpio.frame_words, mmio.Device.of(gpio.Gpio, &self.gpio));
        try mem.attach(gpa, flash.ctrl_base, flash.Ctrl.frame_words, mmio.Device.of(flash.Ctrl, &self.flash_ctrl));
        try mem.attach(gpa, flash.ecc_base, flash.Ecc.frame_words, mmio.Device.of(flash.Ecc, &self.flash_ecc));
        try mem.attach(gpa, flash.semaphore_base, flash.FlashSemaphore.frame_words, mmio.Device.of(flash.FlashSemaphore, &self.flash_semaphore));
        try mem.attach(gpa, reset.base, reset.frame_words, mmio.Device.of(reset.Controller, &self.reset_controller));
        try mem.attach(gpa, i2c_controller.base_i2ca, i2c_controller.frame_words, mmio.Device.of(i2c_controller.Controller, &self.i2ca));
        try mem.attach(gpa, i2c_controller.base_i2cb, i2c_controller.frame_words, mmio.Device.of(i2c_controller.Controller, &self.i2cb));
        try mem.attach(gpa, can_controller.base_mcana, can_controller.frame_words, mmio.Device.of(can_controller.Controller, &self.mcana));
        try mem.attach(gpa, can_controller.base_mcanb, can_controller.frame_words, mmio.Device.of(can_controller.Controller, &self.mcanb));
        try mem.attach(gpa, dcan.base_cana, dcan.frame_words, mmio.Device.of(dcan.Dcan, &self.cana));
    }

    /// Registers the signals of every device on `bus`: GPIO pins first, then
    /// SYSCLK, the watchdog counter, CPU timer flags, `cpu.reset` and the MCAN
    /// interrupt lines.
    pub fn connect(self: *Peripherals, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        try self.gpio.connect(gpa, bus);
        try self.clocks.connect(gpa, bus);
        try self.watchdog.connect(gpa, bus);
        try self.cpu_timer0.connect(gpa, bus, "cpu_timer0");
        try self.cpu_timer1.connect(gpa, bus, "cpu_timer1");
        try self.cpu_timer2.connect(gpa, bus, "cpu_timer2");
        try self.reset_controller.connect(gpa, bus);
        try self.mcana.connect(gpa, bus, "mcana");
        try self.mcanb.connect(gpa, bus, "mcanb");
    }
};

const test_device = &@import("device/root.zig").f28p65x;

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
    try periph.attach(&mem, t.allocator);

    var cpu = Cpu.init(&mem, try loader.load(&mem, &elf));
    // SysCtl_isPLLValid disables DCC0 right after DCC_clearErrorFlag and
    // DCC_clearDoneFlag, which OR-in each flag.
    const stop: memory.Address = @intCast(elf.findSymbol("DCC_disableModule").?.value);
    try t.expectEqual(.none, try cpu.runUntil(stop, 1_000_000));
    try t.expectEqual(stop, cpu.pc);
    try t.expectEqual(0, try mem.read16(dcc.base_dcc0 + dcc.Dcc.Regs.offsetOf("STATUS")));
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
    try periph.attach(&mem, t.allocator);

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
    try periph.attach(&mem, t.allocator);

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
    const gpadat = gpio.base + gpio.data_offset + gpio.data_dat;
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
        try t.expectEqual(periph.gpio.first_signal + 12, event.signal);
        try t.expectEqual(@intFromBool(i % 2 == 0), event.value);
        if (i > 0) try t.expect(event.cycle > events[i - 1].cycle);
    }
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
    try periph.attach(&mem, t.allocator);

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
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, @embedFile("flash_blink_elf"));
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena);
    _ = try loader.load(&mem, &elf);
    const entry = try loader.entryPoint(&elf, .auto, test_device.flash_entry);
    try t.expectEqual(test_device.flash_entry, entry);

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
    for (events) |event| try t.expectEqual(periph.gpio.first_signal + 12, event.signal);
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
    try periph.attach(&mem, t.allocator);
    const ram: memory.Address = 0xB000;
    const resc = reset.base + reset.Controller.Regs.offsetOf("RESC");
    var cpu = Cpu.init(&mem, 0x8000);
    cpu.reset_controller = &periph.reset_controller;
    try t.expectEqual(reset.resc_por | reset.resc_xrsn_pin_status, try mem.read32(resc));

    for (0..4) |i| try mem.write16(ram + @as(memory.Address, @intCast(i)), 0xA5A5);
    try mem.write16(clocks.base + clocks.Clocks.Regs.offsetOf("SYSCLKDIVSEL"), 0);
    try mem.write16(watchdog.base + watchdog.Watchdog.Regs.offsetOf("WDCR"), 0x28 | watchdog.wdcr_wddis);
    try mem.write32(reset.base + reset.Controller.Regs.offsetOf("RESCCLR"), reset.resc_por);
    cpu.acc = 0x1234;
    cpu.pc = 0x8100;
    try mem.write16(cpu.pc, 0x7700); // NOP

    // SIMRESET.CPU1RSn: applied at the end of the next instruction.
    try mem.write32(reset.base, reset.simreset_key.value | reset.simreset_cpu1rsn);
    _ = try cpu.step();
    try t.expectEqual(0x8000, cpu.pc);
    try t.expectEqual(0, cpu.acc);
    try t.expectEqual(0xA5A5, try mem.read16(ram + 3));
    try t.expectEqual(reset.resc_simreset_cpu1rsn | reset.resc_xrsn_pin_status, try mem.read32(resc));
    try t.expect(periph.watchdog.enabled());
    try t.expectEqual(2_500_000, periph.clocks.sysclkHz());

    cpu.reset(.wdrs);
    try t.expectEqual(0xA5A5, try mem.read16(ram));
    try t.expectEqual(reset.resc_simreset_cpu1rsn | reset.resc_wdrsn | reset.resc_xrsn_pin_status, try mem.read32(resc));

    cpu.reset(.por);
    try t.expectEqual(0, try mem.read16(ram));
    try t.expectEqual(reset.resc_por | reset.resc_xrsn_pin_status, try mem.read32(resc));
    try t.expectEqual(3, periph.reset_controller.reset_count);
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
    try periph.attach(&mem, arena);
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
    const resc = reset.base + reset.Controller.Regs.offsetOf("RESC");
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
    try periph.attach(&mem, arena);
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
    try t.expectEqual(199_999, periph.cpu_timer2.regs.get("PRD"));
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
