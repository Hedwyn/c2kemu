//! Internal signals of a run that no device model owns, published on the trace
//! bus next to the device signals so that waveform exports show them alongside
//! pin activity:
//! * `cpu.halted` and `cpu.stop_reason`: whether the run is over and why.
//! * `marker.<symbol>`: a pulse each time execution reaches an address, usually
//!   a function entry point, high for the duration of the instruction there.
//!
//! Markers need a PC compare per instruction: the CPU runs through
//! `Markers.run`, used instead of `Cpu.run` only when markers are set.
//!
//! @date: 03.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const trace = @import("trace.zig");
const cpu_mod = @import("cpu.zig");
const Cpu = cpu_mod.Cpu;
const Address = @import("memory.zig").Address;

/// Values of `cpu.stop_reason`.
pub const StopReason = enum(u4) {
    running = 0,
    /// ESTOP0 / ESTOP1 software breakpoint.
    software_breakpoint = 1,
    cycle_budget = 2,
    /// Execution reached the requested stop address.
    stop_address = 3,
    /// Emulation error (illegal instruction without a vector, unmapped access).
    fault = 4,
    /// Emulated time limit reached.
    time_limit = 5,
    /// Stopped by the user (Ctrl-C).
    interrupted = 6,
    /// Lockstep: the master closed the connection or ended the run.
    master_disconnect = 7,
    /// Lockstep: no grant from the master within the timeout.
    grant_timeout = 8,
};

pub const RunState = struct {
    bus: *trace.Bus,
    halted_signal: trace.SignalId,
    reason_signal: trace.SignalId,

    /// Registers `cpu.halted` and `cpu.stop_reason` on `bus`.
    pub fn connect(gpa: std.mem.Allocator, bus: *trace.Bus) !RunState {
        return .{
            .bus = bus,
            .halted_signal = try bus.register(gpa, .{ .scope = "cpu", .name = "halted" }),
            .reason_signal = try bus.register(gpa, .{ .scope = "cpu", .name = "stop_reason", .width = @bitSizeOf(StopReason) }),
        };
    }

    /// Reports the end of the run, at the current cycle count.
    pub fn stop(self: RunState, reason: StopReason) void {
        self.bus.publish(self.halted_signal, 1);
        self.bus.publish(self.reason_signal, @intFromEnum(reason));
    }
};

pub const Marker = struct {
    /// Signal name, usually the symbol at `address`.
    name: []const u8,
    address: Address,
};

pub const Markers = struct {
    bus: *trace.Bus,
    /// By signal id from `first_signal`. Must outlive the bus.
    markers: []const Marker,
    first_signal: trace.SignalId,

    /// Registers one `marker` signal per entry of `markers` on `bus`.
    pub fn connect(gpa: std.mem.Allocator, bus: *trace.Bus, markers: []const Marker) !Markers {
        var first_signal: trace.SignalId = 0;
        for (markers, 0..) |marker, i| {
            const id = try bus.register(gpa, .{ .scope = "marker", .name = marker.name });
            if (i == 0) first_signal = id;
        }
        return .{ .bus = bus, .markers = markers, .first_signal = first_signal };
    }

    /// `Cpu.run`, or `Cpu.runUntil` when `stop_at` is set, pulsing markers on the
    /// way.
    pub fn run(self: Markers, cpu: *Cpu, max_cycles: u64, stop_at: ?Address) cpu_mod.Error!cpu_mod.Event {
        while (cpu.cycles < max_cycles and cpu.pc != stop_at) {
            const pc = cpu.pc;
            self.pulse(pc, 1);
            const event = try cpu.step();
            self.pulse(pc, 0);
            if (event != .none) return event;
        }
        return .none;
    }

    fn pulse(self: Markers, pc: Address, value: u1) void {
        for (self.markers, 0..) |marker, i| {
            if (marker.address == pc) self.bus.publish(self.first_signal + @as(trace.SignalId, @intCast(i)), value);
        }
    }
};

// Tests.

const testing = std.testing;

const test_device = &@import("device/root.zig").f28p65x;

test "led_blink: SYSCLK at 200 MHz before the first toggle, markers ahead of GPIO12 edges" {
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const memory = @import("memory.zig");
    const Peripherals = @import("peripherals.zig").Peripherals;
    const TimeBase = @import("timebase.zig").TimeBase;

    var elf = try elf_mod.Elf.parse(testing.allocator, @embedFile("led_blink_elf"));
    defer elf.deinit(testing.allocator);
    var mem = try memory.Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    var periph: Peripherals = .{};
    try periph.attach(&mem, testing.allocator, &test_device.peripherals);

    var cpu = Cpu.init(&mem, try loader.load(&mem, &elf));
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    try periph.connect(testing.allocator, &bus);
    const run_state: RunState = try .connect(testing.allocator, &bus);
    const toggle: Address = @intCast(elf.findSymbol("GPIO_togglePin").?.value);
    const delay: Address = @intCast(elf.findSymbol("SysCtl_delay").?.value);
    const markers: Markers = try .connect(testing.allocator, &bus, &.{.{ .name = "GPIO_togglePin", .address = toggle }});

    var buffer: [64]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(testing.allocator, .{ .ring = &ring, .patterns = &.{ "GPIO12", "sysclk_hz", "marker.*", "cpu.*" } });
    try bus.begin(testing.allocator);

    const gpio12 = periph.gpio.pinSignal(12).?;
    for (0..3) |_| {
        try testing.expectEqual(.none, try markers.run(&cpu, cpu.cycles + 1_000_000, toggle));
        try testing.expectEqual(.none, try markers.run(&cpu, cpu.cycles + 1_000, delay));
        // Shortens the main loop delay (loop count in ACC) to keep the test fast.
        cpu.acc = 10;
    }
    run_state.stop(.cycle_budget);

    var last_hz: u64 = 0;
    var rise: ?u64 = null;
    var toggles: usize = 0;
    var marker_count: usize = 0;
    for (ring.readable()) |event| {
        if (event.signal == periph.clocks.sysclk_signal) last_hz = event.value;
        if (event.signal == markers.first_signal) {
            if (event.value == 1) rise = event.cycle;
            marker_count += 1;
        }
        if (event.signal == gpio12) {
            try testing.expectEqual(200_000_000, last_hz);
            // The GPATOGGLE store is the 17th instruction of GPIO_togglePin, all
            // single-cycle before it.
            try testing.expectEqual(16, event.cycle - rise.?);
            toggles += 1;
        }
    }
    try testing.expectEqual(3, toggles);
    try testing.expectEqual(6, marker_count);
    const events = ring.readable();
    try testing.expectEqualSlices(u64, &.{ 1, @intFromEnum(StopReason.cycle_budget) }, &.{ events[events.len - 2].value, events[events.len - 1].value });
    try testing.expectEqual(run_state.reason_signal, events[events.len - 1].signal);
}
