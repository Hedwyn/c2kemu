//! Linux SocketCAN interface (`vcan0`, `can0`) as the host side of a
//! `HostBridge`, through canzig's `socketcan` module.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const socketcan = @import("host_can_backend");
const host_frame = @import("host_frame.zig");
const Frame = @import("frame.zig").Frame;
const Received = @import("bridge.zig").Received;

pub const HostCan = struct {
    fd: std.posix.socket_t,
    /// Frames come with their kernel receive timestamp.
    timestamps: bool,

    /// `timestamps`: stamps received frames with their kernel receive time.
    /// `bit_rate` is unused: the interface's bit rate is set by the host (`ip link`).
    pub fn open(interface: []const u8, timestamps: bool, bit_rate: u32) !HostCan {
        _ = bit_rate;
        return .{
            .fd = try socketcan.openSocketCan(interface, .{ .enable_timestamps = timestamps }),
            .timestamps = timestamps,
        };
    }

    pub fn close(self: *HostCan) void {
        socketcan.closeSocketCan(self.fd);
    }

    /// Descriptor the host I/O thread waits readable on.
    pub fn waitHandle(self: *HostCan) ?std.posix.fd_t {
        return self.fd;
    }

    /// Classic frames only.
    pub fn send(self: *HostCan, frame: *const Frame) !void {
        const sent = host_frame.toHost(frame);
        _ = try socketcan.canSend(self.fd, &sent);
    }

    /// `canRecv` blocks: the socket is polled first.
    pub fn receive(self: *HostCan) !?Received {
        while (true) {
            var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, 0) == 0) return null;
            if (self.timestamps) {
                const stamped = try socketcan.canRecvTimestamped(self.fd);
                // Only received when requested at opening.
                if (stamped.frame.isError()) continue;
                return .{
                    .frame = host_frame.fromHost(&stamped.frame),
                    .timestamp = .fromNanoseconds(@intCast(stamped.timestamp.ns_since_epoch)),
                };
            }
            const received = try socketcan.canRecv(self.fd);
            if (received.isError()) continue;
            return .{ .frame = host_frame.fromHost(&received) };
        }
    }
};
