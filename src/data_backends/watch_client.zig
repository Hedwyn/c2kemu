//! Reader of the sample stream of `watch.zig`: parses its frames from any
//! `std.Io.Reader` (a socket from `watch.Endpoint`, a file). Used by the tests
//! and as a reference for front ends: the frame layout is documented in
//! `docs/reference/watch.md`.
//!
//! @date: 30.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const watch = @import("watch.zig");

pub const Sample = struct {
    signal: u16,
    value: u64,
    time_ps: u64,
};

pub const Frame = union(enum) {
    hello: struct { version: u16, signal_count: u16 },
    samples: Samples,
};

/// A `samples` frame; `records` is valid until the next `Client.next`.
pub const Samples = struct {
    seq: u32,
    dropped: u64,
    end_ps: u64,
    count: u32,
    records: []const u8,

    pub fn at(self: Samples, index: usize) Sample {
        const record = self.records[index * watch.record_len ..][0..watch.record_len];
        return .{
            .signal = std.mem.readInt(u16, record[0..2], .little),
            .value = std.mem.readInt(u64, record[2..10], .little),
            .time_ps = std.mem.readInt(u64, record[10..18], .little),
        };
    }
};

pub const Error = error{ EndOfStream, ReadFailed, MalformedFrame, OutOfMemory };

pub const Client = struct {
    reader: *Io.Reader,
    gpa: std.mem.Allocator,
    payload: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, reader: *Io.Reader) Client {
        return .{ .reader = reader, .gpa = gpa };
    }

    pub fn deinit(self: *Client) void {
        self.payload.deinit(self.gpa);
    }

    /// Next frame. Unknown frame types are skipped.
    pub fn next(self: *Client) Error!Frame {
        while (true) {
            const length = try self.reader.takeInt(u32, .little);
            if (length == 0 or length > 1 << 20) return error.MalformedFrame;
            try self.payload.resize(self.gpa, length);
            try self.reader.readSliceAll(self.payload.items);
            const body = self.payload.items;
            switch (body[0]) {
                @intFromEnum(watch.FrameType.hello) => {
                    if (body.len != 5) return error.MalformedFrame;
                    return .{ .hello = .{
                        .version = std.mem.readInt(u16, body[1..3], .little),
                        .signal_count = std.mem.readInt(u16, body[3..5], .little),
                    } };
                },
                @intFromEnum(watch.FrameType.samples) => {
                    const header = watch.samples_header_len - 4;
                    if (body.len < header) return error.MalformedFrame;
                    const count = std.mem.readInt(u32, body[21..25], .little);
                    if (body.len != header + count * watch.record_len) return error.MalformedFrame;
                    return .{ .samples = .{
                        .seq = std.mem.readInt(u32, body[1..5], .little),
                        .dropped = std.mem.readInt(u64, body[5..13], .little),
                        .end_ps = std.mem.readInt(u64, body[13..21], .little),
                        .count = count,
                        .records = body[header..],
                    } };
                },
                else => continue,
            }
        }
    }
};

// Tests.

const testing = std.testing;
const trace = @import("../trace.zig");
const vcd = @import("vcd.zig");
const transport = @import("../lockstep/transport.zig");
const live_watch = @import("../live_watch.zig");

/// Value changes of a VCD dump after its initial values: time, signal id
/// (single-character codes), level.
fn parseVcd(gpa: std.mem.Allocator, text: []const u8) !std.ArrayList(Sample) {
    var changes: std.ArrayList(Sample) = .empty;
    errdefer changes.deinit(gpa);
    const dump = std.mem.indexOf(u8, text, "$dumpvars\n") orelse return error.MalformedVcd;
    const end = std.mem.indexOfPos(u8, text, dump, "$end\n") orelse return error.MalformedVcd;
    var time: u64 = 0;
    var lines = std.mem.tokenizeScalar(u8, text[end + "$end\n".len ..], '\n');
    while (lines.next()) |line| {
        if (line[0] == '#') {
            time = try std.fmt.parseInt(u64, line[1..], 10);
            continue;
        }
        try changes.append(gpa, .{ .signal = line[1] - '!', .value = line[0] - '0', .time_ps = time });
    }
    return changes;
}

test "led_blink: the stream carries the VCD export's value changes at the same times" {
    var rig: @import("../test_rig.zig").Rig = undefined;
    try rig.init(testing.allocator, @embedFile("led_blink_elf"), .{ .entry = .image });
    defer rig.deinit();
    rig.startTime();
    const cpu = &rig.cpu;
    const bus = &rig.bus;
    try rig.periph.gpio.connect(testing.allocator, bus);

    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    var events: [64]trace.Event = undefined;
    var encoder: vcd.Encoder = .init(&text.writer, bus.signals.items, &.{ "GPIO12", "GPIO13" }, &events);
    try bus.subscribe(testing.allocator, encoder.registration());
    var hub: watch.Hub = undefined;
    try hub.init(testing.allocator, testing.io, bus, false, false);
    defer hub.deinit();
    try bus.begin(testing.allocator);
    try hub.begin();
    try encoder.writeHeader("test");

    const endpoint = try hub.open(.{ .tcp = 0 });
    const stream = try transport.connect(testing.io, endpoint);
    defer stream.close(testing.io);
    var buffer: [4096]u8 = undefined;
    var stream_reader = stream.reader(testing.io, &buffer);
    var client: Client = .init(testing.allocator, &stream_reader.interface);
    defer client.deinit();
    const hello = (try client.next()).hello;
    try testing.expectEqual(watch.version, hello.version);
    try testing.expectEqual(bus.signals.items.len, hello.signal_count);

    try testing.expectEqual(2, hub.subscribe(&.{ "GPIO12", "GPIO13" }));
    hub.flush(0, cpu.cycles, rig.time.hz);

    const toggle = rig.symbol("GPIO_togglePin");
    const delay = rig.symbol("SysCtl_delay");
    for (0..4) |_| {
        try testing.expectEqual(.none, try cpu.runUntil(toggle, cpu.cycles + 1_000_000));
        try testing.expectEqual(.none, try cpu.runUntil(delay, cpu.cycles + 1_000));
        cpu.acc = 10;
        hub.flush(rig.time.nowPs(), cpu.cycles, rig.time.hz);
    }
    try encoder.finish(rig.time.nowPs());
    var expected = try parseVcd(testing.allocator, text.written());
    defer expected.deinit(testing.allocator);
    try testing.expect(expected.items.len >= 4);

    var received: usize = 0;
    var last_seq: ?u32 = null;
    // Selecting a signal delivers its value at that time first: both start low at time 0.
    var seeds_left: usize = 2;
    while (received < expected.items.len) {
        const samples = (try client.next()).samples;
        if (last_seq) |seq| try testing.expectEqual(seq +% 1, samples.seq);
        last_seq = samples.seq;
        try testing.expectEqual(0, samples.dropped);
        for (0..samples.count) |i| {
            const sample = samples.at(i);
            if (seeds_left > 0) {
                try testing.expectEqual(0, sample.time_ps);
                try testing.expectEqual(0, sample.value);
                seeds_left -= 1;
                continue;
            }
            try testing.expectEqualDeep(expected.items[received], sample);
            received += 1;
        }
    }
    try testing.expectEqual(expected.items.len, received);
}

test "timer_isr: a variable watch reaches the stream as raw words with the slice's time" {
    var rig: @import("../test_rig.zig").Rig = undefined;
    try rig.init(testing.allocator, @embedFile("timer_isr_elf"), .{ .arena = true });
    defer rig.deinit();
    rig.wireCpu();
    rig.startTime();
    const bus = &rig.bus;
    try rig.periph.connect(rig.gpa, bus);
    try rig.cpu.connect(rig.gpa, bus);
    var sampler: live_watch.Sampler = try .connect(rig.gpa, bus, &rig.mem);
    var hub: watch.Hub = undefined;
    try hub.init(rig.gpa, testing.io, bus, false, false);
    defer hub.deinit();
    try bus.begin(rig.gpa);
    try hub.begin();

    const endpoint = try hub.open(.{ .tcp = 0 });
    const stream = try transport.connect(testing.io, endpoint);
    defer stream.close(testing.io);
    var buffer: [4096]u8 = undefined;
    var stream_reader = stream.reader(testing.io, &buffer);
    var client: Client = .init(testing.allocator, &stream_reader.interface);
    defer client.deinit();
    _ = (try client.next()).hello;

    const millis = rig.symbol("millis");
    const slot = sampler.add(.{ .address = millis, .words = 2, .mode = .boundary }).?;
    try testing.expectEqual(1, hub.subscribe(&.{"watch.0"}));
    hub.flush(0, 0, rig.time.hz);

    const slices = 5;
    var expected: [slices]struct { value: u64, time_ps: u64 } = undefined;
    for (&expected) |*slot_expected| {
        try testing.expectEqual(.none, try rig.cpu.run(rig.cpu.cycles + 2_000_000));
        sampler.sampleBoundary();
        slot_expected.* = .{ .value = try rig.mem.read32(millis), .time_ps = rig.time.nowPs() };
        hub.flush(rig.time.nowPs(), rig.cpu.cycles, rig.time.hz);
    }
    try testing.expect(expected[slices - 1].value > expected[0].value);

    var received: usize = 0;
    while (received < slices) {
        const samples = (try client.next()).samples;
        for (0..samples.count) |i| {
            const sample = samples.at(i);
            try testing.expectEqual(sampler.signalOf(slot), sample.signal);
            try testing.expectEqual(expected[received].value, sample.value);
            try testing.expectEqual(expected[received].time_ps, sample.time_ps);
            received += 1;
        }
    }
}

test "a client that never reads does not block the run: batches are dropped and counted" {
    var time_cycles: u64 = 0;
    var time_base: @import("../timebase.zig").TimeBase = .init(&time_cycles, 100_000_000);
    var bus: trace.Bus = .init(&time_base);
    defer bus.deinit(testing.allocator);
    const id = try bus.register(testing.allocator, .{ .scope = "test", .name = "wire" });
    var hub: watch.Hub = undefined;
    try hub.init(testing.allocator, testing.io, &bus, false, false);
    defer hub.deinit();
    try bus.begin(testing.allocator);
    try hub.begin();
    const endpoint = try hub.open(.{ .tcp = 0 });
    const stream = try transport.connect(testing.io, endpoint);
    defer stream.close(testing.io);
    // Hello written: the sender is running.
    while (!hub.figuresNow().connected) try testing.io.sleep(.fromMilliseconds(1), .awake);

    _ = hub.subscribe(&.{"test.wire"});
    var level: u64 = 0;
    // Far more than the queue and the socket buffers hold.
    for (0..2000) |_| {
        for (0..900) |_| {
            level ^= 1;
            time_cycles += 1;
            bus.publish(id, level);
        }
        hub.flush(time_base.nowPs(), time_cycles, time_base.hz);
    }
    try testing.expect(hub.figuresNow().dropped > 0);
}
