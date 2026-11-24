//! Built-in I2C bus taps, showing virtual bus traffic to the user:
//! * `LogTap`: transaction log, one text line per transaction
//!   (`S 0x50 W A 0x00 A 0x10 A P`), stamped with the emulated time of its start.
//! * `SignalTap`: bus activity as trace bus signals, for waveform exports
//!   (busy, address, current byte). Decoded transactions stay in the log.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const i2c = @import("bus.zig");
const trace = @import("../../trace.zig");
const timebase = @import("../../timebase.zig");

/// Transaction log of one bus. Tokens: `S` start, `Sr` repeated start, address
/// and direction (`W`, `R`), bytes, acknowledge (`A`, `N`, or `stuck` when a
/// target holds the bus), `P` stop, or `abandoned (<reason>)` when the
/// transaction ends without a stop (module reset by firmware, device reset, end
/// of the run). A line is written when its transaction ends (stop, abandon, or
/// the bus held by a target), so that it never mixes with other output to the
/// same writer.
pub const LogTap = struct {
    gpa: std.mem.Allocator,
    writer: *Io.Writer,
    /// Line prefix, e.g. `i2c.I2CA`.
    bus_name: []const u8,
    /// Tokens of the pending transaction.
    line: std.ArrayList(u8) = .empty,
    /// Start of the pending transaction, null between transactions.
    started_at: ?i2c.Time = null,
    /// First write or allocation error. Nothing is logged afterwards.
    err: ?anyerror = null,

    pub fn init(gpa: std.mem.Allocator, writer: *Io.Writer, bus_name: []const u8) LogTap {
        return .{ .gpa = gpa, .writer = writer, .bus_name = bus_name };
    }

    pub fn deinit(self: *LogTap) void {
        self.line.deinit(self.gpa);
    }

    pub fn onEvent(self: *LogTap, now: i2c.Time, event: *const i2c.Event) void {
        if (self.err != null) return;
        self.record(now, event) catch |err| {
            self.err = err;
        };
    }

    /// Flushes the writer; returns the first error met while logging.
    pub fn flush(self: *LogTap) !void {
        if (self.err) |err| return err;
        if (self.writer.buffered().len != 0) try self.writer.flush();
    }

    /// End of the run: writes the pending transaction, marked as abandoned,
    /// then flushes.
    pub fn finish(self: *LogTap) !void {
        if (self.err == null and self.started_at != null) {
            self.line.appendSlice(self.gpa, " abandoned (end of run)") catch |err| {
                self.err = err;
            };
            if (self.err == null) self.writeLine() catch |err| {
                self.err = err;
            };
        }
        try self.flush();
    }

    fn record(self: *LogTap, now: i2c.Time, event: *const i2c.Event) !void {
        const gpa = self.gpa;
        switch (event.*) {
            .start => |start| {
                if (self.started_at == null) {
                    self.started_at = now;
                } else {
                    try self.line.append(gpa, ' ');
                }
                try self.line.print(gpa, "{s} 0x{x:0>2} {s} {s}", .{
                    if (start.repeated) "Sr" else "S",
                    start.address,
                    if (start.direction == .write) "W" else "R",
                    switch (start.response) {
                        .ack => "A",
                        .nack => "N",
                        .stuck => "stuck",
                    },
                });
                // The bus reports nothing more until a reset.
                if (start.response == .stuck) try self.writeLine();
            },
            .byte => |byte| {
                if (self.started_at == null) self.started_at = now else try self.line.append(gpa, ' ');
                try self.line.print(gpa, "0x{x:0>2} {s}", .{ byte.value, if (byte.acked) "A" else "N" });
            },
            .stop => {
                // A stop on an idle bus (bus recovery) is a line of its own.
                if (self.started_at == null) self.started_at = now else try self.line.append(gpa, ' ');
                try self.line.append(gpa, 'P');
                try self.writeLine();
            },
            .abandoned => |reason| {
                if (self.started_at == null) return;
                try self.line.print(gpa, " abandoned ({s})", .{switch (reason) {
                    .module_reset => "module reset",
                    .device_reset => "device reset",
                }});
                try self.writeLine();
            },
        }
    }

    fn writeLine(self: *LogTap) !void {
        const start = self.started_at.?;
        try self.writer.print("cycle {d:>12} ", .{start.cycle});
        try timebase.formatSeconds(start.ps, self.writer);
        try self.writer.print(": {s}: {s}\n", .{ self.bus_name, self.line.items });
        self.line.clearRetainingCapacity();
        self.started_at = null;
    }
};

/// Bus activity on the trace bus, scope `i2c`, for bus `<name>`:
/// * `<name>_busy`: between a start and a stop, or held by a target.
/// * `<name>_address`: 7-bit address of the last start.
/// * `<name>_byte`: last byte written or read.
///
/// Events are stamped with the time of the bus call, which can lie a few cycles
/// before the current cycle count (bus calls happen when the controller is
/// advanced). A device reset frees the bus without an event: `busy` then stays
/// set until the next stop.
pub const SignalTap = struct {
    trace_bus: *trace.Bus,
    busy_signal: trace.SignalId,
    address_signal: trace.SignalId,
    byte_signal: trace.SignalId,
    busy: bool = false,
    address: i2c.Address = 0,
    byte: u8 = 0,

    /// Registers the signals of bus `bus_name` on `trace_bus`. Their names
    /// are allocated from `arena`, which must outlive `trace_bus`.
    pub fn connect(arena: std.mem.Allocator, trace_bus: *trace.Bus, bus_name: []const u8) !SignalTap {
        return .{
            .trace_bus = trace_bus,
            .busy_signal = try trace_bus.register(arena, .{ .scope = "i2c", .name = try std.fmt.allocPrint(arena, "{s}_busy", .{bus_name}) }),
            .address_signal = try trace_bus.register(arena, .{ .scope = "i2c", .name = try std.fmt.allocPrint(arena, "{s}_address", .{bus_name}), .width = 7 }),
            .byte_signal = try trace_bus.register(arena, .{ .scope = "i2c", .name = try std.fmt.allocPrint(arena, "{s}_byte", .{bus_name}), .width = 8 }),
        };
    }

    pub fn onEvent(self: *SignalTap, now: i2c.Time, event: *const i2c.Event) void {
        switch (event.*) {
            .start => |start| {
                self.setBusy(now, true);
                if (start.address != self.address) {
                    self.address = start.address;
                    self.trace_bus.publishAt(self.address_signal, start.address, now.cycle, now.ps);
                }
            },
            .byte => |byte| if (byte.value != self.byte) {
                self.byte = byte.value;
                self.trace_bus.publishAt(self.byte_signal, byte.value, now.cycle, now.ps);
            },
            .stop, .abandoned => self.setBusy(now, false),
        }
    }

    fn setBusy(self: *SignalTap, now: i2c.Time, busy: bool) void {
        if (busy == self.busy) return;
        self.busy = busy;
        self.trace_bus.publishAt(self.busy_signal, @intFromBool(busy), now.cycle, now.ps);
    }
};

// Tests.

const testing = std.testing;

/// Acknowledges every start and byte, reads return 0xA5.
const TestTarget = struct {
    pub fn onStart(_: *TestTarget, _: i2c.Time, _: i2c.Direction) bool {
        return true;
    }

    pub fn onWrite(_: *TestTarget, _: i2c.Time, _: u8) bool {
        return true;
    }

    pub fn onRead(_: *TestTarget, _: i2c.Time, _: bool) u8 {
        return 0xA5;
    }
};

/// 10 ns per cycle.
fn at(cycle: u64) i2c.Time {
    return .{ .cycle = cycle, .ps = cycle * 10_000 };
}

test "log tap: one line per transaction" {
    var bus: i2c.Bus = .init("I2CA");
    defer bus.deinit(testing.allocator);
    var target: TestTarget = .{};
    try bus.attach(0x50, .of(TestTarget, &target));
    var text: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&text);
    var log: LogTap = .init(testing.allocator, &writer, "i2c.I2CA");
    defer log.deinit();
    try bus.attachTap(testing.allocator, .of(LogTap, &log));

    _ = bus.start(at(10), 0x50, .write);
    _ = bus.writeByte(at(20), 0x00);
    _ = bus.writeByte(at(30), 0x10);
    bus.stop(at(40));
    _ = bus.start(at(50), 0x50, .write);
    _ = bus.writeByte(at(60), 0x01);
    _ = bus.start(at(70), 0x50, .read);
    _ = bus.readByte(at(80), true);
    _ = bus.readByte(at(90), false);
    bus.stop(at(100));
    _ = bus.start(at(110), 0x51, .write);
    bus.stop(at(120));
    bus.stop(at(130));
    bus.setFault(0x50, .stuck_busy);
    _ = bus.start(at(140), 0x50, .write);
    try log.flush();

    try testing.expectEqualStrings(
        \\cycle           10 0.000000100000 s: i2c.I2CA: S 0x50 W A 0x00 A 0x10 A P
        \\cycle           50 0.000000500000 s: i2c.I2CA: S 0x50 W A 0x01 A Sr 0x50 R A 0xa5 A 0xa5 N P
        \\cycle          110 0.000001100000 s: i2c.I2CA: S 0x51 W N P
        \\cycle          130 0.000001300000 s: i2c.I2CA: P
        \\cycle          140 0.000001400000 s: i2c.I2CA: S 0x50 W stuck
        \\
    , writer.buffered());
}

test "log tap: pending transaction written at the end of the run" {
    var bus: i2c.Bus = .init("I2CB");
    defer bus.deinit(testing.allocator);
    var target: TestTarget = .{};
    try bus.attach(0x50, .of(TestTarget, &target));
    var text: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&text);
    var log: LogTap = .init(testing.allocator, &writer, "i2c.I2CB");
    defer log.deinit();
    try bus.attachTap(testing.allocator, .of(LogTap, &log));

    _ = bus.start(at(1), 0x50, .write);
    _ = bus.writeByte(at(2), 0xFF);
    try log.finish();
    try testing.expectEqualStrings("cycle            1 0.000000010000 s: i2c.I2CB: S 0x50 W A 0xff A abandoned (end of run)\n", writer.buffered());
}

test "log tap: abandoned transaction with its reason, then a normal one" {
    var bus: i2c.Bus = .init("I2CA");
    defer bus.deinit(testing.allocator);
    var target: TestTarget = .{};
    try bus.attach(0x50, .of(TestTarget, &target));
    var text: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&text);
    var log: LogTap = .init(testing.allocator, &writer, "i2c.I2CA");
    defer log.deinit();
    try bus.attachTap(testing.allocator, .of(LogTap, &log));

    _ = bus.start(at(1), 0x50, .write);
    bus.abandon(at(2), .module_reset);
    // Nothing pending: no line.
    bus.abandon(at(3), .module_reset);
    _ = bus.start(at(4), 0x50, .write);
    bus.reset(at(5), .warm);
    _ = bus.start(at(6), 0x50, .write);
    bus.stop(at(7));
    try log.flush();
    try testing.expectEqualStrings(
        "cycle            1 0.000000010000 s: i2c.I2CA: S 0x50 W A abandoned (module reset)\n" ++
            "cycle            4 0.000000040000 s: i2c.I2CA: S 0x50 W A abandoned (device reset)\n" ++
            "cycle            6 0.000000060000 s: i2c.I2CA: S 0x50 W A P\n",
        writer.buffered(),
    );
}

test "signal tap: busy, address and byte on the trace bus, stamped with the bus call time" {
    var cycles: u64 = 0;
    var time: timebase.TimeBase = .init(&cycles, 100_000_000);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var trace_bus: trace.Bus = .init(&time);
    var signals: SignalTap = try .connect(arena, &trace_bus, "I2CA");
    var buffer: [16]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try trace_bus.subscribe(arena, .{ .ring = &ring });
    try trace_bus.begin(arena);
    try testing.expectEqualStrings("I2CA_busy", trace_bus.signals.items[signals.busy_signal].name);

    var bus: i2c.Bus = .init("I2CA");
    defer bus.deinit(testing.allocator);
    var target: TestTarget = .{};
    try bus.attach(0x50, .of(TestTarget, &target));
    try bus.attachTap(testing.allocator, .of(SignalTap, &signals));

    cycles = 100;
    _ = bus.start(at(10), 0x50, .write);
    _ = bus.writeByte(at(20), 0x00);
    _ = bus.writeByte(at(30), 0x10);
    _ = bus.writeByte(at(40), 0x10);
    bus.stop(at(50));

    const busy = signals.busy_signal;
    const address = signals.address_signal;
    const byte = signals.byte_signal;
    try testing.expectEqualSlices(trace.Event, &.{
        .{ .cycle = 10, .time_ps = 100_000, .signal = busy, .value = 1 },
        .{ .cycle = 10, .time_ps = 100_000, .signal = address, .value = 0x50 },
        .{ .cycle = 30, .time_ps = 300_000, .signal = byte, .value = 0x10 },
        .{ .cycle = 50, .time_ps = 500_000, .signal = busy, .value = 0 },
    }, ring.readable());
}
