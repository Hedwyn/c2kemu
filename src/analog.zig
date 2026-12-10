//! Analog input stimuli: the voltages the ADC pins see, as described by the
//! board file `[analog]` section.
//!
//! Firmware reads sensors through the ADC; without a model of the circuit
//! around the device, the board file says what each analog pin carries over
//! emulated time: a constant, a repeating ramp, a table of points or a plugin,
//! with optional noise. A pin nobody describes sits at mid-scale.
//!
//! Pins are named after the ADC channels they feed (`A0`, `B15`). Several
//! channels can share one pin (`A2/B6` on F28004x): the device lists these
//! groups, and a stimulus on any member applies to all of them. Voltages are
//! in microvolts; the ADC full scale is 3.3 V.
//!
//! A pin can carry a `Scale` (board file `[analog_scale]`): the circuit between
//! the quantity of interest (a bus voltage behind a divider, a current behind
//! a sense amplifier) and the pin. The values of its stimulus are then micro-
//! units of that quantity, and the pin voltage follows from the scale, clamped
//! to the ADC span.
//!
//! @date: 17.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const analog_trace = @import("analog_trace.zig");

/// ADC reference span: 0 V to `full_scale_uv`.
pub const full_scale_uv: i64 = 3_300_000;

/// Voltage of a pin nothing is connected to.
pub const idle_uv: i64 = full_scale_uv / 2;

/// Conditioning between a quantity and its pin: `pin_V = offset + quantity * gain`.
pub const Scale = struct {
    /// Unit of the quantity (`V`, `A`).
    unit: []const u8,
    /// Volts at the pin per unit of the quantity.
    gain: f64,
    /// Volts at the pin for a null quantity.
    offset: f64 = 0,

    /// Pin voltage in microvolts for `micro_units` of the quantity, held to
    /// the ADC span.
    pub fn pinMicrovolts(self: Scale, micro_units: i64) i64 {
        const volts_uv = self.offset * 1e6 + @as(f64, @floatFromInt(micro_units)) * self.gain;
        const clamped = std.math.clamp(volts_uv, 0, @as(f64, @floatFromInt(full_scale_uv)));
        return @intFromFloat(@round(clamped));
    }

    /// Micro-units of the quantity that put the pin at `pin_uv`.
    pub fn microUnits(self: Scale, pin_uv: i64) i64 {
        return @intFromFloat(@round((@as(f64, @floatFromInt(pin_uv)) - self.offset * 1e6) / self.gain));
    }
};

/// Time stamp and value of a table point: microvolts of the pin, or micro-units
/// of the quantity on a scaled pin.
pub const Point = struct { time_ps: u64, uv: i64 };

/// How the noise-free voltage of a stimulus evolves from a time on.
pub const Trend = struct {
    /// Microvolts per picosecond.
    slope: f64,
    /// Time up to which the slope holds, null when it holds for ever.
    until_ps: ?u64,
};

/// Plugin giving the voltage of one pin. Queries come from the ADC at the end
/// of the sample window and from the comparators, in no guaranteed time order.
pub const Driver = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Voltage of `pin` at `now_ps`, in microvolts.
        microvolts: *const fn (ptr: *anyopaque, now_ps: u64, pin: [*:0]const u8) i64,
        /// Slope of the voltage at `now_ps` and how long it holds.
        trend: *const fn (ptr: *anyopaque, now_ps: u64, pin: [*:0]const u8) Trend,
    };

    /// Driver of `ptr`, whose type has `microvolts(now_ps, pin)` and
    /// `trend(now_ps, pin)`.
    pub fn of(comptime T: type, ptr: *T) Driver {
        const adapter = struct {
            fn microvolts(p: *anyopaque, now_ps: u64, pin: [*:0]const u8) i64 {
                const self: *T = @ptrCast(@alignCast(p));
                return self.microvolts(now_ps, pin);
            }
            fn trendOf(p: *anyopaque, now_ps: u64, pin: [*:0]const u8) Trend {
                const self: *T = @ptrCast(@alignCast(p));
                return self.trend(now_ps, pin);
            }
            const table: VTable = .{ .microvolts = microvolts, .trend = trendOf };
        };
        return .{ .ptr = ptr, .vtable = &adapter.table };
    }
};

pub const Source = union(enum) {
    constant: i64,
    /// Sawtooth from `from_uv` to `to_uv` every `period_ps`.
    ramp: struct { from_uv: i64, to_uv: i64, period_ps: u64 },
    /// Linear interpolation between points sorted by time; the first and last
    /// values hold outside the table.
    table: []const Point,
    /// Voltage given by a plugin, which is told the pin it serves.
    plugin: struct { driver: Driver, pin: [:0]const u8 },
};

pub const Entry = struct {
    /// Pin group (`A2/B6`) or single channel (`A5`) the stimulus applies to.
    pin: []const u8,
    /// Values of the source are microvolts at the pin, or micro-units of the
    /// quantity when the pin has a scale.
    source: Source,
    scale: ?Scale = null,
    /// Peak of the uniform noise added to every sample.
    noise_uv: u32 = 0,
    /// The ADC asks the run to stop where a conversion of this pin begins
    /// (`Memory.run_stop`), so that a lockstep master can refresh the voltage
    /// before the sample is taken.
    sample_stop: bool = false,
    /// Traced signal of a stimulus that is a function of time: the ADC reports
    /// its value (noise excluded) when a conversion samples it. Null for
    /// inputs fed by changes, which report them themselves.
    signal: ?*analog_trace.Signal = null,

    /// Voltage of the pin at `time_ps`, noise excluded, in microvolts.
    pub fn pinMicrovolts(self: Entry, time_ps: u64) i64 {
        const raw = evaluate(self.source, time_ps);
        return if (self.scale) |scale| scale.pinMicrovolts(raw) else raw;
    }

    /// Slope of the pin voltage (see `trend`), in microvolts per picosecond.
    /// A scaled pin holds its clamp value outside the ADC span; the slope
    /// then still follows the quantity, which only makes a caller look at
    /// the pin more often.
    pub fn pinTrend(self: Entry, time_ps: u64) Trend {
        const raw = trend(self.source, time_ps);
        const scale = self.scale orelse return raw;
        return .{ .slope = raw.slope * scale.gain, .until_ps = raw.until_ps };
    }
};

pub const Analog = struct {
    seed: u64 = 0,
    entries: []const Entry = &.{},

    /// Voltage on the pin of channel `channel` of ADC `adc` (0 = A) at time
    /// `time_ps`, in microvolts.
    pub fn microvolts(self: *const Analog, adc: u8, channel: u8, time_ps: u64) i64 {
        return self.entryMicrovolts(self.channelEntry(adc, channel), time_ps);
    }

    /// Whether conversions of channel `channel` of ADC `adc` stop the run
    /// (`Entry.sample_stop`).
    pub fn stopsSampling(self: *const Analog, adc: u8, channel: u8) bool {
        const entry = self.channelEntry(adc, channel) orelse return false;
        return entry.sample_stop;
    }

    /// Stimulus of channel `channel` of ADC `adc` (0 = A), null when nobody
    /// describes it. Matches pin names: callers converting often look it up
    /// once and keep it.
    pub fn channelEntry(self: *const Analog, adc: u8, channel: u8) ?*const Entry {
        if (adc >= adc_count or channel >= channel_count) return null;
        return self.find(channel_names[adc][channel]);
    }

    /// Voltage on the pin that carries channel `name` (`B6`) at time `time_ps`.
    pub fn pinMicrovolts(self: *const Analog, name: []const u8, time_ps: u64) i64 {
        return self.entryMicrovolts(self.find(name), time_ps);
    }

    /// Voltage on the pin of `entry` at time `time_ps`, noise included;
    /// mid-scale without a stimulus.
    pub fn entryMicrovolts(self: *const Analog, stimulus: ?*const Entry, time_ps: u64) i64 {
        const entry = stimulus orelse return idle_uv;
        var uv = entry.pinMicrovolts(time_ps);
        if (entry.noise_uv != 0) uv += self.noise(entry.pin, time_ps, entry.noise_uv);
        return uv;
    }

    /// Stimulus of the pin that carries channel `name`, null when nobody
    /// describes it.
    pub fn find(self: *const Analog, name: []const u8) ?*const Entry {
        for (self.entries) |*entry| {
            if (memberOf(entry.pin, name)) return entry;
        }
        return null;
    }

    /// Deterministic noise: a function of the seed, the pin and the time only,
    /// not of how often or in which order samples are taken.
    fn noise(self: *const Analog, pin: []const u8, time_ps: u64, peak_uv: u32) i64 {
        var hash = std.hash.Wyhash.init(self.seed);
        hash.update(pin);
        hash.update(std.mem.asBytes(&time_ps));
        const span: u64 = 2 * @as(u64, peak_uv) + 1;
        return @as(i64, @intCast(hash.final() % span)) - peak_uv;
    }
};

/// ADCs (A to D) and channels per ADC (5-bit channel select) that pins are
/// named after.
pub const adc_count = 4;
pub const channel_count = 32;

/// Pin name (`B6`) of each channel, by ADC (0 = A) and channel.
const channel_names = blk: {
    var names: [adc_count][channel_count][]const u8 = undefined;
    for (0..adc_count) |adc| {
        const letter = [_]u8{'A' + adc};
        for (0..channel_count) |channel| {
            const digits = if (channel < 10) [_]u8{'0' + channel} else [_]u8{ '0' + channel / 10, '0' + channel % 10 };
            names[adc][channel] = &(letter ++ digits);
        }
    }
    const final = names;
    break :blk final;
};

/// Whether `name` (`B6`) is a member of the `/`-separated pin group `group`.
pub fn memberOf(group: []const u8, name: []const u8) bool {
    var members = std.mem.splitScalar(u8, group, '/');
    while (members.next()) |member| {
        if (std.ascii.eqlIgnoreCase(member, name)) return true;
    }
    return false;
}

pub fn evaluate(source: Source, time_ps: u64) i64 {
    switch (source) {
        .plugin => |plugin| return plugin.driver.vtable.microvolts(plugin.driver.ptr, time_ps, plugin.pin.ptr),
        .constant => |uv| return uv,
        .ramp => |ramp| {
            if (ramp.period_ps == 0) return ramp.from_uv;
            const phase: i128 = time_ps % ramp.period_ps;
            const span: i128 = ramp.to_uv - ramp.from_uv;
            return ramp.from_uv + @as(i64, @intCast(@divTrunc(span * phase, ramp.period_ps)));
        },
        .table => |points| {
            if (points.len == 0) return idle_uv;
            if (time_ps <= points[0].time_ps) return points[0].uv;
            for (points[1..], points[0 .. points.len - 1]) |next, previous| {
                if (time_ps > next.time_ps) continue;
                const width: i128 = next.time_ps - previous.time_ps;
                if (width == 0) return next.uv;
                const span: i128 = next.uv - previous.uv;
                const phase: i128 = time_ps - previous.time_ps;
                return previous.uv + @as(i64, @intCast(@divTrunc(span * phase, width)));
            }
            return points[points.len - 1].uv;
        },
    }
}

/// Slope of `source` at `time_ps` and how long it lasts: a ramp holds its
/// slope until it wraps, a table until the end of its segment, a plugin as it
/// declares (a slope that does not hold past `time_ps` is polled every cycle).
pub fn trend(source: Source, time_ps: u64) Trend {
    switch (source) {
        .plugin => |plugin| {
            const declared = plugin.driver.vtable.trend(plugin.driver.ptr, time_ps, plugin.pin.ptr);
            if (!std.math.isFinite(declared.slope)) return .{ .slope = 0, .until_ps = time_ps +| 1 };
            const until = declared.until_ps orelse return declared;
            return .{ .slope = declared.slope, .until_ps = @max(until, time_ps +| 1) };
        },
        .constant => return .{ .slope = 0, .until_ps = null },
        .ramp => |ramp| {
            if (ramp.period_ps == 0) return .{ .slope = 0, .until_ps = null };
            const span: f64 = @floatFromInt(ramp.to_uv - ramp.from_uv);
            const slope = span / @as(f64, @floatFromInt(ramp.period_ps));
            return .{ .slope = slope, .until_ps = time_ps - time_ps % ramp.period_ps + ramp.period_ps };
        },
        .table => |points| {
            if (points.len == 0 or time_ps >= points[points.len - 1].time_ps) return .{ .slope = 0, .until_ps = null };
            if (time_ps < points[0].time_ps) return .{ .slope = 0, .until_ps = points[0].time_ps };
            for (points[1..], points[0 .. points.len - 1]) |next, previous| {
                if (time_ps >= next.time_ps) continue;
                const width: f64 = @floatFromInt(next.time_ps - previous.time_ps);
                const span: f64 = @floatFromInt(next.uv - previous.uv);
                return .{ .slope = span / width, .until_ps = next.time_ps };
            }
            return .{ .slope = 0, .until_ps = null };
        },
    }
}

/// Plugin stand-in for tests: a ramp of `to_uv` over `period_ps` that records
/// the last time it was asked for a voltage, with or without a slope to offer.
pub const RampDriver = struct {
    to_uv: i64,
    period_ps: u64,
    with_slope: bool,
    last_query_ps: u64 = 0,

    pub fn microvolts(self: *RampDriver, now_ps: u64, _: [*:0]const u8) i64 {
        self.last_query_ps = now_ps;
        return evaluate(.{ .ramp = .{ .from_uv = 0, .to_uv = self.to_uv, .period_ps = self.period_ps } }, now_ps);
    }

    pub fn trend(self: *RampDriver, now_ps: u64, _: [*:0]const u8) Trend {
        if (!self.with_slope) return .{ .slope = 0, .until_ps = now_ps + 1 };
        return analog_trend(.{ .ramp = .{ .from_uv = 0, .to_uv = self.to_uv, .period_ps = self.period_ps } }, now_ps);
    }
};

const analog_trend = trend;

const testing = std.testing;

test "unconnected pins sit at mid-scale" {
    const analog: Analog = .{};
    try testing.expectEqual(idle_uv, analog.microvolts(0, 3, 0));
}

test "channel entries: by pin name, in groups, none outside the channels" {
    const analog: Analog = .{ .entries = &.{
        .{ .pin = "A2/B12", .source = .{ .constant = 1_000_000 } },
        .{ .pin = "D31", .source = .{ .constant = 2_000_000 } },
    } };
    try testing.expectEqual(&analog.entries[0], analog.channelEntry(0, 2).?);
    try testing.expectEqual(&analog.entries[0], analog.channelEntry(1, 12).?);
    try testing.expectEqual(&analog.entries[1], analog.channelEntry(3, 31).?);
    try testing.expectEqual(null, analog.channelEntry(1, 1));
    try testing.expectEqual(null, analog.channelEntry(0, 32));
    try testing.expectEqual(null, analog.channelEntry(4, 2));
}

test "a stimulus on a pin group applies to every channel of the group" {
    const analog: Analog = .{ .entries = &.{.{ .pin = "A2/B6", .source = .{ .constant = 1_000_000 } }} };
    try testing.expectEqual(1_000_000, analog.microvolts(0, 2, 0));
    try testing.expectEqual(1_000_000, analog.microvolts(1, 6, 0));
    try testing.expectEqual(idle_uv, analog.microvolts(1, 2, 0));
}

test "ramp repeats, table interpolates and holds its ends" {
    const analog: Analog = .{ .entries = &.{
        .{ .pin = "A0", .source = .{ .ramp = .{ .from_uv = 0, .to_uv = 3_000_000, .period_ps = 1000 } } },
        .{ .pin = "A1", .source = .{ .table = &.{ .{ .time_ps = 100, .uv = 1000 }, .{ .time_ps = 200, .uv = 3000 } } } },
    } };
    try testing.expectEqual(1_500_000, analog.microvolts(0, 0, 500));
    try testing.expectEqual(1_500_000, analog.microvolts(0, 0, 1500));
    try testing.expectEqual(1000, analog.microvolts(0, 1, 0));
    try testing.expectEqual(2000, analog.microvolts(0, 1, 150));
    try testing.expectEqual(3000, analog.microvolts(0, 1, 5000));
}

test "noise is bounded and repeatable" {
    const analog: Analog = .{ .seed = 7, .entries = &.{.{ .pin = "A0", .source = .{ .constant = 1_000_000 }, .noise_uv = 500 }} };
    var distinct = false;
    for (0..100) |i| {
        const uv = analog.microvolts(0, 0, i * 1000);
        try testing.expect(uv >= 999_500 and uv <= 1_000_500);
        try testing.expectEqual(uv, analog.microvolts(0, 0, i * 1000));
        if (uv != 1_000_000) distinct = true;
    }
    try testing.expect(distinct);
}

test "trend gives the slope and its validity" {
    const ramp: Source = .{ .ramp = .{ .from_uv = 0, .to_uv = 1000, .period_ps = 100 } };
    const r = trend(ramp, 250);
    try testing.expectEqual(10.0, r.slope);
    try testing.expectEqual(300, r.until_ps.?);
    const table: Source = .{ .table = &.{ .{ .time_ps = 100, .uv = 0 }, .{ .time_ps = 200, .uv = 1000 } } };
    try testing.expectEqual(10.0, trend(table, 150).slope);
    try testing.expectEqual(200, trend(table, 150).until_ps.?);
    try testing.expectEqual(0.0, trend(table, 300).slope);
}

const TestSteps = struct {
    calls: u32 = 0,

    fn microvolts(self: *TestSteps, now_ps: u64, pin: [*:0]const u8) i64 {
        self.calls += 1;
        return if (std.mem.eql(u8, std.mem.span(pin), "A0")) @intCast(now_ps) else -1;
    }

    fn trend(_: *TestSteps, now_ps: u64, _: [*:0]const u8) Trend {
        return .{ .slope = 1, .until_ps = now_ps };
    }
};

test "plugin source: voltage with noise on top, trend validity clamped past now" {
    var steps: TestSteps = .{};
    const analog: Analog = .{ .seed = 3, .entries = &.{
        .{ .pin = "A0", .source = .{ .plugin = .{ .driver = .of(TestSteps, &steps), .pin = "A0" } } },
        .{ .pin = "A1", .source = .{ .plugin = .{ .driver = .of(TestSteps, &steps), .pin = "A1" } }, .noise_uv = 5 },
    } };
    try testing.expectEqual(1234, analog.microvolts(0, 0, 1234));
    try testing.expectEqual(1, steps.calls);
    const noisy = analog.microvolts(0, 1, 0);
    try testing.expect(noisy >= -6 and noisy <= 4);
    const t = trend(analog.entries[0].source, 500);
    try testing.expectEqual(1.0, t.slope);
    try testing.expectEqual(501, t.until_ps.?);
}
