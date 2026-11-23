//! Plugins: user code compiled into the emulator (`zig build -Dplugin=<file>`)
//! acting as bus participants, in Zig, C or C++.
//!
//! Plugins of every language share one C ABI (`c2k_plugin` module, C header
//! `include/c2k_plugin.h`): a descriptor naming the plugin, creating and
//! destroying instances, and giving callbacks per role. The build generates the
//! list of compiled-in descriptors; this module checks them at startup (ABI
//! version, unique names) and turns each into a board model, so that board files
//! instantiate plugins like native models. Compiled in is not instantiated:
//! only participants of the board file create instances.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Allocator = std.mem.Allocator;
const c2k = @import("c2k_plugin");
const models = @import("models.zig");
const toml = @import("toml.zig");
const i2c = @import("../vbus/i2c/bus.zig");
const mmio = @import("../mmio.zig");
const gpio_input = @import("../gpio_input.zig");
const analog = @import("../analog.zig");
const pin_tap = @import("../pin_tap.zig");

/// Board models of the plugin `descriptors`, after the startup checks: ABI
/// version, names unique among plugins and `native` models.
pub fn toModels(
    arena: Allocator,
    descriptors: []const *const c2k.Plugin,
    native: []const models.Model,
    diag: *toml.Diagnostic,
) ![]const models.Model {
    const result = try arena.alloc(models.Model, descriptors.len);
    for (result, descriptors, 0..) |*model, descriptor, i| {
        const name = std.mem.span(descriptor.name);
        if (descriptor.abi_version != c2k.abi_version) {
            return diag.fail(0, "plugin '{s}': ABI version {d}, the emulator expects {d}", .{ name, descriptor.abi_version, c2k.abi_version });
        }
        if (name.len == 0) return diag.fail(0, "plugin #{d}: empty name", .{i});
        if (descriptor.can_node != null or descriptor.can_tap != null) {
            return diag.fail(0, "plugin '{s}': CAN roles are not supported yet", .{name});
        }
        for (native) |other| {
            if (std.mem.eql(u8, other.name, name)) return diag.fail(0, "plugin '{s}': name taken by a native model", .{name});
        }
        for (result[0..i]) |other| {
            if (std.mem.eql(u8, other.name, name)) return diag.fail(0, "plugin '{s}': compiled in twice", .{name});
        }
        model.* = .{
            .name = name,
            .context = descriptor,
            .i2c_target = if (descriptor.i2c_target != null) buildTarget else null,
            .i2c_tap = if (descriptor.i2c_tap != null) buildTap else null,
            .gpio_input = if (descriptor.gpio_input != null) buildGpioInput else null,
            .analog_input = if (descriptor.analog_input != null) buildAnalogInput else null,
            .pin_tap = if (descriptor.pin_tap != null) buildPinTap else null,
            .analog_output_tap = if (descriptor.analog_output_tap != null) buildAnalogOutputTap else null,
        };
    }
    return result;
}

/// Roles of a plugin, for listings (`i2c target, i2c tap`).
pub const RoleList = struct {
    descriptor: *const c2k.Plugin,

    pub fn format(self: RoleList, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var first = true;
        const roles = [_]struct { present: bool, name: []const u8 }{
            .{ .present = self.descriptor.i2c_target != null, .name = "i2c target" },
            .{ .present = self.descriptor.i2c_tap != null, .name = "i2c tap" },
            .{ .present = self.descriptor.gpio_input != null, .name = "gpio input" },
            .{ .present = self.descriptor.analog_input != null, .name = "analog input" },
            .{ .present = self.descriptor.pin_tap != null, .name = "pin tap" },
            .{ .present = self.descriptor.analog_output_tap != null, .name = "analog output tap" },
        };
        for (roles) |role| {
            if (!role.present) continue;
            if (!first) try writer.writeAll(", ");
            try writer.writeAll(role.name);
            first = false;
        }
        if (first) try writer.writeAll("no role");
    }
};

/// Plugin instance, context of its bus participant and of its release.
const Instance = struct {
    descriptor: *const c2k.Plugin,
    handle: *anyopaque,
    /// Taps to bring up to date before answering analog queries.
    taps: *pin_tap.Dispatcher,

    fn release(ctx: *anyopaque) void {
        const self: *Instance = @ptrCast(@alignCast(ctx));
        if (self.descriptor.destroy) |destroy_fn| destroy_fn(self.handle);
    }

    fn targetOps(self: *const Instance) *const c2k.I2cTargetOps {
        return self.descriptor.i2c_target.?;
    }

    pub fn onStart(self: *Instance, now: i2c.Time, direction: i2c.Direction) bool {
        return self.targetOps().on_start(self.handle, time(now), toDirection(direction));
    }

    pub fn onWrite(self: *Instance, now: i2c.Time, value: u8) bool {
        return self.targetOps().on_write(self.handle, time(now), value);
    }

    pub fn onRead(self: *Instance, now: i2c.Time, controller_ack: bool) u8 {
        return self.targetOps().on_read(self.handle, time(now), controller_ack);
    }

    pub fn onStop(self: *Instance, now: i2c.Time) void {
        if (self.targetOps().on_stop) |f| f(self.handle, time(now));
    }

    pub fn reset(self: *Instance, kind: mmio.ResetKind) void {
        if (self.targetOps().on_reset) |f| f(self.handle, switch (kind) {
            .power_on => .power_on,
            .warm => .warm,
        });
    }

    pub fn persist(self: *Instance) !void {
        const f = self.targetOps().on_persist orelse return;
        if (f(self.handle) != 0) return error.PluginPersistFailed;
    }

    pub fn onEvent(self: *Instance, now: i2c.Time, event: *const i2c.Event) void {
        const converted: c2k.I2cEvent = switch (event.*) {
            .start => |start| .{
                .kind = .start,
                .direction = toDirection(start.direction),
                .address = start.address,
                .repeated = start.repeated,
                .response = switch (start.response) {
                    .ack => .ack,
                    .nack => .nack,
                    .stuck => .stuck,
                },
            },
            .byte => |byte| .{
                .kind = .byte,
                .direction = toDirection(byte.direction),
                .value = byte.value,
                .acked = byte.acked,
            },
            .stop => .{ .kind = .stop },
        };
        self.descriptor.i2c_tap.?.on_event(self.handle, time(now), &converted);
    }

    fn gpioInputOps(self: *const Instance) *const c2k.GpioInputOps {
        return self.descriptor.gpio_input.?;
    }

    pub fn level(self: *Instance, now: gpio_input.Time) bool {
        return self.gpioInputOps().level(self.handle, .{ .cycle = now.cycle, .ps = now.ps });
    }

    pub fn nextEdgePs(self: *Instance, now: gpio_input.Time) ?u64 {
        const at = self.gpioInputOps().next_edge_ps(self.handle, .{ .cycle = now.cycle, .ps = now.ps });
        return if (at == std.math.maxInt(u64)) null else at;
    }

    fn analogInputOps(self: *const Instance) *const c2k.AnalogInputOps {
        return self.descriptor.analog_input.?;
    }

    pub fn microvolts(self: *Instance, now_ps: u64, pin: [*:0]const u8) i64 {
        self.taps.flush();
        return self.analogInputOps().microvolts(self.handle, now_ps, pin);
    }

    pub fn trend(self: *Instance, now_ps: u64, pin: [*:0]const u8) analog.Trend {
        self.taps.flush();
        const slope_fn = self.analogInputOps().slope orelse return .{ .slope = 0, .until_ps = now_ps +| 1 };
        var slope: f64 = 0;
        var until: u64 = std.math.maxInt(u64);
        slope_fn(self.handle, now_ps, pin, &slope, &until);
        return .{ .slope = slope, .until_ps = if (until == std.math.maxInt(u64)) null else until };
    }

    fn pinTapOps(self: *const Instance) *const c2k.PinTapOps {
        return self.descriptor.pin_tap.?;
    }

    fn onChange(ptr: *anyopaque, now: pin_tap.Time, name: [:0]const u8, value: u64) void {
        const self: *Instance = @ptrCast(@alignCast(ptr));
        self.pinTapOps().on_edge(self.handle, .{ .cycle = now.cycle, .ps = now.ps }, name.ptr, value != 0);
    }

    fn onValue(ptr: *anyopaque, now: pin_tap.Time, name: [:0]const u8, value: u64) void {
        const self: *Instance = @ptrCast(@alignCast(ptr));
        self.descriptor.analog_output_tap.?.on_value(self.handle, .{ .cycle = now.cycle, .ps = now.ps }, name.ptr, @bitCast(value));
    }

    fn time(now: i2c.Time) c2k.Time {
        return .{ .cycle = now.cycle, .ps = now.ps };
    }

    fn toDirection(value: i2c.Direction) c2k.I2cDirection {
        return switch (value) {
            .write => .write,
            .read => .read,
        };
    }
};

fn buildTarget(build: models.Build) models.BuildError!i2c.Target {
    return .of(Instance, try create(build, .i2c_target));
}

fn buildTap(build: models.Build) models.BuildError!i2c.Tap {
    return .of(Instance, try create(build, .i2c_tap));
}

fn buildGpioInput(build: models.Build) models.BuildError!gpio_input.Driver {
    return .of(Instance, try create(build, .gpio_input));
}

fn buildAnalogInput(build: models.Build) models.BuildError!analog.Driver {
    return .of(Instance, try create(build, .analog_input));
}

fn buildPinTap(build: models.Build) models.BuildError!pin_tap.Tap {
    const instance = try create(build, .pin_tap);
    return .{ .ptr = instance, .vtable = &.{ .on_change = Instance.onChange } };
}

fn buildAnalogOutputTap(build: models.Build) models.BuildError!pin_tap.Tap {
    const instance = try create(build, .analog_output_tap);
    return .{ .ptr = instance, .vtable = &.{ .on_change = Instance.onValue } };
}

/// Creates a plugin instance, released with the board.
fn create(build: models.Build, role: c2k.Role) !*Instance {
    const descriptor: *const c2k.Plugin = @ptrCast(@alignCast(build.model.context.?));
    const instance = try build.arena.create(Instance);
    var host_context: HostContext = .{ .build = build };
    const host: c2k.Host = .{
        .ctx = &host_context,
        .param_int = HostContext.paramInt,
        .param_bool = HostContext.paramBool,
        .param_string = HostContext.paramString,
        .reject = HostContext.reject,
    };
    const handle = descriptor.create(&host, role) orelse {
        if (host_context.failed) return error.InvalidInput;
        return build.params.diag.fail(build.params.table.line, "{s}: instance creation failed", .{build.model.name});
    };
    instance.* = .{ .descriptor = descriptor, .handle = handle, .taps = build.taps };
    build.onDestroy(instance, Instance.release) catch |err| {
        Instance.release(instance);
        return err;
    };
    // Created despite rejected parameters: released with the board.
    if (host_context.failed) return error.InvalidInput;
    return instance;
}

/// `c2k.Host` services during `create`.
const HostContext = struct {
    build: models.Build,
    /// Parameters rejected, by a type mismatch or by the plugin.
    failed: bool = false,

    fn cast(ctx: ?*anyopaque) *HostContext {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn paramInt(ctx: ?*anyopaque, key: [*:0]const u8, value: *i64) callconv(.c) c2k.ParamStatus {
        const self = cast(ctx);
        const found = self.build.params.integer(std.mem.span(key)) catch return self.invalid();
        value.* = found orelse return .absent;
        return .ok;
    }

    fn paramBool(ctx: ?*anyopaque, key: [*:0]const u8, value: *bool) callconv(.c) c2k.ParamStatus {
        const self = cast(ctx);
        const found = self.build.params.boolean(std.mem.span(key)) catch return self.invalid();
        value.* = found orelse return .absent;
        return .ok;
    }

    fn paramString(ctx: ?*anyopaque, key: [*:0]const u8, value: *[*:0]const u8) callconv(.c) c2k.ParamStatus {
        const self = cast(ctx);
        const found = self.build.params.string(std.mem.span(key)) catch return self.invalid();
        const text = found orelse return .absent;
        value.* = self.build.arena.dupeSentinel(u8, text, 0) catch {
            self.build.params.diag.fail(self.build.params.table.line, "{s}: out of memory", .{self.build.model.name}) catch {};
            return self.invalid();
        };
        return .ok;
    }

    fn reject(ctx: ?*anyopaque, message: [*:0]const u8) callconv(.c) void {
        const self = cast(ctx);
        self.build.params.diag.fail(self.build.params.table.line, "{s}: {s}", .{ self.build.model.name, std.mem.span(message) }) catch {};
        self.failed = true;
    }

    fn invalid(self: *HostContext) c2k.ParamStatus {
        self.failed = true;
        return .invalid;
    }
};

const testing = std.testing;

fn noCreate(_: *const c2k.Host, _: c2k.Role) callconv(.c) ?*anyopaque {
    return null;
}

fn expectRejected(descriptors: []const *const c2k.Plugin, message: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: toml.Diagnostic = .{};
    const native: []const models.Model = &.{.{ .name = "native" }};
    try testing.expectError(error.InvalidInput, toModels(arena_state.allocator(), descriptors, native, &diag));
    try testing.expectEqualStrings(message, diag.message);
}

test "startup checks" {
    const tap_ops: c2k.I2cTapOps = .{ .on_event = undefined };
    const good: c2k.Plugin = .{ .abi_version = c2k.abi_version, .name = "good", .create = noCreate, .i2c_tap = &tap_ops };
    const old: c2k.Plugin = .{ .abi_version = 0, .name = "old", .create = noCreate };
    const clash: c2k.Plugin = .{ .abi_version = c2k.abi_version, .name = "native", .create = noCreate };
    const can: c2k.Plugin = .{ .abi_version = c2k.abi_version, .name = "can", .create = noCreate, .can_node = &tap_ops };
    try expectRejected(&.{ &good, &old }, "plugin 'old': ABI version 0, the emulator expects 4");
    try expectRejected(&.{ &good, &good }, "plugin 'good': compiled in twice");
    try expectRejected(&.{&clash}, "plugin 'native': name taken by a native model");
    try expectRejected(&.{&can}, "plugin 'can': CAN roles are not supported yet");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: toml.Diagnostic = .{};
    const result = try toModels(arena_state.allocator(), &.{&good}, &.{}, &diag);
    try testing.expectEqualStrings("good", result[0].name);
    try testing.expectEqual(null, result[0].i2c_target);
    try testing.expect(result[0].i2c_tap != null);
    var buffer: [32]u8 = undefined;
    try testing.expectEqualStrings("i2c tap", try std.fmt.bufPrint(&buffer, "{f}", .{RoleList{ .descriptor = &good }}));
}
