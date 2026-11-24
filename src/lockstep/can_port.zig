//! CAN bus of a lockstep session: the master stands for the rest of the CAN
//! network. It sends frames from time stamps it chooses and receives every
//! frame the other nodes put on the bus, the device's included.
//!
//! The port is a node of the virtual bus of a CAN module. It acknowledges
//! what it receives, so that a device alone with its master gets an answer.
//! Frames are queued in the order the master gave them, each no earlier than
//! its time stamp, and sent again until someone acknowledges them.
//!
//! @date: 24.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const can = @import("../vbus/can/bus.zig");
const protocol = @import("protocol.zig");

pub const CanPort = struct {
    gpa: std.mem.Allocator,
    /// CAN module, which names the bus (`MCANA`).
    name: []const u8,
    /// Set by `attach`.
    bus: ?*can.Bus = null,
    /// Frames of the master, by time stamp; consumed from `head`.
    queue: std.ArrayList(Queued) = .empty,
    head: usize = 0,
    /// Frames received since the last report.
    received: std.ArrayList(protocol.CanEvent) = .empty,
    /// Time stamp of the last frame queued.
    last_stamp_ps: u64 = 0,
    /// A received frame could not be stored.
    overflow: bool = false,

    const Queued = struct { stamp_ps: u64, frame: can.Frame };

    pub fn deinit(self: *CanPort) void {
        self.queue.deinit(self.gpa);
        self.received.deinit(self.gpa);
    }

    /// Puts the port on `bus`.
    pub fn attach(self: *CanPort, bus: *can.Bus) !void {
        _ = try bus.attach(self.gpa, .of(CanPort, self));
        self.bus = bus;
    }

    /// Queues `frame` from `stamp_ps`, which must not precede the previous one.
    pub fn push(self: *CanPort, stamp_ps: u64, frame: can.Frame) !void {
        std.debug.assert(stamp_ps >= self.last_stamp_ps);
        self.last_stamp_ps = stamp_ps;
        if (self.head == self.queue.items.len) {
            self.queue.clearRetainingCapacity();
            self.head = 0;
        }
        try self.queue.append(self.gpa, .{ .stamp_ps = stamp_ps, .frame = frame });
    }

    /// Runs the bus up to `now`, so that the frames ended by then are received.
    pub fn advance(self: *CanPort, now_ps: u64) void {
        const bus = self.bus orelse return;
        const cycle = if (bus.time_base) |base| base.cycleAt(now_ps) else 0;
        bus.advance(.{ .cycle = cycle, .ps = now_ps });
    }

    /// Moves the frames received up to `up_to_ps` into `out`, tagged with
    /// `index` (the port's index in the bus binding list).
    pub fn collect(self: *CanPort, index: u16, up_to_ps: u64, out: *std.ArrayList(protocol.CanEvent)) !void {
        var kept: usize = 0;
        for (self.received.items) |event| {
            if (event.ps > up_to_ps) {
                self.received.items[kept] = event;
                kept += 1;
                continue;
            }
            var reported = event;
            reported.bus = index;
            try out.append(self.gpa, reported);
        }
        self.received.shrinkRetainingCapacity(kept);
    }

    pub fn nextTx(self: *CanPort) ?can.TxRequest {
        if (self.head == self.queue.items.len) return null;
        const queued = &self.queue.items[self.head];
        return .{ .frame = &queued.frame, .ready_ps = queued.stamp_ps };
    }

    pub fn onTxDone(self: *CanPort, _: can.Time, _: *const can.Frame, acked: bool) void {
        if (acked) self.head += 1;
    }

    pub fn onRx(self: *CanPort, now: can.Time, frame: *const can.Frame) void {
        // A frame lost would break determinism silently: the report is short
        // of it, which the session notices through `overflow`.
        self.received.append(self.gpa, .{ .bus = 0, .ps = now.ps, .frame = frame.* }) catch {
            self.overflow = true;
        };
    }

};

const testing = std.testing;

/// Acknowledges, answers 0x100 with 0x101 (same data) right away.
const Device = struct {
    pending: ?can.Frame = null,

    pub fn nextTx(self: *Device) ?can.TxRequest {
        return .{ .frame = &(self.pending orelse return null), .ready_ps = 0 };
    }

    pub fn onTxDone(self: *Device, _: can.Time, _: *const can.Frame, acked: bool) void {
        if (acked) self.pending = null;
    }

    pub fn onRx(self: *Device, _: can.Time, frame: *const can.Frame) void {
        if (frame.id != 0x100) return;
        var answer = frame.*;
        answer.id = 0x101;
        self.pending = answer;
    }
};

test "master frames from their stamps, device frames reported with their end time" {
    var port: CanPort = .{ .gpa = testing.allocator, .name = "MCANA" };
    defer port.deinit();
    var device: Device = .{};
    var bus: can.Bus = .init("MCANA", .{ .bit_rate = 1_000_000 });
    defer bus.deinit(testing.allocator);
    try port.attach(&bus);
    _ = try bus.attach(testing.allocator, .of(Device, &device));

    try port.push(100_000_000, .classic(0x100, false, &.{ 1, 2 }));
    port.advance(50_000_000);
    var out: std.ArrayList(protocol.CanEvent) = .empty;
    defer out.deinit(testing.allocator);
    try port.collect(3, 50_000_000, &out);
    try testing.expectEqual(0, out.items.len);

    port.advance(1_000_000_000);
    try port.collect(3, 1_000_000_000, &out);
    // The device's answer: the master's own frame is not reported back.
    try testing.expectEqual(1, out.items.len);
    try testing.expectEqual(3, out.items[0].bus);
    try testing.expectEqual(0x101, out.items[0].frame.id);
    try testing.expect(out.items[0].ps > 100_000_000);
    try testing.expectEqual(0, port.received.items.len);
}
