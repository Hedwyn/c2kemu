//! Models of off-chip parts that a board file can place on the virtual buses.
//!
//! A board file names a model per participant; the model builds an instance for
//! the participant's role (I2C target, I2C tap) from the participant's
//! parameters. Models are either native (part of the emulator) or plugins
//! compiled into it; both are looked up by name in a `Registry`.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const Allocator = std.mem.Allocator;
const toml = @import("toml.zig");
const i2c = @import("../vbus/i2c/bus.zig");

/// Parameters of a participant (`params` table of the board file). Every
/// parameter must be read by the model: the others are reported as unknown.
pub const Params = toml.Fields;

/// Errors of instance builders. `error.InvalidInput` means the parameters were
/// rejected, described in the `Params` diagnostic.
pub const BuildError = anyerror;

pub const Model = struct {
    name: []const u8,
    /// Builds an instance answering I2C transactions, allocated in `arena`
    /// (freed with the board). Null when the model cannot be an I2C target.
    i2c_target: ?*const fn (arena: Allocator, params: Params) BuildError!i2c.Target = null,
    /// Builds an I2C bus observer. Null when the model cannot be an I2C tap.
    i2c_tap: ?*const fn (arena: Allocator, params: Params) BuildError!i2c.Tap = null,
};

pub const Registry = struct {
    native: []const Model,
    plugins: []const Model,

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

/// Plugins compiled into the emulator. Empty: plugin builds are not supported
/// yet.
pub const plugins: []const Model = &.{};

/// Models of the emulator executable.
pub const default: Registry = .{ .native = native, .plugins = plugins };

test "lookup and name lists" {
    const registry: Registry = .{
        .native = &.{.{ .name = "a" }},
        .plugins = &.{ .{ .name = "b" }, .{ .name = "c" } },
    };
    try std.testing.expectEqualStrings("b", registry.find("b").?.name);
    try std.testing.expectEqual(null, registry.find("d"));
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("b, c", try std.fmt.bufPrint(&buffer, "{f}", .{NameList{ .models = registry.plugins }}));
    try std.testing.expectEqualStrings("none", try std.fmt.bufPrint(&buffer, "{f}", .{NameList{ .models = default.plugins }}));
}
