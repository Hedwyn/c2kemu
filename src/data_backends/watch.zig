//! Live sample stream for front ends: the signals a client subscribed to, as
//! binary batches over a local socket, while the run goes on. A DAP session
//! (`c2k/watch/*` requests) chooses the signals and the speed; this stream
//! carries the data, which JSON requests would be too slow for.
//!
//! The hub is a trace bus subscriber whose selection starts empty and is
//! changed between run slices (`Bus.select`): nothing is published to it, and
//! nothing happens per instruction, until a client subscribes.
//!
//! Threads: the emulation thread encodes the bus ring into batches (`flush`,
//! once per run slice) and queues them; a sender thread accepts one client at
//! a time and writes the queue to it. A full queue drops the batch and counts
//! it: a slow client never blocks the run, it sees gaps (`seq`) and the
//! dropped counter. The DAP thread only changes the requested selection and
//! reads the figures, both under a mutex.
//!
//! Stream: little-endian frames `len: u32` (bytes after this field),
//! `type: u8`, payload.
//! * `hello` (0, first frame): `version: u16`, `signal_count: u16`. Signal ids
//!   are indices of the list `c2k/watch/sources` returns.
//! * `samples` (1): `seq: u32` (counts batches, dropped ones included),
//!   `dropped: u64` (samples lost so far), `end_ps: u64` (the time reached
//!   when the batch was cut), `count: u32`, then `count` records
//!   `signal: u16`, `value: u64`, `time_ps: u64`. Batches without records
//!   keep time moving while nothing changes.
//!
//! Times are those of the VCD export: emulated picoseconds, never going back
//! (an event stamped before the previous one is reported at the previous
//! one's time).
//!
//! @date: 30.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const trace = @import("../trace.zig");
const util = @import("../util/root.zig");
const transport = @import("../lockstep/transport.zig");

pub const Endpoint = transport.Endpoint;

pub const version: u16 = 1;

pub const FrameType = enum(u8) { hello = 0, samples = 1 };

/// Bytes of a `samples` frame before its records, length field included.
pub const samples_header_len = 4 + 1 + 4 + 8 + 8 + 4;
pub const record_len = 2 + 8 + 8;

const batch_bytes = 16 << 10;
const records_per_batch = (batch_bytes - samples_header_len) / record_len;
/// Batches in flight to the client: a few seconds of a busy stream.
const queue_len = 128;
const ring_events = 8192;
/// Wall-clock time after which an idle stream gets an empty batch.
const heartbeat_ns = 50 * std.time.ns_per_ms;
const figures_window_ns = 250 * std.time.ns_per_ms;

/// One encoded `samples` frame.
const Batch = struct {
    len: u32 = 0,
    bytes: [batch_bytes]u8 = undefined,
};

/// Run figures, refreshed once per run slice.
pub const Figures = struct {
    emulated_ps: u64 = 0,
    cycles: u64 = 0,
    sysclk_hz: u64 = 0,
    /// Wall time per emulated time over the last window (above 1: slower than
    /// real time), 0 until measured.
    wall_ratio: f64 = 0,
    /// Paced runs: how far the emulation is behind the wall clock, ps.
    lag_ps: u64 = 0,
    /// Samples lost between the bus and the client.
    dropped: u64 = 0,
    subscribed: u32 = 0,
    connected: bool = false,
};

pub const Hub = struct {
    gpa: std.mem.Allocator,
    io: Io,
    bus: *trace.Bus,
    /// Subscriber index on `bus`.
    entry: usize,
    signals: []const trace.Signal,
    /// Whether the run follows the wall clock (`lag_ps` is meaningful).
    paced: bool,
    /// Something else sets the speed: the wall clock (`paced`) or a master.
    speed_fixed: bool,
    ring: trace.Ring,
    events: []trace.Event,

    // Emulation thread.
    batch: *Batch,
    record_count: u32 = 0,
    seq: u32 = 0,
    last_ps: u64 = 0,
    samples_dropped: u64 = 0,
    last_commit: Io.Timestamp,
    selected_count: u32 = 0,
    window_start: Io.Timestamp,
    window_ps: u64 = 0,
    run_start: Io.Timestamp,
    wall_ratio: f64 = 0,
    throttle_anchor: ?struct { wall: Io.Timestamp, ps: u64 } = null,

    // Two threads.
    queue: util.Ring(Batch),
    queue_slots: []Batch,
    waker: util.Waker,
    connected: std.atomic.Value(bool) = .init(false),
    stop_requested: std.atomic.Value(bool) = .init(false),
    /// Emulated time per wall-clock time, as `f64` bits: 0 is as fast as
    /// possible.
    speed: std.atomic.Value(u64) = .init(0),
    speed_changed: std.atomic.Value(bool) = .init(false),

    /// Guards the fields below.
    mutex: Io.Mutex = .init,
    /// Signals the client asked for.
    requested: std.DynamicBitSetUnmanaged = .{},
    requested_changed: bool = false,
    figures: Figures = .{},
    listener: ?transport.Listener = null,
    endpoint: ?Endpoint = null,
    thread: ?std.Thread = null,
    stream: ?Io.net.Stream = null,

    /// Registers the hub on `bus`, which must not have begun yet. The hub must
    /// not move afterwards.
    pub fn init(self: *Hub, gpa: std.mem.Allocator, io: Io, bus: *trace.Bus, paced: bool, speed_fixed: bool) !void {
        const events = try gpa.alloc(trace.Event, ring_events);
        errdefer gpa.free(events);
        const batch = try gpa.create(Batch);
        errdefer gpa.destroy(batch);
        const slots = try gpa.alloc(Batch, queue_len);
        errdefer gpa.free(slots);
        var waker: util.Waker = try .init();
        errdefer waker.deinit();
        const now = Io.Clock.awake.now(io);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .bus = bus,
            .entry = undefined,
            .signals = undefined,
            .paced = paced,
            .speed_fixed = speed_fixed,
            .ring = .init(events),
            .events = events,
            .batch = batch,
            .last_commit = now,
            .window_start = now,
            .run_start = now,
            .queue = .init(slots),
            .queue_slots = slots,
            .waker = waker,
        };
        self.entry = try bus.subscribeAt(gpa, .{
            .ring = &self.ring,
            // Nothing until a client asks.
            .patterns = &.{},
            .drain_handler = .{ .ctx = self, .func = drainFn },
        });
    }

    /// Stops the sender thread and frees everything.
    pub fn deinit(self: *Hub) void {
        self.close();
        self.requested.deinit(self.gpa);
        self.waker.deinit();
        self.gpa.free(self.queue_slots);
        self.gpa.destroy(self.batch);
        self.gpa.free(self.events);
    }

    /// Called once the bus has begun: the signal list is complete.
    pub fn begin(self: *Hub) !void {
        self.signals = self.bus.signals.items;
        self.requested = try .initEmpty(self.gpa, self.signals.len);
    }

    // DAP thread.

    /// Starts listening on `endpoint` (TCP port 0 for a free one) and
    /// returns where. Opening twice returns the first endpoint.
    pub fn open(self: *Hub, endpoint: Endpoint) !Endpoint {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.endpoint) |open_endpoint| return open_endpoint;
        var listener: transport.Listener = try .open(self.io, endpoint);
        errdefer listener.close(self.io);
        self.listener = listener;
        const bound: Endpoint = switch (endpoint) {
            .tcp => .{ .tcp = listener.port() },
            .unix => endpoint,
        };
        self.endpoint = bound;
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return bound;
    }

    /// Adds the signals matching `patterns` to the subscription; returns how
    /// many matched. Applied before the next run slice.
    pub fn subscribe(self: *Hub, patterns: []const []const u8) usize {
        return self.change(patterns, true);
    }

    pub fn unsubscribe(self: *Hub, patterns: []const []const u8) usize {
        return self.change(patterns, false);
    }

    fn change(self: *Hub, patterns: []const []const u8, add: bool) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var matched: usize = 0;
        for (self.signals, 0..) |signal, id| {
            for (patterns) |pattern| {
                if (!trace.matches(pattern, signal)) continue;
                self.requested.setValue(id, add);
                matched += 1;
                break;
            }
        }
        self.requested_changed = true;
        return matched;
    }

    /// Runs `factor` times faster than real time (1: real time), 0 as fast as
    /// possible. Refused when the run mode sets the speed.
    pub fn setSpeed(self: *Hub, factor: f64) error{SpeedFixed}!void {
        if (self.speed_fixed) return error.SpeedFixed;
        self.speed.store(@bitCast(factor), .release);
        self.speed_changed.store(true, .release);
    }

    pub fn speedNow(self: *const Hub) f64 {
        return @bitCast(self.speed.load(.acquire));
    }

    pub fn figuresNow(self: *Hub) Figures {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var figures = self.figures;
        figures.connected = self.connected.load(.acquire);
        return figures;
    }

    // Emulation thread.

    /// Applies a changed subscription, encodes what the bus delivered and
    /// queues it, once per run slice. `now_ps` is the time reached.
    pub fn flush(self: *Hub, now_ps: u64, cycles: u64, sysclk_hz: u64) void {
        self.applyRequest();
        const wall = Io.Clock.awake.now(self.io);
        if (self.selected_count != 0) {
            self.encode();
            const idle = self.last_commit.durationTo(wall).nanoseconds;
            if (self.record_count != 0 or (self.connected.load(.acquire) and idle >= heartbeat_ns)) {
                self.commit(@max(now_ps, self.last_ps));
                self.last_commit = wall;
            }
        }
        self.updateFigures(wall, now_ps, cycles, sysclk_hz);
        self.throttle(wall, now_ps);
    }

    /// The wall time spent stopped by a debugger is not caught up.
    pub fn reanchor(self: *Hub) void {
        self.throttle_anchor = null;
    }

    /// Waits so that the run goes at the requested speed.
    fn throttle(self: *Hub, wall: Io.Timestamp, now_ps: u64) void {
        if (self.speed_changed.swap(false, .acq_rel)) self.throttle_anchor = null;
        const factor = self.speedNow();
        if (factor <= 0) return;
        const anchor = self.throttle_anchor orelse {
            self.throttle_anchor = .{ .wall = wall, .ps = now_ps };
            return;
        };
        const due_ns: i96 = @intFromFloat(@as(f64, @floatFromInt(now_ps - anchor.ps)) / 1000.0 / factor);
        const wait_ns = due_ns - anchor.wall.durationTo(wall).nanoseconds;
        if (wait_ns <= 0) return;
        // Short waits: a new speed or a debugger command is not kept waiting.
        const wait: Io.Duration = .fromNanoseconds(@intCast(@min(wait_ns, 100 * std.time.ns_per_ms)));
        self.io.sleep(wait, .awake) catch {};
    }

    fn applyRequest(self: *Hub) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.requested_changed) return;
        self.requested_changed = false;
        var ids: std.ArrayList(trace.SignalId) = .empty;
        defer ids.deinit(self.gpa);
        var it = self.requested.iterator(.{});
        while (it.next()) |id| ids.append(self.gpa, @intCast(id)) catch return;
        // What was delivered under the old selection goes out first.
        self.encode();
        self.bus.select(self.entry, ids.items);
        self.selected_count = @intCast(ids.items.len);
    }

    fn updateFigures(self: *Hub, wall: Io.Timestamp, now_ps: u64, cycles: u64, sysclk_hz: u64) void {
        const window_ns = self.window_start.durationTo(wall).nanoseconds;
        if (window_ns >= figures_window_ns) {
            const emulated_ps = now_ps -| self.window_ps;
            if (emulated_ps != 0) self.wall_ratio = @as(f64, @floatFromInt(window_ns)) * 1000.0 / @as(f64, @floatFromInt(emulated_ps));
            self.window_start = wall;
            self.window_ps = now_ps;
        }
        const wall_ps: u64 = @intCast(@max(0, self.run_start.durationTo(wall).nanoseconds) * 1000);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.figures = .{
            .emulated_ps = now_ps,
            .cycles = cycles,
            .sysclk_hz = sysclk_hz,
            .wall_ratio = self.wall_ratio,
            .lag_ps = if (self.paced) wall_ps -| now_ps else 0,
            .dropped = self.ring.dropped + self.samples_dropped,
            .subscribed = self.selected_count,
        };
    }

    fn drainFn(ctx: *anyopaque, _: *trace.Ring) anyerror!void {
        const self: *Hub = @ptrCast(@alignCast(ctx));
        self.encode();
    }

    /// Moves the bus ring's events into the current batch, cutting it when full.
    fn encode(self: *Hub) void {
        while (true) {
            const events = self.ring.readable();
            if (events.len == 0) return;
            for (events) |event| {
                if (self.record_count == records_per_batch) self.commit(self.last_ps);
                const at = samples_header_len + self.record_count * record_len;
                const record = self.batch.bytes[at..][0..record_len];
                std.mem.writeInt(u16, record[0..2], event.signal, .little);
                std.mem.writeInt(u64, record[2..10], event.value, .little);
                std.mem.writeInt(u64, record[10..18], event.time_ps, .little);
                self.record_count += 1;
            }
            self.ring.release(events.len);
        }
    }

    /// Puts the records of the batch in time order and keeps time from going
    /// back across batches, as in the VCD export. Plugins report what they
    /// observed after the slice's device events, with earlier stamps: the
    /// sort is stable, so events of one time keep their order. Returns the
    /// time of the last record, or the last one before when empty.
    fn orderRecords(self: *Hub) u64 {
        const records = self.batch.bytes[samples_header_len..][0 .. self.record_count * record_len];
        var i: usize = 1;
        while (i < self.record_count) : (i += 1) {
            var held: [record_len]u8 = records[i * record_len ..][0..record_len].*;
            const held_ps = std.mem.readInt(u64, held[10..18], .little);
            var j = i;
            while (j > 0 and std.mem.readInt(u64, records[(j - 1) * record_len ..][10..18], .little) > held_ps) : (j -= 1) {
                @memcpy(records[j * record_len ..][0..record_len], records[(j - 1) * record_len ..][0..record_len]);
            }
            @memcpy(records[j * record_len ..][0..record_len], &held);
        }
        var at: usize = 0;
        while (at < records.len) : (at += record_len) {
            const ps = @max(self.last_ps, std.mem.readInt(u64, records[at..][10..18], .little));
            std.mem.writeInt(u64, records[at..][10..18], ps, .little);
            self.last_ps = ps;
        }
        return self.last_ps;
    }

    /// Queues the current batch, dropping it when the client is behind.
    fn commit(self: *Hub, end_ps_hint: u64) void {
        const count = self.record_count;
        const end_ps = @max(end_ps_hint, self.orderRecords());
        const total_len: u32 = samples_header_len + count * record_len;
        const bytes = &self.batch.bytes;
        std.mem.writeInt(u32, bytes[0..4], total_len - 4, .little);
        bytes[4] = @intFromEnum(FrameType.samples);
        std.mem.writeInt(u32, bytes[5..9], self.seq, .little);
        std.mem.writeInt(u64, bytes[9..17], self.ring.dropped + self.samples_dropped, .little);
        std.mem.writeInt(u64, bytes[17..25], end_ps, .little);
        std.mem.writeInt(u32, bytes[25..29], count, .little);
        self.batch.len = total_len;
        self.seq +%= 1;
        self.record_count = 0;
        // Nobody to send to yet: the batch is kept only as long as the queue
        // holds, a late client sees the gap.
        if (self.queue.pushShared(self.batch.*)) {
            self.waker.wake();
        } else {
            self.samples_dropped += count;
        }
    }

    // Sender thread.

    fn run(self: *Hub) void {
        while (!self.stop_requested.load(.acquire)) {
            const stream = self.listener.?.accept(self.io) catch return;
            if (self.stop_requested.load(.acquire)) {
                stream.close(self.io);
                return;
            }
            self.mutex.lockUncancelable(self.io);
            self.stream = stream;
            self.mutex.unlock(self.io);
            self.serveClient(stream);
            self.mutex.lockUncancelable(self.io);
            self.stream = null;
            self.mutex.unlock(self.io);
            self.connected.store(false, .release);
            stream.close(self.io);
        }
    }

    fn serveClient(self: *Hub, stream: Io.net.Stream) void {
        var buffer: [4096]u8 = undefined;
        var writer = stream.writer(self.io, &buffer);
        const w = &writer.interface;
        var hello: [4 + 1 + 2 + 2]u8 = undefined;
        std.mem.writeInt(u32, hello[0..4], hello.len - 4, .little);
        hello[4] = @intFromEnum(FrameType.hello);
        std.mem.writeInt(u16, hello[5..7], version, .little);
        std.mem.writeInt(u16, hello[7..9], @intCast(self.signals.len), .little);
        w.writeAll(&hello) catch return;
        w.flush() catch return;
        self.connected.store(true, .release);
        while (!self.stop_requested.load(.acquire)) {
            const batches = self.queue.readableShared();
            if (batches.len == 0) {
                self.waker.announceSleep();
                defer self.waker.announceWake();
                if (self.queue.readableShared().len != 0) continue;
                if (self.stop_requested.load(.acquire)) return;
                _ = self.waker.event.wait(100 * std.time.ns_per_ms);
                continue;
            }
            for (batches) |*batch| {
                w.writeAll(batch.bytes[0..batch.len]) catch return;
            }
            w.flush() catch return;
            self.queue.releaseShared(batches.len);
        }
    }

    /// Stops the sender thread and closes the sockets.
    pub fn close(self: *Hub) void {
        self.mutex.lockUncancelable(self.io);
        const thread = self.thread;
        self.thread = null;
        const endpoint = self.endpoint;
        self.mutex.unlock(self.io);
        const joined = thread orelse return;
        self.stop_requested.store(true, .release);
        self.waker.wakeAlways();
        // A client that does not read blocks the thread in a write.
        self.mutex.lockUncancelable(self.io);
        if (self.stream) |stream| stream.shutdown(self.io, .both) catch {};
        self.mutex.unlock(self.io);
        // Unblocks `accept`.
        if (!self.connected.load(.acquire)) {
            if (transport.connect(self.io, endpoint.?)) |poke| poke.close(self.io) else |_| {}
        }
        joined.join();
        if (self.listener) |*listener| listener.close(self.io);
        self.listener = null;
        self.endpoint = null;
    }
};

test "records are cut into batches with sequence numbers and drop counts" {
    const t = std.testing;
    var time_base: @import("../timebase.zig").TimeBase = .init(&zero_cycles, 1_000_000);
    var bus: trace.Bus = .init(&time_base);
    defer bus.deinit(t.allocator);
    const id = try bus.register(t.allocator, .{ .scope = "gpio", .name = "GPIO1" });
    var hub: Hub = undefined;
    try hub.init(t.allocator, t.io, &bus, false, false);
    defer hub.deinit();
    try bus.begin(t.allocator);
    try hub.begin();
    try t.expectEqual(1, hub.subscribe(&.{"gpio.GPIO1"}));
    hub.flush(0, 0, 1_000_000);
    try t.expect(bus.isSelected(id));
    // Late event (a plugin's): put in time order within the batch.
    bus.publishAt(id, 1, 0, 100);
    bus.publishAt(id, 0, 0, 90);
    hub.flush(200, 0, 1_000_000);
    const batch = hub.queue.readableShared()[0];
    try t.expectEqual(samples_header_len + 2 * record_len, batch.len);
    try t.expectEqual(2, std.mem.readInt(u32, batch.bytes[25..29], .little));
    try t.expectEqual(200, std.mem.readInt(u64, batch.bytes[17..25], .little));
    try t.expectEqual(90, std.mem.readInt(u64, batch.bytes[samples_header_len + 10 ..][0..8], .little));
    try t.expectEqual(0, std.mem.readInt(u64, batch.bytes[samples_header_len + 2 ..][0..8], .little));
    try t.expectEqual(100, std.mem.readInt(u64, batch.bytes[samples_header_len + record_len + 10 ..][0..8], .little));
    // Earlier than the previous batch: reported at its end.
    hub.queue.releaseShared(1);
    bus.publishAt(id, 1, 0, 50);
    hub.flush(250, 0, 1_000_000);
    const later = hub.queue.readableShared()[0];
    try t.expectEqual(100, std.mem.readInt(u64, later.bytes[samples_header_len + 10 ..][0..8], .little));
    // Nobody reads: the queue fills, batches are dropped and counted.
    for (0..queue_len + 4) |i| {
        bus.publishAt(id, @intCast(i & 1), 0, 300 + i);
        hub.flush(300 + i, 0, 1_000_000);
    }
    try t.expect(hub.samples_dropped >= 4);
    try t.expectEqual(hub.samples_dropped, hub.figuresNow().dropped);
}

var zero_cycles: u64 = 0;
