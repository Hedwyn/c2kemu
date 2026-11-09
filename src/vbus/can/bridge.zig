//! Host CAN bridge: a virtual CAN bus node standing for a CAN interface of the
//! host (SocketCAN `vcan0`, a USB adapter), so that firmware talks to real
//! tools and ECUs.
//!
//! Host sockets belong to the host I/O thread (`host_io.zig`), never to the
//! emulation thread: the two exchange frames through bounded rings (`Link`).
//! The I/O thread reads the host interface (`readHost`) and sends the frames
//! of the virtual bus at their due wall time (`sendDue`); the emulation thread
//! only drains and fills rings, including while it waits.
//!
//! Host traffic runs on wall-clock time. With `timing` set (real-time modes
//! `lazy` and `accurate`), frames are converted between the two clock domains
//! through the wall clock map of the pacer:
//! * host frames, taken from the RX ring by `poll` between CPU slices, are due at the emulated
//!   time of their kernel receive timestamp: queued until then, the bus
//!   delivering them at that exact time (`Bus.scheduleDelivery`), or delivered
//!   at once when already past;
//! * frames from the virtual bus are due on the wall clock at their emulated
//!   end of frame (plus `tx_delay_ps`): they are pushed to the TX ring with
//!   that time, and the whole emulation freezes until then, so that it never
//!   runs ahead of a frame already sent to the outside world.
//! Without `timing` (`fast`), host frames are delivered at the emulated time of
//! the poll that takes them, and frames are sent as soon as they end. Frames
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
const Ring = @import("../../util/root.zig").Ring;

const Frame = can.Frame;

/// Frames the rings hold, per direction. Hosts send up to a few frames per
/// millisecond, and the emulation thread drains the RX ring at least every
/// millisecond.
pub const ring_capacity = 4096;
const lag_ring_capacity = 256;

/// Sending later than this past the due time (or the push) counts as late TX:
/// below, the I/O thread is only reading the clock.
const late_tolerance_ns = 1000;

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
        /// File descriptor the I/O thread waits readable on, null when the
        /// interface has none (the thread then polls it).
        fd_handler: *const fn (ctx: *anyopaque) ?std.posix.fd_t,
    };

    /// Wraps `ptr`, whose type provides public `send(*T, *const Frame) !void`
    /// and `receive(*T) !?Received`, and optionally `pollFd(*T) ?fd_t`.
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

            fn fdFn(ctx: *anyopaque) ?std.posix.fd_t {
                if (!@hasDecl(T, "pollFd")) return null;
                const self: *T = @ptrCast(@alignCast(ctx));
                return self.pollFd();
            }

            const vtable: VTable = .{ .send_handler = sendFn, .receive_handler = receiveFn, .fd_handler = fdFn };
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
    /// time. Called on the I/O thread only: lags found by the emulation thread
    /// reach it through a ring.
    on_lag: ?pacing.LagHandler = null,
};

/// Frame for the host interface.
pub const Outgoing = struct {
    frame: Frame,
    /// Wall time to send it at, null: at once.
    due: ?Io.Timestamp,
    /// Wall time it was pushed at (with `due`). A frame pushed past its due
    /// time is late by that much (the emulation lagged); the wake-up of the I/O
    /// thread comes on top, as the response delay of any frame sent in
    /// `accurate` mode. Pushed in time, it is late if sent past `due`.
    pushed: Io.Timestamp = .zero,
    /// Emulated end of frame.
    end_ps: u64,
};

/// What the emulation thread and the I/O thread of a bridge share.
pub const Link = struct {
    /// Host to emulation.
    rx: Ring(Received) = .empty,
    /// Emulation to host.
    tx: Ring(Outgoing) = .empty,
    /// Emulation to I/O thread: host frames handled late, for `Timing.on_lag`.
    lags: Ring(pacing.Lag) = .empty,
    /// Wakes the I/O thread when a frame is pushed to `tx`.
    waker: ?*Waker = null,
    /// `@intFromError` of the first host interface error, 0 when none.
    io_error: std.atomic.Value(u16) = .init(0),

    fn init(gpa: std.mem.Allocator) !Link {
        // One slot of a ring stays free.
        const rx = try gpa.alloc(Received, ring_capacity + 1);
        errdefer gpa.free(rx);
        const tx = try gpa.alloc(Outgoing, ring_capacity + 1);
        errdefer gpa.free(tx);
        const lags = try gpa.alloc(pacing.Lag, lag_ring_capacity + 1);
        return .{ .rx = .init(rx), .tx = .init(tx), .lags = .init(lags) };
    }

    fn deinit(self: *Link, gpa: std.mem.Allocator) void {
        gpa.free(self.rx.buffer);
        gpa.free(self.tx.buffer);
        gpa.free(self.lags.buffer);
    }
};

/// Wakes the I/O thread out of its wait. It announces it sleeps (`sleeping`)
/// and checks the TX rings again before: a producer pushing a frame then
/// reading `sleeping` cannot both miss each other, and the thread is only woken
/// (one syscall) when it sleeps. Both sides access `sleeping` with
/// read-modify-write operations, which order the ring accesses around them.
pub const Waker = struct {
    /// Eventfd the I/O thread waits readable on.
    fd: std.posix.fd_t,
    sleeping: std.atomic.Value(u32) = .init(0),

    /// Producer, after pushing a frame.
    pub fn wake(self: *Waker) void {
        if (self.sleeping.fetchAdd(0, .seq_cst) == 0) return;
        const one: u64 = 1;
        _ = std.os.linux.write(self.fd, std.mem.asBytes(&one), @sizeOf(u64));
    }

    /// I/O thread, before the last check of the rings.
    pub fn announceSleep(self: *Waker) void {
        _ = self.sleeping.swap(1, .seq_cst);
    }

    pub fn announceWake(self: *Waker) void {
        self.sleeping.store(0, .monotonic);
    }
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
    link: Link = .{},
    /// Host frames taken from the RX ring, not handled yet.
    rx_stage: std.ArrayList(Received) = .empty,
    /// Host frames waiting for their due time, by due time from `rx_head` on.
    rx_queue: std.ArrayList(Pending) = .empty,
    rx_head: usize = 0,
    /// Written by the emulation thread, except `to_host`, `late_tx` and
    /// `max_late_tx_ps`, written by the I/O thread: read both once it stopped.
    stats: Stats = .{},
    /// Wait canceled on the emulation thread. Frames are no longer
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
        /// Frames dropped because a ring was full: host frames (RX), frames
        /// of the virtual bus (TX). Filled by `statsSnapshot`.
        rx_overflow: u64 = 0,
        tx_overflow: u64 = 0,
    };

    pub fn init(host: Host) HostBridge {
        return .{ .host = host };
    }

    pub fn deinit(self: *HostBridge) void {
        self.rx_queue.deinit(self.gpa);
        self.rx_stage.deinit(self.gpa);
        self.link.deinit(self.gpa);
    }

    /// Attaches the bridge to `bus`. The bridge must not move afterwards.
    pub fn attach(self: *HostBridge, gpa: std.mem.Allocator, bus: *can.Bus) !void {
        self.link = try .init(gpa);
        errdefer self.link.deinit(gpa);
        self.id = try bus.attach(gpa, .of(HostBridge, self));
        self.bus = bus;
        self.gpa = gpa;
    }

    /// First error of the host interface (I/O thread) or of a wait.
    pub fn failure(self: *const HostBridge) ?anyerror {
        if (self.err) |err| return err;
        const code = self.link.io_error.load(.acquire);
        return if (code == 0) null else @errorFromInt(code);
    }

    /// `stats` with the ring overflows filled.
    pub fn statsSnapshot(self: *const HostBridge) Stats {
        var snapshot = self.stats;
        snapshot.rx_overflow = self.link.rx.overflows();
        snapshot.tx_overflow = self.link.tx.overflows();
        return snapshot;
    }

    // I/O thread side.

    /// Reads every frame the host interface has received into the RX ring
    /// (full: dropped and counted). Never blocks. Returns the number read.
    pub fn readHost(self: *HostBridge) usize {
        if (self.link.io_error.load(.monotonic) != 0) return 0;
        var count: usize = 0;
        while (true) {
            const received = self.host.vtable.receive_handler(self.host.ctx) catch |err| {
                self.link.io_error.store(@intFromError(err), .release);
                break;
            } orelse break;
            _ = self.link.rx.pushShared(received);
            count += 1;
        }
        return count;
    }

    /// Sends the frames of the TX ring due at `now`. Returns the wall time the
    /// next frame is due at, null when the ring is empty.
    pub fn sendDue(self: *HostBridge, now: Io.Timestamp) ?Io.Timestamp {
        while (self.link.tx.frontShared()) |outgoing| {
            if (outgoing.due) |due| if (due.nanoseconds > now.nanoseconds) return due;
            self.sendFront(now);
        }
        return null;
    }

    /// Sends what is left in the TX ring, due or not.
    pub fn flushTx(self: *HostBridge, now: Io.Timestamp) void {
        while (self.link.tx.frontShared() != null) self.sendFront(now);
    }

    fn sendFront(self: *HostBridge, now: Io.Timestamp) void {
        const outgoing = self.link.tx.frontShared().?.*;
        self.link.tx.discardShared();
        if (self.link.io_error.load(.monotonic) != 0) return;
        if (outgoing.due) |due| {
            const lateness_ns = due.durationTo(if (outgoing.pushed.nanoseconds > due.nanoseconds) outgoing.pushed else now).nanoseconds;
            if (lateness_ns > late_tolerance_ns) {
                const lateness_ps: u64 = @intCast(lateness_ns * 1000);
                self.stats.late_tx += 1;
                self.stats.max_late_tx_ps = @max(self.stats.max_late_tx_ps, lateness_ps);
                if (self.timing) |timing| if (timing.on_lag) |on_lag| on_lag.call(.{ .direction = .tx, .lateness_ps = lateness_ps, .now_ps = outgoing.end_ps });
            }
        }
        self.host.vtable.send_handler(self.host.ctx, &outgoing.frame) catch |err| {
            self.link.io_error.store(@intFromError(err), .release);
            return;
        };
        self.stats.to_host += 1;
    }

    /// Hands the lags the emulation thread found to `Timing.on_lag`.
    pub fn reportLags(self: *HostBridge) void {
        while (self.link.lags.popShared()) |lag| {
            if (self.timing) |timing| if (timing.on_lag) |on_lag| on_lag.call(lag);
        }
    }

    // Emulation thread side.

    /// Moves the frames of the RX ring to `rx_stage`: keeps the ring from
    /// overflowing while the emulation thread waits. Never touches the bus.
    pub fn drainRx(self: *HostBridge) !void {
        while (true) {
            const received = self.link.rx.readableShared();
            if (received.len == 0) return;
            try self.rx_stage.appendSlice(self.gpa, received);
            self.link.rx.releaseShared(received.len);
        }
    }

    fn reportLag(self: *HostBridge, timing: Timing, lag: pacing.Lag) void {
        if (timing.on_lag != null) _ = self.link.lags.pushShared(lag);
    }

    /// Takes every frame the host received since the last poll, at `now`:
    /// delivered to the other nodes of the bus, or queued until their due
    /// time. Returns the number of frames taken: when non-zero, devices on the
    /// bus must be synchronized.
    pub fn poll(self: *HostBridge, now: can.Time) !usize {
        try self.drainRx();
        defer self.rx_stage.clearRetainingCapacity();
        const count = self.rx_stage.items.len;
        for (self.rx_stage.items) |received| {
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
                    self.reportLag(timing, .{ .direction = .rx, .lateness_ps = lateness_ps, .now_ps = now.ps });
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
        if (self.failure() != null) return;
        const timing = self.timing orelse {
            if (self.link.tx.pushShared(.{ .frame = frame.*, .due = null, .end_ps = now.ps })) self.wakeIo();
            return;
        };
        const due_ps = now.ps + timing.tx_delay_ps;
        if (self.link.tx.pushShared(.{ .frame = frame.*, .due = timing.pacer.clock.wallAt(due_ps), .pushed = .now(timing.pacer.io, .awake), .end_ps = now.ps })) self.wakeIo();
        // The I/O thread sends the frame at its due time: emulated time must
        // not pass it before.
        _ = timing.pacer.waitForPs(due_ps) catch |err| {
            self.err = err;
        };
    }

    fn wakeIo(self: *HostBridge) void {
        if (self.link.waker) |waker| waker.wake();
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
    defer bridge.deinit();
    var echo: EchoNode = .{};
    try bridge.attach(testing.allocator, &bus);
    _ = try bus.attach(testing.allocator, .of(EchoNode, &echo));

    _ = bridge.readHost();

    try testing.expectEqual(1, try bridge.poll(.{ .cycle = 0, .ps = 1_000_000 }));
    _ = bridge.readHost();
    try testing.expectEqual(0, try bridge.poll(.{ .cycle = 0, .ps = 2_000_000 }));
    // Received at the poll time, the echo then goes through arbitration.
    try testing.expectEqual(1, echo.received_len);
    try testing.expectEqual(1_000_000, echo.received_ps[0]);
    bus.advance(.{ .cycle = 0, .ps = 1_000_000_000 });

    host.incoming = incoming[1..2];
    _ = bridge.readHost();
    try testing.expectEqual(1, try bridge.poll(.{ .cycle = 0, .ps = 2_000_000_000 }));
    try testing.expectEqual(2_000_000_000, echo.received_ps[1]);
    bus.advance(.{ .cycle = 0, .ps = 3_000_000_000 });
    bridge.flushTx(.zero);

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
    defer bridge.deinit();
    var counter: CountingNode = .{};
    try bridge.attach(testing.allocator, &bus);
    _ = try bus.attach(testing.allocator, .of(CountingNode, &counter));

    _ = bridge.readHost();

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
    defer bridge.deinit();
    var echo: EchoNode = .{};
    try bridge.attach(testing.allocator, &bus);
    const echo_id = try bus.attach(testing.allocator, .of(EchoNode, &echo));

    bus.setFault(echo_id, .no_ack);
    _ = bridge.readHost();
    _ = try bridge.poll(.{ .cycle = 0, .ps = 0 });
    try testing.expectEqual(1, bridge.stats.unacked);
    try testing.expectEqual(0, echo.received_len);

    bus.setFault(echo_id, .none);
    echo.pending = .{ .id = 0x300, .fd = true, .dlc = 9 };
    echo.ready_ps = 2_000_000_000;
    bus.advance(.{ .cycle = 0, .ps = 3_000_000_000 });
    bridge.flushTx(.zero);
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

        _ = bridge.readHost();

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

        _ = bridge.readHost();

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
            bridge.reportLags();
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

    _ = bridge.readHost();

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

    _ = bridge.readHost();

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

test "timed TX: the emulation freezes until the end of frame (+ tx delay) on the wall clock, the frame is due then" {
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
        // The emulation waited for the due time; sending is up to the I/O thread.
        try testing.expectEqual(0, host.sent_len);
        try testing.expectEqual(null, bench.bridge.sendDue(due));
        try testing.expectEqual(1, host.sent_len);
        try testing.expect(host.sent_at[0].nanoseconds >= due.nanoseconds);
        try testing.expectEqual(1, pacer.wait_count);
        try testing.expectEqual(0, bench.bridge.stats.late_tx);
        try testing.expectEqual(1, bench.bridge.stats.to_host);
    }
}

test "timed TX: frames past due on the wall clock are sent at once, counted late" {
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
    try testing.expectEqual(0, pacer.wait_count);
    try testing.expectEqual(null, bench.bridge.sendDue(.now(io, .awake)));
    try testing.expectEqual(1, host.sent_len);
    try testing.expectEqual(1, bench.bridge.stats.late_tx);
    try testing.expect(bench.bridge.stats.max_late_tx_ps > 900_000_000_000);
    try testing.expectEqual(1, lags.len);
    try testing.expectEqual(.tx, lags.lags[0].direction);
    try testing.expectEqual(bench.bridge.stats.max_late_tx_ps, lags.lags[0].lateness_ps);
    try testing.expectEqual(end_ps, lags.lags[0].now_ps);
}
