//! Wake-up of a thread sleeping on an eventfd (Linux), for producers handing
//! it work through shared memory (rings, atomics), e.g. the host I/O thread.
//!
//! The sleeper announces it sleeps (`announceSleep`), then checks its inputs
//! once more before sleeping. A producer publishes its input, then reads the
//! announcement (`wake`): the two cannot both miss each other, and the eventfd
//! is only written (one syscall) when the thread sleeps. Both sides access
//! `sleeping` with sequentially consistent read-modify-write operations, which
//! order the accesses to the inputs around them.
//!
//! Off Linux there is no eventfd yet: `Waker.fd` is null, `wake` does nothing
//! and sleepers only wait out their timeout (wake-up layer: M12.2).
//!
//! @date: 09.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

/// Descriptor of an eventfd, null when the platform has none.
pub const Handle = std.posix.fd_t;

/// Readiness record of `pollFds`. Off Linux, a placeholder with the same
/// fields, since `poll(2)` is not available there.
pub const PollFd = if (builtin.os.tag == .linux) std.posix.pollfd else extern struct {
    fd: Handle,
    events: i16,
    revents: i16,
};

pub const Waker = struct {
    /// Eventfd the thread waits readable on, null when the platform has none.
    fd: ?Handle,
    sleeping: std.atomic.Value(u32) = .init(0),

    /// Producer, after publishing its input.
    pub fn wake(self: *Waker) void {
        if (self.sleeping.fetchAdd(0, .seq_cst) == 0) return;
        if (self.fd) |fd| signalEventFd(fd);
    }

    /// Sleeping thread, before the last check of its inputs.
    pub fn announceSleep(self: *Waker) void {
        _ = self.sleeping.swap(1, .seq_cst);
    }

    pub fn announceWake(self: *Waker) void {
        self.sleeping.store(0, .monotonic);
    }
};

/// Nonblocking, close-on-exec eventfd with a zero counter. Null off Linux.
pub fn openEventFd() !?Handle {
    if (builtin.os.tag != .linux) return null;
    const result = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
    if (linux.errno(result) != .SUCCESS) return error.EventFdFailed;
    return @intCast(result);
}

pub fn closeEventFd(fd: ?Handle) void {
    if (builtin.os.tag != .linux) return;
    const handle = fd orelse return;
    _ = linux.close(handle);
}

/// Adds one to the counter, making the eventfd readable.
pub fn signalEventFd(fd: Handle) void {
    if (builtin.os.tag != .linux) return;
    const one: u64 = 1;
    _ = linux.write(fd, std.mem.asBytes(&one), @sizeOf(u64));
}

/// Resets the counter of an eventfd found readable.
pub fn consumeEventFd(fd: Handle) void {
    if (builtin.os.tag != .linux) return;
    var count: u64 = 0;
    _ = linux.read(fd, std.mem.asBytes(&count), @sizeOf(u64));
}

/// `POLLIN`, the readiness event of `PollFd`.
pub const poll_in: i16 = 0x0001;

/// Waits until one of `fds` is readable or `timeout_ns` elapsed; `revents` of
/// the ready ones is set. Off Linux, where `poll(2)` is not available, it only
/// waits out the timeout.
pub fn pollFds(fds: []PollFd, timeout_ns: u64) void {
    if (builtin.os.tag != .linux) return sleepNs(timeout_ns);
    var timeout: linux.timespec = .{
        .sec = @intCast(timeout_ns / std.time.ns_per_s),
        .nsec = @intCast(timeout_ns % std.time.ns_per_s),
    };
    const ready = linux.ppoll(fds.ptr, fds.len, &timeout, null);
    // A failed wait (e.g. interrupted) leaves `revents` untouched: clear it.
    if (linux.errno(ready) != .SUCCESS) for (fds) |*fd| {
        fd.revents = 0;
    };
}

/// Sleeps until `fd` is signalled or `timeout_ns` elapsed; the counter is
/// reset when signalled. Without an eventfd, only the timeout applies.
pub fn awaitEventFd(fd: ?Handle, timeout_ns: u64) void {
    const handle = fd orelse {
        var no_fds: [0]PollFd = .{};
        return pollFds(&no_fds, timeout_ns);
    };
    var fds = [_]PollFd{.{ .fd = handle, .events = poll_in, .revents = 0 }};
    pollFds(&fds, timeout_ns);
    if (fds[0].revents != 0) consumeEventFd(handle);
}

/// Sleeps for `ns` nanoseconds (1 ms granularity). Windows only.
fn sleepNs(ns: u64) void {
    if (builtin.os.tag != .windows) @compileError("no wait primitive for this OS");
    const kernel32 = struct {
        extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;
    };
    kernel32.Sleep(@intCast(ns / std.time.ns_per_ms));
}
