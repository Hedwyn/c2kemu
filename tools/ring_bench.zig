//! Ring benchmark: the trace bus publishing into a ring (single thread, full
//! ring drained by the subscriber), and the ring between two threads, for
//! small and large items.
//!
//! Usage: `zig build ring-bench`. Always built in ReleaseFast.
//!
//! @date: 09.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const emu = @import("c2000_emulator");
const Io = std.Io;

const trace_events = 200_000_000;
const thread_items = 20_000_000;
const runs = 7;

const Small = u64;
const Large = struct { words: [12]u64 };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    var out_buffer: [1024]u8 = undefined;
    var out_writer: Io.File.Writer = .init(.stdout(), io, &out_buffer);
    const out = &out_writer.interface;

    try out.print("| case | median | best |\n|---|---|---|\n", .{});
    try report(out, "trace publish, 1 subscriber, drained when full", "ns/event", try sample(io, gpa, traceRun));
    try report(out, "  same loop, old trace.Ring (reference)", "ns/event", try sample(io, gpa, oldLoop));
    try report(out, "  same loop, util.Ring primitives", "ns/event", try sample(io, gpa, newLoop));
    try report(out, "2 threads, 8-byte items", "ns/item", try sample(io, gpa, threadRunOf(Small)));
    try report(out, "2 threads, 96-byte items", "ns/item", try sample(io, gpa, threadRunOf(Large)));
    try report(out, "2 threads, 8-byte items, consumer in batches", "ns/item", try sample(io, gpa, batchRun));
    try out.flush();
}

fn report(out: *Io.Writer, name: []const u8, unit: []const u8, samples: [runs]f64) !void {
    var sorted = samples;
    std.mem.sort(f64, &sorted, {}, std.sort.asc(f64));
    try out.print("| {s} | {d:.2} {s} | {d:.2} {s} |\n", .{ name, sorted[runs / 2], unit, sorted[0], unit });
}

fn sample(io: Io, gpa: std.mem.Allocator, comptime run: anytype) ![runs]f64 {
    var samples: [runs]f64 = undefined;
    for (&samples) |*s| s.* = try run(io, gpa);
    return samples;
}

/// Subscriber emptying its ring when the bus finds it full.
const Drainer = struct {
    sum: u64 = 0,

    fn drainFn(ctx: *anyopaque, ring: *emu.trace.Ring) anyerror!void {
        const self: *Drainer = @ptrCast(@alignCast(ctx));
        const events = ring.readable();
        for (events) |event| self.sum +%= event.value;
        ring.release(events.len);
    }
};

fn traceRun(io: Io, gpa: std.mem.Allocator) !f64 {
    var cycles: u64 = 0;
    var time: emu.timebase.TimeBase = .init(&cycles, 200_000_000);
    var bus: emu.trace.Bus = .init(&time);
    defer bus.deinit(gpa);
    const a = try bus.register(gpa, .{ .scope = "s", .name = "a" });
    const b = try bus.register(gpa, .{ .scope = "s", .name = "b" });
    var buffer: [4096]emu.trace.Event = undefined;
    var ring: emu.trace.Ring = .init(&buffer);
    var drainer: Drainer = .{};
    try bus.subscribe(gpa, .{ .ring = &ring, .drain_handler = .{ .ctx = &drainer, .func = Drainer.drainFn } });
    try bus.begin(gpa);

    const start = Io.Clock.awake.now(io);
    for (0..trace_events / 2) |i| {
        bus.publishAt(a, i, i, i);
        bus.publishAt(b, i, i, i);
    }
    const ns = start.untilNow(io, .awake).toNanoseconds();
    std.mem.doNotOptimizeAway(drainer.sum);
    return @as(f64, @floatFromInt(ns)) / trace_events;
}

fn threadRunOf(comptime T: type) fn (Io, std.mem.Allocator) anyerror!f64 {
    return struct {
        fn run(io: Io, gpa: std.mem.Allocator) anyerror!f64 {
            var ring = try RingUnderTest(T).create(gpa, 4096);
            defer ring.destroy(gpa);
            const producer = try std.Thread.spawn(.{}, produce, .{ T, &ring });
            const start = Io.Clock.awake.now(io);
            var count: usize = 0;
            var sum: u64 = 0;
            while (count < thread_items) {
                if (ring.consume()) |item| {
                    sum +%= firstWord(item);
                    count += 1;
                } else std.atomic.spinLoopHint();
            }
            const ns = start.untilNow(io, .awake).toNanoseconds();
            producer.join();
            std.mem.doNotOptimizeAway(sum);
            return @as(f64, @floatFromInt(ns)) / thread_items;
        }
    }.run;
}

fn firstWord(item: anytype) u64 {
    return if (@TypeOf(item) == Small) item else item.words[0];
}

fn produce(comptime T: type, ring: *RingUnderTest(T)) void {
    var i: u64 = 0;
    while (i < thread_items) {
        const item: T = if (T == Small) i else .{ .words = @splat(i) };
        if (ring.produce(item)) i += 1 else std.atomic.spinLoopHint();
    }
}

/// The ring between two threads, as the host I/O uses it.
fn RingUnderTest(comptime T: type) type {
    return struct {
        ring: emu.util.Ring(T),

        fn create(gpa: std.mem.Allocator, capacity: usize) !@This() {
            return .{ .ring = .init(try gpa.alloc(T, capacity)) };
        }

        fn destroy(self: *@This(), gpa: std.mem.Allocator) void {
            gpa.free(self.ring.buffer);
        }

        fn produce(self: *@This(), item: T) bool {
            return self.ring.pushShared(item);
        }

        fn consume(self: *@This()) ?T {
            return self.ring.popShared();
        }
    };
}

/// The ring of the trace bus before it moved to `util.Ring`.
const OldRing = struct {
    events: []emu.trace.Event,
    read_index: usize = 0,
    write_index: usize = 0,
    dropped: u64 = 0,

    fn readable(self: *const OldRing) []const emu.trace.Event {
        const end = if (self.write_index >= self.read_index) self.write_index else self.events.len;
        return self.events[self.read_index..end];
    }

    fn release(self: *OldRing, count: usize) void {
        self.read_index += count;
        if (self.read_index == self.events.len) self.read_index = 0;
    }
};

fn oldLoop(io: Io, _: std.mem.Allocator) !f64 {
    var buffer: [4096]emu.trace.Event = undefined;
    var ring: OldRing = .{ .events = &buffer };
    var sum: u64 = 0;
    const start = Io.Clock.awake.now(io);
    for (0..trace_events) |i| {
        const event: emu.trace.Event = .{ .cycle = i, .time_ps = i, .signal = 0, .value = i };
        var next = ring.write_index + 1;
        if (next == ring.events.len) next = 0;
        if (next == ring.read_index) {
            const events = ring.readable();
            for (events) |ev| sum +%= ev.value;
            ring.release(events.len);
        }
        ring.events[ring.write_index] = event;
        ring.write_index = next;
    }
    const ns = start.untilNow(io, .awake).toNanoseconds();
    std.mem.doNotOptimizeAway(sum);
    return @as(f64, @floatFromInt(ns)) / trace_events;
}

fn newLoop(io: Io, _: std.mem.Allocator) !f64 {
    var buffer: [4096]emu.trace.Event = undefined;
    var ring: emu.trace.Ring = .init(&buffer);
    var sum: u64 = 0;
    const start = Io.Clock.awake.now(io);
    for (0..trace_events) |i| {
        const event: emu.trace.Event = .{ .cycle = i, .time_ps = i, .signal = 0, .value = i };
        if (!ring.tryPush(event)) {
            const events = ring.readable();
            for (events) |ev| sum +%= ev.value;
            ring.release(events.len);
            _ = ring.tryPush(event);
        }
    }
    const ns = start.untilNow(io, .awake).toNanoseconds();
    std.mem.doNotOptimizeAway(sum);
    return @as(f64, @floatFromInt(ns)) / trace_events;
}

fn batchRun(io: Io, gpa: std.mem.Allocator) !f64 {
    var ring = try RingUnderTest(Small).create(gpa, 4096);
    defer ring.destroy(gpa);
    const producer = try std.Thread.spawn(.{}, produce, .{ Small, &ring });
    const start = Io.Clock.awake.now(io);
    var count: usize = 0;
    var sum: u64 = 0;
    while (count < thread_items) {
        const items = ring.ring.readableShared();
        if (items.len == 0) {
            std.atomic.spinLoopHint();
            continue;
        }
        for (items) |item| sum +%= item;
        count += items.len;
        ring.ring.releaseShared(items.len);
    }
    const ns = start.untilNow(io, .awake).toNanoseconds();
    producer.join();
    std.mem.doNotOptimizeAway(sum);
    return @as(f64, @floatFromInt(ns)) / thread_items;
}
