//! Host I/O thread: owns the host CAN interfaces of the bridges, so that the
//! emulation thread never blocks on them.
//!
//! The emulation freezes on purpose until a frame it sends is due on the wall
//! clock, and host sockets were then not read: bursts overflowed the socket
//! buffer. The I/O thread keeps reading host frames (kernel receive
//! timestamps) into the RX rings of the bridges, and sends the frames of their
//! TX rings at their due wall time, independently of what the emulation thread
//! does. It also writes the lag warnings.
//!
//! The thread sleeps in `ppoll` on the host interfaces and a wake-up eventfd,
//! until the next frame is due (it keeps polling for a short while after
//! traffic); it busy-waits the last `spin_margin_ns`, as the
//! pacer does. Interfaces without a file descriptor are polled.
//!
//! @date: 09.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const linux = std.os.linux;
const bridge_mod = @import("bridge.zig");

const HostBridge = bridge_mod.HostBridge;

/// The last part of a wait before a due time is a busy-wait: sleeps wake up
/// late by up to tens of microseconds.
const spin_margin_ns = 20_000;
/// Longest sleep, which bounds the delay of lag warnings (the emulation thread
/// does not wake the thread for them).
const idle_timeout_ns = 10 * std.time.ns_per_ms;
/// After host traffic, the thread keeps polling for this long instead of
/// sleeping: the firmware answers within a few hundred microseconds, and
/// waking a sleeping thread takes tens of microseconds, which would delay the
/// answer past its due time.
const hot_period_ns = 500_000;
/// Period at which the host is read while the thread is hot.
const hot_poll_ns = 20_000;
/// Polling period for hosts without file descriptor.
const poll_period_ns = 50_000;

pub const HostIo = struct {
    io: Io,
    gpa: std.mem.Allocator,
    bridges: []const *HostBridge,
    waker: bridge_mod.Waker,
    /// Eventfd and host descriptors, for `ppoll`.
    poll_fds: []std.posix.pollfd,
    /// Some host has no file descriptor.
    polled_hosts: bool,
    /// Last time a frame was read or waiting to be sent.
    last_activity: Io.Timestamp = .zero,
    stop_requested: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn init(io: Io, gpa: std.mem.Allocator, bridges: []const *HostBridge) !HostIo {
        const result = linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC);
        if (linux.errno(result) != .SUCCESS) return error.EventFdFailed;
        const wake_fd: std.posix.fd_t = @intCast(result);
        errdefer _ = linux.close(wake_fd);
        const poll_fds = try gpa.alloc(std.posix.pollfd, bridges.len + 1);
        poll_fds[0] = .{ .fd = wake_fd, .events = std.posix.POLL.IN, .revents = 0 };
        var polled_hosts = false;
        var len: usize = 1;
        for (bridges) |bridge| {
            if (bridge.host.vtable.fd_handler(bridge.host.ctx)) |fd| {
                poll_fds[len] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
                len += 1;
            } else polled_hosts = true;
        }
        return .{
            .io = io,
            .gpa = gpa,
            .bridges = bridges,
            .waker = .{ .fd = wake_fd },
            .poll_fds = poll_fds[0..len],
            .polled_hosts = polled_hosts,
        };
    }

    /// Stops the thread if running.
    pub fn deinit(self: *HostIo) void {
        self.stop();
        _ = linux.close(self.waker.fd);
        self.gpa.free(self.poll_fds.ptr[0 .. self.bridges.len + 1]);
    }

    /// Starts the thread. `self` and the bridges must not move until `stop`.
    pub fn start(self: *HostIo) !void {
        for (self.bridges) |bridge| bridge.link.waker = &self.waker;
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Stops the thread, after it sent what the TX rings hold. Does nothing
    /// when not running.
    pub fn stop(self: *HostIo) void {
        const thread = self.thread orelse return;
        self.stop_requested.store(true, .release);
        self.wakeUp();
        thread.join();
        self.thread = null;
        for (self.bridges) |bridge| bridge.link.waker = null;
    }

    fn wakeUp(self: *HostIo) void {
        const one: u64 = 1;
        _ = linux.write(self.waker.fd, std.mem.asBytes(&one), @sizeOf(u64));
    }

    fn run(self: *HostIo) void {
        if (builtin.os.tag == .linux) _ = linux.prctl(@intFromEnum(linux.PR.SET_TIMERSLACK), 1, 0, 0, 0);
        while (!self.stop_requested.load(.acquire)) {
            const now: Io.Timestamp = .now(self.io, .awake);
            const next_due = self.service(now);
            self.wait(now, next_due);
        }
        const now: Io.Timestamp = .now(self.io, .awake);
        for (self.bridges) |bridge| {
            _ = bridge.readHost();
            bridge.flushTx(now);
            bridge.reportLags();
        }
    }

    /// One pass over the bridges: host frames read, due frames sent, lags
    /// reported. Returns the wall time the next frame is due at.
    pub fn service(self: *HostIo, now: Io.Timestamp) ?Io.Timestamp {
        var next_due: ?Io.Timestamp = null;
        for (self.bridges) |bridge| {
            if (bridge.sendDue(now)) |due| {
                if (next_due == null or due.nanoseconds < next_due.?.nanoseconds) next_due = due;
            }
            if (bridge.readHost() != 0 or bridge.link.tx.frontShared() != null) self.last_activity = now;
            bridge.reportLags();
        }
        return next_due;
    }

    /// Hot wait: no syscall (the host is read again every `hot_poll_ns`), so
    /// that the thread loads its core, and the SMT sibling of the emulation
    /// thread, as little as possible. Returns when a frame is waiting to be sent.
    fn spin(self: *HostIo, since: Io.Timestamp) void {
        var now = since;
        while (since.durationTo(now).nanoseconds < hot_poll_ns) : (now = .now(self.io, .awake)) {
            for (self.bridges) |bridge| if (bridge.link.tx.frontShared() != null) return;
            std.atomic.spinLoopHint();
        }
    }

    fn wait(self: *HostIo, now: Io.Timestamp, next_due: ?Io.Timestamp) void {
        if (self.last_activity.durationTo(now).nanoseconds < hot_period_ns) return self.spin(now);
        var timeout_ns: i64 = idle_timeout_ns;
        if (self.polled_hosts) timeout_ns = poll_period_ns;
        if (next_due) |due| {
            const until_ns = now.durationTo(due).nanoseconds - spin_margin_ns;
            if (until_ns <= 0) {
                // Busy-wait: sending right at the due time matters more than
                // reading host frames, which carry kernel timestamps.
                var spun: Io.Timestamp = now;
                while (spun.nanoseconds < due.nanoseconds) : (spun = .now(self.io, .awake)) std.atomic.spinLoopHint();
                return;
            }
            timeout_ns = @min(timeout_ns, @as(i64, @intCast(until_ns)));
        }
        self.waker.announceSleep();
        defer self.waker.announceWake();
        // A frame pushed before `sleeping` was seen would not wake the thread:
        // one pushed to an empty ring is the only one that changes the next
        // due time.
        if (next_due == null) for (self.bridges) |bridge| if (bridge.link.tx.frontShared() != null) return;
        var timeout: linux.timespec = .{ .sec = @divTrunc(timeout_ns, std.time.ns_per_s), .nsec = @rem(timeout_ns, std.time.ns_per_s) };
        const ready = linux.ppoll(self.poll_fds.ptr, self.poll_fds.len, &timeout, null);
        if (linux.errno(ready) == .SUCCESS and self.poll_fds[0].revents != 0) {
            var count: u64 = 0;
            _ = linux.read(self.waker.fd, std.mem.asBytes(&count), @sizeOf(u64));
        }
    }
};

const testing = std.testing;
const pacing = @import("../../pacing.zig");
const can = @import("bus.zig");
const Frame = can.Frame;

/// Host interface with a file descriptor: frames fed through `incoming`
/// (eventfd-like pipe), sends recorded with their wall time.
const ThreadHost = struct {
    io: Io,
    pipe: [2]std.posix.fd_t,
    sent: [64]Frame = undefined,
    sent_at: [64]Io.Timestamp = undefined,
    sent_len: std.atomic.Value(usize) = .init(0),

    fn init(io: Io) !ThreadHost {
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .NONBLOCK = true })) != .SUCCESS) return error.PipeFailed;
        return .{ .io = io, .pipe = fds };
    }

    fn deinit(self: *ThreadHost) void {
        _ = linux.close(self.pipe[0]);
        _ = linux.close(self.pipe[1]);
    }

    /// Frame becomes receivable, stamped (CLOCK_REALTIME ns).
    fn feed(self: *ThreadHost, id: u8) void {
        _ = linux.write(self.pipe[1], &.{id}, 1);
    }

    pub fn pollFd(self: *ThreadHost) ?std.posix.fd_t {
        return self.pipe[0];
    }

    pub fn receive(self: *ThreadHost) !?bridge_mod.Received {
        var byte: [1]u8 = undefined;
        if (linux.errno(linux.read(self.pipe[0], &byte, 1)) != .SUCCESS) return null;
        return .{ .frame = .classic(byte[0], false, &.{}), .timestamp = .now(self.io, .real) };
    }

    pub fn send(self: *ThreadHost, frame: *const Frame) !void {
        const len = self.sent_len.load(.monotonic);
        self.sent[len] = frame.*;
        self.sent_at[len] = .now(self.io, .awake);
        self.sent_len.store(len + 1, .release);
    }

    fn waitSent(self: *ThreadHost, count: usize) !void {
        for (0..2000) |_| {
            if (self.sent_len.load(.acquire) >= count) return;
            self.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        return error.Timeout;
    }
};

/// Bus with a timed bridge on `host` and a node sending `frames`.
const Rig = struct {
    bus: can.Bus,
    bridge: HostBridge,
    pacer: pacing.Pacer,

    fn init(self: *Rig, host: *ThreadHost, mode: pacing.Mode) !void {
        self.* = .{
            .bus = .init("MCANA", .{}),
            .bridge = .init(.of(ThreadHost, host)),
            .pacer = .start(host.io, 0),
        };
        self.bridge.timing = .{ .pacer = &self.pacer, .mode = mode };
        try self.bridge.attach(testing.allocator, &self.bus);
    }

    fn deinit(self: *Rig) void {
        self.bridge.deinit();
        self.bus.deinit(testing.allocator);
    }
};

/// Acknowledges everything.
const SinkNode = struct {
    received: usize = 0,
    last_ps: u64 = 0,

    pub fn nextTx(_: *SinkNode) ?can.TxRequest {
        return null;
    }

    pub fn onTxDone(_: *SinkNode, _: can.Time, _: *const Frame, _: bool) void {}

    pub fn onRx(self: *SinkNode, now: can.Time, _: *const Frame) void {
        self.received += 1;
        self.last_ps = now.ps;
    }
};

test "host frames arriving during a freeze are read and delivered at their due time" {
    const io = testing.io;
    var host: ThreadHost = try .init(io);
    defer host.deinit();
    var rig: Rig = undefined;
    try rig.init(&host, .accurate);
    defer rig.deinit();
    var sink: SinkNode = .{};
    _ = try rig.bus.attach(testing.allocator, .of(SinkNode, &sink));
    var bridges = [_]*HostBridge{&rig.bridge};
    var host_io: HostIo = try .init(io, testing.allocator, &bridges);
    defer host_io.deinit();
    try host_io.start();
    defer host_io.stop();

    // Emulation frozen for 30 ms while the host sends a burst.
    const burst = 200;
    for (0..burst) |i| host.feed(@intCast(i));
    const freeze_end_ps = rig.pacer.clock.virtualAt(.now(io, .awake)) + 30_000_000_000;
    _ = try rig.pacer.waitForPs(freeze_end_ps);
    try rig.bridge.drainRx();
    try testing.expectEqual(burst, rig.bridge.rx_stage.items.len);
    try testing.expectEqual(0, rig.bridge.link.rx.overflows());

    // Taken at the poll: all stamped before the freeze ended.
    try testing.expectEqual(burst, try rig.bridge.poll(.{ .cycle = 0, .ps = freeze_end_ps }));
    try testing.expectEqual(burst, sink.received);
}

test "bursts are drained by the idle hook during a wait, beyond the ring capacity" {
    const io = testing.io;
    var host: ThreadHost = try .init(io);
    defer host.deinit();
    var rig: Rig = undefined;
    try rig.init(&host, .lazy);
    defer rig.deinit();
    var bridges = [_]*HostBridge{&rig.bridge};
    var host_io: HostIo = try .init(io, testing.allocator, &bridges);
    defer host_io.deinit();
    try host_io.start();
    defer host_io.stop();
    const Drain = struct {
        bridge: *HostBridge,

        pub fn onIdle(self: *@This()) void {
            self.bridge.drainRx() catch {};
        }
    };
    var drain: Drain = .{ .bridge = &rig.bridge };
    rig.pacer.idle_hook = .of(Drain, &drain);

    const total = bridge_mod.ring_capacity * 2;
    const feeder = try std.Thread.spawn(.{}, struct {
        fn run(h: *ThreadHost) void {
            // The pipe holds 64 KiB: pace the feeding.
            for (0..total) |i| {
                h.feed(@truncate(i));
                if (i % 256 == 255) h.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
        }
    }.run, .{&host});
    defer feeder.join();
    _ = try rig.pacer.waitForPs(rig.pacer.clock.virtualAt(.now(io, .awake)) + 100_000_000_000);
    try rig.bridge.drainRx();
    try testing.expectEqual(total, rig.bridge.rx_stage.items.len);
    try testing.expectEqual(0, rig.bridge.link.rx.overflows());
}

test "ring overflow drops host frames and counts them" {
    const io = testing.io;
    var host: ThreadHost = try .init(io);
    defer host.deinit();
    var rig: Rig = undefined;
    try rig.init(&host, .accurate);
    defer rig.deinit();
    for (0..bridge_mod.ring_capacity + 5) |i| _ = rig.bridge.link.rx.pushShared(.{ .frame = .classic(@truncate(i), false, &.{}) });
    try testing.expectEqual(5, rig.bridge.statsSnapshot().rx_overflow);
}

test "frames of the virtual bus are sent at their due wall time, by the I/O thread" {
    const io = testing.io;
    var host: ThreadHost = try .init(io);
    defer host.deinit();
    var rig: Rig = undefined;
    try rig.init(&host, .accurate);
    defer rig.deinit();
    var bridges = [_]*HostBridge{&rig.bridge};
    var host_io: HostIo = try .init(io, testing.allocator, &bridges);
    defer host_io.deinit();
    try host_io.start();
    defer host_io.stop();

    // Due in 3 ms: the emulation thread freezes, the I/O thread sends.
    const end_ps = rig.pacer.clock.virtualAt(.now(io, .awake)) + 3_000_000_000;
    const due = rig.pacer.clock.wallAt(end_ps);
    rig.bridge.onRx(.{ .cycle = 0, .ps = end_ps }, &.classic(0x55, false, &.{1}));
    try host.waitSent(1);
    try testing.expect(host.sent_at[0].nanoseconds >= due.nanoseconds);
    try testing.expectEqual(0x55, host.sent[0].id);
    host_io.stop();
    try testing.expectEqual(1, rig.bridge.stats.to_host);
    try testing.expectEqual(0, rig.bridge.stats.late_tx);
}

test "frames past due are sent at once and counted late; lags reach the handler on the I/O thread" {
    const io = testing.io;
    const Lags = struct {
        count: std.atomic.Value(u32) = .init(0),
        thread: std.atomic.Value(std.Thread.Id) = .init(0),

        pub fn onLag(self: *@This(), _: pacing.Lag) void {
            self.thread.store(std.Thread.getCurrentId(), .monotonic);
            _ = self.count.fetchAdd(1, .monotonic);
        }
    };
    var lags: Lags = .{};
    var host: ThreadHost = try .init(io);
    defer host.deinit();
    var rig: Rig = undefined;
    try rig.init(&host, .accurate);
    defer rig.deinit();
    rig.bridge.timing.?.on_lag = .of(Lags, &lags);
    var bridges = [_]*HostBridge{&rig.bridge};
    var host_io: HostIo = try .init(io, testing.allocator, &bridges);
    defer host_io.deinit();
    try host_io.start();
    defer host_io.stop();

    // Emulated time 0 was 2 ms ago on the wall clock.
    io.sleep(.fromMilliseconds(2), .awake) catch {};
    rig.bridge.onRx(.{ .cycle = 0, .ps = 0 }, &.classic(0x56, false, &.{}));
    try host.waitSent(1);
    host_io.stop();
    try testing.expectEqual(1, rig.bridge.stats.late_tx);
    try testing.expectEqual(1, lags.count.load(.monotonic));
    try testing.expect(lags.thread.load(.monotonic) != std.Thread.getCurrentId());
}
