//! Virtual CAN bus: connects the on-chip CAN controllers to everything else on
//! the same physical bus (other ECUs, scripted nodes, bridges to host CAN
//! interfaces) and to taps observing the traffic.
//!
//! The bus works at frame level. Nodes queue frames; the bus places them on a
//! timeline in emulated picoseconds: when the bus is idle, every node with a
//! frame ready competes, the lowest arbitration field wins and holds the bus for
//! the frame duration (from the bit rate and the frame content, stuff bits
//! included), then for the intermission. Losers stay queued for the next
//! arbitration. At the end of the frame, every other node receives it.
//!
//! A frame is acknowledged when at least one other node able to acknowledge is
//! on the bus. An unacknowledged frame ends with an error frame, is delivered to
//! nobody, and the transmitter decides whether to send it again (CAN
//! controllers retransmit automatically by default).
//!
//! The bus is evaluated lazily: `advance(now)` runs the timeline up to `now`.
//! Nodes call it before looking at the bus state (e.g. a controller before
//! firmware reads its RX status) and the run loop calls it regularly;
//! `nextEventPs` tells when the next frame ends, `nextDeliveryPs` when a node
//! delivers frames from outside the bus (host frames due at their arrival
//! time). Frames are stamped with the time they actually occupied the bus,
//! whenever `advance` runs. An arbitration is only decided once emulated time
//! has gone past it, so that every frame queued up to that instant takes part.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const mmio = @import("../../mmio.zig");
const timebase = @import("../../timebase.zig");
const frame_mod = @import("frame.zig");

pub const Frame = frame_mod.Frame;

/// Emulated time of a bus event.
pub const Time = struct {
    /// CPU cycle count.
    cycle: u64,
    /// Emulated time, in picoseconds.
    ps: u64,
};

/// Index of a node on its bus, in attach order.
pub const NodeId = u16;

pub const Fault = enum {
    none,
    /// Off the bus: neither transmits, receives nor acknowledges.
    absent,
    /// Receives frames but never acknowledges them (listen-only node, broken
    /// transceiver).
    no_ack,
    /// Every transmission of the node fails with a bit error (e.g. broken
    /// transmit path): it ends with an error frame, timed as an
    /// unacknowledged frame, and is delivered to nobody. The node still
    /// receives and acknowledges frames.
    tx_error,
};

/// Frame a node wants to send, and from when.
pub const TxRequest = struct {
    frame: *const Frame,
    /// Earliest start of the frame, in picoseconds.
    ready_ps: u64,
};

/// Type-erased CAN node.
pub const Node = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Frame the node wants to send next, null when it has none. Called at
        /// every arbitration; must not change the node state.
        next_tx: *const fn (ctx: *anyopaque) ?TxRequest,
        /// End of the transmission of the frame last returned by `next_tx`.
        /// Unacknowledged frames stay queued unless the node drops them.
        on_tx_done: *const fn (ctx: *anyopaque, now: Time, frame: *const Frame, acked: bool) void,
        /// Frame sent by another node.
        on_rx: *const fn (ctx: *anyopaque, now: Time, frame: *const Frame) void,
        /// Device reset. Off-chip nodes usually only react to a power-on reset.
        on_reset: ?*const fn (ctx: *anyopaque, kind: mmio.ResetKind) void,
        /// Whether the node currently acknowledges frames, e.g. false for a
        /// CAN controller in initialization or bus monitoring mode. Null:
        /// always, unless faulted. Must not change the node state.
        acknowledges: ?*const fn (ctx: *anyopaque) bool = null,
        /// Emulated time reached a delivery the node scheduled
        /// (`Bus.scheduleDelivery`): the node delivers its frames due by `now`
        /// (`Bus.deliver`) and schedules the next one.
        on_delivery_due: ?*const fn (ctx: *anyopaque, now: Time) void = null,
    };

    /// Wraps `ptr`, whose type provides `nextTx`, `onTxDone` and `onRx` with the
    /// `VTable` signatures (minus the context), optionally `reset`,
    /// `acknowledges` and `onDeliveryDue`, all public.
    pub fn of(comptime T: type, ptr: *T) Node {
        const gen = struct {
            fn cast(ctx: *anyopaque) *T {
                return @ptrCast(@alignCast(ctx));
            }

            fn nextTxFn(ctx: *anyopaque) ?TxRequest {
                return cast(ctx).nextTx();
            }

            fn onTxDoneFn(ctx: *anyopaque, now: Time, frame: *const Frame, acked: bool) void {
                cast(ctx).onTxDone(now, frame, acked);
            }

            fn onRxFn(ctx: *anyopaque, now: Time, frame: *const Frame) void {
                cast(ctx).onRx(now, frame);
            }

            fn onResetFn(ctx: *anyopaque, kind: mmio.ResetKind) void {
                cast(ctx).reset(kind);
            }

            fn acknowledgesFn(ctx: *anyopaque) bool {
                return cast(ctx).acknowledges();
            }

            fn onDeliveryDueFn(ctx: *anyopaque, now: Time) void {
                cast(ctx).onDeliveryDue(now);
            }

            const vtable: VTable = .{
                .next_tx = nextTxFn,
                .on_tx_done = onTxDoneFn,
                .on_rx = onRxFn,
                .on_reset = if (@hasDecl(T, "reset")) onResetFn else null,
                .acknowledges = if (@hasDecl(T, "acknowledges")) acknowledgesFn else null,
                .on_delivery_due = if (@hasDecl(T, "onDeliveryDue")) onDeliveryDueFn else null,
            };
        };
        return .{ .ctx = ptr, .vtable = &gen.vtable };
    }
};

/// What taps see.
pub const Event = union(enum) {
    /// A frame won arbitration; stamped with its start of frame.
    frame_start: struct { frame: *const Frame, transmitter: NodeId },
    /// End of a frame (end of frame field, or end of the error frame when
    /// unacknowledged).
    frame_end: struct { frame: *const Frame, transmitter: NodeId, acked: bool },
};

/// Observer receiving every bus event, with no influence on the bus.
pub const Tap = struct {
    ctx: *anyopaque,
    on_event: *const fn (ctx: *anyopaque, now: Time, event: *const Event) void,

    /// Wraps `ptr`, whose type provides a public
    /// `onEvent(*T, Time, *const Event) void`.
    pub fn of(comptime T: type, ptr: *T) Tap {
        const gen = struct {
            fn onEventFn(ctx: *anyopaque, now: Time, event: *const Event) void {
                const self: *T = @ptrCast(@alignCast(ctx));
                self.onEvent(now, event);
            }
        };
        return .{ .ctx = ptr, .on_event = gen.onEventFn };
    }
};

pub const Config = struct {
    /// Nominal bit rate, in bit/s.
    bit_rate: u32 = 500_000,
    /// FD data phase bit rate, for frames switching bit rate.
    data_bit_rate: u32 = 2_000_000,
};

pub const Bus = struct {
    /// Bus name, as shown in logs (`MCANA`).
    name: []const u8,
    config: Config,
    /// Converts frame times into cycle counts. Without it, events are stamped
    /// with the cycle count of the `advance` call that ran them.
    time_base: ?*const timebase.TimeBase = null,
    nodes: std.ArrayList(Entry) = .empty,
    taps: std.ArrayList(Tap) = .empty,
    /// End of the intermission following the last frame.
    idle_at_ps: u64 = 0,
    /// Frame on the wire.
    current: ?Transmission = null,
    /// Earliest delivery scheduled by a node (`scheduleDelivery`), max when
    /// none.
    delivery_ps: u64 = std.math.maxInt(u64),

    const Entry = struct {
        node: Node,
        fault: Fault = .none,
    };

    const Transmission = struct {
        frame: Frame,
        transmitter: NodeId,
        acked: bool,
        /// End of frame (or of the error frame when unacknowledged).
        end_ps: u64,
    };

    pub fn init(name: []const u8, config: Config) Bus {
        std.debug.assert(config.bit_rate != 0 and config.data_bit_rate != 0);
        return .{ .name = name, .config = config };
    }

    pub fn deinit(self: *Bus, gpa: std.mem.Allocator) void {
        self.nodes.deinit(gpa);
        self.taps.deinit(gpa);
    }

    pub fn attach(self: *Bus, gpa: std.mem.Allocator, node: Node) !NodeId {
        if (self.nodes.items.len > std.math.maxInt(NodeId)) return error.TooManyNodes;
        const id: NodeId = @intCast(self.nodes.items.len);
        try self.nodes.append(gpa, .{ .node = node });
        return id;
    }

    pub fn attachTap(self: *Bus, gpa: std.mem.Allocator, tap: Tap) !void {
        try self.taps.append(gpa, tap);
    }

    /// Applies from the next arbitration on.
    pub fn setFault(self: *Bus, node: NodeId, fault: Fault) void {
        self.nodes.items[node].fault = fault;
    }

    pub fn faultOf(self: *const Bus, node: NodeId) Fault {
        return self.nodes.items[node].fault;
    }

    /// Node sending the frame on the wire, null when the bus is idle.
    pub fn currentTransmitter(self: *const Bus) ?NodeId {
        const current = self.current orelse return null;
        return current.transmitter;
    }

    /// A frame is on the wire, or its intermission is not over.
    pub fn isBusy(self: *const Bus, now_ps: u64) bool {
        return self.current != null or now_ps < self.idle_at_ps;
    }

    /// End of the frame on the wire, null when the bus is idle. Frames still
    /// waiting for arbitration are not known ahead: nodes queuing frames in the
    /// future report it themselves.
    pub fn nextEventPs(self: *const Bus) ?u64 {
        const current = self.current orelse return null;
        return current.end_ps;
    }

    /// Start of the next frame among those queued now, null when none is.
    /// The arbitration at that time is decided by an `advance` past it. A frame
    /// on the wire ends first (`nextEventPs`).
    pub fn nextStartPs(self: *const Bus) ?u64 {
        var start: ?u64 = null;
        for (self.nodes.items) |entry| {
            if (entry.fault == .absent) continue;
            const request = entry.node.vtable.next_tx(entry.node.ctx) orelse continue;
            const start_ps = @max(request.ready_ps, self.idle_at_ps);
            start = @min(start orelse start_ps, start_ps);
        }
        return start;
    }

    /// Next delivery scheduled by a node, null when none.
    pub fn nextDeliveryPs(self: *const Bus) ?u64 {
        return if (self.delivery_ps == std.math.maxInt(u64)) null else self.delivery_ps;
    }

    /// Frames a node holds for delivery at a set emulated time (host frames
    /// stamped with their arrival time): `advance` stops the timeline at `ps`
    /// and calls the `on_delivery_due` handler of the nodes providing one.
    pub fn scheduleDelivery(self: *Bus, ps: u64) void {
        self.delivery_ps = @min(self.delivery_ps, ps);
    }

    /// Runs the bus timeline up to `now`: scheduled deliveries, arbitrations
    /// decided before `now`, frames ended at or before `now` delivered.
    pub fn advance(self: *Bus, now: Time) void {
        if (self.delivery_ps <= now.ps) self.runDeliveries(now);
        self.runTimeline(now);
    }

    /// Runs the timeline up to each scheduled delivery due by `now`, then
    /// calls the delivery handlers.
    fn runDeliveries(self: *Bus, now: Time) void {
        @branchHint(.cold);
        while (self.delivery_ps <= now.ps) {
            const due = self.timeAt(now, self.delivery_ps);
            self.runTimeline(due);
            // Handlers schedule their next delivery again.
            self.delivery_ps = std.math.maxInt(u64);
            for (self.nodes.items) |entry| {
                if (entry.node.vtable.on_delivery_due) |f| f(entry.node.ctx, due);
            }
        }
    }

    /// Arbitrations decided before `now`, frames ended at or before `now`
    /// delivered.
    fn runTimeline(self: *Bus, now: Time) void {
        while (true) {
            if (self.current) |*current| {
                if (current.end_ps > now.ps) return;
                self.complete(now, current);
                self.current = null;
            }
            if (!self.arbitrate(now)) return;
        }
    }

    /// Delivers a frame that already went over another physical bus (a host
    /// bridge): the other nodes receive it at `now`, outside arbitration and
    /// without occupying the bus, so that it never waits for bus time. Taps see
    /// its start and end at `now`. As for a regular frame, it is delivered to
    /// nobody when no other node acknowledges it.
    /// \return Whether the frame was acknowledged.
    pub fn deliver(self: *Bus, now: Time, transmitter: NodeId, frame: *const Frame) bool {
        // Frames ended before `now` are received first.
        self.advance(now);
        var acked = false;
        for (self.nodes.items, 0..) |entry, i| {
            if (i != transmitter and acknowledges(entry)) acked = true;
        }
        self.publish(now, &.{ .frame_start = .{ .frame = frame, .transmitter = transmitter } });
        if (acked) {
            for (self.nodes.items, 0..) |entry, i| {
                if (i == transmitter or entry.fault == .absent) continue;
                entry.node.vtable.on_rx(entry.node.ctx, now, frame);
            }
        }
        self.publish(now, &.{ .frame_end = .{ .frame = frame, .transmitter = transmitter, .acked = acked } });
        return acked;
    }

    /// Forwards a device reset to the nodes. The frame on the wire, if any,
    /// completes.
    pub fn reset(self: *Bus, kind: mmio.ResetKind) void {
        for (self.nodes.items) |entry| {
            if (entry.node.vtable.on_reset) |f| f(entry.node.ctx, kind);
        }
    }

    /// Duration of a frame on the wire, end of frame included, intermission
    /// excluded.
    pub fn frameDurationPs(self: *const Bus, frame: *const Frame) u64 {
        const bits = frame_mod.frameBits(frame);
        return self.bitsPs(bits.nominal, self.config.bit_rate) + self.bitsPs(bits.data, self.config.data_bit_rate);
    }

    fn bitsPs(_: *const Bus, bits: u32, bit_rate: u32) u64 {
        return @intCast(@as(u128, bits) * timebase.ps_per_s / bit_rate);
    }

    /// Picks the frame starting next. Returns false when no frame starts
    /// before `now`.
    fn arbitrate(self: *Bus, now: Time) bool {
        var winner: ?struct { node: NodeId, frame: *const Frame, start_ps: u64, key: u32 } = null;
        for (self.nodes.items, 0..) |entry, i| {
            if (entry.fault == .absent) continue;
            const request = entry.node.vtable.next_tx(entry.node.ctx) orelse continue;
            const start_ps = @max(request.ready_ps, self.idle_at_ps);
            const key = request.frame.arbitrationKey();
            if (winner) |best| {
                // Same start: arbitration. Equal keys (a collision on real
                // hardware) go to the first node attached.
                if (start_ps > best.start_ps or (start_ps == best.start_ps and key >= best.key)) continue;
            }
            winner = .{ .node = @intCast(i), .frame = request.frame, .start_ps = start_ps, .key = key };
        }
        const best = winner orelse return false;
        if (best.start_ps >= now.ps) return false;

        var acked = false;
        if (self.nodes.items[best.node].fault != .tx_error) {
            for (self.nodes.items, 0..) |entry, i| {
                if (i != best.node and acknowledges(entry)) acked = true;
            }
        }
        var end_ps = best.start_ps + self.frameDurationPs(best.frame);
        if (!acked) {
            const error_bits = frame_mod.error_frame_bits;
            end_ps = end_ps - self.bitsPs(frame_mod.bits_after_ack_slot, self.config.bit_rate) +
                self.bitsPs(1 + error_bits, self.config.bit_rate);
        }
        self.current = .{ .frame = best.frame.*, .transmitter = best.node, .acked = acked, .end_ps = end_ps };
        self.idle_at_ps = end_ps + self.bitsPs(frame_mod.intermission_bits, self.config.bit_rate);
        const current = &self.current.?;
        self.publish(self.timeAt(now, best.start_ps), &.{ .frame_start = .{
            .frame = &current.frame,
            .transmitter = best.node,
        } });
        return true;
    }

    fn acknowledges(entry: Entry) bool {
        if (entry.fault != .none and entry.fault != .tx_error) return false;
        const f = entry.node.vtable.acknowledges orelse return true;
        return f(entry.node.ctx);
    }

    fn complete(self: *Bus, now: Time, current: *const Transmission) void {
        const end = self.timeAt(now, current.end_ps);
        if (current.acked) {
            for (self.nodes.items, 0..) |entry, i| {
                if (i == current.transmitter or entry.fault == .absent) continue;
                entry.node.vtable.on_rx(entry.node.ctx, end, &current.frame);
            }
        }
        const transmitter = self.nodes.items[current.transmitter].node;
        transmitter.vtable.on_tx_done(transmitter.ctx, end, &current.frame, current.acked);
        self.publish(end, &.{ .frame_end = .{
            .frame = &current.frame,
            .transmitter = current.transmitter,
            .acked = current.acked,
        } });
    }

    /// Time of an event at `ps`, at or before `now`. The cycle count assumes
    /// SYSCLK did not change in between.
    fn timeAt(self: *const Bus, now: Time, ps: u64) Time {
        const time_base = self.time_base orelse return .{ .cycle = now.cycle, .ps = ps };
        const elapsed_cycles = @as(u128, now.ps - ps) * time_base.hz / timebase.ps_per_s;
        return .{ .cycle = now.cycle -| @as(u64, @intCast(elapsed_cycles)), .ps = ps };
    }

    fn publish(self: *const Bus, now: Time, event: *const Event) void {
        for (self.taps.items) |tap| tap.on_event(tap.ctx, now, event);
    }
};

const testing = std.testing;

/// Fixed-capacity record of test observations.
fn Records(comptime T: type) type {
    return struct {
        buffer: [16]T = undefined,
        len: usize = 0,

        fn append(self: *@This(), item: T) void {
            self.buffer[self.len] = item;
            self.len += 1;
        }

        fn get(self: *const @This(), i: usize) T {
            return self.buffer[i];
        }

        fn slice(self: *const @This()) []const T {
            return self.buffer[0..self.len];
        }
    };
}

/// Sends its queued frames in order, all ready at `ready_ps`, and records what
/// it receives.
const TestNode = struct {
    queue: []const Frame = &.{},
    ready_ps: u64 = 0,
    /// Retransmits unacknowledged frames.
    retransmit: bool = true,
    sent: Records(struct { ps: u64, id: u29, acked: bool }) = .{},
    received: Records(struct { ps: u64, cycle: u64, id: u29 }) = .{},
    resets: u32 = 0,
    /// Acknowledges frames sent by other nodes.
    acks: bool = true,

    pub fn nextTx(self: *TestNode) ?TxRequest {
        if (self.queue.len == 0) return null;
        return .{ .frame = &self.queue[0], .ready_ps = self.ready_ps };
    }

    pub fn onTxDone(self: *TestNode, now: Time, frame: *const Frame, acked: bool) void {
        self.sent.append(.{ .ps = now.ps, .id = frame.id, .acked = acked });
        if (acked or !self.retransmit) self.queue = self.queue[1..];
    }

    pub fn onRx(self: *TestNode, now: Time, frame: *const Frame) void {
        self.received.append(.{ .ps = now.ps, .cycle = now.cycle, .id = frame.id });
    }

    pub fn reset(self: *TestNode, _: mmio.ResetKind) void {
        self.resets += 1;
    }

    pub fn acknowledges(self: *TestNode) bool {
        return self.acks;
    }
};

const TestTap = struct {
    events: Records(struct { ps: u64, kind: std.meta.Tag(Event), id: u29 }) = .{},

    pub fn onEvent(self: *TestTap, now: Time, event: *const Event) void {
        const id = switch (event.*) {
            .frame_start => |start| start.frame.id,
            .frame_end => |end| end.frame.id,
        };
        self.events.append(.{ .ps = now.ps, .kind = event.*, .id = id });
    }
};

/// 500 kbit/s: 2 us per bit.
const bit_ps = 2_000_000;

fn at(ps: u64) Time {
    return .{ .cycle = 0, .ps = ps };
}

test "frames timed from the bit rate, delivered to the other nodes at their end" {
    var bus: Bus = .init("CANA", .{});
    defer bus.deinit(testing.allocator);
    // 50 bits, then 116 bits.
    const frames = [_]Frame{ .classic(0x000, false, &.{}), .classic(0x123, false, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }) };
    var sender: TestNode = .{ .queue = &frames, .ready_ps = 10 * bit_ps };
    var receiver: TestNode = .{};
    var tap: TestTap = .{};
    _ = try bus.attach(testing.allocator, .of(TestNode, &sender));
    _ = try bus.attach(testing.allocator, .of(TestNode, &receiver));
    try bus.attachTap(testing.allocator, .of(TestTap, &tap));
    try testing.expectEqual(50 * bit_ps, bus.frameDurationPs(&frames[0]));

    // Arbitration at 10 bits is only decided once time is past it.
    bus.advance(at(10 * bit_ps));
    try testing.expectEqual(null, bus.nextEventPs());
    bus.advance(at(20 * bit_ps));
    try testing.expectEqual(60 * bit_ps, bus.nextEventPs());
    try testing.expect(bus.isBusy(20 * bit_ps));
    try testing.expectEqual(0, receiver.received.len);

    bus.advance(at(1000 * bit_ps));
    try testing.expectEqual(null, bus.nextEventPs());
    try testing.expect(!bus.isBusy(1000 * bit_ps));
    // Second frame after the intermission: 63 to 179 bits.
    try testing.expectEqualSlices(@TypeOf(receiver.received.buffer[0]), &.{
        .{ .ps = 60 * bit_ps, .cycle = 0, .id = 0x000 },
        .{ .ps = 179 * bit_ps, .cycle = 0, .id = 0x123 },
    }, receiver.received.slice());
    try testing.expectEqual(2, sender.sent.len);
    try testing.expect(sender.sent.get(1).acked);
    try testing.expectEqual(0, sender.received.len);
    try testing.expectEqualSlices(@TypeOf(tap.events.buffer[0]), &.{
        .{ .ps = 10 * bit_ps, .kind = .frame_start, .id = 0x000 },
        .{ .ps = 60 * bit_ps, .kind = .frame_end, .id = 0x000 },
        .{ .ps = 63 * bit_ps, .kind = .frame_start, .id = 0x123 },
        .{ .ps = 179 * bit_ps, .kind = .frame_end, .id = 0x123 },
    }, tap.events.slice());
}

test "arbitration by identifier, losers wait for the bus to be idle" {
    var bus: Bus = .init("CANA", .{});
    defer bus.deinit(testing.allocator);
    const a_frames = [_]Frame{ .classic(0x200, false, &.{}), .classic(0x050, false, &.{}) };
    const b_frames = [_]Frame{.classic(0x100, false, &.{})};
    // Extended, base identifier 0x7FF: lowest priority.
    const c_frames = [_]Frame{.classic(0x1FFFFFFF, true, &.{})};
    var a: TestNode = .{ .queue = &a_frames };
    var b: TestNode = .{ .queue = &b_frames };
    // Ready during the first frame: competes at the next arbitration.
    var c: TestNode = .{ .queue = &c_frames, .ready_ps = 5 * bit_ps };
    var tap: TestTap = .{};
    _ = try bus.attach(testing.allocator, .of(TestNode, &a));
    _ = try bus.attach(testing.allocator, .of(TestNode, &b));
    _ = try bus.attach(testing.allocator, .of(TestNode, &c));
    try bus.attachTap(testing.allocator, .of(TestTap, &tap));

    bus.advance(at(10_000 * bit_ps));
    var order: [8]u29 = undefined;
    var count: usize = 0;
    for (tap.events.slice()) |event| {
        if (event.kind != .frame_start) continue;
        order[count] = event.id;
        count += 1;
    }
    // Each node competes with the head of its queue.
    try testing.expectEqualSlices(u29, &.{ 0x100, 0x200, 0x050, 0x1FFFFFFF }, order[0..count]);
    // Back to back, each start one intermission after the previous end.
    const events = tap.events.slice();
    for (1..events.len / 2) |i| {
        try testing.expectEqual(events[2 * i - 1].ps + 3 * bit_ps, events[2 * i].ps);
    }
}

test "no acknowledge without another node, retransmission until one shows up" {
    var bus: Bus = .init("CANA", .{});
    defer bus.deinit(testing.allocator);
    const frames = [_]Frame{.classic(0x123, false, &.{0xAA})};
    var sender: TestNode = .{ .queue = &frames };
    var listener: TestNode = .{};
    _ = try bus.attach(testing.allocator, .of(TestNode, &sender));
    const listener_id = try bus.attach(testing.allocator, .of(TestNode, &listener));
    bus.setFault(listener_id, .no_ack);

    const duration = bus.frameDurationPs(&frames[0]);
    // Up to the ACK slot, then error flag and delimiter.
    const attempt = duration - 8 * bit_ps + 15 * bit_ps;
    bus.advance(at(attempt));
    try testing.expectEqual(1, sender.sent.len);
    try testing.expect(!sender.sent.get(0).acked);
    try testing.expectEqual(attempt, sender.sent.get(0).ps);
    try testing.expectEqual(0, listener.received.len);

    bus.advance(at(attempt + 3 * bit_ps + attempt - 1));
    try testing.expectEqual(1, sender.sent.len);
    bus.setFault(listener_id, .none);
    bus.advance(at(10 * attempt));
    try testing.expectEqual(3, sender.sent.len);
    try testing.expect(sender.sent.get(2).acked);
    try testing.expectEqual(1, listener.received.len);
    try testing.expectEqual(sender.sent.get(2).ps, listener.received.get(0).ps);

    // Absent nodes neither transmit nor receive.
    var other: TestNode = .{ .queue = &frames, .ready_ps = 20 * attempt };
    const other_id = try bus.attach(testing.allocator, .of(TestNode, &other));
    bus.setFault(other_id, .absent);
    bus.advance(at(30 * attempt));
    try testing.expectEqual(0, other.sent.len);
}

test "event cycles from the time base, reset forwarded to the nodes" {
    var cycles: u64 = 0;
    var time: timebase.TimeBase = .init(&cycles, 100_000_000);
    var bus: Bus = .init("CANA", .{ .bit_rate = 1_000_000 });
    defer bus.deinit(testing.allocator);
    bus.time_base = &time;
    const frames = [_]Frame{.classic(0x000, false, &.{})};
    var sender: TestNode = .{ .queue = &frames };
    var receiver: TestNode = .{};
    _ = try bus.attach(testing.allocator, .of(TestNode, &sender));
    _ = try bus.attach(testing.allocator, .of(TestNode, &receiver));

    // Frame ends at 50 us, cycle 5000 at 100 MHz.
    cycles = 10_000;
    bus.advance(.{ .cycle = cycles, .ps = time.nowPs() });
    try testing.expectEqual(5_000, receiver.received.get(0).cycle);
    try testing.expectEqual(50_000_000, receiver.received.get(0).ps);

    bus.reset(.warm);
    try testing.expectEqual(1, receiver.resets);
}

test "nodes not acknowledging, transmit errors, next frame start" {
    var bus: Bus = .init("CANA", .{});
    defer bus.deinit(testing.allocator);
    const frames = [_]Frame{.classic(0x123, false, &.{0xAA})};
    var sender: TestNode = .{ .queue = &frames, .ready_ps = 10 * bit_ps };
    var receiver: TestNode = .{ .acks = false };
    const sender_id = try bus.attach(testing.allocator, .of(TestNode, &sender));
    _ = try bus.attach(testing.allocator, .of(TestNode, &receiver));
    try testing.expectEqual(10 * bit_ps, bus.nextStartPs());

    // Not acknowledging: as with a `no_ack` fault.
    const attempt = bus.frameDurationPs(&frames[0]) - 8 * bit_ps + 15 * bit_ps;
    bus.advance(at(10 * bit_ps + attempt));
    try testing.expectEqual(1, sender.sent.len);
    try testing.expect(!sender.sent.get(0).acked);
    try testing.expectEqual(0, receiver.received.len);
    // Retransmission after the intermission.
    try testing.expectEqual(10 * bit_ps + attempt + 3 * bit_ps, bus.nextStartPs());

    // Transmit errors despite an acknowledging receiver.
    receiver.acks = true;
    bus.setFault(sender_id, .tx_error);
    bus.advance(at(10 * bit_ps + 2 * attempt + 3 * bit_ps));
    try testing.expectEqual(2, sender.sent.len);
    try testing.expect(!sender.sent.get(1).acked);
    try testing.expectEqual(0, receiver.received.len);

    bus.setFault(sender_id, .none);
    bus.advance(at(1000 * bit_ps));
    try testing.expect(sender.sent.get(2).acked);
    try testing.expectEqual(1, receiver.received.len);
    try testing.expectEqual(null, bus.nextStartPs());
}
