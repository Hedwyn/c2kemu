//! VCD (IEEE 1364 value change dump) encoder: turns trace bus events into a
//! waveform file that viewers such as GTKWave or Surfer open, so that emulated
//! pin activity can be inspected like a logic analyzer capture.
//!
//! The header declares every selected signal (VCD has no way to add one later),
//! one `$scope module` per signal scope, then dumps their initial values at
//! time 0. Each event becomes a value change, preceded by a `#<ps>` timestamp
//! line when time advanced since the previous one. Output is written strictly
//! in order, never patched afterwards, so it can go to a pipe; a live viewer is
//! kept scrolling by timestamps without value changes (`advance`).
//!
//! @date: 02.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const trace = @import("../trace.zig");

pub const Encoder = struct {
    writer: *Io.Writer,
    /// Bus signal list, indexed by `trace.SignalId`.
    signals: []const trace.Signal,
    /// Signal patterns (see `trace.matches`), null for all signals.
    patterns: ?[]const []const u8,
    ring: trace.Ring,
    /// Time of the last timestamp line written.
    time_ps: u64 = 0,

    pub fn init(writer: *Io.Writer, signals: []const trace.Signal, patterns: ?[]const []const u8, buffer: []trace.Event) Encoder {
        return .{ .writer = writer, .signals = signals, .patterns = patterns, .ring = .init(buffer) };
    }

    /// Must not move afterwards: the bus keeps pointers to it.
    pub fn registration(self: *Encoder) trace.Registration {
        return .{ .ring = &self.ring, .patterns = self.patterns, .drain_handler = .{ .ctx = self, .func = drainFn } };
    }

    /// Declarations and initial values. Written before the first event, once
    /// every signal is registered. `date` is free text.
    pub fn writeHeader(self: *Encoder, date: []const u8) Io.Writer.Error!void {
        const w = self.writer;
        try w.print("$date {s} $end\n$version c2kemu $end\n$timescale 1 ps $end\n", .{date});
        for (self.signals, 0..) |signal, first| {
            if (!self.selects(signal) or self.scopeSeen(first)) continue;
            try w.print("$scope module {s} $end\n", .{signal.scope});
            for (self.signals[first..], first..) |member, id| {
                if (!std.mem.eql(u8, member.scope, signal.scope) or !self.selects(member)) continue;
                try w.print("$var {t} {d} ", .{ member.kind, member.width });
                try writeCode(w, @intCast(id));
                try w.print(" {s} $end\n", .{member.name});
            }
            try w.writeAll("$upscope $end\n");
        }
        try w.writeAll("$enddefinitions $end\n#0\n$dumpvars\n");
        for (self.signals, 0..) |signal, id| {
            if (self.selects(signal)) try self.writeValue(@intCast(id), signal.initial);
        }
        try w.writeAll("$end\n");
        self.time_ps = 0;
    }

    /// Writes every pending event.
    pub fn encode(self: *Encoder) Io.Writer.Error!void {
        while (true) {
            const events = self.ring.readable();
            if (events.len == 0) return;
            for (events) |event| {
                // VCD time never goes back: an event stamped slightly before
                // the last timestamp (`trace.Bus.publishAt`) is written at it.
                if (event.time_ps > self.time_ps) {
                    try self.writer.print("#{d}\n", .{event.time_ps});
                    self.time_ps = event.time_ps;
                }
                try self.writeValue(event.signal, event.value);
            }
            self.ring.release(events.len);
        }
    }

    /// Writes pending events and a timestamp at `now_ps`, so that viewers show
    /// the current values up to now, even when nothing changed.
    pub fn advance(self: *Encoder, now_ps: u64) Io.Writer.Error!void {
        try self.encode();
        if (now_ps > self.time_ps) {
            try self.writer.print("#{d}\n", .{now_ps});
            self.time_ps = now_ps;
        }
    }

    /// `advance` to the end of the run, then flushes the writer.
    pub fn finish(self: *Encoder, now_ps: u64) Io.Writer.Error!void {
        try self.advance(now_ps);
        try self.writer.flush();
    }

    /// Drops pending events without writing them.
    pub fn discard(self: *Encoder) void {
        while (true) {
            const events = self.ring.readable();
            if (events.len == 0) return;
            self.ring.release(events.len);
        }
    }

    fn writeValue(self: *Encoder, id: trace.SignalId, value: u64) Io.Writer.Error!void {
        const w = self.writer;
        const signal = self.signals[id];
        if (signal.kind == .real) {
            try w.print("r{d} ", .{value});
        } else if (signal.width == 1) {
            try w.writeByte(if (value & 1 != 0) '1' else '0');
        } else {
            try w.print("b{b} ", .{value});
        }
        try writeCode(w, id);
        try w.writeByte('\n');
    }

    fn selects(self: *const Encoder, signal: trace.Signal) bool {
        const patterns = self.patterns orelse return true;
        for (patterns) |pattern| if (trace.matches(pattern, signal)) return true;
        return false;
    }

    /// Whether a selected signal before `id` has the same scope.
    fn scopeSeen(self: *const Encoder, id: usize) bool {
        const scope = self.signals[id].scope;
        for (self.signals[0..id]) |signal| {
            if (std.mem.eql(u8, signal.scope, scope) and self.selects(signal)) return true;
        }
        return false;
    }

    fn drainFn(ctx: *anyopaque, _: *trace.Ring) anyerror!void {
        const self: *Encoder = @ptrCast(@alignCast(ctx));
        try self.encode();
    }
};

/// Identifier code of signal `id`: base 94 over the printable ASCII characters
/// `!` to `~`, least significant digit first.
fn writeCode(writer: *Io.Writer, id: trace.SignalId) Io.Writer.Error!void {
    var n: u32 = id;
    while (true) {
        try writer.writeByte(@intCast('!' + n % 94));
        n /= 94;
        if (n == 0) return;
    }
}

// Tests.

const testing = std.testing;
const TimeBase = @import("../timebase.zig").TimeBase;

test "identifier codes" {
    var text: [16]u8 = undefined;
    var writer: Io.Writer = .fixed(&text);
    for ([_]trace.SignalId{ 0, 93, 94, 255 }) |id| {
        try writeCode(&writer, id);
        try writer.writeByte(' ');
    }
    try testing.expectEqualStrings("! ~ !\" d# ", writer.buffered());
}

test "scopes, vectors, one timestamp per distinct time, final timestamp" {
    var cycles: u64 = 0;
    // 10 ns per cycle.
    var time: TimeBase = .init(&cycles, 100_000_000);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    const a = try bus.register(testing.allocator, .{ .scope = "gpio", .name = "GPIO0" });
    const state = try bus.register(testing.allocator, .{ .scope = "cpu", .name = "STATE", .width = 4, .initial = 5 });
    const b = try bus.register(testing.allocator, .{ .scope = "gpio", .name = "GPIO1", .initial = 1 });
    _ = try bus.register(testing.allocator, .{ .scope = "clocks", .name = "PLL" });

    var text: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&text);
    var buffer: [4]trace.Event = undefined;
    var vcd: Encoder = .init(&writer, bus.signals.items, &.{ "gpio.*", "STATE" }, &buffer);
    try bus.subscribe(testing.allocator, vcd.registration());
    try bus.begin(testing.allocator);
    try vcd.writeHeader("today");

    bus.publish(a, 1);
    cycles = 3;
    bus.publish(a, 0);
    bus.publish(state, 0);
    // Ring holds 3 events: this one drains it.
    bus.publish(b, 0);
    cycles = 4;
    bus.publish(state, 10);
    cycles = 10;
    try vcd.finish(time.nowPs());

    try testing.expectEqualStrings(
        \\$date today $end
        \\$version c2kemu $end
        \\$timescale 1 ps $end
        \\$scope module gpio $end
        \\$var wire 1 ! GPIO0 $end
        \\$var wire 1 # GPIO1 $end
        \\$upscope $end
        \\$scope module cpu $end
        \\$var wire 4 " STATE $end
        \\$upscope $end
        \\$enddefinitions $end
        \\#0
        \\$dumpvars
        \\0!
        \\b101 "
        \\1#
        \\$end
        \\1!
        \\#30000
        \\0!
        \\b0 "
        \\0#
        \\#40000
        \\b1010 "
        \\#100000
        \\
    , writer.buffered());
}

test "real variables" {
    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, 100_000_000);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    const hz = try bus.register(testing.allocator, .{ .scope = "clocks", .name = "sysclk_hz", .width = 64, .initial = 2_500_000, .kind = .real });

    var text: [512]u8 = undefined;
    var writer: Io.Writer = .fixed(&text);
    var buffer: [4]trace.Event = undefined;
    var vcd: Encoder = .init(&writer, bus.signals.items, null, &buffer);
    try bus.subscribe(testing.allocator, vcd.registration());
    try bus.begin(testing.allocator);
    try vcd.writeHeader("today");
    cycles = 1;
    bus.publish(hz, 200_000_000);
    try vcd.finish(time.nowPs());

    try testing.expectEqualStrings(
        \\$date today $end
        \\$version c2kemu $end
        \\$timescale 1 ps $end
        \\$scope module clocks $end
        \\$var real 64 ! sysclk_hz $end
        \\$upscope $end
        \\$enddefinitions $end
        \\#0
        \\$dumpvars
        \\r2500000 !
        \\$end
        \\#10000
        \\r200000000 !
        \\
    , writer.buffered());
}

test "advance: idle timestamps, none backwards or repeated" {
    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, 100_000_000);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    const a = try bus.register(testing.allocator, .{ .scope = "gpio", .name = "GPIO0" });

    var text: [512]u8 = undefined;
    var writer: Io.Writer = .fixed(&text);
    var buffer: [4]trace.Event = undefined;
    var vcd: Encoder = .init(&writer, bus.signals.items, null, &buffer);
    try bus.subscribe(testing.allocator, vcd.registration());
    try bus.begin(testing.allocator);
    try vcd.writeHeader("today");
    writer.end = 0;

    cycles = 2;
    try vcd.advance(time.nowPs());
    try vcd.advance(time.nowPs());
    bus.publish(a, 1);
    cycles = 5;
    try vcd.advance(time.nowPs());
    try testing.expectEqualStrings(
        \\#20000
        \\1!
        \\#50000
        \\
    , writer.buffered());
}

const test_device = &@import("../device/root.zig").f28p65x;

test "led_blink: golden VCD of GPIO12 toggles" {
    const elf_mod = @import("../elf.zig");
    const loader = @import("../loader.zig");
    const memory = @import("../memory.zig");
    const Peripherals = @import("../peripherals.zig").Peripherals;
    const Cpu = @import("../cpu.zig").Cpu;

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
    try periph.gpio.connect(testing.allocator, &bus);

    var text: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&text);
    var buffer: [8]trace.Event = undefined;
    var vcd: Encoder = .init(&writer, bus.signals.items, &.{ "GPIO12", "GPIO13" }, &buffer);
    try bus.subscribe(testing.allocator, vcd.registration());
    try bus.begin(testing.allocator);
    try vcd.writeHeader("led_blink test");

    const toggle: memory.Address = @intCast(elf.findSymbol("GPIO_togglePin").?.value);
    const delay: memory.Address = @intCast(elf.findSymbol("SysCtl_delay").?.value);
    for (0..4) |_| {
        try testing.expectEqual(.none, try cpu.runUntil(toggle, cpu.cycles + 1_000_000));
        try testing.expectEqual(.none, try cpu.runUntil(delay, cpu.cycles + 1_000));
        // Shortens the main loop delay (loop count in ACC) to keep the test fast.
        cpu.acc = 10;
    }
    try vcd.finish(time.nowPs());
    try testing.expectEqualStrings(@embedFile("testdata/led_blink.vcd"), writer.buffered());
}
