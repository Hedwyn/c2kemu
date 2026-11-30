//! Signals that plugins publish on the trace bus, next to the device's: a
//! plant model's inductor current or temperature, shown in waveform exports
//! and the sample stream on the time axis of the PWM edges.
//!
//! The board is built before the bus exists, while a plugin registers its
//! signals when its instance is created: the registry keeps them until the
//! bus is known (`connect`). Values are signed integers in a unit the signal
//! name states (`il1_mA`), as for the analog taps. A plugin reports a value
//! with the time it applies to, which usually falls before the end of the run
//! slice (plugins hear of device events after the slice): stream consumers
//! get them in time order (`data_backends/watch.zig`).
//!
//! @date: 30.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const trace = @import("trace.zig");

pub const Entry = struct {
    /// Model name of the plugin (`buck_plant`).
    scope: []const u8,
    name: []const u8,
    /// Set by `connect`.
    id: trace.SignalId = 0,
    bus: ?*trace.Bus = null,

    /// Reports `value` as of the cycle and time given. Nothing before the
    /// bus has begun, or when the board is not run on a bus.
    pub fn publish(self: *const Entry, cycle: u64, ps: u64, value: i64) void {
        const bus = self.bus orelse return;
        if (!bus.started) return;
        bus.publishAt(self.id, @bitCast(value), cycle, ps);
    }
};

pub const Registry = struct {
    entries: std.ArrayList(*Entry) = .empty,

    /// Adds signal `name` of `scope`. Both must outlive the registry.
    pub fn add(self: *Registry, gpa: std.mem.Allocator, scope: []const u8, name: []const u8) !*Entry {
        const entry = try gpa.create(Entry);
        errdefer gpa.destroy(entry);
        entry.* = .{ .scope = scope, .name = name };
        try self.entries.append(gpa, entry);
        return entry;
    }

    /// Registers the signals on `bus`, which must not have begun.
    pub fn connect(self: *Registry, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        for (self.entries.items) |entry| {
            entry.id = try bus.register(gpa, .{ .scope = entry.scope, .name = entry.name, .width = 64, .kind = .real, .signed = true });
            entry.bus = bus;
        }
    }
};

const testing = std.testing;

test "signals are registered on the bus and publish with the time given" {
    var cycles: u64 = 0;
    var time: @import("timebase.zig").TimeBase = .init(&cycles, 100_000_000);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    var registry: Registry = .{};
    defer {
        for (registry.entries.items) |entry| testing.allocator.destroy(entry);
        registry.entries.deinit(testing.allocator);
    }
    const entry = try registry.add(testing.allocator, "plant", "il_mA");
    // Not on a bus yet: ignored.
    entry.publish(0, 0, 5);
    try registry.connect(testing.allocator, &bus);
    var buffer: [4]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(testing.allocator, .{ .ring = &ring });
    entry.publish(0, 0, 5);
    try bus.begin(testing.allocator);
    cycles = 100;
    entry.publish(40, 400_000, -7);
    const events = ring.readable();
    try testing.expectEqual(1, events.len);
    try testing.expectEqual(400_000, events[0].time_ps);
    try testing.expectEqual(-7, @as(i64, @bitCast(events[0].value)));
    try testing.expectEqualStrings("il_mA", bus.signals.items[entry.id].name);
}
