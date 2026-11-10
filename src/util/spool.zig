//! Output written by a background thread (Linux).
//!
//! In runs paced to real time, the emulation thread must not block on stdout,
//! files or pipes: a slow terminal or a viewer reading a live export would
//! make it fall behind the wall clock. A `Spool` is an `Io.Writer` whose
//! output goes through a byte ring; a `SpoolThread` writes the rings out to
//! their target writers. A full ring makes the producer wait (counted in
//! `stalls`): output is never dropped.
//!
//! Without a running thread (before `SpoolThread.start`, after `stop`), a
//! spool writes to its target directly.
//!
//! @date: 09.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const Ring = @import("ring.zig").Ring;
const Waker = @import("waker.zig").Waker;

pub const Spool = struct {
    /// Producer side.
    interface: Io.Writer,
    ring: Ring(u8),
    /// Where the bytes go, written by the spool thread while it runs.
    target: *Io.Writer,
    /// Set while a spool thread serves the spool.
    waker: ?*Waker = null,
    /// A write to `target` failed: the rest is discarded, producers get
    /// `error.WriteFailed`. The target writer holds the details.
    failed: std.atomic.Value(bool) = .init(false),
    /// Times the producer waited for room in the ring.
    stalls: u64 = 0,

    /// `buffer`: producer-side buffer; `ring_buffer`: bytes in flight.
    pub fn init(target: *Io.Writer, buffer: []u8, ring_buffer: []u8) Spool {
        return .{
            .interface = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = buffer },
            .ring = .init(ring_buffer),
            .target = target,
        };
    }

    pub fn failure(self: *const Spool) bool {
        return self.failed.load(.acquire);
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Spool = @alignCast(@fieldParentPtr("interface", w));
        try self.put(w.buffered());
        w.end = 0;
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.put(bytes);
            consumed += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try self.put(last);
            consumed += last.len;
        }
        if (self.waker) |waker| waker.wake();
        return consumed;
    }

    fn flush(w: *Io.Writer) Io.Writer.Error!void {
        const self: *Spool = @alignCast(@fieldParentPtr("interface", w));
        if (w.end != 0) _ = try drain(w, &.{""}, 1);
        if (self.waker == null) try self.target.flush();
    }

    fn put(self: *Spool, bytes: []const u8) Io.Writer.Error!void {
        const waker = self.waker orelse return self.target.writeAll(bytes);
        var rest = bytes;
        while (rest.len != 0) {
            if (self.failure()) return error.WriteFailed;
            rest = rest[self.ring.pushManyShared(rest)..];
            if (rest.len == 0) break;
            self.stalls += 1;
            waker.wake();
            std.atomic.spinLoopHint();
        }
    }
};

/// Writes the rings of its spools out. Sleeps on an eventfd while they are
/// empty.
pub const SpoolThread = struct {
    spools: std.ArrayList(*Spool) = .empty,
    waker: Waker,
    stop_requested: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    /// Longest sleep, in case a wake-up is missed.
    const idle_timeout_ns = 100 * std.time.ns_per_ms;

    pub fn init() !SpoolThread {
        const result = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
        if (linux.errno(result) != .SUCCESS) return error.EventFdFailed;
        return .{ .waker = .{ .fd = @intCast(result) } };
    }

    /// Stops the thread if running.
    pub fn deinit(self: *SpoolThread, gpa: std.mem.Allocator) void {
        self.stop();
        _ = linux.close(self.waker.fd);
        self.spools.deinit(gpa);
    }

    /// Before `start`.
    pub fn add(self: *SpoolThread, gpa: std.mem.Allocator, spool: *Spool) !void {
        std.debug.assert(self.thread == null);
        try self.spools.append(gpa, spool);
    }

    /// Starts the thread; the spools go through their rings from now on.
    /// Producers flush their spools first: what they buffered is written by
    /// the thread.
    pub fn start(self: *SpoolThread) !void {
        for (self.spools.items) |spool| spool.waker = &self.waker;
        errdefer for (self.spools.items) |spool| {
            spool.waker = null;
        };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Stops the thread once the rings are written out; the spools write to
    /// their targets directly afterwards. Does nothing when not running.
    pub fn stop(self: *SpoolThread) void {
        const thread = self.thread orelse return;
        self.stop_requested.store(true, .release);
        const one: u64 = 1;
        _ = linux.write(self.waker.fd, std.mem.asBytes(&one), @sizeOf(u64));
        thread.join();
        self.thread = null;
        self.stop_requested.store(false, .monotonic);
        for (self.spools.items) |spool| spool.waker = null;
    }

    fn run(self: *SpoolThread) void {
        while (!self.stop_requested.load(.acquire)) {
            if (self.writeOut()) continue;
            self.sleep();
        }
        _ = self.writeOut();
    }

    /// Writes every spool's ring out, then flushes the targets written to.
    /// Returns whether anything was written.
    fn writeOut(self: *SpoolThread) bool {
        var wrote = false;
        for (self.spools.items) |spool| {
            var written = false;
            while (true) {
                const bytes = spool.ring.readableShared();
                if (bytes.len == 0) break;
                if (!spool.failure()) spool.target.writeAll(bytes) catch spool.failed.store(true, .release);
                spool.ring.releaseShared(bytes.len);
                written = true;
            }
            if (written and !spool.failure()) spool.target.flush() catch spool.failed.store(true, .release);
            wrote = wrote or written;
        }
        return wrote;
    }

    fn sleep(self: *SpoolThread) void {
        self.waker.announceSleep();
        defer self.waker.announceWake();
        // Bytes pushed before `sleeping` was seen would not wake the thread.
        for (self.spools.items) |spool| if (spool.ring.readableShared().len != 0) return;
        if (self.stop_requested.load(.acquire)) return;
        var poll_fds = [_]std.posix.pollfd{.{ .fd = self.waker.fd, .events = std.posix.POLL.IN, .revents = 0 }};
        var timeout: linux.timespec = .{ .sec = 0, .nsec = idle_timeout_ns };
        const ready = linux.ppoll(&poll_fds, poll_fds.len, &timeout, null);
        if (linux.errno(ready) == .SUCCESS and poll_fds[0].revents != 0) {
            var count: u64 = 0;
            _ = linux.read(self.waker.fd, std.mem.asBytes(&count), @sizeOf(u64));
        }
    }
};

const testing = std.testing;

test "output goes through the thread in order, directly without it" {
    var text: [1 << 16]u8 = undefined;
    var target: Io.Writer = .fixed(&text);
    var buffer: [16]u8 = undefined;
    var ring_buffer: [64]u8 = undefined;
    var spool: Spool = .init(&target, &buffer, &ring_buffer);
    try spool.interface.writeAll("direct ");
    try spool.interface.flush();
    try testing.expectEqualStrings("direct ", target.buffered());

    var thread: SpoolThread = try .init();
    defer thread.deinit(testing.allocator);
    try thread.add(testing.allocator, &spool);
    try thread.start();
    // More than the ring holds: the producer waits for the thread.
    for (0..1000) |i| try spool.interface.print("{d},", .{i});
    try spool.interface.flush();
    thread.stop();
    try spool.interface.writeAll(" end");
    try spool.interface.flush();

    var expected: Io.Writer.Allocating = .init(testing.allocator);
    defer expected.deinit();
    try expected.writer.writeAll("direct ");
    for (0..1000) |i| try expected.writer.print("{d},", .{i});
    try expected.writer.writeAll(" end");
    try testing.expectEqualStrings(expected.written(), target.buffered());
    try testing.expect(spool.stalls > 0);
}

test "a failing target fails the producer" {
    var text: [4]u8 = undefined;
    var target: Io.Writer = .fixed(&text);
    var buffer: [4]u8 = undefined;
    var ring_buffer: [8]u8 = undefined;
    var spool: Spool = .init(&target, &buffer, &ring_buffer);
    var thread: SpoolThread = try .init();
    defer thread.deinit(testing.allocator);
    try thread.add(testing.allocator, &spool);
    try thread.start();
    // The fixed target holds 4 bytes.
    var result: Io.Writer.Error!void = {};
    for (0..100) |_| {
        result = spool.interface.writeAll("0123456789");
        if (result) |_| {} else |_| break;
        spool.interface.flush() catch |err| {
            result = err;
            break;
        };
        std.Thread.yield() catch {};
    }
    try testing.expectError(error.WriteFailed, result);
    try testing.expect(spool.failure());
}
