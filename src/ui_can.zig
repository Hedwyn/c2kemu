//! CAN traffic of a debug session, for the UI: the frames seen on the buses it
//! listens to, and a node through which it sends frames of its own. The front
//! end is one more node of the bus, next to the device and the scripted nodes
//! of the board file.
//!
//! Frames: a tap on each bus records every frame that ends (acknowledged or
//! not) in a ring with increasing sequence numbers. The debugger thread reads
//! the ring (`Log.read`) from the last number it saw; a client too slow loses
//! the oldest frames and is told how many.
//!
//! Sending: requests of the debugger thread only park the frame in a mailbox;
//! the run loop moves it to the node between slices (`Ui.drain`), ready at the
//! emulated time reached then, so the device never sees a frame appear inside
//! a slice.
//!
//! @date: 02.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const can = @import("vbus/can/bus.zig");
const kcd = @import("can_db/kcd.zig");

/// What the UI file gives the UI on the CAN side.
pub const Wiring = struct {
    /// CAN modules the UI listens to and sends on (`MCANA`).
    buses: []const []const u8 = &.{},
    /// Signal database (`can_db`), null without one.
    database: ?*const kcd.Database = null,
};

pub const Frame = can.Frame;

/// Who sent a frame, seen from the device.
pub const Direction = enum { rx, tx };

/// A frame that ended on a bus.
pub const Record = struct {
    /// Number in the ring: increases by one per frame, from 0.
    seq: u64,
    /// End of the frame, emulated picoseconds.
    ps: u64,
    /// Index in `Ui.buses`.
    bus: u8,
    direction: Direction,
    /// Some node acknowledged it (an unacknowledged frame ends as an error frame).
    acked: bool,
    frame: Frame,
};

/// Frames kept for the debugger thread.
pub const ring_len = 16384;

/// Ring of the recorded frames, shared by the run loop (taps) and the
/// debugger thread.
pub const Log = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    records: []Record,
    /// Number of the next frame; also how many were ever recorded.
    next_seq: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, io: Io, capacity: usize) !Log {
        return .{ .io = io, .records = try gpa.alloc(Record, capacity) };
    }

    pub fn deinit(self: *Log, gpa: std.mem.Allocator) void {
        gpa.free(self.records);
    }

    /// Run loop (taps).
    pub fn append(self: *Log, bus: u8, ps: u64, direction: Direction, acked: bool, frame: *const Frame) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.records[@intCast(self.next_seq % self.records.len)] = .{
            .seq = self.next_seq,
            .ps = ps,
            .bus = bus,
            .direction = direction,
            .acked = acked,
            .frame = frame.*,
        };
        self.next_seq += 1;
    }

    pub const Batch = struct {
        /// Number to ask for next time.
        next: u64,
        /// Frames between `since` and the first one returned that the ring
        /// no longer holds.
        lost: u64,
    };

    /// Appends to `out` the frames numbered `since` and above, at most
    /// `limit` of them.
    pub fn read(self: *Log, gpa: std.mem.Allocator, since: u64, limit: usize, out: *std.ArrayList(Record)) !Batch {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const oldest = self.next_seq -| self.records.len;
        const first = @max(since, oldest);
        const end = @min(self.next_seq, first +| limit);
        try out.ensureUnusedCapacity(gpa, @intCast(end - first));
        var seq = first;
        while (seq < end) : (seq += 1) out.appendAssumeCapacity(self.records[@intCast(seq % self.records.len)]);
        return .{ .next = end, .lost = first -| since };
    }
};

/// Tap of a bus feeding the log.
const Tap = struct {
    log: *Log,
    bus: u8,
    /// Node of the device controller on this bus: its frames are `tx`.
    device_node: can.NodeId,

    pub fn onEvent(self: *Tap, now: can.Time, event: *const can.Event) void {
        switch (event.*) {
            .frame_start => {},
            .frame_end => |end| self.log.append(self.bus, now.ps, if (end.transmitter == self.device_node) .tx else .rx, end.acked, end.frame),
        }
    }
};

/// Frames a node can hold before the UI is told the queue is full.
pub const queue_len = 32;

/// A node on a bus that acknowledges every frame and sends the frames queued
/// by `Ui.drain`, in order, each one again until acknowledged (as a
/// controller would). The board file creates it (`[[can]]` without script),
/// so the bus has it in every run; the UI of a debug session sends through it.
pub const Sender = struct {
    frames: [queue_len]Frame = undefined,
    ready_ps: [queue_len]u64 = undefined,
    head: usize = 0,
    count: usize = 0,

    pub fn nextTx(self: *Sender) ?can.TxRequest {
        if (self.count == 0) return null;
        return .{ .frame = &self.frames[self.head], .ready_ps = self.ready_ps[self.head] };
    }

    pub fn onTxDone(self: *Sender, _: can.Time, _: *const Frame, acked: bool) void {
        if (!acked or self.count == 0) return;
        self.head = (self.head + 1) % queue_len;
        self.count -= 1;
    }

    pub fn onRx(_: *Sender, _: can.Time, _: *const Frame) void {}

    fn push(self: *Sender, frame: Frame, ready_ps: u64) bool {
        if (self.count == queue_len) return false;
        const slot = (self.head + self.count) % queue_len;
        self.frames[slot] = frame;
        self.ready_ps[slot] = ready_ps;
        self.count += 1;
        return true;
    }
};

pub const SendError = error{ UnknownBus, QueueFull };

/// One bus of the UI.
const UiBus = struct {
    name: []const u8,
    bus: *can.Bus,
    sender: *Sender,
    /// Holds the node when the UI created it (`connect`).
    own_sender: Sender = .{},
    tap: Tap,
    /// Frames posted by the debugger thread, guarded by `Ui.mutex`.
    mailbox: [queue_len]Frame = undefined,
    mailbox_count: usize = 0,
};

/// What the UI sees and drives on the CAN buses of a run.
pub const Ui = struct {
    gpa: std.mem.Allocator,
    io: Io,
    log: Log,
    buses: std.ArrayList(*UiBus) = .empty,
    mutex: Io.Mutex = .init,
    /// Any mailbox not empty: lets the run loop skip the mutex.
    any_posted: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: std.mem.Allocator, io: Io) !Ui {
        return .{ .gpa = gpa, .io = io, .log = try .init(gpa, io, ring_len) };
    }

    pub fn deinit(self: *Ui) void {
        for (self.buses.items) |entry| self.gpa.destroy(entry);
        self.buses.deinit(self.gpa);
        self.log.deinit(self.gpa);
    }

    /// Puts the UI on `bus`: a tap recording the frames, and a sending node
    /// of its own. `device_node` is the controller of the device on that bus.
    pub fn connect(self: *Ui, bus: *can.Bus, device_node: can.NodeId) !void {
        try self.add(bus, device_node, null);
    }

    /// As `connect`, sending through `sender`, a node already on `bus`.
    pub fn connectNode(self: *Ui, bus: *can.Bus, device_node: can.NodeId, sender: *Sender) !void {
        try self.add(bus, device_node, sender);
    }

    fn add(self: *Ui, bus: *can.Bus, device_node: can.NodeId, sender: ?*Sender) !void {
        const index = self.buses.items.len;
        const entry = try self.gpa.create(UiBus);
        errdefer self.gpa.destroy(entry);
        entry.* = .{
            .name = bus.name,
            .bus = bus,
            .sender = sender orelse undefined,
            .tap = .{ .log = &self.log, .bus = @intCast(index), .device_node = device_node },
        };
        try self.buses.append(self.gpa, entry);
        errdefer _ = self.buses.pop();
        if (sender == null) {
            entry.sender = &entry.own_sender;
            _ = try bus.attach(self.gpa, .of(Sender, entry.sender));
        }
        try bus.attachTap(self.gpa, .of(Tap, &entry.tap));
    }

    fn find(self: *const Ui, name: []const u8) ?*UiBus {
        for (self.buses.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry;
        }
        return null;
    }

    /// Debugger thread: asks to send `frame` on the bus `name`; takes effect
    /// at the next slice of the run.
    pub fn send(self: *Ui, name: []const u8, frame: Frame) SendError!void {
        const entry = self.find(name) orelse return error.UnknownBus;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (entry.mailbox_count == queue_len) return error.QueueFull;
        entry.mailbox[entry.mailbox_count] = frame;
        entry.mailbox_count += 1;
        self.any_posted.store(true, .release);
    }

    /// Run loop, between slices: moves the posted frames to the nodes, ready
    /// at `now_ps`. Returns whether any moved (the bus has something to do
    /// earlier than the device expected).
    pub fn drain(self: *Ui, now_ps: u64) bool {
        if (!self.any_posted.load(.acquire)) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.any_posted.store(false, .monotonic);
        var moved = false;
        for (self.buses.items) |entry| {
            for (entry.mailbox[0..entry.mailbox_count]) |frame| {
                if (entry.sender.push(frame, now_ps)) moved = true;
            }
            entry.mailbox_count = 0;
        }
        return moved;
    }
};

const testing = std.testing;

/// Stand-in for the device controller: acknowledges everything and sends
/// the frames set in `outgoing`.
const TestDevice = struct {
    outgoing: ?Frame = null,
    received: u32 = 0,

    pub fn nextTx(self: *TestDevice) ?can.TxRequest {
        const frame = &(self.outgoing orelse return null);
        return .{ .frame = frame, .ready_ps = 0 };
    }

    pub fn onTxDone(self: *TestDevice, _: can.Time, _: *const Frame, acked: bool) void {
        if (acked) self.outgoing = null;
    }

    pub fn onRx(self: *TestDevice, _: can.Time, _: *const Frame) void {
        self.received += 1;
    }
};

test "a frame sent by the UI reaches the device and is logged as received" {
    var bus: can.Bus = .init("MCANA", .{});
    defer bus.deinit(testing.allocator);
    var device: TestDevice = .{};
    const device_node = try bus.attach(testing.allocator, .of(TestDevice, &device));
    var ui: Ui = try .init(testing.allocator, testing.io);
    defer ui.deinit();
    try ui.connect(&bus, device_node);

    try ui.send("mcana", .classic(0x110, false, &.{ 0xA0, 0x0F }));
    try testing.expectError(error.UnknownBus, ui.send("CANB", .classic(1, false, &.{})));
    try testing.expect(bus.nextStartPs() == null);
    try testing.expect(ui.drain(1_000_000));
    try testing.expect(!ui.drain(2_000_000));
    try testing.expectEqual(@as(?u64, 1_000_000), bus.nextStartPs());
    bus.advance(.{ .cycle = 0, .ps = 10_000_000_000 });
    try testing.expectEqual(1, device.received);

    var records: std.ArrayList(Record) = .empty;
    defer records.deinit(testing.allocator);
    const batch = try ui.log.read(testing.allocator, 0, 100, &records);
    try testing.expectEqual(1, batch.next);
    try testing.expectEqual(0, batch.lost);
    try testing.expectEqual(1, records.items.len);
    try testing.expectEqual(Direction.rx, records.items[0].direction);
    try testing.expect(records.items[0].acked);
    try testing.expectEqual(0x110, records.items[0].frame.id);
    try testing.expectEqual(@as(u7, 2), records.items[0].frame.len());
}

test "frames of the device are logged as sent" {
    var bus: can.Bus = .init("MCANA", .{});
    defer bus.deinit(testing.allocator);
    var device: TestDevice = .{ .outgoing = .classic(0x111, false, &.{1}) };
    const device_node = try bus.attach(testing.allocator, .of(TestDevice, &device));
    var ui: Ui = try .init(testing.allocator, testing.io);
    defer ui.deinit();
    try ui.connect(&bus, device_node);
    bus.advance(.{ .cycle = 0, .ps = 10_000_000_000 });
    var records: std.ArrayList(Record) = .empty;
    defer records.deinit(testing.allocator);
    _ = try ui.log.read(testing.allocator, 0, 100, &records);
    try testing.expectEqual(1, records.items.len);
    try testing.expectEqual(Direction.tx, records.items[0].direction);
}

test "log: reading from a number, and losing the oldest frames" {
    var log: Log = try .init(testing.allocator, testing.io, 4);
    defer log.deinit(testing.allocator);
    const frame: Frame = .classic(1, false, &.{});
    for (0..6) |index| log.append(0, index * 10, .rx, true, &frame);
    var records: std.ArrayList(Record) = .empty;
    defer records.deinit(testing.allocator);
    // Frames 0 and 1 are gone.
    const batch = try log.read(testing.allocator, 0, 100, &records);
    try testing.expectEqual(2, batch.lost);
    try testing.expectEqual(6, batch.next);
    try testing.expectEqual(4, records.items.len);
    try testing.expectEqual(2, records.items[0].seq);
    // Limit, then the rest.
    records.clearRetainingCapacity();
    const first = try log.read(testing.allocator, 3, 2, &records);
    try testing.expectEqual(5, first.next);
    const rest = try log.read(testing.allocator, first.next, 100, &records);
    try testing.expectEqual(6, rest.next);
    try testing.expectEqual(0, rest.lost);
    try testing.expectEqual(3, records.items.len);
}

test "a frame nobody acknowledges stays queued" {
    var bus: can.Bus = .init("MCANA", .{});
    defer bus.deinit(testing.allocator);
    var ui: Ui = try .init(testing.allocator, testing.io);
    defer ui.deinit();
    // No device on the bus: node 0 is the UI's own, so give a dummy id.
    try ui.connect(&bus, 99);
    try ui.send("MCANA", .classic(0x7, false, &.{}));
    try testing.expect(ui.drain(0));
    bus.advance(.{ .cycle = 0, .ps = 5_000_000_000 });
    try testing.expectEqual(1, ui.buses.items[0].sender.count);
}
