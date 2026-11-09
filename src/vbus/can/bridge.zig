//! Host CAN bridge: a virtual CAN bus node standing for a CAN interface of the
//! host (SocketCAN `vcan0`, a USB adapter), so that firmware talks to real
//! tools and ECUs.
//!
//! Host traffic runs on wall-clock time. With `timing` set (real-time modes
//! `lazy` and `accurate`), frames are converted between the two clock domains
//! through the wall clock map of the pacer:
//! * host frames, read by `poll` between CPU slices, are due at the emulated
//!   time of their kernel receive timestamp: queued until then, the bus
//!   delivering them at that exact time (`Bus.scheduleDelivery`), or delivered
//!   at once when already past;
//! * frames from the virtual bus are due on the wall clock at their emulated
//!   end of frame (plus `tx_delay_ps`): the whole emulation freezes until then,
//!   so that it never runs ahead of a frame already sent to the outside world.
//! Without `timing` (`fast`), host frames are delivered at the emulated time of
//! the poll that reads them, and frames are sent as soon as they end. Frames
//! handled past their due time are counted, and told to `Timing.on_lag` except
//! `lazy` run-ahead (emulated time ahead of the map is that mode's design).
//!
//! Host frames already went over the host bus, bandwidth included: they are
//! delivered outside arbitration (`Bus.deliver`), never queued behind virtual
//! bus time. Otherwise, an emulator running behind real time would compress host
//! traffic into less emulated time than the virtual bus needs to carry it, and
//! lose frames that the host bus carried fine.
//!
//! Host frames were already acknowledged on the host bus: each one is delivered
//! once, acknowledged or not. The host interface carries classic frames only;
//! FD frames of the virtual bus are not forwarded.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const Io = std.Io;
const can = @import("bus.zig");
const pacing = @import("../../pacing.zig");

const Frame = can.Frame;

/// Frame read from the host interface.
pub const Received = struct {
    frame: Frame,
    /// Kernel receive time (CLOCK_REALTIME), null when the interface does not
    /// stamp frames.
    timestamp: ?Io.Timestamp = null,
};

/// Type-erased host CAN interface.
pub const Host = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Sends a classic frame on the host interface.
        send_handler: *const fn (ctx: *anyopaque, frame: *const Frame) anyerror!void,
        /// Next frame received by the host interface, null when none is
        /// waiting. Never blocks.
        receive_handler: *const fn (ctx: *anyopaque) anyerror!?Received,
    };

    /// Wraps `ptr`, whose type provides public `send(*T, *const Frame) !void`
    /// and `receive(*T) !?Received`.
    pub fn of(comptime T: type, ptr: *T) Host {
        const gen = struct {
            fn sendFn(ctx: *anyopaque, frame: *const Frame) anyerror!void {
                const self: *T = @ptrCast(@alignCast(ctx));
                return self.send(frame);
            }

            fn receiveFn(ctx: *anyopaque) anyerror!?Received {
                const self: *T = @ptrCast(@alignCast(ctx));
                return self.receive();
            }

            const vtable: VTable = .{ .send_handler = sendFn, .receive_handler = receiveFn };
        };
        return .{ .ctx = ptr, .vtable = &gen.vtable };
    }
};

/// Conversion of host frames between the wall clock and emulated time.
pub const Timing = struct {
    pacer: *pacing.Pacer,
    /// `lazy` or `accurate`: tells host frames read past their due time apart,
    /// run-ahead (`lazy`) or lag (`accurate`).
    mode: pacing.Mode,
    /// Added to the end of frame of frames sent to the host. In `accurate`
    /// mode, one slice: emulated time runs up to one slice behind the map, so
    /// the end of frame itself is always past on the wall clock.
    tx_delay_ps: u64 = 0,
    /// Told about host frames delivered (`accurate`) or sent past their due
    /// time.
    on_lag: ?pacing.LagHandler = null,
};

pub const HostBridge = struct {
    host: Host,
    /// Null: host frames delivered at the poll reading them, frames sent at
    /// once (real-time mode `fast`).
    timing: ?Timing = null,
    /// Virtual bus and node of the bridge on it, set by `attach`.
    bus: ?*can.Bus = null,
    id: can.NodeId = 0,
    gpa: std.mem.Allocator = undefined,
    /// Host frames waiting for their due time, by due time from `rx_head` on.
    rx_queue: std.ArrayList(Pending) = .empty,
    rx_head: usize = 0,
    stats: Stats = .{},
    /// First host send error, or wait canceled. Frames are no longer
    /// forwarded afterwards.
    err: ?anyerror = null,

    const Pending = struct {
        due_ps: u64,
        frame: Frame,
    };

    pub const Stats = struct {
        /// Virtual bus frames sent to the host.
        to_host: u64 = 0,
        /// Host frames delivered on the virtual bus.
        from_host: u64 = 0,
        /// FD frames of the virtual bus, not forwarded.
        fd_dropped: u64 = 0,
        /// Host frames nobody acknowledged on the virtual bus.
        unacked: u64 = 0,
        /// `lazy`: host frames read after emulated time ran past their due
        /// time, delivered at once, and the largest lateness.
        run_ahead: u64 = 0,
        max_run_ahead_ps: u64 = 0,
        /// `accurate`: host frames read past their due time (lag), delivered
        /// at once, and the largest lateness.
        late_rx: u64 = 0,
        max_late_rx_ps: u64 = 0,
        /// Frames sent to the host after their due time on the wall clock, and
        /// the largest lateness.
        late_tx: u64 = 0,
        max_late_tx_ps: u64 = 0,
    };

    pub fn init(host: Host) HostBridge {
        return .{ .host = host };
    }

    pub fn deinit(self: *HostBridge) void {
        self.rx_queue.deinit(self.gpa);
    }

    /// Attaches the bridge to `bus`. The bridge must not move afterwards.
    pub fn attach(self: *HostBridge, gpa: std.mem.Allocator, bus: *can.Bus) !void {
        self.id = try bus.attach(gpa, .of(HostBridge, self));
        self.bus = bus;
        self.gpa = gpa;
    }

    /// Reads every frame the host received since the last poll, at `now`:
    /// delivered to the other nodes of the bus, or queued until their due
    /// time. Returns the number of frames read: when non-zero, devices on the
    /// bus must be synchronized.
    pub fn poll(self: *HostBridge, now: can.Time) !usize {
        var count: usize = 0;
        while (try self.host.vtable.receive_handler(self.host.ctx)) |received| : (count += 1) {
            const timing = self.timing orelse {
                self.deliver(now, &received.frame);
                continue;
            };
            const timestamp = received.timestamp orelse {
                self.deliver(now, &received.frame);
                continue;
            };
            const due_ps = timing.pacer.clock.virtualAtRealtime(timestamp);
            if (due_ps > now.ps) {
                try self.enqueue(due_ps, &received.frame);
                continue;
            }
            const lateness_ps = now.ps - due_ps;
            if (lateness_ps != 0) switch (timing.mode) {
                .lazy => {
                    self.stats.run_ahead += 1;
                    self.stats.max_run_ahead_ps = @max(self.stats.max_run_ahead_ps, lateness_ps);
                },
                else => {
                    self.stats.late_rx += 1;
                    self.stats.max_late_rx_ps = @max(self.stats.max_late_rx_ps, lateness_ps);
                    if (timing.on_lag) |on_lag| on_lag.call(.{ .direction = .rx, .lateness_ps = lateness_ps, .now_ps = now.ps });
                },
            };
            self.deliver(now, &received.frame);
        }
        return count;
    }

    /// Host frames queued, waiting for their due time.
    pub fn queuedLen(self: *const HostBridge) usize {
        return self.rx_queue.items.len - self.rx_head;
    }

    fn enqueue(self: *HostBridge, due_ps: u64, frame: *const Frame) !void {
        try self.rx_queue.append(self.gpa, .{ .due_ps = due_ps, .frame = frame.* });
        // Receive timestamps only go back on a wall clock step.
        const items = self.rx_queue.items;
        var i = items.len - 1;
        while (i > self.rx_head and items[i - 1].due_ps > due_ps) : (i -= 1) std.mem.swap(Pending, &items[i - 1], &items[i]);
        self.bus.?.scheduleDelivery(due_ps);
    }

    fn deliver(self: *HostBridge, now: can.Time, frame: *const Frame) void {
        if (!self.bus.?.deliver(now, self.id, frame)) self.stats.unacked += 1;
        self.stats.from_host += 1;
    }

    /// Delivers the queued host frames due by `now`.
    pub fn onDeliveryDue(self: *HostBridge, now: can.Time) void {
        while (self.rx_head < self.rx_queue.items.len) {
            const pending = self.rx_queue.items[self.rx_head];
            if (pending.due_ps > now.ps) {
                self.bus.?.scheduleDelivery(pending.due_ps);
                return;
            }
            self.rx_head += 1;
            self.deliver(now, &pending.frame);
        }
        self.rx_queue.clearRetainingCapacity();
        self.rx_head = 0;
    }

    /// Host frames are delivered by `poll`, never through arbitration.
    pub fn nextTx(_: *HostBridge) ?can.TxRequest {
        return null;
    }

    pub fn onTxDone(_: *HostBridge, _: can.Time, _: *const Frame, _: bool) void {
        unreachable;
    }

    pub fn onRx(self: *HostBridge, now: can.Time, frame: *const Frame) void {
        if (frame.fd) {
            self.stats.fd_dropped += 1;
            return;
        }
        if (self.err != null) return;
        if (self.timing) |timing| {
            const lateness_ps = timing.pacer.waitForPs(now.ps + timing.tx_delay_ps) catch |err| {
                self.err = err;
                return;
            };
            if (lateness_ps != 0) {
                self.stats.late_tx += 1;
                self.stats.max_late_tx_ps = @max(self.stats.max_late_tx_ps, lateness_ps);
                if (timing.on_lag) |on_lag| on_lag.call(.{ .direction = .tx, .lateness_ps = lateness_ps, .now_ps = now.ps });
            }
        }
        self.host.vtable.send_handler(self.host.ctx, frame) catch |err| {
            self.err = err;
            return;
        };
        self.stats.to_host += 1;
    }
};

const testing = std.testing;

/// Host interface recording what it is sent and receiving from a list.
const TestHost = struct {
    incoming: []const Frame = &.{},
    /// Receive timestamps of `incoming` (CLOCK_REALTIME), in nanoseconds;
    /// frames are not stamped when empty.
    stamps_ns: []const i96 = &.{},
    /// Records the wall time of each send when set.
    io: ?Io = null,
    sent: [8]Frame = undefined,
    sent_at: [8]Io.Timestamp = undefined,
    sent_len: usize = 0,

    pub fn send(self: *TestHost, frame: *const Frame) !void {
        self.sent[self.sent_len] = frame.*;
        if (self.io) |io| self.sent_at[self.sent_len] = .now(io, .awake);
        self.sent_len += 1;
    }

    pub fn receive(self: *TestHost) !?Received {
        if (self.incoming.len == 0) return null;
        defer self.incoming = self.incoming[1..];
        defer if (self.stamps_ns.len != 0) {
            self.stamps_ns = self.stamps_ns[1..];
        };
        return .{
            .frame = self.incoming[0],
            .timestamp = if (self.stamps_ns.len != 0) .fromNanoseconds(self.stamps_ns[0]) else null,
        };
    }
};

/// Acknowledges everything and echoes each frame with its identifier + 1.
const EchoNode = struct {
    pending: ?Frame = null,
    ready_ps: u64 = 0,
    received_ps: [8]u64 = undefined,
    received_len: usize = 0,

    pub fn nextTx(self: *EchoNode) ?can.TxRequest {
        const frame = &(self.pending orelse return null);
        return .{ .frame = frame, .ready_ps = self.ready_ps };
    }

    pub fn onTxDone(self: *EchoNode, _: can.Time, _: *const Frame, acked: bool) void {
        if (acked) self.pending = null;
    }

    pub fn onRx(self: *EchoNode, now: can.Time, frame: *const Frame) void {
        self.received_ps[self.received_len] = now.ps;
        self.received_len += 1;
        if (frame.fd) return;
        var echo = frame.*;
        echo.id += 1;
        self.pending = echo;
        self.ready_ps = now.ps;
    }
};

test "host frames delivered at the poll time, bus frames forwarded to the host" {
    var bus: can.Bus = .init("MCANA", .{});
    defer bus.deinit(testing.allocator);
    const incoming = [_]Frame{ .classic(0x100, false, &.{1}), .classic(0x12345678, true, &.{ 2, 3 }) };
    var host: TestHost = .{ .incoming = incoming[0..1] };
    var bridge: HostBridge = .init(.of(TestHost, &host));
    var echo: EchoNode = .{};
    try bridge.attach(testing.allocator, &bus);
    _ = try bus.attach(testing.allocator, .of(EchoNode, &echo));

    try testing.expectEqual(1, try bridge.poll(.{ .cycle = 0, .ps = 1_000_000 }));
    try testing.expectEqual(0, try bridge.poll(.{ .cycle = 0, .ps = 2_000_000 }));
    // Received at the poll time, the echo then goes through arbitration.
    try testing.expectEqual(1, echo.received_len);
    try testing.expectEqual(1_000_000, echo.received_ps[0]);
    bus.advance(.{ .cycle = 0, .ps = 1_000_000_000 });

    host.incoming = incoming[1..2];
    try testing.expectEqual(1, try bridge.poll(.{ .cycle = 0, .ps = 2_000_000_000 }));
    try testing.expectEqual(2_000_000_000, echo.received_ps[1]);
    bus.advance(.{ .cycle = 0, .ps = 3_000_000_000 });

    try testing.expectEqual(2, bridge.stats.from_host);
    try testing.expectEqual(2, host.sent_len);
    try testing.expectEqual(0x101, host.sent[0].id);
    try testing.expectEqual(0x12345679, host.sent[1].id);
    try testing.expect(host.sent[1].extended);
    try testing.expectEqualSlices(u8, &.{ 2, 3 }, host.sent[1].payload());
    try testing.expectEqual(2, bridge.stats.to_host);
}

/// Acknowledges and counts received frames, never transmits.
const CountingNode = struct {
    received: usize = 0,
    last_ps: u64 = 0,

    pub fn nextTx(_: *CountingNode) ?can.TxRequest {
        return null;
    }

    pub fn onTxDone(_: *CountingNode, _: can.Time, _: *const Frame, _: bool) void {}

    pub fn onRx(self: *CountingNode, now: can.Time, _: *const Frame) void {
        self.received += 1;
        self.last_ps = now.ps;
    }
};

test "host frame bursts beyond the virtual bus bandwidth are all delivered at once" {
    var bus: can.Bus = .init("MCANA", .{});
    defer bus.deinit(testing.allocator);
    // Far more frames than the bus carries in no time, as a host sends them
    // while the emulator runs behind real time.
    var burst: [1000]Frame = undefined;
    for (&burst, 0..) |*frame, i| frame.* = .classic(0x18AB00A2, true, &.{ @truncate(i), 0, 0, 0, 0, 0, 3, 0 });
    var host: TestHost = .{ .incoming = &burst };
    var bridge: HostBridge = .init(.of(TestHost, &host));
    var counter: CountingNode = .{};
    try bridge.attach(testing.allocator, &bus);
    _ = try bus.attach(testing.allocator, .of(CountingNode, &counter));

    try testing.expectEqual(burst.len, try bridge.poll(.{ .cycle = 0, .ps = 5_000_000 }));
    try testing.expectEqual(burst.len, counter.received);
    try testing.expectEqual(5_000_000, counter.last_ps);
    try testing.expectEqual(burst.len, bridge.stats.from_host);
    try testing.expectEqual(0, bridge.stats.unacked);
    // The bus stays free for its own nodes.
    try testing.expect(!bus.isBusy(5_000_000));
}

test "FD frames not forwarded, unacknowledged host frames delivered to nobody" {
    var bus: can.Bus = .init("MCANA", .{});
    defer bus.deinit(testing.allocator);
    const incoming = [_]Frame{.classic(0x100, false, &.{1})};
    var host: TestHost = .{ .incoming = &incoming };
    var bridge: HostBridge = .init(.of(TestHost, &host));
    var echo: EchoNode = .{};
    try bridge.attach(testing.allocator, &bus);
    const echo_id = try bus.attach(testing.allocator, .of(EchoNode, &echo));

    bus.setFault(echo_id, .no_ack);
    _ = try bridge.poll(.{ .cycle = 0, .ps = 0 });
    try testing.expectEqual(1, bridge.stats.unacked);
    try testing.expectEqual(0, echo.received_len);

    bus.setFault(echo_id, .none);
    echo.pending = .{ .id = 0x300, .fd = true, .dlc = 9 };
    echo.ready_ps = 2_000_000_000;
    bus.advance(.{ .cycle = 0, .ps = 3_000_000_000 });
    try testing.expectEqual(1, bridge.stats.fd_dropped);
    try testing.expectEqual(0, host.sent_len);
}

/// Pacer whose wall clock map is anchored at monotonic time `anchor_wall`
/// (emulated time 0), CLOCK_REALTIME equal to CLOCK_MONOTONIC: host frames
/// stamped `t` ns are due at `t - anchor_wall` ns of emulated time.
fn testPacer(anchor_wall: Io.Timestamp) pacing.Pacer {
    return .{ .io = testing.io, .clock = .{ .anchor_wall = anchor_wall, .anchor_ps = 0 } };
}

test "timed RX: host frames delivered at the emulated time of their receive timestamps" {
    for ([_]pacing.Mode{ .lazy, .accurate }) |mode| {
        var bus: can.Bus = .init("MCANA", .{});
        defer bus.deinit(testing.allocator);
        var pacer = testPacer(.zero);
        const incoming = [_]Frame{ .classic(0x100, false, &.{1}), .classic(0x101, false, &.{2}), .classic(0x102, false, &.{3}) };
        // 1 ms, 1 ms + 1 us, 1 ms + 3 us: a burst read at a single poll.
        var host: TestHost = .{ .incoming = &incoming, .stamps_ns = &.{ 1_000_000, 1_001_000, 1_003_000 } };
        var bridge: HostBridge = .init(.of(TestHost, &host));
        bridge.timing = .{ .pacer = &pacer, .mode = mode };
        defer bridge.deinit();
        var counter: CountingNode = .{};
        try bridge.attach(testing.allocator, &bus);
        _ = try bus.attach(testing.allocator, .of(CountingNode, &counter));

        try testing.expectEqual(3, try bridge.poll(.{ .cycle = 0, .ps = 900_000_000 }));
        try testing.expectEqual(0, counter.received);
        try testing.expectEqual(3, bridge.queuedLen());
        try testing.expectEqual(1_000_000_000, bus.nextDeliveryPs());

        bus.advance(.{ .cycle = 0, .ps = 1_000_000_000 });
        try testing.expectEqual(1, counter.received);
        try testing.expectEqual(1_000_000_000, counter.last_ps);
        try testing.expectEqual(1_001_000_000, bus.nextDeliveryPs());
        bus.advance(.{ .cycle = 0, .ps = 1_002_000_000 });
        try testing.expectEqual(2, counter.received);
        try testing.expectEqual(1_001_000_000, counter.last_ps);
        bus.advance(.{ .cycle = 0, .ps = 5_000_000_000 });
        try testing.expectEqual(3, counter.received);
        try testing.expectEqual(1_003_000_000, counter.last_ps);
        try testing.expectEqual(null, bus.nextDeliveryPs());
        try testing.expectEqual(0, bridge.queuedLen());
        try testing.expectEqual(3, bridge.stats.from_host);
        try testing.expectEqual(0, bridge.stats.run_ahead + bridge.stats.late_rx);
    }
}

/// Lag handler recording what it is told.
const LagRecorder = struct {
    lags: [8]pacing.Lag = undefined,
    len: usize = 0,

    pub fn onLag(self: *LagRecorder, lag: pacing.Lag) void {
        self.lags[self.len] = lag;
        self.len += 1;
    }
};

test "timed RX: frames already past due delivered at once, run-ahead (lazy) or lag (accurate)" {
    for ([_]pacing.Mode{ .lazy, .accurate }) |mode| {
        var lags: LagRecorder = .{};
        var bus: can.Bus = .init("MCANA", .{});
        defer bus.deinit(testing.allocator);
        var pacer = testPacer(.zero);
        const incoming = [_]Frame{ .classic(0x100, false, &.{1}), .classic(0x101, false, &.{2}), .classic(0x102, false, &.{3}) };
        var host: TestHost = .{ .incoming = &incoming, .stamps_ns = &.{ 1_000_000, 2_000_000, 7_000_000 } };
        var bridge: HostBridge = .init(.of(TestHost, &host));
        bridge.timing = .{ .pacer = &pacer, .mode = mode, .on_lag = .of(LagRecorder, &lags) };
        defer bridge.deinit();
        var counter: CountingNode = .{};
        try bridge.attach(testing.allocator, &bus);
        _ = try bus.attach(testing.allocator, .of(CountingNode, &counter));

        try testing.expectEqual(3, try bridge.poll(.{ .cycle = 0, .ps = 5_000_000_000 }));
        try testing.expectEqual(2, counter.received);
        try testing.expectEqual(5_000_000_000, counter.last_ps);
        try testing.expectEqual(1, bridge.queuedLen());
        const stats = bridge.stats;
        if (mode == .lazy) {
            try testing.expectEqual(2, stats.run_ahead);
            try testing.expectEqual(4_000_000_000, stats.max_run_ahead_ps);
            try testing.expectEqual(0, stats.late_rx);
            // Run-ahead is not lag.
            try testing.expectEqual(0, lags.len);
        } else {
            try testing.expectEqual(2, stats.late_rx);
            try testing.expectEqual(4_000_000_000, stats.max_late_rx_ps);
            try testing.expectEqual(0, stats.run_ahead);
            try testing.expectEqual(2, lags.len);
            for (lags.lags[0..2], [_]u64{ 4_000_000_000, 3_000_000_000 }) |lag, lateness_ps| {
                try testing.expectEqual(.rx, lag.direction);
                try testing.expectEqual(lateness_ps, lag.lateness_ps);
                try testing.expectEqual(5_000_000_000, lag.now_ps);
            }
        }
    }
}

test "timed RX: queued frames kept in due time order" {
    var bus: can.Bus = .init("MCANA", .{});
    defer bus.deinit(testing.allocator);
    var pacer = testPacer(.zero);
    const incoming = [_]Frame{ .classic(0x100, false, &.{}), .classic(0x101, false, &.{}), .classic(0x102, false, &.{}) };
    // Second stamp before the first: wall clock stepped back.
    var host: TestHost = .{ .incoming = &incoming, .stamps_ns = &.{ 3_000_000, 2_000_000, 4_000_000 } };
    var bridge: HostBridge = .init(.of(TestHost, &host));
    bridge.timing = .{ .pacer = &pacer, .mode = .accurate };
    defer bridge.deinit();
    var echo: EchoNode = .{};
    try bridge.attach(testing.allocator, &bus);
    _ = try bus.attach(testing.allocator, .of(EchoNode, &echo));

    _ = try bridge.poll(.{ .cycle = 0, .ps = 0 });
    try testing.expectEqual(2_000_000_000, bus.nextDeliveryPs());
    bus.advance(.{ .cycle = 0, .ps = 3_500_000_000 });
    try testing.expectEqual(2, echo.received_len);
    try testing.expectEqualSlices(u64, &.{ 2_000_000_000, 3_000_000_000 }, echo.received_ps[0..2]);
}

test "fast: stamped host frames delivered at the poll time" {
    var bus: can.Bus = .init("MCANA", .{});
    defer bus.deinit(testing.allocator);
    const incoming = [_]Frame{.classic(0x100, false, &.{1})};
    var host: TestHost = .{ .incoming = &incoming, .stamps_ns = &.{9_000_000} };
    var bridge: HostBridge = .init(.of(TestHost, &host));
    defer bridge.deinit();
    var counter: CountingNode = .{};
    try bridge.attach(testing.allocator, &bus);
    _ = try bus.attach(testing.allocator, .of(CountingNode, &counter));

    _ = try bridge.poll(.{ .cycle = 0, .ps = 1_000_000 });
    try testing.expectEqual(1, counter.received);
    try testing.expectEqual(1_000_000, counter.last_ps);
    try testing.expectEqual(null, bus.nextDeliveryPs());
}

/// Bus with a bridge (timing from `pacer`, sending to `host`) and a node
/// sending one frame at emulated time 0.
const TxBench = struct {
    bus: can.Bus,
    bridge: HostBridge,
    sender: EchoNode,

    fn init(self: *TxBench, host: *TestHost, timing: Timing) !void {
        self.* = .{ .bus = .init("MCANA", .{}), .bridge = .init(.of(TestHost, host)), .sender = .{} };
        self.bridge.timing = timing;
        try self.bridge.attach(testing.allocator, &self.bus);
        _ = try self.bus.attach(testing.allocator, .of(EchoNode, &self.sender));
        self.sender.pending = .classic(0x200, false, &.{ 1, 2 });
    }

    fn deinit(self: *TxBench) void {
        self.bridge.deinit();
        self.bus.deinit(testing.allocator);
    }

    /// End of frame of the frame sent.
    fn endPs(self: *const TxBench) u64 {
        return self.bus.frameDurationPs(&self.sender.pending.?);
    }
};

test "timed TX: sending freezes until the end of frame (+ tx delay) on the wall clock" {
    const io = testing.io;
    for ([_]u64{ 0, 2_000_000_000 }) |tx_delay_ps| {
        // Emulated time 0 is 2 ms ahead.
        var pacer = testPacer(Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(2)));
        var host: TestHost = .{ .io = io };
        var bench: TxBench = undefined;
        try bench.init(&host, .{ .pacer = &pacer, .mode = .accurate, .tx_delay_ps = tx_delay_ps });
        defer bench.deinit();
        const due = pacer.clock.wallAt(bench.endPs() + tx_delay_ps);

        bench.bus.advance(.{ .cycle = 0, .ps = 1_000_000_000 });
        try testing.expectEqual(1, host.sent_len);
        try testing.expect(host.sent_at[0].nanoseconds >= due.nanoseconds);
        try testing.expectEqual(1, pacer.wait_count);
        try testing.expectEqual(0, bench.bridge.stats.late_tx);
        try testing.expectEqual(1, bench.bridge.stats.to_host);
    }
}

test "timed TX: frames past due on the wall clock sent at once, counted late" {
    const io = testing.io;
    // Emulated time 0 was 1 s ago.
    var pacer = testPacer(Io.Timestamp.now(io, .awake).subDuration(.fromSeconds(1)));
    var host: TestHost = .{};
    var lags: LagRecorder = .{};
    var bench: TxBench = undefined;
    try bench.init(&host, .{ .pacer = &pacer, .mode = .lazy, .on_lag = .of(LagRecorder, &lags) });
    defer bench.deinit();
    const end_ps = bench.endPs();

    bench.bus.advance(.{ .cycle = 0, .ps = 1_000_000_000 });
    try testing.expectEqual(1, host.sent_len);
    try testing.expectEqual(0, pacer.wait_count);
    try testing.expectEqual(1, bench.bridge.stats.late_tx);
    try testing.expect(bench.bridge.stats.max_late_tx_ps > 900_000_000_000);
    try testing.expectEqual(1, lags.len);
    try testing.expectEqual(.tx, lags.lags[0].direction);
    try testing.expectEqual(bench.bridge.stats.max_late_tx_ps, lags.lags[0].lateness_ps);
    try testing.expectEqual(end_ps, lags.lags[0].now_ps);
}
