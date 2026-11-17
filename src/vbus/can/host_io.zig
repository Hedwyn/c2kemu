//! Host I/O thread: owns the host CAN interfaces of the bridges, so that the
//! emulation thread never blocks on them.
//!
//! The emulation freezes on purpose until a frame it sends is due on the wall
//! clock, and host sockets were then not read: bursts overflowed the socket
//! buffer. The I/O thread keeps reading host frames (kernel receive
//! timestamps) into the RX rings of the bridges, and sends the frames of their
//! TX rings at their due wall time, independently of what the emulation thread
//! does. It also writes the lag warnings. In `accurate` mode, it reads the host
//! at the end of each pacer wait (`pacing.ReadBarrier`), so that the frames
//! received before it are taken in the slice that follows.
//!
//! The thread sleeps on the host interfaces' handles and a wake-up event,
//! until the next frame is due (it keeps polling for a short while after
//! traffic); it busy-waits the last `spin_margin_ns`, as the pacer does.
//! Interfaces without a handle are polled. In `accurate` mode it
//! never sleeps, and takes a core: a frame can be pushed microseconds before
//! its due time, less than a wake-up takes.
//!
//! @date: 09.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const linux = std.os.linux;
const bridge_mod = @import("bridge.zig");
const affinity = @import("../../affinity.zig");
const util = @import("../../util/root.zig");
const platform = util.platform;
const Waker = util.Waker;
const pacing = @import("../../pacing.zig");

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
/// A read requested by the pacer at most this long before a frame is due is
/// made right after sending the frame (the pacer waits that much longer).
const merge_window_ns = 20_000;
/// Polling period for hosts without file descriptor.
const poll_period_ns = 50_000;

pub const HostIo = struct {
    io: Io,
    gpa: std.mem.Allocator,
    bridges: []const *HostBridge,
    waker: Waker,
    /// Wake-up event and host handles, waited on together.
    wait_handles: []platform.Handle,
    /// Some host has no handle.
    polled_hosts: bool,
    /// Last time a frame was read or waiting to be sent.
    last_activity: Io.Timestamp = .zero,
    stop_requested: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    /// CPUs the thread runs on, null: any. Set before `start`.
    cpus: ?affinity.CpuSet = null,
    /// Reads the host at the wall times the pacer requests. Set before
    /// `start`.
    barrier: ?*pacing.ReadBarrier = null,
    /// Last read request of the pacer `service` planned for.
    planned_request_ns: i64 = 0,

    pub fn init(io: Io, gpa: std.mem.Allocator, bridges: []const *HostBridge) !HostIo {
        if (bridges.len + 1 > platform.max_handles) return error.TooManyBridges;
        var waker: Waker = try .init();
        errdefer waker.deinit();
        const wait_handles = try gpa.alloc(platform.Handle, bridges.len + 1);
        wait_handles[0] = waker.event.handle;
        var polled_hosts = false;
        var len: usize = 1;
        for (bridges) |bridge| {
            if (bridge.host.vtable.handle_handler(bridge.host.ctx)) |handle| {
                wait_handles[len] = handle;
                len += 1;
            } else polled_hosts = true;
        }
        return .{
            .io = io,
            .gpa = gpa,
            .bridges = bridges,
            .waker = waker,
            .wait_handles = wait_handles[0..len],
            .polled_hosts = polled_hosts,
        };
    }

    /// Stops the thread if running.
    pub fn deinit(self: *HostIo) void {
        self.stop();
        self.waker.deinit();
        self.gpa.free(self.wait_handles.ptr[0 .. self.bridges.len + 1]);
    }

    /// Starts the thread. `self` and the bridges must not move until `stop`.
    pub fn start(self: *HostIo) !void {
        for (self.bridges) |bridge| bridge.link.waker = &self.waker;
        if (self.barrier) |barrier| barrier.waker = &self.waker;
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
        if (self.barrier) |barrier| barrier.waker = null;
    }

    fn wakeUp(self: *HostIo) void {
        self.waker.wakeAlways();
    }

    fn run(self: *HostIo) void {
        if (builtin.os.tag == .linux) _ = linux.prctl(@intFromEnum(linux.PR.SET_TIMERSLACK), 1, 0, 0, 0);
        // Best effort: the thread runs anywhere otherwise.
        if (self.cpus) |*cpus| affinity.pinCurrentThread(cpus) catch {};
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

    /// One pass over the bridges: due frames sent, host frames read, lags
    /// reported. Returns the wall time the next frame is due at, or the pacer
    /// wants the host read at.
    pub fn service(self: *HostIo, now: Io.Timestamp) ?Io.Timestamp {
        var next_tx: ?Io.Timestamp = null;
        for (self.bridges) |bridge| {
            if (bridge.sendDue(now)) |due| next_tx = earliest(next_tx, due);
            if (bridge.readHost() != 0 or bridge.link.tx.frontShared() != null) self.last_activity = now;
            bridge.reportLags();
        }
        const barrier = self.barrier orelse return next_tx;
        barrier.publish(@intCast(now.nanoseconds));
        const requested_ns = barrier.pending() orelse return next_tx;
        self.planned_request_ns = requested_ns;
        // A read requested shortly before a send is made right after the
        // send: reading first would delay it by the read's syscalls.
        if (next_tx) |tx| if (tx.nanoseconds >= requested_ns and tx.nanoseconds - requested_ns <= merge_window_ns) return tx;
        return earliest(next_tx, .fromNanoseconds(requested_ns));
    }

    fn earliest(a: ?Io.Timestamp, b: Io.Timestamp) Io.Timestamp {
        const first = a orelse return b;
        return if (b.nanoseconds < first.nanoseconds) b else first;
    }

    /// Whether the pacer requested a read `service` has not planned for.
    fn newRequest(self: *HostIo) bool {
        const barrier = self.barrier orelse return false;
        const requested_ns = barrier.pending() orelse return false;
        return requested_ns != self.planned_request_ns;
    }

    /// Hot wait: no syscall (the host is read again every `hot_poll_ns`), so
    /// that the thread loads its core, and the SMT sibling of the emulation
    /// thread, as little as possible. Returns early when `next_due` comes
    /// within the spin margin, a frame is pushed (none was waiting), or the
    /// pacer requests a read.
    fn spin(self: *HostIo, since: Io.Timestamp, next_due: ?Io.Timestamp) void {
        var now = since;
        while (since.durationTo(now).nanoseconds < hot_poll_ns) : (now = .now(self.io, .awake)) {
            if (next_due) |due| {
                if (now.durationTo(due).nanoseconds <= spin_margin_ns) return;
            } else for (self.bridges) |bridge| if (bridge.link.tx.frontShared() != null) return;
            if (self.newRequest()) return;
            std.atomic.spinLoopHint();
        }
    }

    fn wait(self: *HostIo, now: Io.Timestamp, next_due: ?Io.Timestamp) void {
        var timeout_ns: i64 = idle_timeout_ns;
        if (self.polled_hosts) timeout_ns = poll_period_ns;
        if (next_due) |due| {
            const until_ns = now.durationTo(due).nanoseconds - spin_margin_ns;
            if (until_ns <= 0) {
                // Busy-wait: sending (or reading for the pacer) right at the
                // due time matters more than reading host frames as they
                // arrive, which carry kernel timestamps.
                var spun: Io.Timestamp = now;
                while (spun.nanoseconds < due.nanoseconds) : (spun = .now(self.io, .awake)) std.atomic.spinLoopHint();
                return;
            }
            timeout_ns = @min(timeout_ns, @as(i64, @intCast(until_ns)));
        }
        // `accurate` (read barrier): frames are pushed between 0 and one slice
        // before their due time, often closer than a wake-up from the wait
        // (5-15 us), which made 4-6 % of them late.
        if (self.barrier != null or self.last_activity.durationTo(now).nanoseconds < hot_period_ns) return self.spin(now, next_due);
        self.waker.announceSleep();
        defer self.waker.announceWake();
        // A frame pushed before `sleeping` was seen would not wake the thread:
        // one pushed to an empty ring is the only one that changes the next
        // due time.
        if (next_due == null) for (self.bridges) |bridge| if (bridge.link.tx.frontShared() != null) return;
        // Same for a read requested by the pacer.
        if (self.newRequest()) return;
        const ready = platform.waitAny(self.wait_handles, @intCast(timeout_ns));
        if (ready & 1 != 0) self.waker.event.consume();
    }
};

const testing = std.testing;
const can = @import("bus.zig");
const Frame = can.Frame;

/// Host interface with a wait handle: frames fed through `feed` (a queue and
/// an event), sends recorded with their wall time.
const ThreadHost = struct {
    io: Io,
    /// Ready while `queue` holds frames.
    event: platform.Event,
    queue: [4096]u8 = undefined,
    queue_head: std.atomic.Value(usize) = .init(0),
    queue_tail: std.atomic.Value(usize) = .init(0),
    sent: [64]Frame = undefined,
    sent_at: [64]Io.Timestamp = undefined,
    sent_len: std.atomic.Value(usize) = .init(0),

    fn init(io: Io) !ThreadHost {
        return .{ .io = io, .event = try .init() };
    }

    fn deinit(self: *ThreadHost) void {
        self.event.deinit();
    }

    /// Frame becomes receivable, stamped (CLOCK_REALTIME ns).
    fn feed(self: *ThreadHost, id: u8) void {
        const tail = self.queue_tail.load(.monotonic);
        // Full: wait for the reader.
        while (tail - self.queue_head.load(.acquire) == self.queue.len) std.Thread.yield() catch {};
        self.queue[tail % self.queue.len] = id;
        self.queue_tail.store(tail + 1, .release);
        self.event.signal();
    }

    pub fn waitHandle(self: *ThreadHost) ?platform.Handle {
        return self.event.handle;
    }

    pub fn receive(self: *ThreadHost) !?bridge_mod.Received {
        const head = self.queue_head.load(.monotonic);
        if (head == self.queue_tail.load(.acquire)) {
            // Empty: not ready any more. A frame fed meanwhile signals again
            // if the reset came after its signal.
            self.event.consume();
            if (head == self.queue_tail.load(.acquire)) return null;
            self.event.signal();
        }
        const id = self.queue[head % self.queue.len];
        self.queue_head.store(head + 1, .release);
        // Windows resets the event when a wait returns: stay ready while
        // frames remain.
        if (head + 1 != self.queue_tail.load(.acquire)) self.event.signal();
        return .{ .frame = .classic(id, false, &.{}), .timestamp = .now(self.io, .real) };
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
            // Pace the feeding.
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
