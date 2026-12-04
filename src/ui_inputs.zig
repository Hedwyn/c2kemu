//! Pin stimuli given by the UI of a debug session: the front end acts as one
//! more co-simulation client, next to a lockstep master.
//!
//! The pins listed in the UI file (`inputs` and button components) are driven by the same
//! input drivers as a lockstep master's (`lockstep/inputs.zig`). Requests of
//! the debugger thread only park the value in a mailbox; the run loop moves it
//! into the driver between slices, stamped with the emulated time it reaches
//! then, so the device never sees a change inside a slice.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const analog = @import("analog.zig");
const lockstep_inputs = @import("lockstep/inputs.zig");

pub const GpioInput = lockstep_inputs.GpioInput;
pub const AnalogInput = lockstep_inputs.AnalogInput;

/// Who sets the level of a pin.
pub const Owner = enum { ui, lockstep, board };

pub const Kind = enum { gpio, analog };

/// A pin the UI drives.
pub const Slot = struct {
    /// Binding name: `gpio.GPIO8`, `analog.A2`.
    name: []const u8,
    driver: union(Kind) {
        gpio: *GpioInput,
        analog: *AnalogInput,
    },
    /// Conditioning of an analog pin: values are in its quantity.
    scale: ?analog.Scale = null,
};

/// A pin with another source, listed so that the UI shows it read-only.
pub const Foreign = struct {
    name: []const u8,
    kind: Kind,
    owner: Owner,
    /// Unit of the quantity of a scaled analog pin.
    unit: ?[]const u8 = null,
};

/// A part of the board the UI draws: a LED or a 7-segment display follows
/// GPIO pins, a button drives one.
pub const Component = struct {
    pub const Type = enum { led, button, segment7 };

    kind: Type,
    label: []const u8,
    /// Binding names of the pins (`gpio.GPIO23`): one for a LED or a button,
    /// eight for a 7-segment display (a to g, then the decimal point).
    pins: []const []const u8,
    /// Lit (or pressed) when the pin is low; for a 7-segment display, a
    /// common anode.
    active_low: bool = false,
};

/// What the UI can drive and show, from the UI file.
pub const Wiring = struct {
    slots: []const Slot = &.{},
    foreign: []const Foreign = &.{},
    components: []const Component = &.{},
};

/// One entry of `Inputs.describe`.
pub const Description = struct {
    name: []const u8,
    kind: Kind,
    owner: Owner,
    unit: ?[]const u8,
    /// Range of an analog value, in `unit` (volts without a scale).
    min: f64,
    max: f64,
    /// Last value set, `idle` before the first one.
    value: f64,
};

pub const SetError = error{ UnknownInput, NotDrivenByUi, OutOfRange };

/// Mailbox between the debugger thread (`set`) and the run loop (`drain`).
pub const Inputs = struct {
    io: Io,
    wiring: Wiring,
    mutex: Io.Mutex = .init,
    /// Per slot, guarded by `mutex`.
    values: []f64,
    changed: []bool,
    /// Any `changed` set: lets the run loop skip the mutex.
    any_changed: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: std.mem.Allocator, io: Io, wiring: Wiring) !Inputs {
        const values = try gpa.alloc(f64, wiring.slots.len);
        errdefer gpa.free(values);
        const changed = try gpa.alloc(bool, wiring.slots.len);
        @memset(changed, false);
        for (values, wiring.slots) |*value, slot| value.* = idleOf(slot);
        return .{ .io = io, .wiring = wiring, .values = values, .changed = changed };
    }

    pub fn deinit(self: *Inputs, gpa: std.mem.Allocator) void {
        gpa.free(self.values);
        gpa.free(self.changed);
    }

    fn idleOf(slot: Slot) f64 {
        return switch (slot.driver) {
            .gpio => |input| if (input.level_now) 1 else 0,
            .analog => |input| @as(f64, @floatFromInt(input.idle)) / 1e6,
        };
    }

    /// Range of the values of an analog slot: the ADC span, in the quantity of
    /// the pin when it has a scale.
    fn rangeOf(slot: Slot) [2]f64 {
        const scale = slot.scale orelse return .{ 0, @as(f64, @floatFromInt(analog.full_scale_uv)) / 1e6 };
        const low = @as(f64, @floatFromInt(scale.microUnits(0))) / 1e6;
        const high = @as(f64, @floatFromInt(scale.microUnits(analog.full_scale_uv))) / 1e6;
        return .{ @min(low, high), @max(low, high) };
    }

    fn find(self: *const Inputs, name: []const u8) ?usize {
        for (self.wiring.slots, 0..) |slot, index| {
            if (std.mem.eql(u8, slot.name, name)) return index;
        }
        return null;
    }

    /// Asks for `value` on the pin `name`: 0 or 1 for a GPIO pin, the quantity
    /// (volts without a scale) for an analog one. Takes effect at the next
    /// slice of the run.
    pub fn set(self: *Inputs, name: []const u8, value: f64) SetError!void {
        const index = self.find(name) orelse {
            for (self.wiring.foreign) |other| if (std.mem.eql(u8, other.name, name)) return error.NotDrivenByUi;
            return error.UnknownInput;
        };
        const slot = self.wiring.slots[index];
        var stored = value;
        switch (slot.driver) {
            .gpio => stored = if (value != 0) 1 else 0,
            .analog => {
                const range = rangeOf(slot);
                if (!(value >= range[0] and value <= range[1])) return error.OutOfRange;
            },
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.values[index] = stored;
        self.changed[index] = true;
        self.any_changed.store(true, .release);
    }

    /// Moves the values set since the last call into the drivers, stamped
    /// `now_ps`. Run loop, before the GPIO levels are applied. Returns whether
    /// a GPIO driver got a change (`gpio_input.Inputs.refreshLive` is due).
    pub fn drain(self: *Inputs, now_ps: u64) bool {
        if (!self.any_changed.load(.acquire)) return false;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.any_changed.store(false, .monotonic);
        var gpio_changed = false;
        for (self.wiring.slots, self.values, self.changed) |slot, value, *changed| {
            if (!changed.*) continue;
            changed.* = false;
            switch (slot.driver) {
                .gpio => |input| {
                    input.push(@max(now_ps, input.last_stamp_ps), value != 0) catch continue;
                    gpio_changed = true;
                },
                .analog => |input| {
                    const stamp = @max(now_ps, if (input.points.items.len != 0) input.points.items[input.points.items.len - 1].stamp_ps else 0);
                    input.push(stamp, @intFromFloat(@round(value * 1e6)), 0, stamp) catch continue;
                },
            }
        }
        return gpio_changed;
    }

    /// Run loop, once the end of the coming slice is known: the analog
    /// voltages hold up to it (the comparators look again there, where a
    /// change may come), and what no query can ask for any more is dropped.
    pub fn setHorizon(self: *Inputs, now_ps: u64, end_ps: u64) void {
        for (self.wiring.slots) |slot| switch (slot.driver) {
            .gpio => {},
            .analog => |input| {
                input.horizon_ps = end_ps;
                if (now_ps > lockstep_inputs.retain_ps) input.prune(now_ps - lockstep_inputs.retain_ps);
            },
        };
    }

    /// Every input of the board, for the front end. `out` is filled in order:
    /// the pins the UI drives, then the others.
    pub fn describe(self: *Inputs, gpa: std.mem.Allocator, out: *std.ArrayList(Description)) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.wiring.slots, self.values) |slot, value| {
            const range: [2]f64 = switch (slot.driver) {
                .gpio => .{ 0, 1 },
                .analog => rangeOf(slot),
            };
            try out.append(gpa, .{
                .name = slot.name,
                .kind = std.meta.activeTag(slot.driver),
                .owner = .ui,
                .unit = if (slot.scale) |scale| scale.unit else null,
                .min = range[0],
                .max = range[1],
                .value = value,
            });
        }
        for (self.wiring.foreign) |other| try out.append(gpa, .{
            .name = other.name,
            .kind = other.kind,
            .owner = other.owner,
            .unit = other.unit,
            .min = 0,
            .max = if (other.kind == .gpio) 1 else 0,
            .value = 0,
        });
    }
};

const testing = std.testing;

test "gpio input: a value set is applied at the stamp of the drain" {
    var pin: GpioInput = .{ .gpa = testing.allocator };
    defer pin.edges.deinit(testing.allocator);
    const slots = [_]Slot{.{ .name = "gpio.GPIO8", .driver = .{ .gpio = &pin } }};
    var inputs: Inputs = try .init(testing.allocator, testing.io, .{ .slots = &slots });
    defer inputs.deinit(testing.allocator);
    try testing.expect(!inputs.drain(100));
    try inputs.set("gpio.GPIO8", 1);
    try testing.expect(inputs.drain(500));
    try testing.expect(!pin.level(.{ .cycle = 0, .ps = 499 }));
    try testing.expect(pin.level(.{ .cycle = 0, .ps = 500 }));
    // Nothing more to move.
    try testing.expect(!inputs.drain(600));
}

test "analog input: scaled value in the quantity, held up to the horizon" {
    var pin: AnalogInput = .{ .gpa = testing.allocator };
    defer pin.points.deinit(testing.allocator);
    const scale: analog.Scale = .{ .unit = "A", .gain = 0.1, .offset = 1.7 };
    pin.idle = scale.microUnits(analog.idle_uv);
    const slots = [_]Slot{.{ .name = "analog.A2", .driver = .{ .analog = &pin }, .scale = scale }};
    var inputs: Inputs = try .init(testing.allocator, testing.io, .{ .slots = &slots });
    defer inputs.deinit(testing.allocator);
    try inputs.set("analog.A2", 8);
    try testing.expectError(error.OutOfRange, inputs.set("analog.A2", 100));
    try testing.expect(!inputs.drain(1_000));
    inputs.setHorizon(1_000, 5_000);
    try testing.expectEqual(@as(i64, 8_000_000), pin.microvolts(1_000, "A2"));
    try testing.expectEqual(@as(?u64, 5_000), pin.trend(1_000, "A2").until_ps);
    var list: std.ArrayList(Description) = .empty;
    defer list.deinit(testing.allocator);
    try inputs.describe(testing.allocator, &list);
    try testing.expectEqual(@as(f64, 8), list.items[0].value);
    try testing.expectEqualStrings("A", list.items[0].unit.?);
    try testing.expectApproxEqAbs(@as(f64, -17), list.items[0].min, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 16), list.items[0].max, 1e-6);
}

test "pins of another source are refused, unknown ones too" {
    const foreign = [_]Foreign{.{ .name = "gpio.GPIO9", .kind = .gpio, .owner = .board }};
    var inputs: Inputs = try .init(testing.allocator, testing.io, .{ .foreign = &foreign });
    defer inputs.deinit(testing.allocator);
    try testing.expectError(error.NotDrivenByUi, inputs.set("gpio.GPIO9", 1));
    try testing.expectError(error.UnknownInput, inputs.set("gpio.GPIO1", 1));
}
