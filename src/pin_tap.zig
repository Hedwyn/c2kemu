//! Taps on what the device drives: plugins observing GPIO pin levels and
//! analog output voltages while the run goes on.
//!
//! The trace exporters (VCD) only show a run once it is over; a model of the
//! board (a power stage fed by PWM outputs, a filter on a DAC) needs the
//! changes as they happen. A `Dispatcher` is a trace bus subscriber that hands
//! each change of the signals its taps listen to to the tap, with the exact
//! time stamp the exporters get. Devices publish changes whether or not
//! anything listens; a signal nobody selects costs nothing, and the devices
//! only treat the signals someone selects as observable events (the run loop
//! stops at them), so a board without taps runs as before.
//!
//! Changes are delivered in order when the dispatcher is flushed: after each
//! slice of the run and before a plugin is asked for an analog voltage. A
//! signal that is high from the start is reported as a change at time 0.
//!
//! @date: 20.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const trace = @import("trace.zig");
const gpio_input = @import("gpio_input.zig");

/// Emulated time of a call.
pub const Time = gpio_input.Time;

/// Observer of one or more signals.
pub const Tap = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Signal `name` took `value` (the trace value) at `now`.
        on_change: *const fn (ptr: *anyopaque, now: Time, name: [:0]const u8, value: u64) void,
    };
};

/// A signal a tap listens to.
pub const Entry = struct {
    /// Trace scope and name of the signal (`gpio`, `GPIO12`).
    scope: []const u8,
    name: [:0]const u8,
    tap: Tap,
    /// Resolved by `connect`.
    signal: trace.SignalId = 0,
};

/// Ring size in events: a full ring is flushed, so this is only a batch size.
const ring_events = 256;

pub const Dispatcher = struct {
    entries: std.ArrayList(Entry) = .empty,
    ring: trace.Ring = .empty,
    /// Owned by `connect`.
    patterns: []const []const u8 = &.{},
    /// The signals that start high have been reported.
    initial_done: bool = false,
    bus: ?*const trace.Bus = null,

    /// Listens to signal `name` of `scope` for `tap`. Before `connect`.
    pub fn add(self: *Dispatcher, gpa: std.mem.Allocator, scope: []const u8, name: [:0]const u8, tap: Tap) !void {
        try self.entries.append(gpa, .{ .scope = scope, .name = name, .tap = tap });
    }

    /// Frees what `connect` allocated with `gpa`. The entries belong to the
    /// allocator given to `add`.
    pub fn deinit(self: *Dispatcher, gpa: std.mem.Allocator) void {
        for (self.patterns) |pattern| gpa.free(pattern);
        gpa.free(self.patterns);
        gpa.free(self.ring.buffer);
    }

    /// Subscribes to the signals of the entries on `bus`, which must have
    /// them registered and not have begun, and whose allocator is `gpa`. The
    /// dispatcher must not move afterwards. Does nothing without entries.
    pub fn connect(self: *Dispatcher, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        if (self.entries.items.len == 0) return;
        const patterns = try gpa.alloc([]const u8, self.entries.items.len);
        self.patterns = patterns;
        @memset(patterns, "");
        for (self.entries.items, patterns) |*entry, *pattern| {
            const id = for (bus.signals.items, 0..) |signal, index| {
                if (std.mem.eql(u8, signal.scope, entry.scope) and std.mem.eql(u8, signal.name, entry.name)) break index;
            } else return error.UnknownSignal;
            entry.signal = @intCast(id);
            pattern.* = try std.fmt.allocPrint(gpa, "{s}.{s}", .{ entry.scope, entry.name });
        }
        self.bus = bus;
        self.ring = .init(try gpa.alloc(trace.Event, ring_events));
        try bus.subscribe(gpa, .{
            .ring = &self.ring,
            .patterns = self.patterns,
            .drain_handler = .{ .ctx = self, .func = drainFn },
        });
    }

    /// Delivers the pending changes. The first call also reports the signals
    /// that start high, as changes at time 0: taps assume every signal starts
    /// at 0.
    pub fn flush(self: *Dispatcher) void {
        if (!self.initial_done) {
            self.initial_done = true;
            if (self.bus) |bus| for (self.entries.items) |entry| {
                const initial = bus.signals.items[entry.signal].initial;
                if (initial != 0) entry.tap.vtable.on_change(entry.tap.ptr, .{ .cycle = 0, .ps = 0 }, entry.name, initial);
            };
        }
        while (true) {
            const events = self.ring.readable();
            if (events.len == 0) return;
            for (events) |event| {
                const now: Time = .{ .cycle = event.cycle, .ps = event.time_ps };
                for (self.entries.items) |entry| {
                    if (entry.signal == event.signal) entry.tap.vtable.on_change(entry.tap.ptr, now, entry.name, event.value);
                }
            }
            self.ring.release(events.len);
        }
    }

    fn drainFn(ctx: *anyopaque, _: *trace.Ring) anyerror!void {
        const self: *Dispatcher = @ptrCast(@alignCast(ctx));
        self.flush();
    }
};

const testing = std.testing;
const timebase = @import("timebase.zig");

const Recorder = struct {
    changes: std.ArrayList(Change) = .empty,

    const Change = struct { now: Time, name: []const u8, value: u64 };

    fn tap(self: *Recorder) Tap {
        return .{ .ptr = self, .vtable = &.{ .on_change = onChange } };
    }

    fn onChange(ptr: *anyopaque, now: Time, name: [:0]const u8, value: u64) void {
        const self: *Recorder = @ptrCast(@alignCast(ptr));
        self.changes.append(testing.allocator, .{ .now = now, .name = name, .value = value }) catch unreachable;
    }
};

test "changes reach the taps of their signal with the trace time stamps" {
    const arena = testing.allocator;
    var cycles: u64 = 0;
    var time: timebase.TimeBase = .init(&cycles, 100_000_000);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    const a = try bus.register(testing.allocator, .{ .scope = "gpio", .name = "GPIO1" });
    const b = try bus.register(testing.allocator, .{ .scope = "gpio", .name = "GPIO2" });
    const c = try bus.register(testing.allocator, .{ .scope = "gpio", .name = "GPIO3" });

    var first: Recorder = .{};
    defer first.changes.deinit(testing.allocator);
    var second: Recorder = .{};
    defer second.changes.deinit(testing.allocator);
    var dispatcher: Dispatcher = .{};
    defer dispatcher.deinit(arena);
    defer dispatcher.entries.deinit(arena);
    try dispatcher.add(arena, "gpio", "GPIO1", first.tap());
    try dispatcher.add(arena, "gpio", "GPIO2", first.tap());
    try dispatcher.add(arena, "gpio", "GPIO2", second.tap());
    try dispatcher.connect(arena, &bus);
    try bus.begin(testing.allocator);

    try testing.expect(bus.isSelected(a));
    try testing.expect(bus.isSelected(b));
    try testing.expect(!bus.isSelected(c));

    bus.publishAt(a, 1, 7, 70_000);
    bus.publishAt(c, 1, 8, 80_000);
    bus.publishAt(b, 1, 9, 90_000);
    try testing.expectEqual(0, first.changes.items.len);
    dispatcher.flush();
    try testing.expectEqual(2, first.changes.items.len);
    try testing.expectEqual(Time{ .cycle = 7, .ps = 70_000 }, first.changes.items[0].now);
    try testing.expectEqualStrings("GPIO1", first.changes.items[0].name);
    try testing.expectEqual(Time{ .cycle = 9, .ps = 90_000 }, first.changes.items[1].now);
    try testing.expectEqual(1, second.changes.items.len);
    try testing.expectEqualStrings("GPIO2", second.changes.items[0].name);
    // Delivered once.
    dispatcher.flush();
    try testing.expectEqual(2, first.changes.items.len);
}

test "a full ring is delivered in order" {
    const arena = testing.allocator;
    var cycles: u64 = 0;
    var time: timebase.TimeBase = .init(&cycles, 100_000_000);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    const pin = try bus.register(testing.allocator, .{ .scope = "gpio", .name = "GPIO1" });
    var recorder: Recorder = .{};
    defer recorder.changes.deinit(testing.allocator);
    var dispatcher: Dispatcher = .{};
    defer dispatcher.deinit(arena);
    defer dispatcher.entries.deinit(arena);
    try dispatcher.add(arena, "gpio", "GPIO1", recorder.tap());
    try dispatcher.connect(arena, &bus);
    try bus.begin(testing.allocator);

    const count = 3 * ring_events + 5;
    for (0..count) |i| bus.publishAt(pin, i % 2, i, i * 10_000);
    dispatcher.flush();
    try testing.expectEqual(count, recorder.changes.items.len);
    for (recorder.changes.items, 0..) |change, i| try testing.expectEqual(i, change.now.cycle);
}

test "signals that start high are reported at time 0, first" {
    const gpa = testing.allocator;
    var cycles: u64 = 0;
    var time: timebase.TimeBase = .init(&cycles, 100_000_000);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(gpa);
    const high = try bus.register(gpa, .{ .scope = "gpio", .name = "GPIO1", .initial = 1 });
    _ = try bus.register(gpa, .{ .scope = "gpio", .name = "GPIO2", .initial = 0 });
    const volts = try bus.register(gpa, .{ .scope = "dac", .name = "DACA", .initial = 0, .width = 64, .kind = .real });
    var recorder: Recorder = .{};
    defer recorder.changes.deinit(gpa);
    var dispatcher: Dispatcher = .{};
    defer dispatcher.deinit(gpa);
    defer dispatcher.entries.deinit(gpa);
    try dispatcher.add(gpa, "gpio", "GPIO1", recorder.tap());
    try dispatcher.add(gpa, "gpio", "GPIO2", recorder.tap());
    try dispatcher.add(gpa, "dac", "DACA", recorder.tap());
    try dispatcher.connect(gpa, &bus);
    try bus.begin(gpa);
    cycles = 4;
    bus.publish(high, 0);
    bus.publish(volts, 5);
    dispatcher.flush();
    dispatcher.flush();
    try testing.expectEqual(3, recorder.changes.items.len);
    try testing.expectEqual(Recorder.Change{ .now = .{ .cycle = 0, .ps = 0 }, .name = "GPIO1", .value = 1 }, recorder.changes.items[0]);
    try testing.expectEqual(@as(u64, 0), recorder.changes.items[1].value);
    try testing.expectEqual(@as(u64, 5), recorder.changes.items[2].value);
}

test "unknown signal" {
    var cycles: u64 = 0;
    var time: timebase.TimeBase = .init(&cycles, 100_000_000);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    var recorder: Recorder = .{};
    var dispatcher: Dispatcher = .{};
    defer dispatcher.deinit(testing.allocator);
    defer dispatcher.entries.deinit(testing.allocator);
    try dispatcher.add(testing.allocator, "gpio", "GPIO1", recorder.tap());
    try testing.expectError(error.UnknownSignal, dispatcher.connect(testing.allocator, &bus));
}
