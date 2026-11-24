//! Scripted CAN node: stands for the rest of a CAN network in tests and
//! scenarios. Replays a timed frame file (candump log format) on the virtual
//! CAN bus and records every frame it receives.
//!
//! Each frame is queued at its timestamp and sent in file order: a frame
//! delayed by a busy bus or a lost arbitration delays the following ones.
//! Unacknowledged frames are sent again, as a CAN controller with automatic
//! retransmission would.
//!
//! A script can repeat with a period (keep-alive frames): cycle n sends every
//! frame n periods later. A cycle still unfinished when the next one is due
//! (nobody acknowledges, e.g. firmware not started) is dropped instead of
//! queueing up, so that the traffic resumes on schedule once someone listens.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const Io = std.Io;
const can = @import("bus.zig");
const candump = @import("candump.zig");
const taps = @import("taps.zig");

pub const ScriptedNode = struct {
    gpa: std.mem.Allocator,
    script: []const Step,
    /// Index of the next frame to send, in the current cycle.
    next_index: usize = 0,
    /// Repetition period, 0 to play the script once.
    period_ps: u64 = 0,
    /// Cycle being played (0 without repetition).
    cycle: u64 = 0,
    /// Cycles dropped, or cut short, because the next one was due.
    dropped_cycles: u64 = 0,
    /// Keeps the received frames in `received` (for `writeReceived`).
    record: bool = true,
    received: std.ArrayList(Received) = .empty,
    /// Where received frames are written as they arrive, as a candump log
    /// whose interface field is `log_interface`.
    log: ?*Io.Writer = null,
    log_interface: []const u8 = "",
    /// First allocation or write error while recording. Nothing is recorded
    /// afterwards.
    err: ?anyerror = null,

    pub const Step = struct {
        ps: u64,
        frame: can.Frame,
    };

    pub const Received = struct {
        time: can.Time,
        frame: can.Frame,
    };

    pub const Timing = enum {
        /// Timestamps are emulated times.
        absolute,
        /// Timestamps are relative to the first frame of the file, which is
        /// sent at `offset_ps` (replay of a capture).
        relative,
    };

    pub const Options = struct {
        timing: Timing = .absolute,
        /// Added to every frame time.
        offset_ps: u64 = 0,
        /// Only replays the lines of this interface; all lines when null.
        interface: ?[]const u8 = null,
        /// Plays the script again every period (0: once). Must exceed the
        /// time from the first frame to the last.
        period_ps: u64 = 0,
    };

    /// Parses a candump log. On a parse error, `error_line` holds the 1-based
    /// line number.
    pub fn parse(gpa: std.mem.Allocator, text: []const u8, options: Options, error_line: *usize) !ScriptedNode {
        var steps: std.ArrayList(Step) = .empty;
        errdefer steps.deinit(gpa);
        var first_ps: ?u128 = null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var line_number: usize = 0;
        while (lines.next()) |line| {
            line_number += 1;
            error_line.* = line_number;
            const record = try candump.parseRecord(line) orelse continue;
            if (options.interface) |interface| {
                if (!std.mem.eql(u8, interface, record.interface)) continue;
            }
            first_ps = first_ps orelse record.ps;
            const base: u128 = switch (options.timing) {
                .absolute => 0,
                .relative => first_ps.?,
            };
            if (record.ps < base) return error.TimestampBeforeFirstFrame;
            const ps = std.math.cast(u64, record.ps - base + options.offset_ps) orelse return error.TimestampOutOfRange;
            try steps.append(gpa, .{ .ps = ps, .frame = record.frame });
        }
        if (options.period_ps != 0 and steps.items.len != 0) {
            const span_ps = steps.items[steps.items.len - 1].ps - steps.items[0].ps;
            if (span_ps >= options.period_ps) return error.PeriodTooShort;
        }
        return .{ .gpa = gpa, .script = try steps.toOwnedSlice(gpa), .period_ps = options.period_ps };
    }

    pub fn deinit(self: *ScriptedNode) void {
        self.gpa.free(self.script);
        self.received.deinit(self.gpa);
    }

    /// Every frame of the script sent (never for a repeating script).
    pub fn isDone(self: *const ScriptedNode) bool {
        return self.script.len == 0 or (self.period_ps == 0 and self.next_index == self.script.len);
    }

    /// Time of the next frame to send, null when done.
    pub fn nextFramePs(self: *const ScriptedNode) ?u64 {
        if (self.isDone()) return null;
        return self.script[self.next_index].ps + self.cycle * self.period_ps;
    }

    pub fn nextTx(self: *ScriptedNode) ?can.TxRequest {
        const ready_ps = self.nextFramePs() orelse return null;
        return .{ .frame = &self.script[self.next_index].frame, .ready_ps = ready_ps };
    }

    pub fn onTxDone(self: *ScriptedNode, now: can.Time, _: *const can.Frame, acked: bool) void {
        if (acked) {
            self.next_index += 1;
            if (self.period_ps != 0 and self.next_index == self.script.len) {
                self.next_index = 0;
                self.cycle += 1;
            }
        } else if (self.period_ps != 0) {
            // The frame is sent again until acknowledged, unless the next
            // cycle is due: then the cycle in progress is dropped.
            const first_ps = self.script[0].ps;
            const due_cycle = if (now.ps >= first_ps) (now.ps - first_ps) / self.period_ps else 0;
            if (due_cycle > self.cycle) {
                self.dropped_cycles += due_cycle - self.cycle;
                self.cycle = due_cycle;
                self.next_index = 0;
            }
        }
    }

    pub fn onRx(self: *ScriptedNode, now: can.Time, frame: *const can.Frame) void {
        if (self.err != null) return;
        if (self.log) |writer| candump.writeRecord(writer, now.ps, self.log_interface, frame) catch |err| {
            self.err = err;
            return;
        };
        if (self.record) self.received.append(self.gpa, .{ .time = now, .frame = frame.* }) catch |err| {
            self.err = err;
        };
    }

    /// Flushes the log; returns the first error met while recording.
    pub fn flushLog(self: *ScriptedNode) !void {
        if (self.err) |err| return err;
        if (self.log) |writer| try writer.flush();
    }

    /// Writes the received frames as a candump log.
    pub fn writeReceived(self: *const ScriptedNode, writer: *Io.Writer, interface: []const u8) !void {
        if (self.err) |err| return err;
        for (self.received.items) |*received| {
            try candump.writeRecord(writer, received.time.ps, interface, &received.frame);
        }
    }
};

const testing = std.testing;

/// Acknowledges everything and echoes each frame with its identifier + 1, one
/// microsecond after reception.
const EchoNode = struct {
    pending: ?can.Frame = null,
    ready_ps: u64 = 0,

    pub fn nextTx(self: *EchoNode) ?can.TxRequest {
        const frame = &(self.pending orelse return null);
        return .{ .frame = frame, .ready_ps = self.ready_ps };
    }

    pub fn onTxDone(self: *EchoNode, _: can.Time, _: *const can.Frame, acked: bool) void {
        if (acked) self.pending = null;
    }

    pub fn onRx(self: *EchoNode, now: can.Time, frame: *const can.Frame) void {
        var echo = frame.*;
        echo.id += 1;
        self.pending = echo;
        self.ready_ps = now.ps + 1_000_000;
    }
};

test "replays a candump log, records the answers" {
    const script =
        \\# Requests to the echo node
        \\(0000000000.000100) can0 100#0102
        \\(0000000000.000110) can1 7FF#FF
        \\(0000000000.000150) can0 200#R
        \\(0000000000.001000) can0 300#
        \\
    ;
    var error_line: usize = 0;
    var node: ScriptedNode = try .parse(testing.allocator, script, .{ .interface = "can0" }, &error_line);
    defer node.deinit();
    try testing.expectEqual(3, node.script.len);
    try testing.expectEqual(100_000_000, node.nextFramePs());

    var bus: can.Bus = .init("MCANA", .{ .bit_rate = 1_000_000 });
    defer bus.deinit(testing.allocator);
    var echo: EchoNode = .{};
    _ = try bus.attach(testing.allocator, .of(ScriptedNode, &node));
    _ = try bus.attach(testing.allocator, .of(EchoNode, &echo));
    var log_text: [512]u8 = undefined;
    var log_writer: Io.Writer = .fixed(&log_text);
    var log: taps.LogTap = .init(&log_writer, "MCANA");
    try bus.attachTap(testing.allocator, .of(taps.LogTap, &log));
    bus.advance(.{ .cycle = 0, .ps = 2_000_000_000 });
    try testing.expect(node.isDone());
    try log.flush();
    try testing.expectEqualStrings(
        \\(0000000000.000164) MCANA 100#0102
        \\(0000000000.000231) MCANA 101#0102
        \\(0000000000.000281) MCANA 200#R
        \\(0000000000.000330) MCANA 201#R
        \\(0000000000.001048) MCANA 300#
        \\(0000000000.001098) MCANA 301#
        \\
    , log_writer.buffered());

    var buffer: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    try node.writeReceived(&writer, "MCANA");
    // 1 us per bit. 100#0102 (64 bits) from 100 us; its echo, ready at 165 us,
    // and 200#R, queued at 150 us, compete at the end of the intermission
    // (167 us): the echo 101#0102 wins, ends at 231 us, then 200#R (47 bits)
    // and its echo 201#R (46 bits) from 284 us. 300# (48 bits) at 1000 us, its
    // echo (47 bits) from 1051 us.
    try testing.expectEqualStrings(
        \\(0000000000.000231) MCANA 101#0102
        \\(0000000000.000330) MCANA 201#R
        \\(0000000000.001098) MCANA 301#
        \\
    , writer.buffered());
}

test "relative timing, parse errors" {
    var error_line: usize = 0;
    var node: ScriptedNode = try .parse(testing.allocator,
        \\(1436509052.249713) vcan0 044#2A
        \\(1436509052.250713) vcan0 045#2B
    , .{ .timing = .relative, .offset_ps = 5 }, &error_line);
    defer node.deinit();
    try testing.expectEqual(5, node.script[0].ps);
    try testing.expectEqual(1_000_000_005, node.script[1].ps);

    try testing.expectError(error.InvalidFrame, ScriptedNode.parse(testing.allocator,
        \\(0.1) can0 044#2A
        \\(0.2) can0 044#2
    , .{}, &error_line));
    try testing.expectEqual(2, error_line);
}

/// Acknowledges frames from `listen_ps` on, records their end times.
const LateListener = struct {
    listen_ps: u64,
    ends_ps: std.ArrayList(u64) = .empty,

    pub fn nextTx(_: *LateListener) ?can.TxRequest {
        return null;
    }

    pub fn onTxDone(_: *LateListener, _: can.Time, _: *const can.Frame, _: bool) void {}

    pub fn onRx(self: *LateListener, now: can.Time, _: *const can.Frame) void {
        self.ends_ps.append(testing.allocator, now.ps) catch unreachable;
    }

    pub fn acknowledges(self: *LateListener) bool {
        // Bus time is not known here: the test moves `listen_ps` to 0 once due.
        return self.listen_ps == 0;
    }
};

test "repeat: keep-alive every period, in order" {
    var error_line: usize = 0;
    var node: ScriptedNode = try .parse(testing.allocator,
        \\(0.000000) can0 100#01
        \\(0.000200) can0 101#02
    , .{ .period_ps = 1_000_000_000 }, &error_line);
    defer node.deinit();
    var listener: LateListener = .{ .listen_ps = 0 };
    defer listener.ends_ps.deinit(testing.allocator);
    var bus: can.Bus = .init("MCANA", .{ .bit_rate = 1_000_000 });
    defer bus.deinit(testing.allocator);
    _ = try bus.attach(testing.allocator, .of(ScriptedNode, &node));
    _ = try bus.attach(testing.allocator, .of(LateListener, &listener));
    bus.advance(.{ .cycle = 0, .ps = 3_500_000_000 });
    // Four cycles (0, 1, 2, 3 ms), two frames each.
    try testing.expectEqual(8, listener.ends_ps.items.len);
    try testing.expectEqual(0, node.dropped_cycles);
    try testing.expect(!node.isDone());
    try testing.expectEqual(4_000_000_000, node.nextFramePs());
}

test "repeat: unacknowledged cycles are dropped, no burst when the listener comes" {
    var error_line: usize = 0;
    var node: ScriptedNode = try .parse(testing.allocator, "(0.000000) can0 100#01\n", .{ .period_ps = 1_000_000_000 }, &error_line);
    defer node.deinit();
    var listener: LateListener = .{ .listen_ps = 1 };
    defer listener.ends_ps.deinit(testing.allocator);
    var bus: can.Bus = .init("MCANA", .{ .bit_rate = 1_000_000 });
    defer bus.deinit(testing.allocator);
    _ = try bus.attach(testing.allocator, .of(ScriptedNode, &node));
    _ = try bus.attach(testing.allocator, .of(LateListener, &listener));
    bus.advance(.{ .cycle = 0, .ps = 10_500_000_000 });
    try testing.expectEqual(0, listener.ends_ps.items.len);
    try testing.expectEqual(10, node.cycle);
    try testing.expectEqual(10, node.dropped_cycles);
    listener.listen_ps = 0;
    bus.advance(.{ .cycle = 0, .ps = 13_500_000_000 });
    // The pending frame goes out at once, then one per period.
    try testing.expectEqual(4, listener.ends_ps.items.len);
    try testing.expectEqual(14_000_000_000, node.nextFramePs());
}

test "repeat: period shorter than the script is rejected" {
    var error_line: usize = 0;
    try testing.expectError(error.PeriodTooShort, ScriptedNode.parse(testing.allocator,
        \\(0.000000) can0 100#01
        \\(0.001000) can0 101#02
    , .{ .period_ps = 1_000_000_000 }, &error_line));
}

test "log: received frames are streamed, not kept" {
    var error_line: usize = 0;
    var node: ScriptedNode = try .parse(testing.allocator, "", .{}, &error_line);
    defer node.deinit();
    var buffer: [128]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    node.log = &writer;
    node.log_interface = "MCANA";
    node.record = false;
    node.onRx(.{ .cycle = 0, .ps = 1_000_000 }, &.classic(0x123, false, &.{0xAB}));
    try node.flushLog();
    try testing.expectEqualStrings("(0000000000.000001) MCANA 123#AB\n", writer.buffered());
    try testing.expectEqual(0, node.received.items.len);
}
