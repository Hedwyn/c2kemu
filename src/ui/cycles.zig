//! Host CPU cycles of this process (user space, threads started later
//! included), for measurements that wall time cannot give when the clock
//! frequency moves. Linux only; elsewhere `open` returns a counter that reads
//! null.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const Counter = struct {
    fd: i32 = -1,

    pub fn open() Counter {
        if (builtin.os.tag != .linux) return .{};
        var attr: linux.perf_event_attr = .{
            .type = .HARDWARE,
            .config = @intFromEnum(linux.PERF.COUNT.HW.CPU_CYCLES),
            .flags = .{ .inherit = true, .exclude_kernel = true, .exclude_hv = true },
        };
        const result: isize = @bitCast(linux.perf_event_open(&attr, 0, -1, -1, 0));
        if (result < 0) return .{};
        return .{ .fd = @intCast(result) };
    }

    pub fn close(self: *Counter) void {
        if (builtin.os.tag == .linux and self.fd >= 0) _ = linux.close(self.fd);
        self.fd = -1;
    }

    /// Cycles counted so far, null without a counter.
    pub fn read(self: *const Counter) ?u64 {
        if (builtin.os.tag != .linux or self.fd < 0) return null;
        var value: u64 = 0;
        const result: isize = @bitCast(linux.read(self.fd, @ptrCast(&value), @sizeOf(u64)));
        return if (result == @sizeOf(u64)) value else null;
    }
};
