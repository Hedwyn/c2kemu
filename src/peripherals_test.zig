//! Peripheral models checked by running the example programs: each test runs
//! a firmware image built for a device and checks what the peripherals did
//! (pin activity, interrupts, resets, register contents).
//!
//! @date: 24.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const t = std.testing;
const memory = @import("memory.zig");
const device = @import("device/root.zig");
const dcc = @import("dcc.zig");
const gpio = @import("gpio.zig");
const clocks = @import("clocks.zig");
const watchdog = @import("watchdog.zig");
const reset = @import("reset.zig");
const nmi = @import("nmi.zig");
const elf_mod = @import("elf.zig");
const trace = @import("trace.zig");
const Peripherals = @import("peripherals.zig").Peripherals;
const Cpu = @import("cpu.zig").Cpu;
const TimeBase = @import("timebase.zig").TimeBase;
const Rig = @import("test_rig.zig").Rig;
const ti_otp = @import("ti_otp.zig");
const hooks = @import("hooks.zig");

const test_device = &device.f28p65x;

test "led_blink: DCC0 status reads 0 after clearing its flags" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("led_blink_elf"), .{ .entry = .image });
    defer rig.deinit();

    // SysCtl_isPLLValid disables DCC0 right after DCC_clearErrorFlag and
    // DCC_clearDoneFlag, which OR-in each flag.
    const stop = rig.symbol("DCC_disableModule");
    try t.expectEqual(.none, try rig.cpu.runUntil(stop, 1_000_000));
    try t.expectEqual(stop, rig.cpu.pc);
    try t.expectEqual(0, try rig.mem.read16(test_device.peripherals.dccs[0] + dcc.Dcc.Regs.offsetOf("STATUS")));
}

test "led_blink: reaches its main loop at 200 MHz with the watchdog disabled" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("led_blink_elf"), .{ .entry = .image });
    defer rig.deinit();

    // GPIO_togglePin is only called from the main loop. An ESTOP0 in
    // SysCtl_setClock (PLL check failed) would stop the run early.
    const stop = rig.symbol("GPIO_togglePin");
    try t.expectEqual(.none, try rig.cpu.runUntil(stop, 1_000_000));
    try t.expectEqual(stop, rig.cpu.pc);
    try t.expectEqual(200_000_000, rig.periph.clocks.sysclkHz());
    try t.expect(!rig.periph.watchdog.enabled());
}

test "led_blink: GPIO12 toggles with cycle timestamps" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("led_blink_elf"), .{ .entry = .image });
    defer rig.deinit();
    rig.startTime();
    try rig.periph.gpio.connect(rig.gpa, &rig.bus);
    var buffer: [8]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try rig.bus.subscribe(rig.gpa, .{ .ring = &ring, .patterns = &.{"GPIO12"} });
    try rig.bus.begin(rig.gpa);

    const cpu = &rig.cpu;
    const toggle = rig.symbol("GPIO_togglePin");
    const delay = rig.symbol("SysCtl_delay");
    const gpadat = test_device.peripherals.gpio.base + gpio.data_offset + gpio.data_dat;
    for (0..3) |i| {
        try t.expectEqual(.none, try cpu.runUntil(toggle, cpu.cycles + 1_000_000));
        try t.expectEqual(.none, try cpu.runUntil(delay, cpu.cycles + 1_000));
        try t.expectEqual(delay, cpu.pc);
        try t.expectEqual(i + 1, ring.readable().len);
        try t.expectEqual(i % 2 == 0, try rig.mem.read32(gpadat) & 0x1000 != 0);
        // Shortens the main loop delay (loop count in ACC) to keep the test fast.
        cpu.acc = 10;
    }
    const events = ring.readable();
    for (events, 0..) |event, i| {
        try t.expectEqual(rig.periph.gpio.pinSignal(12).?, event.signal);
        try t.expectEqual(@intFromBool(i % 2 == 0), event.value);
        if (i > 0) try t.expect(event.cycle > events[i - 1].cycle);
    }
}

test "led_blink COFF build (F28004x): runs to main by its C name, toggles its LED" {
    const f28004x = &device.f280049;
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("led_blink_coff"), .{ .target = f28004x, .format = .coff, .entry = .image, .arena = true });
    defer rig.deinit();
    // LAUNCHXL-F280049C crystal.
    rig.periph.clocks.xtal_hz = 20_000_000;
    rig.startTime();

    // As `--stop_at main`: `_main` in the symbol table.
    const cpu = &rig.cpu;
    const main_fn = rig.symbol("main");
    try t.expectEqual(.none, try cpu.runUntil(main_fn, 1_000_000));
    try t.expectEqual(main_fn, cpu.pc);

    // LED1 of the LaunchPad: GPIO23.
    const toggle = rig.symbol("GPIO_togglePin");
    const delay = rig.symbol("SysCtl_delay");
    const gpadat = f28004x.peripherals.gpio.base + gpio.data_offset + gpio.data_dat;
    for (0..2) |i| {
        try t.expectEqual(.none, try cpu.runUntil(toggle, cpu.cycles + 1_000_000));
        try t.expectEqual(.none, try cpu.runUntil(delay, cpu.cycles + 1_000));
        try t.expectEqual(i % 2 == 0, try rig.mem.read32(gpadat) & (1 << 23) != 0);
        // Shortens the main loop delay (loop count in ACC) to keep the test fast.
        cpu.acc = 10;
    }
    try t.expectEqual(0, rig.mem.ignored_writes);
}

test "led_blink: SysCtl_delay costs 5 cycles per count between GPIO12 toggles" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("led_blink_elf"), .{ .entry = .image });
    defer rig.deinit();
    rig.startTime();
    try rig.periph.gpio.connect(rig.gpa, &rig.bus);
    var buffer: [4]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try rig.bus.subscribe(rig.gpa, .{ .ring = &ring, .patterns = &.{"GPIO12"} });
    try rig.bus.begin(rig.gpa);

    // led_blink is linked to RAM (SysCtl_delay in RAMM0): all fetches are zero wait state.
    // The first GPIO12 event is Board_initLed driving the LED off, then toggles.
    const half_period_counts = 20_000_000;
    while (ring.readable().len < 3) {
        try t.expectEqual(.none, try rig.cpu.run(rig.cpu.cycles + 1_000_000));
        try t.expect(rig.cpu.cycles < 3 * 5 * half_period_counts);
    }
    // Loop overhead between the two GPATOGGLE stores:
    // * SysCtl_delay exit: last SUBB (1) + BF not taken (4) + LRETR (4)
    // * main loop: SB (4), MOVB (1), LCR GPIO_togglePin (4), then MOV AL/AH (2), LCR SysCtl_delay (4)
    // * GPIO_togglePin: 16 single-cycle instructions before the store, store + SUBB SP (2) + LRETR (4)
    const events = ring.readable();
    try t.expectEqual(5 * half_period_counts + 46, events[1].cycle - events[0].cycle);
    // Both toggles at 200 MHz: 5 ns per cycle, half period ~0.5 s.
    try t.expectEqual(200_000_000, rig.time.hz);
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
    var rig: Rig = undefined;
    try rig.init(t.allocator, bytes, .{ .arena = true });
    defer rig.deinit();
    const mem = &rig.mem;
    const cpu = &rig.cpu;
    try t.expectEqual(entry, cpu.pc);

    // .TI.ramfunc: loaded in flash, run from RAMD0, copied by _c_int00 (BINIT).
    const ramfunc = for (rig.elf.segments) |segment| {
        if (segment.kind == elf_mod.pt_load and segment.data.len != 0 and segment.vaddr != segment.paddr) break segment;
    } else return error.TestMissingRamfunc;
    const words = ramfunc.data.len / 2;
    try t.expectEqual(0, try mem.read16(@intCast(ramfunc.vaddr)));

    rig.startTime();
    try rig.periph.gpio.connect(rig.gpa, &rig.bus);
    try mem.connect(rig.gpa, &rig.bus);
    var buffer: [4]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try rig.bus.subscribe(rig.gpa, .{ .ring = &ring, .patterns = &.{ "GPIO12", "memory.*" } });
    try rig.bus.begin(rig.gpa);

    const main = rig.symbol("main");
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
    const periph = &rig.periph;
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
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("watchdog_reset_elf"), .{ .arena = true });
    defer rig.deinit();
    rig.cpu.reset_controller = &rig.periph.reset_controller;
    rig.startTime();
    try rig.periph.connect(rig.gpa, &rig.bus);
    var buffer: [16]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try rig.bus.subscribe(rig.gpa, .{ .ring = &ring, .patterns = &.{"cpu.reset"} });
    try rig.bus.begin(rig.gpa);

    const mem = &rig.mem;
    const cpu = &rig.cpu;
    // BootRecord: magic, boot_count, wd_reset_count, reset_cause, resc (32-bit), reset_mode.
    const record = rig.symbol("boot_record");
    const ctl = &rig.periph.reset_controller;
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
        try t.expectEqual(reset_ms[boot - 1], rig.time.nowPs() / 1_000_000_000);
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
    const delay = rig.symbol("SysCtl_delay");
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
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("timer_poll_elf"), .{ .arena = true });
    defer rig.deinit();
    rig.cpu.reset_controller = &rig.periph.reset_controller;
    rig.startTime();
    try rig.periph.connect(rig.gpa, &rig.bus);
    var buffer: [8]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try rig.bus.subscribe(rig.gpa, .{ .ring = &ring, .patterns = &.{"GPIO12"} });
    try rig.bus.begin(rig.gpa);

    // The first GPIO12 event is Board_initLed driving the LED off, then toggles.
    while (ring.readable().len < 4) {
        try t.expectEqual(.none, try rig.cpu.run(rig.cpu.cycles + 1_000_000));
        try t.expect(rig.cpu.cycles < 2 * 200_000_000);
    }
    // Timer2: SYSCLK / 1, PRD = 199,999, 1 ms per overflow.
    try t.expectEqual(200_000_000, rig.periph.clocks.sysclkHz());
    try t.expectEqual(199_999, rig.periph.cpu_timers[2].regs.get("PRD"));
    // Runs stop at most 1,000,000 cycles (5 ms) after the third toggle.
    const millis_value = try rig.mem.read32(rig.symbol("millis"));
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
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("timer_isr_elf"), .{ .arena = true });
    defer rig.deinit();
    rig.wireCpu();
    rig.startTime();
    try rig.periph.connect(rig.gpa, &rig.bus);
    try rig.cpu.connect(rig.gpa, &rig.bus);
    var buffer: [64]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try rig.bus.subscribe(rig.gpa, .{ .ring = &ring, .patterns = &.{ "GPIO12", "cpu.int_vector" } });
    try rig.bus.begin(rig.gpa);

    const cpu = &rig.cpu;
    // `use_idle` is initialized by the RTS boot: patched once in main.
    try t.expectEqual(.none, try cpu.runUntil(rig.symbol("main"), 10_000_000));
    try rig.mem.write16(rig.symbol("use_idle"), @intFromBool(use_idle));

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
    const millis = try rig.mem.read32(rig.symbol("millis"));
    try t.expect(millis >= 300 and millis <= 305);
    return run;
}

test "timer_isr: Timer 0 ISR toggles GPIO12 every period, same timing with and without IDLE" {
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
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("epwm_soc_elf"), .{ .arena = true });
    defer rig.deinit();
    rig.wireCpu();
    rig.startTime();
    try rig.periph.connect(rig.gpa, &rig.bus);
    try rig.cpu.connect(rig.gpa, &rig.bus);
    var buffer: [64]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try rig.bus.subscribe(rig.gpa, .{ .ring = &ring, .patterns = &.{ "epwm*.SOCA", "gpio.GPIO0", "gpio.GPIO2" } });
    try rig.bus.begin(rig.gpa);

    const cpu = &rig.cpu;
    const pwms = rig.periph.epwms();
    const soc = [3]trace.SignalId{ pwms[0].signals.soca, pwms[1].signals.soca, pwms[2].signals.soca };
    const pin_a1 = rig.periph.gpio.pinSignal(0).?;
    const pin_a2 = rig.periph.gpio.pinSignal(2).?;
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
    // ADCA (triggered by ePWM2) and ADCB (ePWM3) interrupt at the SOCA rate:
    // one conversion per 4000 cycles.
    const before_a = try rig.mem.read32(rig.symbol("adca_count"));
    const before_b = try rig.mem.read32(rig.symbol("adcb_count"));
    try t.expectEqual(.none, try cpu.run(cpu.cycles + 40_000));
    const adca = try rig.mem.read32(rig.symbol("adca_count")) - before_a;
    const adcb = try rig.mem.read32(rig.symbol("adcb_count")) - before_b;
    try t.expect(adca >= 9 and adca <= 10);
    try t.expect(adcb >= 9 and adcb <= 10);
}

test "adc_isr: ePWM-triggered ADC interrupt at the PWM cadence, offset calibration passes" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("adc_isr_elf"), .{ .arena = true });
    defer rig.deinit();
    // ADCIN0 at 2.475 V (code 3071), ADCIN1 at 0.825 V (code 1024).
    rig.periph.analog_inputs = .{ .entries = &.{
        .{ .pin = "A0", .source = .{ .constant = 2_475_000 } },
        .{ .pin = "A1", .source = .{ .constant = 825_000 } },
    } };
    rig.wireCpu();
    rig.startTime();
    try rig.periph.connect(rig.gpa, &rig.bus);
    try rig.cpu.connect(rig.gpa, &rig.bus);
    var buffer: [64]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try rig.bus.subscribe(rig.gpa, .{ .ring = &ring, .patterns = &.{ "GPIO12", "epwm1.SOCA" } });
    try rig.bus.begin(rig.gpa);

    const cpu = &rig.cpu;
    const mem = &rig.mem;
    const led_signal = rig.periph.gpio.pinSignal(12).?;
    const soca_signal = rig.periph.epwms()[0].signals.soca;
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
    // The calibration averaged 32 conversions of ADCIN1 before the PWM started.
    try t.expectEqual(0, try mem.read16(rig.symbol("calibration_status")));
    try t.expectEqual(1024, try mem.read16(rig.symbol("calibration_offset")));
    try t.expectEqual(3071, try mem.read16(rig.symbol("adc_result")));
    try t.expect(try mem.read32(rig.symbol("adc_count")) >= toggles.len);
    // One interrupt per PWM period (2000 cycles), at a constant delay after the SOCA edge:
    // trigger latency, sampling, conversion and the interrupt entry.
    for (toggles[1..], toggles[0 .. toggles.len - 1]) |toggle, previous| try t.expectEqual(2000, toggle - previous);
    const entry_delay = toggles[0] - soca[0];
    try t.expect(entry_delay > 0 and entry_delay < 400);
    for (toggles, soca[0..toggles.len]) |toggle, edge| try t.expectEqual(entry_delay, toggle - edge - 0);
}

test "adc_isr (F28004x): driver ADC set-up runs past the TI OTP trims, Device_cal hooked, trims observable" {
    const layout = device.f280049.ti_otp.?;
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("adc_isr_f28004x_elf"), .{ .target = &device.f280049, .arena = true });
    defer rig.deinit();
    const trims: ti_otp.Trims = (ti_otp.Overrides{ .offset = .{ 0x2A15, null, null } }).apply(.factory(layout));
    try ti_otp.program(&rig.mem, layout, trims);
    rig.periph.analog_inputs = .{ .entries = &.{
        .{ .pin = "A0", .source = .{ .constant = 2_475_000 } },
        .{ .pin = "A1", .source = .{ .constant = 825_000 } },
    } };
    rig.wireCpu();
    rig.cpu.ti_otp_region = ti_otp.region(device.f280049.regions);
    var device_cal: ti_otp.DeviceCal = .{ .layout = layout, .adc_bases = &.{ 0x7400, 0x7480, 0x7500 } };
    for (device_cal.adc_bases, device.f280049.peripherals.adc.modules) |base, module| try t.expectEqual(module.base, base);
    var table: hooks.Table = .{};
    try table.add(rig.gpa, .{ .name = "Device_cal", .address = device.f280049.device_cal, .handler = device_cal.handler() });
    rig.cpu.attachHooks(&table);
    rig.startTime();
    try rig.periph.connect(rig.gpa, &rig.bus);
    try rig.cpu.connect(rig.gpa, &rig.bus);
    try rig.bus.begin(rig.gpa);
    // Calibration is over once the first conversion interrupt came.
    while (try rig.mem.read32(rig.symbol("adc_count")) == 0) {
        try t.expectEqual(.none, try rig.cpu.run(rig.cpu.cycles + 100_000));
        try t.expect(rig.cpu.cycles < 50_000_000);
    }
    // Device_cal ran once; ADCA holds the 3.3 V offset trim (upper byte) and
    // the INL trims of the OTP.
    try t.expectEqual(1, table.hooks.items[0].calls);
    try t.expectEqual(0x2A, try rig.mem.read16(rig.symbol("adc_offset_trim")));
    try t.expectEqual(trims.adc[0].inl2, try rig.mem.read32(rig.symbol("adc_inl_trim2")));
    try t.expectEqual(trims.adc[0].inl3, try rig.mem.read32(rig.symbol("adc_inl_trim3")));
}

test "watchdog_isr: watchdog timeouts interrupt through PIE 1.8, no reset" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("watchdog_isr_elf"), .{ .arena = true });
    defer rig.deinit();
    rig.wireCpu();
    rig.startTime();
    try rig.periph.connect(rig.gpa, &rig.bus);
    try rig.cpu.connect(rig.gpa, &rig.bus);
    var buffer: [16]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try rig.bus.subscribe(rig.gpa, .{ .ring = &ring, .patterns = &.{ "GPIO12", "cpu.int_vector", "cpu.reset" } });
    try rig.bus.begin(rig.gpa);

    const cpu = &rig.cpu;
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
                try t.expectEqual(rig.periph.gpio.pinSignal(12).?, event.signal);
                toggles[count] = event.cycle;
                count += 1;
            }
        }
    }
    // WDCLK = INTOSC1 / 4096: 256 counts of 81,920 cycles at 200 MHz. The ISR
    // services the counter at the start of a count, the period stays 256 counts.
    for (toggles[2..], toggles[1..3]) |toggle, previous| try t.expectEqual(256 * 81_920, toggle - previous);
    try t.expectEqual(3, try rig.mem.read32(rig.symbol("wd_interrupt_count")));
    try t.expectEqual(null, rig.periph.reset_controller.request);
}

test "nmi_watchdog: forced NMI handled, then left set until the NMI watchdog resets the device" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("nmi_watchdog_elf"), .{ .arena = true });
    defer rig.deinit();
    rig.cpu.reset_controller = &rig.periph.reset_controller;
    rig.cpu.pie = &rig.periph.pie;
    rig.startTime();
    try rig.periph.connect(rig.gpa, &rig.bus);
    try rig.cpu.connect(rig.gpa, &rig.bus);
    var buffer: [16]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try rig.bus.subscribe(rig.gpa, .{ .ring = &ring, .patterns = &.{ "cpu.int_vector", "cpu.int_depth", "cpu.reset" } });
    try rig.bus.begin(rig.gpa);

    const cpu = &rig.cpu;
    const mem = &rig.mem;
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
    const record = rig.symbol("boot_record");
    // magic, boot_count, nmi_count, nmiwd_reset_count, resc, shadow_flags.
    try t.expectEqual(2, try mem.read32(record + 2));
    try t.expectEqual(2, try mem.read32(record + 4));
    try t.expectEqual(1, try mem.read32(record + 6));
    try t.expect(try mem.read32(record + 8) & reset.resc_nmiwdrsn != 0);
    try t.expectEqual(nmi.flg_clockfail, try mem.read16(record + 10));
    try t.expect(!rig.periph.gpio.pinLevel(12));
}

test "reduced set: absent modules are not attached, have no instance and no signal" {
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
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("cmpss_trip_f28004x_elf"), .{ .target = &device.f280049, .arena = true });
    defer rig.deinit();
    // Pins of CMPSS1 to CMPSS3 (positive input HP0): A2, A4 and B2, held at
    // 1.0, 1.5 and 2.0 V. B4, the input of CMPSS4, stays at 0 V until 60 ms,
    // then rises to 3.3 V in 1 ms: it passes the mid-scale DAC at 60.5 ms.
    const ms: u64 = 1_000_000_000;
    rig.periph.analog_inputs = .{ .entries = &.{
        .{ .pin = "A2", .source = .{ .constant = 1_000_000 } },
        .{ .pin = "A4", .source = .{ .constant = 1_500_000 } },
        .{ .pin = "B2", .source = .{ .constant = 2_000_000 } },
        .{ .pin = "B4", .source = .{ .table = &.{
            .{ .time_ps = 0, .uv = 0 },
            .{ .time_ps = 60 * ms, .uv = 0 },
            .{ .time_ps = 61 * ms, .uv = 3_300_000 },
        } } },
    } };
    rig.wireCpu();
    rig.startTime();
    try rig.periph.connect(rig.gpa, &rig.bus);
    try rig.cpu.connect(rig.gpa, &rig.bus);
    var buffer: [4096]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try rig.bus.subscribe(rig.gpa, .{ .ring = &ring, .patterns = &.{ "epwm1.A", "cmpss4.CTRIPH" } });
    try rig.bus.begin(rig.gpa);

    const cpu = &rig.cpu;
    const mem = &rig.mem;
    const trip_signal = rig.periph.cmpss_bank.modules[3].trip_signals[0];
    const output_signal = rig.periph.epwms()[0].signals.a;
    var last_edge: ?trace.Event = null;
    var trip_rise: ?trace.Event = null;
    var edges: usize = 0;
    while (try mem.read16(rig.symbol("trip_seen")) == 0) {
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
    try t.expectEqual(0, try mem.read16(rig.symbol("selftest_status")));
    const pins_uv = [3]i64{ 1_000_000, 1_500_000, 2_000_000 };
    const high_base = rig.symbol("high_trip_code");
    const low_base = rig.symbol("low_trip_code");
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
    var rig: Rig = undefined;
    try rig.init(t.allocator, @embedFile("fsi_spi_loopback_f28004x_elf"), .{ .target = &device.f280049, .arena = true });
    defer rig.deinit();
    rig.wireCpu();
    rig.startTime();
    try rig.periph.connect(rig.gpa, &rig.bus);
    try rig.cpu.connect(rig.gpa, &rig.bus);
    try rig.bus.begin(rig.gpa);

    const finished = rig.symbol("finished");
    while (try rig.mem.read16(finished) == 0) {
        try t.expectEqual(.none, try rig.cpu.run(rig.cpu.cycles + 50_000));
        try t.expect(rig.cpu.cycles < 20_000_000);
    }
    try t.expectEqual(0, try rig.mem.read16(rig.symbol("spi_status")));
    try t.expectEqual(0, try rig.mem.read16(rig.symbol("fsi_status")));
}

test "device identification: F28004x and F28P65x parametrics, overrides, read-only" {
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
