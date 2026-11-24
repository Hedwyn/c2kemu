//! Built-in CAN bus taps, showing virtual bus traffic to the user:
//! * `LogTap`: candump log of the frames delivered on the bus, readable by
//!   can-utils (`canplayer`, `log2asc`) and by scripted nodes.
//! * `SignalTap`: bus activity as trace bus signals, for waveform exports
//!   (busy, identifier of the frame on the wire).
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const Io = std.Io;
const can = @import("bus.zig");
const candump = @import("candump.zig");
const trace = @import("../../trace.zig");
const timebase = @import("../../timebase.zig");

/// candump log of one bus, one line per acknowledged frame, stamped with its
/// end of frame (when receivers get it). Unacknowledged attempts are not
/// logged. The interface field is the bus name, so that a log replays on a
/// host interface with `canplayer vcan0=<bus name> -I <file>`.
pub const LogTap = struct {
    writer: *Io.Writer,
    bus_name: []const u8,
    /// First write error. Nothing is logged afterwards.
    err: ?anyerror = null,

    pub fn init(writer: *Io.Writer, bus_name: []const u8) LogTap {
        return .{ .writer = writer, .bus_name = bus_name };
    }

    pub fn onEvent(self: *LogTap, now: can.Time, event: *const can.Event) void {
        if (self.err != null) return;
        const end = switch (event.*) {
            .frame_start => return,
            .frame_end => |end| end,
        };
        if (!end.acked) return;
        candump.writeRecord(self.writer, now.ps, self.bus_name, end.frame) catch |err| {
            self.err = err;
        };
    }

    /// Flushes the writer; returns the first error met while logging.
    pub fn flush(self: *LogTap) !void {
        if (self.err) |err| return err;
        if (self.writer.buffered().len != 0) try self.writer.flush();
    }
};

/// Bus activity on the trace bus, scope `can`, for bus `<name>`:
/// * `<name>_busy`: a frame (or the error frame ending it) on the wire;
/// * `<name>_id`: identifier of the last frame that won arbitration.
///
/// Events are stamped with the bus timeline, which can lie before the current
/// cycle count (the bus is evaluated lazily).
pub const SignalTap = struct {
    trace_bus: *trace.Bus,
    busy_signal: trace.SignalId,
    id_signal: trace.SignalId,
    id: u29 = 0,

    /// Registers the signals of bus `bus_name` on `trace_bus`.
    pub fn connect(gpa: std.mem.Allocator, trace_bus: *trace.Bus, bus_name: []const u8) !SignalTap {
        return .{
            .trace_bus = trace_bus,
            .busy_signal = try trace_bus.register(gpa, .{ .scope = "can", .name = try std.fmt.allocPrint(gpa, "{s}_busy", .{bus_name}) }),
            .id_signal = try trace_bus.register(gpa, .{ .scope = "can", .name = try std.fmt.allocPrint(gpa, "{s}_id", .{bus_name}), .width = 29 }),
        };
    }

    pub fn onEvent(self: *SignalTap, now: can.Time, event: *const can.Event) void {
        switch (event.*) {
            .frame_start => |start| {
                self.trace_bus.publishAt(self.busy_signal, 1, now.cycle, now.ps);
                if (start.frame.id != self.id) {
                    self.id = start.frame.id;
                    self.trace_bus.publishAt(self.id_signal, start.frame.id, now.cycle, now.ps);
                }
            },
            .frame_end => self.trace_bus.publishAt(self.busy_signal, 0, now.cycle, now.ps),
        }
    }
};

const testing = std.testing;

/// Sends its frames, all ready at 0.
const TestSender = struct {
    queue: []const can.Frame,

    pub fn nextTx(self: *TestSender) ?can.TxRequest {
        if (self.queue.len == 0) return null;
        return .{ .frame = &self.queue[0], .ready_ps = 0 };
    }

    pub fn onTxDone(self: *TestSender, _: can.Time, _: *const can.Frame, acked: bool) void {
        if (acked) self.queue = self.queue[1..];
    }

    pub fn onRx(_: *TestSender, _: can.Time, _: *const can.Frame) void {}
};

const frames = [_]can.Frame{ .classic(0x123, false, &.{ 0xDE, 0xAD }), .classic(0x1ABCDE12, true, &.{}) };

test "log tap: candump lines at the end of each frame" {
    var bus: can.Bus = .init("MCANA", .{});
    defer bus.deinit(testing.allocator);
    var a: TestSender = .{ .queue = &frames };
    var b: TestSender = .{ .queue = &.{} };
    _ = try bus.attach(testing.allocator, .of(TestSender, &a));
    const b_id = try bus.attach(testing.allocator, .of(TestSender, &b));
    var text: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&text);
    var log: LogTap = .init(&writer, "MCANA");
    try bus.attachTap(testing.allocator, .of(LogTap, &log));

    bus.advance(.{ .cycle = 0, .ps = 1 });
    // Unacknowledged attempts, retransmitted until 1 ms, are not logged.
    bus.setFault(b_id, .no_ack);
    bus.advance(.{ .cycle = 0, .ps = 1_000_000_000 });
    bus.setFault(b_id, .none);
    bus.advance(.{ .cycle = 0, .ps = 2_000_000_000 });
    try log.flush();
    const end_first = bus.frameDurationPs(&frames[0]);
    // 61 bits at 500 kbit/s.
    try testing.expectEqual(122_000_000, end_first);
    try testing.expectStringStartsWith(writer.buffered(),
        \\(0000000000.000122) MCANA 123#DEAD
        \\(0000000000.001
    );
    try testing.expectStringEndsWith(writer.buffered(), " MCANA 1ABCDE12#\n");
}

test "signal tap: busy and identifier" {
    var cycles: u64 = 0;
    var time: timebase.TimeBase = .init(&cycles, 100_000_000);
    var trace_bus: trace.Bus = .init(&time);
    // Signal names live as long as the trace bus: both use the arena, as in a run.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var signals: SignalTap = try .connect(arena, &trace_bus, "MCANA");
    var buffer: [16]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try trace_bus.subscribe(arena, .{ .ring = &ring });
    try trace_bus.begin(arena);
    try testing.expectEqualStrings("MCANA_id", trace_bus.signals.items[signals.id_signal].name);

    var bus: can.Bus = .init("MCANA", .{});
    defer bus.deinit(testing.allocator);
    bus.time_base = &time;
    var a: TestSender = .{ .queue = &frames };
    var b: TestSender = .{ .queue = &.{} };
    _ = try bus.attach(testing.allocator, .of(TestSender, &a));
    _ = try bus.attach(testing.allocator, .of(TestSender, &b));
    try bus.attachTap(testing.allocator, .of(SignalTap, &signals));

    // 1 ms at 100 MHz.
    cycles = 100_000;
    bus.advance(.{ .cycle = cycles, .ps = time.nowPs() });
    const busy = signals.busy_signal;
    const id = signals.id_signal;
    const first_end = bus.frameDurationPs(&frames[0]);
    const second_start = first_end + 3 * 2_000_000;
    const second_end = second_start + bus.frameDurationPs(&frames[1]);
    try testing.expectEqualSlices(trace.Event, &.{
        .{ .cycle = 0, .time_ps = 0, .signal = busy, .value = 1 },
        .{ .cycle = 0, .time_ps = 0, .signal = id, .value = 0x123 },
        .{ .cycle = first_end / 10_000, .time_ps = first_end, .signal = busy, .value = 0 },
        .{ .cycle = second_start / 10_000, .time_ps = second_start, .signal = busy, .value = 1 },
        .{ .cycle = second_start / 10_000, .time_ps = second_start, .signal = id, .value = 0x1ABCDE12 },
        .{ .cycle = second_end / 10_000, .time_ps = second_end, .signal = busy, .value = 0 },
    }, ring.readable());
}
