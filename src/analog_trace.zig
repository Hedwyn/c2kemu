//! Traced signals of the analog inputs of a board (`analog.A2`): the
//! quantities a plant, a lockstep master or the UI feeds to the ADC pins, shown
//! in waveform exports and the sample stream on the time axis of the PWM edges.
//!
//! The board is built before the trace bus exists: the registry keeps the
//! signals until the bus is known (`connect`). Values are signed integers in
//! micro-units of the quantity of the pin (microvolts, or micro-amperes and so
//! on when the pin has a scale), the unit the lockstep master supplies them in.
//! An input driven by a queue of changes (`lockstep.inputs.AnalogInput`) hands
//! its changes over when the run reaches their time stamp (`Registry.flush`,
//! once per run slice), so that they join the events of the slice that
//! contains them and the stream keeps its time order. A stimulus that is a
//! function of time (`[analog]` script, plugin) has no changes to report: the
//! ADC reports its value when a conversion samples it.
//!
//! @date: 09.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const trace = @import("trace.zig");

/// Micro-units to units.
pub const unit_scale: f64 = 1e-6;

/// Source of changes the registry asks, once per slice, to report those due.
pub const Feeder = struct {
    ptr: *anyopaque,
    /// Reports the changes stamped at or before `up_to_ps`.
    call: *const fn (ptr: *anyopaque, up_to_ps: u64) void,
};

pub const Signal = struct {
    /// Pin as the board names it (`A2`).
    name: []const u8,
    /// Unit of the quantity (`V`, `A`).
    unit: []const u8,
    /// Value before the first change.
    initial: i64,
    /// Set by `Registry.connect`.
    id: trace.SignalId = 0,
    bus: ?*trace.Bus = null,
    /// Last value reported; null when nobody listened to it.
    last: ?i64 = null,
    feeder: ?Feeder = null,

    /// Whether a subscriber receives the signal now. Nothing is computed for
    /// an unwatched signal.
    pub fn live(self: *const Signal) bool {
        const bus = self.bus orelse return false;
        return bus.started and bus.isSelected(self.id);
    }

    /// Reports `value` from time `ps`, unless it is the one already shown.
    pub fn publish(self: *Signal, ps: u64, value: i64) void {
        if (!self.live()) {
            self.last = null;
            return;
        }
        if (self.last) |last| if (last == value) return;
        self.last = value;
        const bus = self.bus.?;
        bus.publishAt(self.id, @bitCast(value), bus.time_base.cycleAt(ps), ps);
    }
};

pub const Registry = struct {
    signals: std.ArrayList(*Signal) = .empty,

    /// Adds the signal of pin `name`. Both strings must outlive the registry.
    pub fn add(self: *Registry, gpa: std.mem.Allocator, name: []const u8, unit: []const u8, initial: i64) !*Signal {
        const signal = try gpa.create(Signal);
        errdefer gpa.destroy(signal);
        signal.* = .{ .name = name, .unit = unit, .initial = initial, .last = initial };
        try self.signals.append(gpa, signal);
        return signal;
    }

    /// Registers the signals on `bus`, which must not have begun.
    pub fn connect(self: *Registry, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        for (self.signals.items) |signal| {
            signal.id = try bus.register(gpa, .{
                .scope = "analog",
                .name = signal.name,
                .width = 64,
                .kind = .real,
                .signed = true,
                .initial = @bitCast(signal.initial),
                .unit = signal.unit,
                .scale = unit_scale,
            });
            signal.bus = bus;
        }
    }

    /// Reports the changes of the inputs stamped at or before `up_to_ps`.
    pub fn flush(self: *const Registry, up_to_ps: u64) void {
        for (self.signals.items) |signal| if (signal.feeder) |feeder| feeder.call(feeder.ptr, up_to_ps);
    }
};

const testing = std.testing;

test "signal: published once per change, only while selected" {
    var cycles: u64 = 0;
    var time: @import("timebase.zig").TimeBase = .init(&cycles, 100_000_000);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    var registry: Registry = .{};
    defer {
        for (registry.signals.items) |signal| testing.allocator.destroy(signal);
        registry.signals.deinit(testing.allocator);
    }
    const signal = try registry.add(testing.allocator, "A2", "A", 5);
    try registry.connect(testing.allocator, &bus);
    var buffer: [8]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    const subscriber = try bus.subscribeAt(testing.allocator, .{ .ring = &ring });
    try bus.begin(testing.allocator);
    try testing.expectEqual("analog", bus.signals.items[signal.id].scope);
    try testing.expectEqual(@as(u64, 5), bus.signals.items[signal.id].initial);
    cycles = 1000;
    signal.publish(100_000, 7);
    signal.publish(200_000, 7);
    signal.publish(300_000, -3);
    try testing.expectEqual(2, ring.readable().len);
    try testing.expectEqual(-3, @as(i64, @bitCast(ring.readable()[1].value)));
    // Unselected: nothing is kept, the value shows again once selected.
    bus.select(subscriber, &.{});
    signal.publish(400_000, -3);
    bus.select(subscriber, &.{signal.id});
    signal.publish(500_000, -3);
    try testing.expectEqual(3, ring.readable().len);
}
