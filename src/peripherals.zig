//! Device models of the F28P65x CPU1 peripherals, and their attachment to the
//! CPU1 address space. Peripherals without a model stay plain storage.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");
const dcc = @import("dcc.zig");
const clocks = @import("clocks.zig");
const watchdog = @import("watchdog.zig");
const gpio = @import("gpio.zig");
const trace = @import("trace.zig");
const TimeBase = @import("timebase.zig").TimeBase;

/// Devices are referenced by address once attached: a `Peripherals` must not
/// move or be freed while its `Memory` is in use.
pub const Peripherals = struct {
    clocks: clocks.Clocks = .{},
    gpio: gpio.Gpio = .{},
    // The watchdog and DCCs reference `clocks`, they are created by `attach`.
    watchdog: watchdog.Watchdog = undefined,
    dcc0: dcc.Dcc = undefined,
    dcc1: dcc.Dcc = undefined,
    dcc2: dcc.Dcc = undefined,

    pub fn attach(self: *Peripherals, mem: *memory.Memory, gpa: std.mem.Allocator) memory.AttachError!void {
        self.watchdog = .{ .clocks = &self.clocks };
        self.dcc0 = .{ .clocks = &self.clocks };
        self.dcc1 = .{ .clocks = &self.clocks };
        self.dcc2 = .{ .clocks = &self.clocks };
        try mem.attach(gpa, clocks.base, clocks.frame_words, mmio.Device.of(clocks.Clocks, &self.clocks));
        try mem.attach(gpa, watchdog.base, watchdog.frame_words, mmio.Device.of(watchdog.Watchdog, &self.watchdog));
        try mem.attach(gpa, dcc.base_dcc0, dcc.frame_words, mmio.Device.of(dcc.Dcc, &self.dcc0));
        try mem.attach(gpa, dcc.base_dcc1, dcc.frame_words, mmio.Device.of(dcc.Dcc, &self.dcc1));
        try mem.attach(gpa, dcc.base_dcc2, dcc.frame_words, mmio.Device.of(dcc.Dcc, &self.dcc2));
        try mem.attach(gpa, gpio.base, gpio.frame_words, mmio.Device.of(gpio.Gpio, &self.gpio));
    }

    /// Registers the signals of every device on `bus`: GPIO pins first, then
    /// SYSCLK and the watchdog counter.
    pub fn connect(self: *Peripherals, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        try self.gpio.connect(gpa, bus);
        try self.clocks.connect(gpa, bus);
        try self.watchdog.connect(gpa, bus);
    }
};

test "led_blink: DCC0 status reads 0 after clearing its flags" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var elf = try elf_mod.Elf.parse(t.allocator, @embedFile("led_blink_elf"));
    defer elf.deinit(t.allocator);
    var mem = try memory.Memory.init(t.allocator, &memory.f28p65x_cpu1);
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
    var mem = try memory.Memory.init(t.allocator, &memory.f28p65x_cpu1);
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
    var mem = try memory.Memory.init(t.allocator, &memory.f28p65x_cpu1);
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
    var mem = try memory.Memory.init(t.allocator, &memory.f28p65x_cpu1);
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
    const half_period_counts = 20_000_000;
    while (ring.readable().len < 2) {
        try t.expectEqual(.none, try cpu.run(cpu.cycles + 1_000_000));
        try t.expect(cpu.cycles < 2 * 5 * half_period_counts);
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
