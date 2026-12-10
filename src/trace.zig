//! Trace bus: how the outside world observes the emulated device.
//!
//! Device models publish value changes of named signals (a GPIO pin level, later
//! PWM outputs or internal state) to a `Bus`, timestamped with the CPU cycle
//! count and the emulated time. Each subscriber registers a ring buffer; publishing copies the event
//! into the ring of every subscriber that selected the signal, with no call into
//! the subscriber. Subscribers (a text log, export backends such as a VCD dump)
//! read their ring when it suits them, typically between chunks of emulation.
//! Devices know nothing about subscribers, subscribers know nothing about devices.
//!
//! When a ring is full the subscriber's reader is behind. If the registration
//! provides a `Drain`, the bus calls it to empty the ring and carries on;
//! otherwise new events are dropped until the reader frees room, and counted in
//! `Ring.dropped`.
//!
//! Signals and subscribers are registered first; `begin` closes registration
//! before the first event. File formats such as VCD declare every signal up
//! front: subscribers read the list from `Bus.signals`.
//!
//! Single-threaded: rings are not safe to read from another thread.
//!
//! @date: 27.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Ringbuf = @import("util/root.zig").Ring;
const timebase = @import("timebase.zig");
const TimeBase = timebase.TimeBase;

pub const SignalId = u16;

pub const Signal = struct {
    /// Group the signal belongs to, usually its device (`gpio`).
    scope: []const u8,
    name: []const u8,
    /// Bit width: 1 for a wire, more for a vector. 64 for a real.
    width: u8 = 1,
    /// Value at the start of the run.
    initial: u64 = 0,
    kind: Kind = .wire,
    /// The value holds between publications (a level). False for a stream of readings, where each
    /// publication is a sample and no value is current in between.
    held: bool = true,
    /// A `real` signal whose value is a two's complement `i64`.
    signed: bool = false,
    /// Unit of the quantity a `real` signal holds (`V`, `A`), null for none.
    unit: ?[]const u8 = null,
    /// Factor from the raw value to `unit`: 1e-6 for a value in micro-units.
    scale: f64 = 1,

    pub const Kind = enum {
        /// Logic level, or bit vector when wider than 1.
        wire,
        /// Quantity shown as a number on an analog axis (a frequency). Values
        /// are integers all the same.
        real,
    };
};

pub const Event = struct {
    /// CPU cycle count at the start of the instruction that caused the change.
    cycle: u64,
    /// Emulated time at `cycle`, in picoseconds.
    time_ps: u64,
    signal: SignalId,
    value: u64,
};

/// Ring buffer of events between the bus (writer) and a subscriber (reader).
pub const Ring = Ringbuf(Event);

/// Called by the bus when a subscriber's ring is full, to empty it.
pub const Drain = Ring.Drain;

pub const Registration = struct {
    ring: *Ring,
    /// Signal name patterns (see `matches`), null for all signals. Must outlive
    /// the bus.
    patterns: ?[]const []const u8 = null,
    drain_handler: ?Drain = null,
};

pub const Bus = struct {
    /// Time base events are stamped with, counting the CPU's cycles.
    time_base: *const TimeBase,
    signals: std.ArrayList(Signal) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    started: bool = false,
    /// Counts `select` calls: devices that cache `isSelected` answers compare
    /// it to know when to ask again.
    generation: u32 = 0,
    /// Last value published per signal (its `initial` until then), indexed by `SignalId`.
    /// Recorded whether or not a subscriber selects the signal.
    values: []u64 = &.{},

    const Entry = struct {
        ring: *Ring,
        drain_handler: ?Drain,
        patterns: ?[]const []const u8,
        /// Signals selected by `patterns`, indexed by `SignalId`.
        selected: std.DynamicBitSetUnmanaged = .{},
        /// First drain error. The drain is no longer called afterwards.
        err: ?anyerror = null,
    };

    pub fn init(time_base: *const TimeBase) Bus {
        return .{ .time_base = time_base };
    }

    pub fn deinit(self: *Bus, gpa: std.mem.Allocator) void {
        for (self.entries.items) |*entry| entry.selected.deinit(gpa);
        gpa.free(self.values);
        self.entries.deinit(gpa);
        self.signals.deinit(gpa);
    }

    pub fn register(self: *Bus, gpa: std.mem.Allocator, signal: Signal) !SignalId {
        std.debug.assert(!self.started);
        if (self.signals.items.len > std.math.maxInt(SignalId)) return error.TooManySignals;
        const id: SignalId = @intCast(self.signals.items.len);
        try self.signals.append(gpa, signal);
        return id;
    }

    pub fn subscribe(self: *Bus, gpa: std.mem.Allocator, registration: Registration) !void {
        _ = try self.subscribeAt(gpa, registration);
    }

    /// `subscribe`, returning the subscriber's index for `select`.
    pub fn subscribeAt(self: *Bus, gpa: std.mem.Allocator, registration: Registration) !usize {
        std.debug.assert(!self.started);
        try self.entries.append(gpa, .{
            .ring = registration.ring,
            .drain_handler = registration.drain_handler,
            .patterns = registration.patterns,
        });
        return self.entries.items.len - 1;
    }

    /// Replaces what subscriber `index` receives by `ids`, from now on. Only
    /// called by the thread that publishes, between publications (e.g. between
    /// run slices). Events already in the ring stay. A wire signal selected
    /// anew is delivered once with its value now, so that a subscriber knows
    /// it before the first change. Neither is a `real` signal (its value is only
    /// computed while selected, and its device reports it on selection) nor a
    /// signal that is not `held`.
    pub fn select(self: *Bus, index: usize, ids: []const SignalId) void {
        std.debug.assert(self.started);
        const entry = &self.entries.items[index];
        const cycle = self.time_base.cycles.*;
        const time_ps = self.time_base.psAt(cycle);
        for (ids) |id| {
            if (entry.selected.isSet(id) or self.signals.items[id].kind == .real or !self.signals.items[id].held) continue;
            const event: Event = .{ .cycle = cycle, .time_ps = time_ps, .signal = id, .value = self.values[id] };
            _ = entry.ring.pushDraining(event, &entry.drain_handler, &entry.err);
        }
        entry.selected.unsetAll();
        for (ids) |id| entry.selected.set(id);
        self.generation +%= 1;
    }

    /// Closes registration and resolves each subscriber's selection.
    pub fn begin(self: *Bus, gpa: std.mem.Allocator) !void {
        std.debug.assert(!self.started);
        const signals = self.signals.items;
        for (self.entries.items) |*entry| {
            entry.selected = try .initEmpty(gpa, signals.len);
            for (signals, 0..) |signal, id| {
                if (entry.patterns == null or matchesAny(entry.patterns.?, signal)) entry.selected.set(id);
            }
        }
        self.values = try gpa.alloc(u64, signals.len);
        for (signals, self.values) |signal, *value| value.* = signal.initial;
        self.started = true;
    }

    /// Reports a new value of signal `id`. Only called on actual changes.
    pub fn publish(self: *Bus, id: SignalId, value: u64) void {
        const cycle = self.time_base.cycles.*;
        self.publishAt(id, value, cycle, self.time_base.psAt(cycle));
    }

    /// `publish` for a change that happened at an earlier time than the
    /// current one (`cycle`, `time_ps`), e.g. reported by a device when it is
    /// advanced.
    pub fn publishAt(self: *Bus, id: SignalId, value: u64, cycle: u64, time_ps: u64) void {
        std.debug.assert(self.started);
        self.values[id] = value;
        const event: Event = .{ .cycle = cycle, .time_ps = time_ps, .signal = id, .value = value };
        for (self.entries.items) |*entry| {
            if (!entry.selected.isSet(id)) continue;
            _ = entry.ring.pushDraining(event, &entry.drain_handler, &entry.err);
        }
    }

    /// Whether any subscriber receives signal `id`. Always true before `begin`,
    /// when the selection is not known yet.
    pub fn isSelected(self: *const Bus, id: SignalId) bool {
        if (!self.started) return true;
        for (self.entries.items) |entry| if (entry.selected.isSet(id)) return true;
        return false;
    }

    /// First drain error, in subscription order.
    pub fn firstError(self: *const Bus) ?anyerror {
        for (self.entries.items) |entry| if (entry.err) |e| return e;
        return null;
    }
};

/// Whether `pattern` selects `signal`. Patterns are globs (`*` any run of
/// characters, `?` one character) matched against the signal name, or against
/// scope and name when the pattern has a dot (`gpio.GPIO1*`).
pub fn matches(pattern: []const u8, signal: Signal) bool {
    if (std.mem.indexOfScalar(u8, pattern, '.')) |dot| {
        return glob(pattern[0..dot], signal.scope) and glob(pattern[dot + 1 ..], signal.name);
    }
    return glob(pattern, signal.name);
}

fn matchesAny(patterns: []const []const u8, signal: Signal) bool {
    for (patterns) |pattern| if (matches(pattern, signal)) return true;
    return false;
}

fn glob(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    // Position of the last `*` and of the text it currently stands for.
    var star: ?usize = null;
    var mark: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and (pattern[p] == '?' or pattern[p] == text[t])) {
            p += 1;
            t += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            mark = t;
            p += 1;
        } else if (star) |s| {
            p = s + 1;
            mark += 1;
            t = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// Text log: one line per event, written by `flush` or when the ring is full.
/// `signals` is the bus signal list, used for names.
pub const LogSubscriber = struct {
    writer: *std.Io.Writer,
    signals: []const Signal,
    ring: Ring,

    pub fn init(writer: *std.Io.Writer, signals: []const Signal, buffer: []Event) LogSubscriber {
        return .{ .writer = writer, .signals = signals, .ring = .init(buffer) };
    }

    /// Must not move afterwards: the bus keeps pointers to it.
    pub fn registration(self: *LogSubscriber, patterns: ?[]const []const u8) Registration {
        return .{ .ring = &self.ring, .patterns = patterns, .drain_handler = .{ .ctx = self, .func = drainFn } };
    }

    /// Writes every pending event.
    pub fn flush(self: *LogSubscriber) !void {
        try self.write();
        if (self.writer.buffered().len != 0) try self.writer.flush();
    }

    fn write(self: *LogSubscriber) !void {
        while (true) {
            const events = self.ring.readable();
            if (events.len == 0) return;
            for (events) |ev| {
                try self.writer.print("cycle {d:>12} ", .{ev.cycle});
                try timebase.formatSeconds(ev.time_ps, self.writer);
                try self.writer.print(": {s} = {d}\n", .{ self.signals[ev.signal].name, ev.value });
            }
            self.ring.release(events.len);
        }
    }

    fn drainFn(ctx: *anyopaque, _: *Ring) anyerror!void {
        const self: *LogSubscriber = @ptrCast(@alignCast(ctx));
        try self.write();
    }
};

// Tests.

const testing = std.testing;

/// 10 ns per cycle.
const test_hz = 100_000_000;

/// Unread events of `ring`, consumed.
fn take(ring: *Ring, out: []Event) []Event {
    var len: usize = 0;
    while (true) {
        const events = ring.readable();
        if (events.len == 0) return out[0..len];
        @memcpy(out[len..][0..events.len], events);
        len += events.len;
        ring.release(events.len);
    }
}

const Counter = struct {
    calls: usize = 0,
    fail: bool = false,

    fn drain(self: *Counter) Drain {
        return .{ .ctx = self, .func = drainFn };
    }

    fn drainFn(ctx: *anyopaque, ring: *Ring) anyerror!void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.fail) return error.BrokenPipe;
        while (!ring.isEmpty()) ring.release(ring.readable().len);
    }
};

test "glob patterns" {
    const pin: Signal = .{ .scope = "gpio", .name = "GPIO12" };
    try testing.expect(matches("GPIO12", pin));
    try testing.expect(matches("GPIO*", pin));
    try testing.expect(matches("*12", pin));
    try testing.expect(matches("GPIO1?", pin));
    try testing.expect(matches("gpio.*", pin));
    try testing.expect(matches("*.GPIO12", pin));
    try testing.expect(!matches("GPIO1", pin));
    try testing.expect(!matches("GPIO1?2", pin));
    try testing.expect(!matches("clocks.*", pin));
}

test "events fan out to the rings of selecting subscribers, stamped with cycle count and time" {
    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, test_hz);
    var bus: Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    const a = try bus.register(testing.allocator, .{ .scope = "gpio", .name = "GPIO0" });
    const b = try bus.register(testing.allocator, .{ .scope = "gpio", .name = "GPIO12" });

    var all_buf: [8]Event = undefined;
    var some_buf: [8]Event = undefined;
    var all: Ring = .init(&all_buf);
    var some: Ring = .init(&some_buf);
    try bus.subscribe(testing.allocator, .{ .ring = &all });
    try bus.subscribe(testing.allocator, .{ .ring = &some, .patterns = &.{"GPIO1*"} });
    try bus.begin(testing.allocator);

    cycles = 7;
    bus.publish(a, 1);
    bus.publish(b, 1);

    var out: [8]Event = undefined;
    try testing.expectEqualSlices(Event, &.{
        .{ .cycle = 7, .time_ps = 70_000, .signal = a, .value = 1 },
        .{ .cycle = 7, .time_ps = 70_000, .signal = b, .value = 1 },
    }, take(&all, &out));
    try testing.expectEqualSlices(Event, &.{.{ .cycle = 7, .time_ps = 70_000, .signal = b, .value = 1 }}, take(&some, &out));
}

test "selecting a signal anew delivers its current value, also when it changed while unselected" {
    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, test_hz);
    var bus: Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    const high = try bus.register(testing.allocator, .{ .scope = "gpio", .name = "HIGH", .initial = 1 });
    const moved = try bus.register(testing.allocator, .{ .scope = "gpio", .name = "MOVED" });
    const analog = try bus.register(testing.allocator, .{ .scope = "adc", .name = "V", .kind = .real, .width = 64 });

    var buf: [8]Event = undefined;
    var ring: Ring = .init(&buf);
    const index = try bus.subscribeAt(testing.allocator, .{ .ring = &ring, .patterns = &.{"nothing"} });
    try bus.begin(testing.allocator);

    cycles = 3;
    bus.publish(moved, 1);
    cycles = 7;
    bus.select(index, &.{ high, moved, analog });
    var out: [8]Event = undefined;
    try testing.expectEqualSlices(Event, &.{
        .{ .cycle = 7, .time_ps = 70_000, .signal = high, .value = 1 },
        .{ .cycle = 7, .time_ps = 70_000, .signal = moved, .value = 1 },
    }, take(&ring, &out));

    // Still selected: no second seed.
    bus.select(index, &.{ high, moved });
    try testing.expectEqual(@as(usize, 0), take(&ring, &out).len);
}

test "ring wraps around and keeps event order" {
    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, test_hz);
    var bus: Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    const id = try bus.register(testing.allocator, .{ .scope = "s", .name = "x" });
    var buf: [4]Event = undefined;
    var ring: Ring = .init(&buf);
    try bus.subscribe(testing.allocator, .{ .ring = &ring });
    try bus.begin(testing.allocator);

    var out: [4]Event = undefined;
    for (0..3) |i| bus.publish(id, i);
    try testing.expectEqual(3, take(&ring, &out).len);
    // Writes slots 3, 0 and 1: readable in two chunks.
    for (3..6) |i| bus.publish(id, i);
    try testing.expectEqual(1, ring.readable().len);
    const events = take(&ring, &out);
    try testing.expectEqual(3, events.len);
    for (events, 3..) |ev, i| try testing.expectEqual(i, ev.value);
    try testing.expectEqual(0, ring.dropped);
}

test "full ring without drain drops new events until read" {
    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, test_hz);
    var bus: Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    const id = try bus.register(testing.allocator, .{ .scope = "s", .name = "x" });
    var buf: [4]Event = undefined;
    var ring: Ring = .init(&buf);
    try bus.subscribe(testing.allocator, .{ .ring = &ring });
    try bus.begin(testing.allocator);

    var out: [4]Event = undefined;
    for (0..5) |i| bus.publish(id, i);
    try testing.expectEqual(2, ring.dropped);
    const kept = take(&ring, &out);
    try testing.expectEqual(3, kept.len);
    try testing.expectEqual(2, kept[2].value);
    bus.publish(id, 5);
    try testing.expectEqual(5, take(&ring, &out)[0].value);
}

test "full ring calls the drain, a failing drain falls back to dropping" {
    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, test_hz);
    var bus: Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    const id = try bus.register(testing.allocator, .{ .scope = "s", .name = "x" });
    var ok_buf: [4]Event = undefined;
    var bad_buf: [4]Event = undefined;
    var ok_ring: Ring = .init(&ok_buf);
    var bad_ring: Ring = .init(&bad_buf);
    var ok: Counter = .{};
    var bad: Counter = .{ .fail = true };
    try bus.subscribe(testing.allocator, .{ .ring = &ok_ring, .drain_handler = ok.drain() });
    try bus.subscribe(testing.allocator, .{ .ring = &bad_ring, .drain_handler = bad.drain() });
    try bus.begin(testing.allocator);

    for (0..7) |i| bus.publish(id, i);
    try testing.expectEqual(2, ok.calls);
    try testing.expectEqual(0, ok_ring.dropped);
    try testing.expectEqual(1, bad.calls);
    try testing.expectEqual(4, bad_ring.dropped);
    try testing.expectEqual(error.BrokenPipe, bus.firstError().?);
}

test "log subscriber prints signal names" {
    var cycles: u64 = 42;
    var time: TimeBase = .init(&cycles, test_hz);
    var bus: Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    const id = try bus.register(testing.allocator, .{ .scope = "gpio", .name = "GPIO12" });

    var text: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&text);
    var buf: [2]Event = undefined;
    var log: LogSubscriber = .init(&writer, bus.signals.items, &buf);
    try bus.subscribe(testing.allocator, log.registration(null));
    try bus.begin(testing.allocator);
    bus.publish(id, 1);
    // Ring holds one event: the second publish drains it.
    cycles = 43;
    bus.publish(id, 0);
    // Time starts at cycle 42.
    try testing.expectEqualStrings("cycle           42 0.000000000000 s: GPIO12 = 1\n", writer.buffered());
    try log.flush();
    try testing.expectEqualStrings(
        "cycle           42 0.000000000000 s: GPIO12 = 1\ncycle           43 0.000000010000 s: GPIO12 = 0\n",
        writer.buffered(),
    );
}
