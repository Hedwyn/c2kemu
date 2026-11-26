//! Step engine of the FMI co-simulation slave: turns the communication steps
//! of an FMI 3 master into lockstep grants, and the edges the device drove
//! into what the master sees (pin levels, output clock ticks, early return at
//! the time of an edge).
//!
//! The device cannot be rewound, so a grant runs the device to the end of the
//! step, or to the instant it asks for the master (a conversion of a bound
//! analog input is about to start); edges inside the step are queued and
//! handed out at their exact time when the master allows an early return,
//! otherwise at the step end.
//! Inputs set by the master reach the device at the first grant that runs it,
//! stamped no earlier than the time the device has reached.
//!
//! Nothing here knows FMI types or sockets: the device is any value with an
//! `advance(to_ps, changes)` method like the lockstep client.
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const emu = @import("c2kemu");

const protocol = emu.lockstep.protocol;

/// Picoseconds per second: FMI times are `Float64` seconds.
pub const ps_per_second: f64 = 1e12;

/// FMI time to picoseconds, the only conversion in the slave: the end of a
/// step and the start of the next one then map to the same instant.
pub fn psFromSeconds(seconds: f64) u64 {
    if (!(seconds > 0)) return 0;
    return @intFromFloat(@round(seconds * ps_per_second));
}

pub fn secondsFromPs(ps: u64) f64 {
    return @as(f64, @floatFromInt(ps)) / ps_per_second;
}

/// What the master gets back from one communication step.
pub const StepResult = struct {
    /// Output clocks ticked: the master enters event mode.
    event_handling_needed: bool,
    /// The step ended before its end, at the first edge.
    early_return: bool,
    /// Time the slave reached, in picoseconds.
    last_successful_ps: u64,
    /// The device run ended (stop reason of the emulator).
    terminate: bool,
};

pub const OutputKind = protocol.OutputKind;

pub const Engine = struct {
    gpa: std.mem.Allocator,
    /// Kind of each output, in binding order.
    output_kinds: []const OutputKind,
    /// The master uses event mode: edges tick clocks.
    event_mode: bool,
    /// The master accepts a step that ends early at an edge.
    early_return: bool,
    /// Time the master has been given.
    time_ps: u64 = 0,
    /// Time the device has reached.
    reached_ps: u64 = 0,
    /// Value of each output at `time_ps`: level of a wire, microvolts of a real.
    values: []u64,
    /// Output clock of each wire ticked in the last step.
    ticks: []bool,
    /// Time of the last tick of each wire clock, and the interval before it.
    last_tick_ps: []u64,
    tick_interval_ps: []u64,
    /// Current value of each input and whether the device has not seen it.
    input_values: []i64,
    input_dirty: []bool,
    /// Changes of outputs not handed to the master yet.
    queue: std.ArrayList(protocol.OutputEvent) = .empty,
    queue_start: usize = 0,
    changes: std.ArrayList(protocol.InputChange) = .empty,
    ended: bool = false,
    /// The device returned before the end of its grant, to be given an input
    /// at `reached_ps` (a conversion of a bound analog input is about to
    /// start; `sample_stops` of the board) and runs on once the master has
    /// been there. Edges the device drove before that instant are handed out
    /// first, so the master may be behind the device meanwhile.
    waiting: bool = false,

    pub fn init(
        gpa: std.mem.Allocator,
        output_kinds: []const OutputKind,
        input_count: usize,
        event_mode: bool,
        early_return: bool,
    ) !Engine {
        const values = try gpa.alloc(u64, output_kinds.len);
        errdefer gpa.free(values);
        const ticks = try gpa.alloc(bool, output_kinds.len);
        errdefer gpa.free(ticks);
        const last_tick_ps = try gpa.alloc(u64, output_kinds.len);
        errdefer gpa.free(last_tick_ps);
        const tick_interval_ps = try gpa.alloc(u64, output_kinds.len);
        errdefer gpa.free(tick_interval_ps);
        const input_values = try gpa.alloc(i64, input_count);
        errdefer gpa.free(input_values);
        const input_dirty = try gpa.alloc(bool, input_count);
        @memset(values, 0);
        @memset(ticks, false);
        @memset(last_tick_ps, 0);
        @memset(tick_interval_ps, 0);
        @memset(input_values, 0);
        @memset(input_dirty, false);
        return .{
            .gpa = gpa,
            .output_kinds = output_kinds,
            .event_mode = event_mode,
            .early_return = early_return,
            .values = values,
            .ticks = ticks,
            .last_tick_ps = last_tick_ps,
            .tick_interval_ps = tick_interval_ps,
            .input_values = input_values,
            .input_dirty = input_dirty,
        };
    }

    pub fn deinit(self: *Engine) void {
        self.gpa.free(self.values);
        self.gpa.free(self.ticks);
        self.gpa.free(self.last_tick_ps);
        self.gpa.free(self.tick_interval_ps);
        self.gpa.free(self.input_values);
        self.gpa.free(self.input_dirty);
        self.queue.deinit(self.gpa);
        self.changes.deinit(self.gpa);
    }

    /// The master set input `index`.
    pub fn setInput(self: *Engine, index: usize, value: i64) void {
        if (self.input_values[index] == value and !self.input_dirty[index]) return;
        self.input_values[index] = value;
        self.input_dirty[index] = true;
    }

    /// Runs the device to `start_ps` with the start values of the inputs, which
    /// gives the initial levels of the outputs.
    pub fn start(self: *Engine, device: anytype, start_ps: u64) !void {
        // Every input is sent once, so the device starts from the master's values.
        @memset(self.input_dirty, true);
        try self.grant(device, start_ps, start_ps);
        _ = self.deliver(start_ps, false);
        self.clearTicks();
        self.time_ps = start_ps;
    }

    /// One communication step from `start_ps` to `end_ps`.
    pub fn step(self: *Engine, device: anytype, start_ps: u64, end_ps: u64) !StepResult {
        self.clearTicks();
        self.time_ps = start_ps;
        while (self.reached_ps < end_ps and !self.ended) {
            // The device is stopped for an input: the master gets there first.
            if (self.waiting and self.early_return) break;
            const before_ps = self.reached_ps;
            try self.grant(device, start_ps, end_ps);
            if (self.reached_ps <= before_ps) break;
        }
        var stop_ps = self.stopTime(end_ps);
        if (self.waiting and self.early_return and self.reached_ps < stop_ps) stop_ps = self.reached_ps;
        // The master has been given the instant the device waits at.
        if (self.waiting and stop_ps >= self.reached_ps) self.waiting = false;
        const ticked = self.deliver(stop_ps, true);
        self.time_ps = stop_ps;
        return .{
            .event_handling_needed = ticked,
            .early_return = stop_ps < end_ps,
            .last_successful_ps = stop_ps,
            .terminate = self.ended and self.queue_start == self.queue.items.len,
        };
    }

    /// Interval of the last tick of output `index`, in picoseconds.
    pub fn intervalPs(self: *const Engine, index: usize) u64 {
        return self.tick_interval_ps[index];
    }

    fn clearTicks(self: *Engine) void {
        @memset(self.ticks, false);
    }

    /// Hands the pending inputs to the device and runs it to `to_ps`.
    fn grant(self: *Engine, device: anytype, start_ps: u64, to_ps: u64) !void {
        self.changes.clearRetainingCapacity();
        // A stamp before the time reached would be refused: the device ran
        // past the master's time (instruction overshoot, early return).
        const stamp_ps = @max(start_ps, self.reached_ps);
        for (self.input_dirty, self.input_values, 0..) |dirty, value, index| {
            if (!dirty) continue;
            try self.changes.append(self.gpa, .{ .input = @intCast(index), .stamp_ps = stamp_ps, .value = value });
        }
        const until_ps = @max(to_ps, stamp_ps);
        const outcome = try device.advance(until_ps, self.changes.items);
        @memset(self.input_dirty, false);
        self.reached_ps = outcome.reached_ps;
        self.waiting = outcome.reached_ps < until_ps and outcome.end_reason == null;
        try self.queue.appendSlice(self.gpa, outcome.events);
        if (outcome.end_reason != null) self.ended = true;
    }

    /// Where the step stops: at the first edge when early return is allowed,
    /// at its end otherwise.
    fn stopTime(self: *const Engine, end_ps: u64) u64 {
        if (!(self.event_mode and self.early_return)) return end_ps;
        for (self.queue.items[self.queue_start..]) |event| {
            if (event.ps > end_ps) break;
            if (self.output_kinds[event.output] == .wire) return event.ps;
        }
        return end_ps;
    }

    /// Applies the queued changes up to `stop_ps`. True when a wire changed
    /// and the master uses event mode (its clock ticks).
    fn deliver(self: *Engine, stop_ps: u64, with_ticks: bool) bool {
        var ticked = false;
        while (self.queue_start < self.queue.items.len) {
            const event = self.queue.items[self.queue_start];
            if (event.ps > stop_ps) break;
            self.queue_start += 1;
            const changed = self.values[event.output] != event.value;
            self.values[event.output] = event.value;
            if (self.output_kinds[event.output] != .wire or !changed or !with_ticks or !self.event_mode) continue;
            self.ticks[event.output] = true;
            self.tick_interval_ps[event.output] = event.ps -| self.last_tick_ps[event.output];
            self.last_tick_ps[event.output] = event.ps;
            ticked = true;
        }
        if (self.queue_start == self.queue.items.len) {
            self.queue.clearRetainingCapacity();
            self.queue_start = 0;
        }
        return ticked;
    }
};

const Fake = struct {
    /// Reply of the next advance.
    reached_ps: u64,
    events: []const protocol.OutputEvent,
    last_to_ps: u64 = 0,
    last_changes: usize = 0,
    last_stamp_ps: u64 = 0,
    /// The next advance that runs past it returns there instead (once).
    stop_ps: ?u64 = null,
    /// What the device drove up to the stop.
    stop_events: []const protocol.OutputEvent = &.{},
    grants: u32 = 0,

    const Outcome = struct { reached_ps: u64, events: []const protocol.OutputEvent, end_reason: ?u8 };

    fn advance(self: *Fake, to_ps: u64, changes: []const protocol.InputChange) !Outcome {
        self.last_to_ps = to_ps;
        self.last_changes = changes.len;
        if (changes.len != 0) self.last_stamp_ps = changes[0].stamp_ps;
        self.grants += 1;
        if (self.stop_ps) |stop| if (to_ps > stop) {
            self.stop_ps = null;
            return .{ .reached_ps = stop, .events = self.stop_events, .end_reason = null };
        };
        return .{ .reached_ps = self.reached_ps, .events = self.events, .end_reason = null };
    }
};

test "time conversion" {
    try std.testing.expectEqual(@as(u64, 1_000_000), psFromSeconds(1e-6));
    try std.testing.expectEqual(@as(u64, 0), psFromSeconds(-1));
    // The end of a step and the start of the next one are the same instant.
    const h = 1e-6;
    var t: f64 = 0;
    for (0..1000) |_| {
        const end = psFromSeconds(t + h);
        t += h;
        try std.testing.expectEqual(end, psFromSeconds(t));
    }
}

test "edges at step end without early return" {
    const kinds = [_]OutputKind{ .wire, .real };
    var engine = try Engine.init(std.testing.allocator, &kinds, 1, true, false);
    defer engine.deinit();
    var device: Fake = .{ .reached_ps = 0, .events = &.{} };
    try engine.start(&device, 0);
    const events = [_]protocol.OutputEvent{
        .{ .output = 0, .ps = 300, .value = 1 },
        .{ .output = 1, .ps = 400, .value = 2_500_000 },
        .{ .output = 0, .ps = 700, .value = 0 },
    };
    device = .{ .reached_ps = 1010, .events = &events };
    const result = try engine.step(&device, 0, 1000);
    try std.testing.expectEqual(@as(u64, 1000), device.last_to_ps);
    try std.testing.expect(!result.early_return);
    try std.testing.expect(result.event_handling_needed);
    try std.testing.expectEqual(@as(u64, 1000), result.last_successful_ps);
    // Two edges in the step: the level at its end, one tick.
    try std.testing.expectEqual(@as(u64, 0), engine.values[0]);
    try std.testing.expectEqual(@as(u64, 2_500_000), engine.values[1]);
    try std.testing.expect(engine.ticks[0]);
}

test "early return hands out edges at their time" {
    const kinds = [_]OutputKind{.wire};
    var engine = try Engine.init(std.testing.allocator, &kinds, 1, true, true);
    defer engine.deinit();
    var device: Fake = .{ .reached_ps = 0, .events = &.{} };
    try engine.start(&device, 0);
    const events = [_]protocol.OutputEvent{
        .{ .output = 0, .ps = 300, .value = 1 },
        .{ .output = 0, .ps = 700, .value = 0 },
    };
    device = .{ .reached_ps = 1000, .events = &events };
    var result = try engine.step(&device, 0, 1000);
    try std.testing.expect(result.early_return and result.event_handling_needed);
    try std.testing.expectEqual(@as(u64, 300), result.last_successful_ps);
    try std.testing.expectEqual(@as(u64, 1), engine.values[0]);
    try std.testing.expectEqual(@as(u64, 300), engine.intervalPs(0));
    // The next step resumes at the edge: no new grant, the second edge comes out.
    device.last_to_ps = 0;
    result = try engine.step(&device, 300, 800);
    try std.testing.expectEqual(@as(u64, 0), device.last_to_ps);
    try std.testing.expectEqual(@as(u64, 700), result.last_successful_ps);
    try std.testing.expectEqual(@as(u64, 0), engine.values[0]);
    try std.testing.expectEqual(@as(u64, 400), engine.intervalPs(0));
    // Then the step runs to its end.
    device = .{ .reached_ps = 1300, .events = &.{} };
    result = try engine.step(&device, 700, 1300);
    try std.testing.expect(!result.early_return and !result.event_handling_needed);
    try std.testing.expectEqual(@as(u64, 1300), device.last_to_ps);
}

test "inputs are stamped no earlier than the device time" {
    const kinds = [_]OutputKind{.wire};
    var engine = try Engine.init(std.testing.allocator, &kinds, 1, false, false);
    defer engine.deinit();
    var device: Fake = .{ .reached_ps = 0, .events = &.{} };
    try engine.start(&device, 0);
    device = .{ .reached_ps = 1010, .events = &.{} };
    _ = try engine.step(&device, 0, 1000);
    engine.setInput(0, 5);
    device.reached_ps = 2000;
    _ = try engine.step(&device, 1000, 2000);
    // Master time 1000, device already at 1010.
    try std.testing.expectEqual(@as(u64, 1010), device.last_stamp_ps);
    try std.testing.expectEqual(@as(usize, 1), device.last_changes);
}

test "the device returning before the step end is an early return when the master allows it" {
    const kinds = [_]OutputKind{.wire};
    var engine = try Engine.init(std.testing.allocator, &kinds, 1, false, true);
    defer engine.deinit();
    var device: Fake = .{ .reached_ps = 0, .events = &.{} };
    try engine.start(&device, 0);
    device = .{ .reached_ps = 1010, .events = &.{}, .stop_ps = 400 };
    const result = try engine.step(&device, 0, 1000);
    try std.testing.expect(result.early_return);
    try std.testing.expectEqual(@as(u64, 400), result.last_successful_ps);
    // The master sets the input at 400: the device gets it stamped there and runs on.
    engine.setInput(0, 7);
    device.reached_ps = 1400;
    const next = try engine.step(&device, 400, 1400);
    try std.testing.expectEqual(@as(u64, 400), device.last_stamp_ps);
    try std.testing.expect(!next.early_return);
    try std.testing.expectEqual(@as(u32, 2), device.grants);
}

test "without early return the device is granted the rest of the step" {
    const kinds = [_]OutputKind{.wire};
    var engine = try Engine.init(std.testing.allocator, &kinds, 1, false, false);
    defer engine.deinit();
    var device: Fake = .{ .reached_ps = 0, .events = &.{} };
    try engine.start(&device, 0);
    device = .{ .reached_ps = 1010, .events = &.{}, .stop_ps = 400 };
    const result = try engine.step(&device, 0, 1000);
    try std.testing.expect(!result.early_return);
    try std.testing.expectEqual(@as(u64, 1000), result.last_successful_ps);
    try std.testing.expectEqual(@as(u32, 2), device.grants);
}

test "an edge before the instant the device waits at is handed out first, the device stays stopped" {
    const kinds = [_]OutputKind{.wire};
    var engine = try Engine.init(std.testing.allocator, &kinds, 1, true, true);
    defer engine.deinit();
    var device: Fake = .{ .reached_ps = 0, .events = &.{} };
    try engine.start(&device, 0);
    const edge = [_]protocol.OutputEvent{.{ .output = 0, .ps = 300, .value = 1 }};
    device = .{ .reached_ps = 1010, .events = &.{}, .stop_ps = 400, .stop_events = &edge };
    // The device is at 400, the master gets the edge at 300.
    var result = try engine.step(&device, 0, 1000);
    try std.testing.expect(result.early_return and result.event_handling_needed);
    try std.testing.expectEqual(@as(u64, 300), result.last_successful_ps);
    try std.testing.expectEqual(@as(u32, 1), device.grants);
    // Then the instant it waits at, without running it: that is where the input applies.
    engine.setInput(0, 7);
    result = try engine.step(&device, 300, 1000);
    try std.testing.expect(result.early_return and !result.event_handling_needed);
    try std.testing.expectEqual(@as(u64, 400), result.last_successful_ps);
    try std.testing.expectEqual(@as(u32, 1), device.grants);
    engine.setInput(0, 8);
    device.reached_ps = 1000;
    _ = try engine.step(&device, 400, 1000);
    try std.testing.expectEqual(@as(u32, 2), device.grants);
    try std.testing.expectEqual(@as(u64, 400), device.last_stamp_ps);
}
