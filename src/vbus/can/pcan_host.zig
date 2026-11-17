//! Windows PEAK PCAN-USB channel (`PCAN_USBBUS1`) as the host side of a
//! `HostBridge`, through canzig's `pcan` module (PCANBasic.dll, loaded at
//! runtime). The channel is opened at the `--can_bit_rate` bit rate: unlike a
//! SocketCAN interface, it has no bit rate set by the host.
//!
//! Windows has no file descriptor to wait on here, so the host I/O thread polls
//! this interface (`waitHandle` is absent).
//!
//! @date: 17.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const pcan = @import("host_can_backend");
const host_frame = @import("host_frame.zig");
const Frame = @import("frame.zig").Frame;
const Received = @import("bridge.zig").Received;

/// Bit rates PCAN-Basic can set, in bit/s.
const supported_bit_rates = [_]u32{ 1_000_000, 800_000, 500_000, 250_000, 125_000, 100_000, 95_000, 83_000, 50_000, 47_000, 33_000, 20_000, 10_000, 5_000 };

pub const HostCan = struct {
    handle: pcan.PcanHandle,
    /// Frames come with their driver receive timestamp.
    timestamps: bool,

    /// `timestamps`: stamps received frames with their driver receive time.
    /// `bit_rate`: in bit/s, one of the rates PCAN-Basic supports.
    pub fn open(interface: []const u8, timestamps: bool, bit_rate: u32) !HostCan {
        // canzig silently falls back to 500 kbit/s on other values.
        if (std.mem.indexOfScalar(u32, &supported_bit_rates, bit_rate) == null) return error.UnsupportedBitRate;
        return .{
            .handle = try pcan.openPcan(interface, bit_rate, .{ .enable_timestamps = timestamps }),
            .timestamps = timestamps,
        };
    }

    pub fn close(self: *HostCan) void {
        pcan.closePcan(&self.handle);
    }

    /// Classic frames only.
    pub fn send(self: *HostCan, frame: *const Frame) !void {
        const sent = host_frame.toHost(frame);
        _ = try pcan.canSend(&self.handle, &sent);
    }

    /// Next frame of the channel, null when none is waiting.
    pub fn receive(self: *HostCan) !?Received {
        while (true) {
            if (self.timestamps) {
                const stamped = (try pcan.tryRecvTimestamped(&self.handle)) orelse return null;
                if (stamped.frame.isError()) continue;
                return .{
                    .frame = host_frame.fromHost(&stamped.frame),
                    .timestamp = .fromNanoseconds(@intCast(stamped.timestamp.ns_since_epoch)),
                };
            }
            const received = (try pcan.tryRecv(&self.handle)) orelse return null;
            if (received.isError()) continue;
            return .{ .frame = host_frame.fromHost(&received) };
        }
    }
};
