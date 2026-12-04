//! Models of off-chip parts that a board file can place on the virtual buses.
//!
//! A board file names a model per participant; the model builds an instance for
//! the participant's role (I2C target, I2C tap, CAN node, CAN tap, GPIO input, analog input, pin tap, analog output tap) from the participant's
//! parameters. Models are either native (part of the emulator) or plugins
//! compiled into it (`plugins.zig`); both are looked up by name in a
//! `Registry`.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Allocator = std.mem.Allocator;
const toml = @import("toml.zig");
const manifest_mod = @import("manifest.zig");
const i2c = @import("../vbus/i2c/bus.zig");
const can = @import("../vbus/can/bus.zig");
const gpio_input = @import("../gpio_input.zig");
const analog = @import("../analog.zig");
const pin_tap = @import("../pin_tap.zig");
const plugin_signals = @import("../plugin_signals.zig");

/// Parameters of a participant (`params` table of the board file). Every
/// parameter must be read by the model: the others are reported as unknown.
pub const Params = toml.Fields;

/// Errors of instance builders. `error.InvalidInput` means the parameters were
/// rejected, described in the `Params` diagnostic.
pub const BuildError = anyerror;

/// Work done when the board is destroyed, e.g. releasing an instance.
pub const Cleanup = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque) void,
};

/// Instance being built for a participant.
pub const Build = struct {
    model: *const Model,
    /// Freed with the board.
    arena: Allocator,
    params: Params,
    cleanups: *std.ArrayList(Cleanup),
    /// Delivers the changes taps have not seen yet; a model whose answers
    /// depend on what taps observed flushes it before answering.
    taps: *pin_tap.Dispatcher,
    /// Signals the instance publishes on the trace bus.
    signals: *plugin_signals.Registry,

    /// Runs `func(ctx)` when the board is destroyed, in reverse order of
    /// registration.
    pub fn onDestroy(self: Build, ctx: *anyopaque, func: *const fn (ctx: *anyopaque) void) Allocator.Error!void {
        try self.cleanups.append(self.arena, .{ .ctx = ctx, .func = func });
    }
};

pub const Model = struct {
    name: []const u8,
    /// Model-specific data, e.g. the plugin descriptor.
    context: ?*const anyopaque = null,
    /// Builds an instance answering I2C transactions. Null when the model
    /// cannot be an I2C target.
    i2c_target: ?*const fn (build: Build) BuildError!i2c.Target = null,
    /// Builds an I2C bus observer. Null when the model cannot be an I2C tap.
    i2c_tap: ?*const fn (build: Build) BuildError!i2c.Tap = null,
    /// Builds a node of a CAN bus. Null when the model cannot be a CAN node.
    can_node: ?*const fn (build: Build) BuildError!can.Node = null,
    /// Builds a CAN bus observer. Null when the model cannot be a CAN tap.
    can_tap: ?*const fn (build: Build) BuildError!can.Tap = null,
    /// Builds a source of the level of a GPIO pin. Null when the model cannot
    /// drive a pin.
    gpio_input: ?*const fn (build: Build) BuildError!gpio_input.Driver = null,
    /// Builds a source of the voltage of an analog pin. Null when the model
    /// cannot drive a pin.
    analog_input: ?*const fn (build: Build) BuildError!analog.Driver = null,
    /// Builds an observer of the levels of GPIO pins (changes are `0` or `1`).
    /// Null when the model cannot tap pins.
    pin_tap: ?*const fn (build: Build) BuildError!pin_tap.Tap = null,
    /// Builds an observer of analog outputs (changes are signed microvolts).
    /// Null when the model cannot tap analog outputs.
    analog_output_tap: ?*const fn (build: Build) BuildError!pin_tap.Tap = null,
    /// What the plugin says about itself, for the UI (name, kind, flows, signals). Null without a manifest.
    manifest: ?*const manifest_mod.Manifest = null,
};

/// Reads files named by the board file (CAN scripts); the board loader does no
/// I/O itself.
pub const Files = struct {
    ctx: *anyopaque,
    read_fn: *const fn (ctx: *anyopaque, arena: Allocator, path: []const u8) anyerror![]const u8,

    pub fn read(self: Files, arena: Allocator, path: []const u8) anyerror![]const u8 {
        return self.read_fn(self.ctx, arena, path);
    }
};

pub const Registry = struct {
    native: []const Model,
    plugins: []const Model,
    /// Without it, board files cannot name files.
    files: ?Files = null,

    pub fn find(self: Registry, name: []const u8) ?*const Model {
        for ([_][]const Model{ self.native, self.plugins }) |list| {
            for (list) |*model| {
                if (std.mem.eql(u8, model.name, name)) return model;
            }
        }
        return null;
    }
};

/// Comma-separated model names, `none` for an empty list.
pub const NameList = struct {
    models: []const Model,

    pub fn format(self: NameList, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.models.len == 0) return writer.writeAll("none");
        for (self.models, 0..) |model, i| {
            if (i != 0) try writer.writeAll(", ");
            try writer.writeAll(model.name);
        }
    }
};

/// Models built into the emulator.
pub const native: []const Model = &.{};

test "lookup and name lists" {
    const registry: Registry = .{
        .native = &.{.{ .name = "a" }},
        .plugins = &.{ .{ .name = "b" }, .{ .name = "c" } },
    };
    try std.testing.expectEqualStrings("b", registry.find("b").?.name);
    try std.testing.expectEqual(null, registry.find("d"));
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("b, c", try std.fmt.bufPrint(&buffer, "{f}", .{NameList{ .models = registry.plugins }}));
    try std.testing.expectEqualStrings("none", try std.fmt.bufPrint(&buffer, "{f}", .{NameList{ .models = &.{} }}));
}
