//! Host OS primitives for waking threads and waiting on several sources:
//! the part of the threading helpers (`Waker`, `Spool`, host I/O thread) that
//! differs between Linux and Windows.
//!
//! * `Event`: auto-reset event a thread can wait on (eventfd on Linux, an
//!   auto-reset event object on Windows).
//! * `waitAny`: waits on several handles with a timeout (`ppoll` on Linux,
//!   `WaitForMultipleObjects` on Windows).
//!
//! A `Handle` is a file descriptor on Linux and a kernel object handle on
//! Windows. On Windows only events are waitable for now: sockets and serial
//! ports would need overlapped I/O events.
//!
//! @date: 17.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const windows = std.os.windows;

/// What `waitAny` waits on.
pub const Handle = switch (builtin.os.tag) {
    .linux => std.posix.fd_t,
    .windows => windows.HANDLE,
    else => @compileError("no wait primitive for this OS"),
};

/// Most handles `waitAny` takes (the Windows limit).
pub const max_handles = 64;

const win = struct {
    extern "kernel32" fn CreateEventW(
        attributes: ?*anyopaque,
        manual_reset: i32,
        initial_state: i32,
        name: ?[*:0]const u16,
    ) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn SetEvent(handle: windows.HANDLE) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(handle: windows.HANDLE) callconv(.winapi) i32;
    extern "kernel32" fn WaitForMultipleObjects(
        count: u32,
        handles: [*]const windows.HANDLE,
        wait_all: i32,
        milliseconds: u32,
    ) callconv(.winapi) u32;
};

/// Auto-reset event: `signal` makes it ready until a wait on it returns
/// (Windows) or `consume` is called (Linux): callers consume after every
/// wait that reported it, which is a no-op on Windows.
pub const Event = struct {
    handle: Handle,

    pub fn init() !Event {
        switch (builtin.os.tag) {
            .linux => {
                const result = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
                if (linux.errno(result) != .SUCCESS) return error.EventFailed;
                return .{ .handle = @intCast(result) };
            },
            .windows => {
                const handle = win.CreateEventW(null, 0, 0, null) orelse return error.EventFailed;
                return .{ .handle = handle };
            },
            else => unreachable,
        }
    }

    pub fn deinit(self: *Event) void {
        switch (builtin.os.tag) {
            .linux => _ = linux.close(self.handle),
            .windows => _ = win.CloseHandle(self.handle),
            else => unreachable,
        }
    }

    pub fn signal(self: *Event) void {
        switch (builtin.os.tag) {
            .linux => {
                const one: u64 = 1;
                _ = linux.write(self.handle, std.mem.asBytes(&one), @sizeOf(u64));
            },
            .windows => _ = win.SetEvent(self.handle),
            else => unreachable,
        }
    }

    /// Resets the event after a wait reported it ready. Does nothing on
    /// Windows, where the wait did.
    pub fn consume(self: *Event) void {
        if (builtin.os.tag != .linux) return;
        var count: u64 = 0;
        _ = linux.read(self.handle, std.mem.asBytes(&count), @sizeOf(u64));
    }

    /// Sleeps until signalled or `timeout_ns` elapsed. Returns whether it
    /// was signalled; the event is reset then.
    pub fn wait(self: *Event, timeout_ns: u64) bool {
        const ready = waitAny(&.{self.handle}, timeout_ns) != 0;
        if (ready) self.consume();
        return ready;
    }
};

/// Waits until one of `handles` is ready or `timeout_ns` elapsed (1 ms
/// granularity on Windows). Returns a mask of the ready ones (bit i for
/// `handles[i]`), 0 on timeout or failure. On Windows, only the first ready
/// handle is reported (and reset); the others are reported by the next wait.
pub fn waitAny(handles: []const Handle, timeout_ns: u64) u64 {
    std.debug.assert(handles.len != 0 and handles.len <= max_handles);
    switch (builtin.os.tag) {
        .linux => {
            var fds: [max_handles]std.posix.pollfd = undefined;
            for (handles, 0..) |handle, index| {
                fds[index] = .{ .fd = handle, .events = std.posix.POLL.IN, .revents = 0 };
            }
            var timeout: linux.timespec = .{
                .sec = @intCast(timeout_ns / std.time.ns_per_s),
                .nsec = @intCast(timeout_ns % std.time.ns_per_s),
            };
            const result = linux.ppoll(&fds, handles.len, &timeout, null);
            if (linux.errno(result) != .SUCCESS) return 0;
            var mask: u64 = 0;
            for (fds[0..handles.len], 0..) |fd, index| {
                if (fd.revents != 0) mask |= @as(u64, 1) << @intCast(index);
            }
            return mask;
        },
        .windows => {
            const infinite = 0xFFFF_FFFF;
            const milliseconds: u32 = @intCast(@min(timeout_ns / std.time.ns_per_ms, infinite - 1));
            const result = win.WaitForMultipleObjects(@intCast(handles.len), handles.ptr, 0, milliseconds);
            if (result >= handles.len) return 0;
            return @as(u64, 1) << @intCast(result);
        },
        else => unreachable,
    }
}

const testing = std.testing;

test "an event wakes a wait once, then times out" {
    var event: Event = try .init();
    defer event.deinit();
    try testing.expect(!event.wait(1 * std.time.ns_per_ms));
    event.signal();
    event.signal();
    try testing.expect(event.wait(std.time.ns_per_s));
    try testing.expect(!event.wait(1 * std.time.ns_per_ms));
}

test "waitAny reports the signalled handle" {
    var first: Event = try .init();
    defer first.deinit();
    var second: Event = try .init();
    defer second.deinit();
    const handles = [_]Handle{ first.handle, second.handle };
    try testing.expectEqual(0, waitAny(&handles, 1 * std.time.ns_per_ms));
    second.signal();
    try testing.expectEqual(0b10, waitAny(&handles, std.time.ns_per_s));
    second.consume();
    try testing.expectEqual(0, waitAny(&handles, 1 * std.time.ns_per_ms));
}
