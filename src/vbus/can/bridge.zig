//! Host CAN bridge: a virtual CAN bus node standing for a CAN interface of the
//! host (SocketCAN `vcan0`, a USB adapter), so that firmware talks to real
//! tools and ECUs.
//!
//! Frames from the virtual bus are sent to the host at the end of their
//! transmission. Host frames are picked up by `poll`, called by the run loop
//! between CPU slices, and delivered to the other nodes at the emulated time of
//! the poll: host traffic runs on wall-clock time, so the run must be paced to
//! real time for both sides to agree on timing.
//!
//! Host frames already went over the host bus, bandwidth included: they are
//! delivered at once (`Bus.deliver`), never queued behind virtual bus time.
//! Otherwise, an emulator running behind real time would compress host traffic
//! into less emulated time than the virtual bus needs to carry it, and lose
//! frames that the host bus carried fine.
//!
//! Host frames were already acknowledged on the host bus: each one is delivered
//! once, acknowledged or not. The host interface carries classic frames only;
//! FD frames of the virtual bus are not forwarded.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const can = @import("bus.zig");

const Frame = can.Frame;

/// Type-erased host CAN interface.
pub const Host = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Sends a classic frame on the host interface.
        send_handler: *const fn (ctx: *anyopaque, frame: *const Frame) anyerror!void,
        /// Next frame received by the host interface, null when none is
        /// waiting. Never blocks.
        receive_handler: *const fn (ctx: *anyopaque) anyerror!?Frame,
    };

    /// Wraps `ptr`, whose type provides public `send(*T, *const Frame) !void`
    /// and `receive(*T) !?Frame`.
    pub fn of(comptime T: type, ptr: *T) Host {
        const gen = struct {
            fn sendFn(ctx: *anyopaque, frame: *const Frame) anyerror!void {
                const self: *T = @ptrCast(@alignCast(ctx));
                return self.send(frame);
            }

            fn receiveFn(ctx: *anyopaque) anyerror!?Frame {
                const self: *T = @ptrCast(@alignCast(ctx));
                return self.receive();
            }

            const vtable: VTable = .{ .send_handler = sendFn, .receive_handler = receiveFn };
        };
        return .{ .ctx = ptr, .vtable = &gen.vtable };
    }
};

pub const HostBridge = struct {
    host: Host,
    /// Virtual bus and node of the bridge on it, set by `attach`.
    bus: ?*can.Bus = null,
    id: can.NodeId = 0,
    stats: Stats = .{},
    /// First host send error. Frames are no longer forwarded afterwards.
    err: ?anyerror = null,

    pub const Stats = struct {
        /// Virtual bus frames sent to the host.
        to_host: u64 = 0,
        /// Host frames delivered on the virtual bus.
        from_host: u64 = 0,
        /// FD frames of the virtual bus, not forwarded.
        fd_dropped: u64 = 0,
        /// Host frames nobody acknowledged on the virtual bus.
        unacked: u64 = 0,
    };

    pub fn init(host: Host) HostBridge {
        return .{ .host = host };
    }

    /// Attaches the bridge to `bus`. The bridge must not move afterwards.
    pub fn attach(self: *HostBridge, gpa: std.mem.Allocator, bus: *can.Bus) !void {
        self.id = try bus.attach(gpa, .of(HostBridge, self));
        self.bus = bus;
    }

    /// Delivers every frame the host received since the last poll to the
    /// other nodes of the bus, at `now`. Returns the number of frames
    /// delivered: when non-zero, devices on the bus must be synchronized.
    pub fn poll(self: *HostBridge, now: can.Time) !usize {
        const bus = self.bus.?;
        var count: usize = 0;
        while (try self.host.vtable.receive_handler(self.host.ctx)) |frame| {
            if (!bus.deliver(now, self.id, &frame)) self.stats.unacked += 1;
            self.stats.from_host += 1;
            count += 1;
        }
        return count;
    }

    /// Host frames are delivered by `poll`, never through arbitration.
    pub fn nextTx(_: *HostBridge) ?can.TxRequest {
        return null;
    }

    pub fn onTxDone(_: *HostBridge, _: can.Time, _: *const Frame, _: bool) void {
        unreachable;
    }

    pub fn onRx(self: *HostBridge, _: can.Time, frame: *const Frame) void {
        if (frame.fd) {
            self.stats.fd_dropped += 1;
            return;
        }
        if (self.err != null) return;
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
    sent: [8]Frame = undefined,
    sent_len: usize = 0,

    pub fn send(self: *TestHost, frame: *const Frame) !void {
        self.sent[self.sent_len] = frame.*;
        self.sent_len += 1;
    }

    pub fn receive(self: *TestHost) !?Frame {
        if (self.incoming.len == 0) return null;
        defer self.incoming = self.incoming[1..];
        return self.incoming[0];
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
