//! Pin stimuli given by the master of a lockstep session: levels of GPIO pins
//! and voltages of analog pins, each applied from the time stamp the master
//! gave it.
//!
//! They plug into the device the way the board file stimuli do: a GPIO input
//! is a `gpio_input.Driver` (levels and the time of the next change, which
//! bounds the CPU slices), an analog input a `analog.Driver` (voltage and its
//! trend, which the comparators use to predict their trips). The master queues
//! changes with `push`; nothing here knows how they arrived.
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const analog = @import("../analog.zig");
const analog_trace = @import("../analog_trace.zig");
const gpio_input = @import("../gpio_input.zig");

const ps_per_s: i128 = 1_000_000_000_000;

/// Analog changes are kept for this long after their time stamp: devices
/// settle some of their work (ADC conversions) later than it happens, and ask
/// for the voltage at the time it did.
pub const retain_ps: u64 = 10_000_000_000;

/// Level of a GPIO pin over time: low until the first change.
pub const GpioInput = struct {
    gpa: std.mem.Allocator,
    /// Changes not applied yet, by time stamp; consumed from `head`.
    edges: std.ArrayList(Edge) = .empty,
    head: usize = 0,
    level_now: bool = false,
    /// Time stamp of the last change queued.
    last_stamp_ps: u64 = 0,

    const Edge = struct { stamp_ps: u64, level: bool };

    /// Queues the level `level` from `stamp_ps`, which must not precede the
    /// previous change.
    pub fn push(self: *GpioInput, stamp_ps: u64, high: bool) !void {
        std.debug.assert(stamp_ps >= self.last_stamp_ps);
        self.last_stamp_ps = stamp_ps;
        if (self.head == self.edges.items.len) {
            self.edges.clearRetainingCapacity();
            self.head = 0;
        }
        try self.edges.append(self.gpa, .{ .stamp_ps = stamp_ps, .level = high });
    }

    pub fn level(self: *GpioInput, now: gpio_input.Time) bool {
        while (self.head < self.edges.items.len and self.edges.items[self.head].stamp_ps <= now.ps) {
            self.level_now = self.edges.items[self.head].level;
            self.head += 1;
        }
        return self.level_now;
    }

    /// Time stamp of the oldest change not applied yet. At or before `now`
    /// when `level` has not been asked for it yet.
    pub fn nextEdgePs(self: *GpioInput, now: gpio_input.Time) ?u64 {
        _ = now;
        return if (self.head < self.edges.items.len) self.edges.items[self.head].stamp_ps else null;
    }

    pub fn driver(self: *GpioInput) gpio_input.Driver {
        return .of(GpioInput, self);
    }
};

/// Voltage of an analog pin over time: mid-scale until the first change, then
/// the last value given, held (zero-order) unless the master gave a slope.
pub const AnalogInput = struct {
    gpa: std.mem.Allocator,
    /// By time stamp, equal stamps in the order they were queued.
    points: std.ArrayList(Point) = .empty,
    /// End of the current grant: no change is queued before it from now on.
    horizon_ps: u64 = 0,
    /// Value before the first change: mid-scale at the pin, so in micro-units
    /// of the quantity when the pin has a scale.
    idle: i64 = analog.idle_uv,
    /// Traced signal of the pin, null when the board does not trace it.
    signal: ?*analog_trace.Signal = null,
    /// Points before this index have been reported to `signal`.
    reported: usize = 0,

    pub const Point = struct {
        stamp_ps: u64,
        uv: i64,
        /// Microvolts per second.
        slope_uv_per_s: i64,
        /// The slope holds up to here: the end of the grant that carried it.
        end_ps: u64,
    };

    /// Queues `uv` from `stamp_ps`, with `slope_uv_per_s` up to `end_ps`
    /// (never before the stamp).
    pub fn push(self: *AnalogInput, stamp_ps: u64, uv: i64, slope_uv_per_s: i64, end_ps: u64) !void {
        try self.points.append(self.gpa, .{
            .stamp_ps = stamp_ps,
            .uv = uv,
            .slope_uv_per_s = slope_uv_per_s,
            .end_ps = @max(end_ps, stamp_ps),
        });
    }

    /// Reports to the traced signal the points stamped at or before `up_to_ps`,
    /// with the value the device sees from the stamp (the slope is not
    /// sampled). Called once the run has reached `up_to_ps`.
    pub fn reportDue(self: *AnalogInput, up_to_ps: u64) void {
        const signal = self.signal orelse return;
        if (self.reported >= self.points.items.len) return;
        const end = if (self.indexAt(up_to_ps)) |index| index + 1 else 0;
        if (end <= self.reported) return;
        for (self.points.items[self.reported..end]) |point| signal.publish(point.stamp_ps, point.uv);
        self.reported = end;
    }

    fn reportDueOf(ptr: *anyopaque, up_to_ps: u64) void {
        const self: *AnalogInput = @ptrCast(@alignCast(ptr));
        self.reportDue(up_to_ps);
    }

    /// Hooks the input to `signal`: the registry asks it for its changes.
    pub fn trace(self: *AnalogInput, signal: *analog_trace.Signal) void {
        self.signal = signal;
        signal.feeder = .{ .ptr = self, .call = reportDueOf };
    }

    /// Index of the last point whose stamp is at or before `at_ps`.
    fn indexAt(self: *const AnalogInput, at_ps: u64) ?usize {
        var low: usize = 0;
        var high: usize = self.points.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.points.items[middle].stamp_ps <= at_ps) low = middle + 1 else high = middle;
        }
        return if (low == 0) null else low - 1;
    }

    fn valueOf(point: Point, at_ps: u64) i64 {
        if (point.slope_uv_per_s == 0) return point.uv;
        const elapsed_ps: i128 = @min(at_ps, point.end_ps) - point.stamp_ps;
        const drift = @divTrunc(@as(i128, point.slope_uv_per_s) * elapsed_ps, ps_per_s);
        return std.math.cast(i64, @as(i128, point.uv) + drift) orelse if (drift < 0) std.math.minInt(i64) else std.math.maxInt(i64);
    }

    pub fn microvolts(self: *AnalogInput, now_ps: u64, pin: [*:0]const u8) i64 {
        _ = pin;
        const index = self.indexAt(now_ps) orelse return self.idle;
        return valueOf(self.points.items[index], now_ps);
    }

    pub fn trend(self: *AnalogInput, now_ps: u64, pin: [*:0]const u8) analog.Trend {
        _ = pin;
        // Past the grant, what comes is not known yet.
        if (now_ps >= self.horizon_ps) return .{ .slope = 0, .until_ps = now_ps +| 1 };
        const index = self.indexAt(now_ps);
        var until_ps = self.horizon_ps;
        var slope: f64 = 0;
        if (index) |i| {
            const point = self.points.items[i];
            if (point.slope_uv_per_s != 0 and now_ps < point.end_ps) {
                slope = @as(f64, @floatFromInt(point.slope_uv_per_s)) / @as(f64, @floatFromInt(ps_per_s));
                until_ps = @min(until_ps, point.end_ps);
            }
        }
        const next = if (index) |i| i + 1 else 0;
        if (next < self.points.items.len) until_ps = @min(until_ps, self.points.items[next].stamp_ps);
        return .{ .slope = slope, .until_ps = until_ps };
    }

    /// Forgets what no query before `before_ps` can need: the points whose
    /// successor is stamped at or before it. Acts once half the points qualify,
    /// so that the cost of the move is amortized.
    pub fn prune(self: *AnalogInput, before_ps: u64) void {
        const index = self.indexAt(before_ps) orelse return;
        if (index == 0 or index * 2 < self.points.items.len) return;
        const kept = self.points.items.len - index;
        std.mem.copyForwards(Point, self.points.items[0..kept], self.points.items[index..]);
        self.points.shrinkRetainingCapacity(kept);
        self.reported -|= index;
    }

    pub fn driver(self: *AnalogInput) analog.Driver {
        return .of(AnalogInput, self);
    }
};

const testing = std.testing;

test "gpio input: low until the first change, edges bound by their stamp" {
    var input: GpioInput = .{ .gpa = testing.allocator };
    defer input.edges.deinit(testing.allocator);
    const origin: gpio_input.Time = .{ .cycle = 0, .ps = 0 };
    try testing.expect(!input.level(origin));
    try testing.expectEqual(null, input.nextEdgePs(origin));
    try input.push(100, true);
    try input.push(300, false);
    try testing.expectEqual(@as(?u64, 100), input.nextEdgePs(origin));
    try testing.expect(!input.level(.{ .cycle = 0, .ps = 99 }));
    try testing.expect(input.level(.{ .cycle = 0, .ps = 100 }));
    try testing.expectEqual(@as(?u64, 300), input.nextEdgePs(.{ .cycle = 0, .ps = 100 }));
    try testing.expect(!input.level(.{ .cycle = 0, .ps = 5_000 }));
    try testing.expectEqual(null, input.nextEdgePs(.{ .cycle = 0, .ps = 5_000 }));
    // A change queued after the queue ran empty.
    try input.push(6_000, true);
    try testing.expectEqual(@as(?u64, 6_000), input.nextEdgePs(.{ .cycle = 0, .ps = 5_000 }));
}

test "analog input: idle until the first change, zero-order hold" {
    var input: AnalogInput = .{ .gpa = testing.allocator, .horizon_ps = 1_000 };
    defer input.points.deinit(testing.allocator);
    try testing.expectEqual(analog.idle_uv, input.microvolts(0, "A2"));
    try input.push(100, 500_000, 0, 1_000);
    try input.push(400, 700_000, 0, 1_000);
    try testing.expectEqual(analog.idle_uv, input.microvolts(99, "A2"));
    try testing.expectEqual(@as(i64, 500_000), input.microvolts(100, "A2"));
    try testing.expectEqual(@as(i64, 500_000), input.microvolts(399, "A2"));
    try testing.expectEqual(@as(i64, 700_000), input.microvolts(400, "A2"));
    try testing.expectEqual(@as(i64, 700_000), input.microvolts(900_000, "A2"));
    // The trend holds up to the next change, then to the end of the grant.
    const flat = input.trend(100, "A2");
    try testing.expectEqual(@as(f64, 0), flat.slope);
    try testing.expectEqual(@as(?u64, 400), flat.until_ps);
    try testing.expectEqual(@as(?u64, 1_000), input.trend(400, "A2").until_ps);
}

test "analog input: slope holds to the end of its grant, then the value stays" {
    var input: AnalogInput = .{ .gpa = testing.allocator, .horizon_ps = 2_000_000 };
    defer input.points.deinit(testing.allocator);
    // 1 uV/ps (1e12 uV/s) from 1 us on, until 2 us.
    try input.push(1_000_000, 1_000_000, 1_000_000_000_000, 2_000_000);
    try testing.expectEqual(@as(i64, 1_000_000), input.microvolts(1_000_000, "A2"));
    try testing.expectEqual(@as(i64, 1_500_000), input.microvolts(1_500_000, "A2"));
    try testing.expectEqual(@as(i64, 2_000_000), input.microvolts(2_000_000, "A2"));
    try testing.expectEqual(@as(i64, 2_000_000), input.microvolts(9_000_000, "A2"));
    const ramp = input.trend(1_200_000, "A2");
    try testing.expectApproxEqAbs(@as(f64, 1.0), ramp.slope, 1e-12);
    try testing.expectEqual(@as(?u64, 2_000_000), ramp.until_ps);
    // Past the grant: nothing known, polled.
    const past = input.trend(2_000_005, "A2");
    try testing.expectEqual(@as(f64, 0), past.slope);
    try testing.expectEqual(@as(?u64, 2_000_006), past.until_ps);
}

test "analog input: a stamp past the grant end carries no slope" {
    var input: AnalogInput = .{ .gpa = testing.allocator, .horizon_ps = 1_000 };
    defer input.points.deinit(testing.allocator);
    try input.push(5_000, 100, 1_000_000_000_000, 1_000);
    try testing.expectEqual(@as(i64, 100), input.microvolts(9_000, "A2"));
}

test "analog input: prune keeps the value held at the horizon of the past" {
    var input: AnalogInput = .{ .gpa = testing.allocator, .horizon_ps = 1_000 };
    defer input.points.deinit(testing.allocator);
    for (0..10) |i| try input.push(i * 100, @intCast(i * 1_000), 0, 1_000);
    input.prune(150);
    try testing.expectEqual(@as(usize, 10), input.points.items.len);
    input.prune(550);
    try testing.expectEqual(@as(usize, 5), input.points.items.len);
    try testing.expectEqual(@as(i64, 5_000), input.microvolts(550, "A2"));
    try testing.expectEqual(@as(i64, 9_000), input.microvolts(5_000, "A2"));
}

test "analog input: the traced signal carries the master's values at its stamps, slopes not sampled" {
    const trace = @import("../trace.zig");
    var cycles: u64 = 0;
    var time: @import("../timebase.zig").TimeBase = .init(&cycles, 100_000_000);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    var registry: analog_trace.Registry = .{};
    defer {
        for (registry.signals.items) |signal| testing.allocator.destroy(signal);
        registry.signals.deinit(testing.allocator);
    }
    var input: AnalogInput = .{ .gpa = testing.allocator, .horizon_ps = 10_000_000 };
    defer input.points.deinit(testing.allocator);
    input.trace(try registry.add(testing.allocator, "A2", "A", input.idle));
    try registry.connect(testing.allocator, &bus);
    var buffer: [64]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(testing.allocator, .{ .ring = &ring });
    try bus.begin(testing.allocator);
    cycles = 2_000;
    // Stamps ahead of the time the run has reached, one with a slope.
    try input.push(1_000_000, 100, 0, 10_000_000);
    try input.push(4_000_000, 250, 1_000_000_000_000, 10_000_000);
    try input.push(4_000_000, 250, 0, 10_000_000);
    try input.push(9_000_000, -40, 0, 10_000_000);
    registry.flush(3_000_000);
    try testing.expectEqual(1, ring.readable().len);
    registry.flush(4_000_000);
    registry.flush(4_000_000);
    registry.flush(10_000_000);
    const events = ring.readable();
    // The repeated 250 is not reported again.
    try testing.expectEqual(3, events.len);
    const expected = [_]struct { ps: u64, value: i64 }{ .{ .ps = 1_000_000, .value = 100 }, .{ .ps = 4_000_000, .value = 250 }, .{ .ps = 9_000_000, .value = -40 } };
    for (events, expected) |event, want| {
        try testing.expectEqual(want.ps, event.time_ps);
        try testing.expectEqual(want.value, @as(i64, @bitCast(event.value)));
    }
    // Pruning keeps the count of what was reported.
    for (0..40) |i| try input.push(20_000_000 + i * 1_000, @intCast(i), 0, 10_000_000);
    registry.flush(20_030_000);
    input.prune(20_025_000);
    registry.flush(30_000_000);
    try testing.expectEqual(3 + 40, ring.readable().len);
}
