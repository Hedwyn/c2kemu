//! Scripted CAN node: stands for the rest of a CAN network in tests and
//! scenarios. Replays a timed frame file (candump log format) on the virtual
//! CAN bus and records every frame it receives.
//!
//! Each frame is queued at its timestamp and sent in file order: a frame
//! delayed by a busy bus or a lost arbitration delays the following ones.
//! Unacknowledged frames are sent again, as a CAN controller with automatic
//! retransmission would.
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
    /// Index of the next frame to send.
    next_index: usize = 0,
    received: std.ArrayList(Received) = .empty,
    /// First allocation error while recording. Nothing is recorded afterwards.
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
        return .{ .gpa = gpa, .script = try steps.toOwnedSlice(gpa) };
    }

    pub fn deinit(self: *ScriptedNode) void {
        self.gpa.free(self.script);
        self.received.deinit(self.gpa);
    }

    /// Every frame of the script sent.
    pub fn isDone(self: *const ScriptedNode) bool {
        return self.next_index == self.script.len;
    }

    /// Time of the next frame to send, null when done.
    pub fn nextFramePs(self: *const ScriptedNode) ?u64 {
        if (self.isDone()) return null;
        return self.script[self.next_index].ps;
    }

    pub fn nextTx(self: *ScriptedNode) ?can.TxRequest {
        if (self.isDone()) return null;
        const step = &self.script[self.next_index];
        return .{ .frame = &step.frame, .ready_ps = step.ps };
    }

    pub fn onTxDone(self: *ScriptedNode, _: can.Time, _: *const can.Frame, acked: bool) void {
        if (acked) self.next_index += 1;
    }

    pub fn onRx(self: *ScriptedNode, now: can.Time, frame: *const can.Frame) void {
        if (self.err != null) return;
        self.received.append(self.gpa, .{ .time = now, .frame = frame.* }) catch |err| {
            self.err = err;
        };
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
