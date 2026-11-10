//! Linux SocketCAN interface (`vcan0`, `can0`) as the host side of a
//! `HostBridge`, through canzig's `socketcan` module.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const socketcan = @import("socketcan");
const Frame = @import("frame.zig").Frame;
const Received = @import("bridge.zig").Received;

pub const SocketCan = struct {
    fd: std.posix.socket_t,
    /// Frames come with their kernel receive timestamp.
    timestamps: bool,

    /// `timestamps`: stamps received frames with their kernel receive time.
    pub fn open(interface: []const u8, timestamps: bool) !SocketCan {
        return .{
            .fd = try socketcan.openSocketCan(interface, .{ .enable_timestamps = timestamps }),
            .timestamps = timestamps,
        };
    }

    pub fn close(self: *SocketCan) void {
        socketcan.closeSocketCan(self.fd);
    }

    /// Descriptor the host I/O thread waits readable on.
    pub fn pollFd(self: *SocketCan) ?std.posix.fd_t {
        return self.fd;
    }

    /// Classic frames only.
    pub fn send(self: *SocketCan, frame: *const Frame) !void {
        const host_frame = toHost(frame);
        _ = try socketcan.canSend(self.fd, &host_frame);
    }

    /// `canRecv` blocks: the socket is polled first.
    pub fn receive(self: *SocketCan) !?Received {
        while (true) {
            var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, 0) == 0) return null;
            if (self.timestamps) {
                const stamped = try socketcan.canRecvTimestamped(self.fd);
                // Only received when requested at opening.
                if (stamped.frame.isError()) continue;
                return .{
                    .frame = fromHost(&stamped.frame),
                    .timestamp = .fromNanoseconds(@intCast(stamped.timestamp.ns_since_epoch)),
                };
            }
            const host_frame = try socketcan.canRecv(self.fd);
            if (host_frame.isError()) continue;
            return .{ .frame = fromHost(&host_frame) };
        }
    }
};

/// A DLC above 8 of a classic data frame goes in `len8_dlc`, which interfaces
/// only send with the `cc-len8-dlc` control mode.
pub fn toHost(frame: *const Frame) socketcan.CanFrame {
    std.debug.assert(!frame.fd);
    var raw_can_id: u32 = frame.id;
    if (frame.extended) raw_can_id |= socketcan.can_eff_flag;
    if (frame.remote) raw_can_id |= socketcan.can_rtr_flag;
    var host_frame: socketcan.CanFrame = .{
        .raw_can_id = raw_can_id,
        // Requested length for remote frames.
        .len = @min(frame.dlc, 8),
        .len8_dlc = if (frame.dlc > 8 and !frame.remote) frame.dlc else 0,
        .data = @splat(0),
    };
    @memcpy(host_frame.data[0..frame.len()], frame.payload());
    return host_frame;
}

pub fn fromHost(host_frame: *const socketcan.CanFrame) Frame {
    const len: u4 = @intCast(@min(host_frame.len, 8));
    var frame: Frame = .{
        .id = @intCast(host_frame.can_id()),
        .extended = host_frame.isExtended(),
        .remote = host_frame.isRtr(),
        .dlc = if (len == 8 and host_frame.len8_dlc > 8 and host_frame.len8_dlc <= 15) @intCast(host_frame.len8_dlc) else len,
    };
    @memcpy(frame.data[0..frame.len()], host_frame.data[0..frame.len()]);
    return frame;
}

const testing = std.testing;

test "frames converted to and from SocketCAN frames" {
    const frames = [_]Frame{
        .classic(0x123, false, &.{ 1, 2, 3 }),
        .classic(0x1234_5678, true, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }),
        .{ .id = 0x7FF, .remote = true, .dlc = 4 },
        .{ .id = 0x10, .dlc = 12, .data = @as([8]u8, @splat(0xAA)) ++ @as([56]u8, @splat(0)) },
    };
    for (&frames) |*frame| {
        const host_frame = toHost(frame);
        try testing.expect(frame.eql(&fromHost(&host_frame)));
    }
    const extended = toHost(&frames[1]);
    try testing.expectEqual(0x9234_5678, extended.raw_can_id);
    try testing.expectEqual(8, extended.len);
    const remote = toHost(&frames[2]);
    try testing.expectEqual(0x4000_07FF, remote.raw_can_id);
    try testing.expectEqual(4, remote.len);
    try testing.expectEqual(12, toHost(&frames[3]).len8_dlc);
}
