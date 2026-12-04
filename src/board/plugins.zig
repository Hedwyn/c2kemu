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
const manifest_mod = @import("manifest.zig");
const toml = @import("toml.zig");
const i2c = @import("../vbus/i2c/bus.zig");
const can = @import("../vbus/can/bus.zig");
const mmio = @import("../mmio.zig");
const gpio_input = @import("../gpio_input.zig");
const analog = @import("../analog.zig");
const pin_tap = @import("../pin_tap.zig");
const plugin_signals = @import("../plugin_signals.zig");

/// Board models of the plugin `descriptors`, after the startup checks: ABI
/// version, names unique among plugins and `native` models, manifests.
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
        for (native) |other| {
            if (std.mem.eql(u8, other.name, name)) return diag.fail(0, "plugin '{s}': name taken by a native model", .{name});
        }
        for (result[0..i]) |other| {
            if (std.mem.eql(u8, other.name, name)) return diag.fail(0, "plugin '{s}': compiled in twice", .{name});
        }
        model.* = .{
            .name = name,
            .manifest = try manifest_mod.load(arena, descriptor, diag),
            .context = descriptor,
            .i2c_target = if (descriptor.i2c_target != null) buildTarget else null,
            .i2c_tap = if (descriptor.i2c_tap != null) buildTap else null,
            .can_node = if (descriptor.can_node != null) buildCanNode else null,
            .can_tap = if (descriptor.can_tap != null) buildCanTap else null,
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
            .{ .present = self.descriptor.can_node != null, .name = "can node" },
            .{ .present = self.descriptor.can_tap != null, .name = "can tap" },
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
            .abandoned => .{ .kind = .abandoned },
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

/// Node of a CAN bus backed by a plugin instance. The frame `next_tx` gives
/// is converted into `tx_frame`, which the bus reads until the next call.
const CanNodeAdapter = struct {
    instance: *Instance,
    tx_frame: can.Frame = .{ .id = 0 },

    fn ops(self: *const CanNodeAdapter) *const c2k.CanNodeOps {
        return self.instance.descriptor.can_node.?;
    }

    pub fn nextTx(self: *CanNodeAdapter) ?can.TxRequest {
        var frame: c2k.CanFrame = undefined;
        var ready_ps: u64 = 0;
        if (!self.ops().next_tx(self.instance.handle, &frame, &ready_ps)) return null;
        self.tx_frame = frameFromC(&frame);
        return .{ .frame = &self.tx_frame, .ready_ps = ready_ps };
    }

    pub fn onTxDone(self: *CanNodeAdapter, now: can.Time, _: *const can.Frame, acked: bool) void {
        self.ops().on_tx_done(self.instance.handle, .{ .cycle = now.cycle, .ps = now.ps }, acked);
    }

    pub fn onRx(self: *CanNodeAdapter, now: can.Time, frame: *const can.Frame) void {
        const converted = frameToC(frame);
        self.ops().on_rx(self.instance.handle, .{ .cycle = now.cycle, .ps = now.ps }, &converted);
    }

    pub fn reset(self: *CanNodeAdapter, kind: mmio.ResetKind) void {
        if (self.ops().on_reset) |f| f(self.instance.handle, switch (kind) {
            .power_on => .power_on,
            .warm => .warm,
        });
    }
};

/// Observer of a CAN bus backed by a plugin instance: told of every frame
/// at its end.
const CanTapAdapter = struct {
    instance: *Instance,

    pub fn onEvent(self: *CanTapAdapter, now: can.Time, event: *const can.Event) void {
        const end = switch (event.*) {
            .frame_start => return,
            .frame_end => |end| end,
        };
        const converted = frameToC(end.frame);
        self.instance.descriptor.can_tap.?.on_frame(self.instance.handle, .{ .cycle = now.cycle, .ps = now.ps }, &converted, end.acked);
    }
};

fn frameToC(frame: *const can.Frame) c2k.CanFrame {
    var converted: c2k.CanFrame = .{
        .id = frame.id,
        .extended = frame.extended,
        .remote = frame.remote,
        .fd = frame.fd,
        .bit_rate_switch = frame.bit_rate_switch,
        .error_state_indicator = frame.error_state_indicator,
        .dlc = frame.dlc,
        .length = frame.len(),
        .data = @splat(0),
    };
    @memcpy(converted.data[0..frame.len()], frame.payload());
    return converted;
}

/// Frame given by a plugin, brought into the ranges the bus expects.
fn frameFromC(frame: *const c2k.CanFrame) can.Frame {
    const id_mask: u32 = if (frame.extended) 0x1FFF_FFFF else 0x7FF;
    var converted: can.Frame = .{
        .id = @intCast(frame.id & id_mask),
        .extended = frame.extended,
        .remote = frame.remote,
        .fd = frame.fd,
        .bit_rate_switch = frame.fd and frame.bit_rate_switch,
        .error_state_indicator = frame.fd and frame.error_state_indicator,
        .dlc = @intCast(@min(frame.dlc, 15)),
    };
    // Remote frames do not exist in CAN FD.
    if (converted.fd) converted.remote = false;
    @memcpy(converted.data[0..converted.len()], frame.data[0..converted.len()]);
    return converted;
}

fn buildCanNode(build: models.Build) models.BuildError!can.Node {
    const adapter = try build.arena.create(CanNodeAdapter);
    adapter.* = .{ .instance = try create(build, .can_node) };
    return .of(CanNodeAdapter, adapter);
}

fn buildCanTap(build: models.Build) models.BuildError!can.Tap {
    const adapter = try build.arena.create(CanTapAdapter);
    adapter.* = .{ .instance = try create(build, .can_tap) };
    return .of(CanTapAdapter, adapter);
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
        .register_signal = HostContext.registerSignal,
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

    fn registerSignal(ctx: ?*anyopaque, name: [*:0]const u8) callconv(.c) ?*const c2k.Signal {
        const self = cast(ctx);
        const arena = self.build.arena;
        const entry = self.build.signals.add(arena, self.build.model.name, arena.dupe(u8, std.mem.span(name)) catch return null) catch return null;
        const signal = arena.create(c2k.Signal) catch return null;
        signal.* = .{ .ctx = entry, .publish = publishSignal };
        return signal;
    }

    fn publishSignal(ctx: ?*anyopaque, now: c2k.Time, value: i64) callconv(.c) void {
        const entry: *const plugin_signals.Entry = @ptrCast(@alignCast(ctx.?));
        entry.publish(now.cycle, now.ps, value);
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
    try expectRejected(&.{ &good, &old }, "plugin 'old': ABI version 0, the emulator expects 6");
    try expectRejected(&.{ &good, &good }, "plugin 'good': compiled in twice");
    try expectRejected(&.{&clash}, "plugin 'native': name taken by a native model");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: toml.Diagnostic = .{};
    const result = try toModels(arena_state.allocator(), &.{&good}, &.{}, &diag);
    try testing.expectEqualStrings("good", result[0].name);
    try testing.expectEqual(null, result[0].i2c_target);
    try testing.expect(result[0].i2c_tap != null);
    var buffer: [32]u8 = undefined;
    try testing.expectEqualStrings("i2c tap", try std.fmt.bufPrint(&buffer, "{f}", .{RoleList{ .descriptor = &good }}));
    try testing.expectEqualStrings("can node, can tap", try std.fmt.bufPrint(&buffer, "{f}", .{RoleList{ .descriptor = &CanPluginState.descriptor }}));
}

const test_manifest =
    \\name = "Tap"
    \\kind = "sensor"
    \\[[flow]]
    \\from = "i2c_tap"
    \\to = "i2c_tap"
    \\label = "bus to itself"
;

test "manifests: read at startup, absent without one, checked against the roles" {
    const tap_ops: c2k.I2cTapOps = .{ .on_event = undefined };
    const with: c2k.Plugin = .{ .abi_version = c2k.abi_version, .name = "with", .create = noCreate, .i2c_tap = &tap_ops, .manifest = test_manifest.ptr, .manifest_len = test_manifest.len };
    const without: c2k.Plugin = .{ .abi_version = c2k.abi_version, .name = "without", .create = noCreate, .i2c_tap = &tap_ops };
    const wrong = "name = \"x\"\n[[flow]]\nfrom = \"pin_tap\"\nto = \"i2c_tap\"\n";
    const bad: c2k.Plugin = .{ .abi_version = c2k.abi_version, .name = "bad", .create = noCreate, .i2c_tap = &tap_ops, .manifest = wrong.ptr, .manifest_len = wrong.len };
    try expectRejected(&.{&bad}, "plugin 'bad' manifest.flow.from: the plugin has no role 'pin_tap'");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: toml.Diagnostic = .{};
    const result = try toModels(arena_state.allocator(), &.{ &with, &without }, &.{}, &diag);
    try testing.expectEqualStrings("Tap", result[0].manifest.?.name);
    try testing.expectEqual(manifest_mod.Kind.sensor, result[0].manifest.?.kind);
    try testing.expectEqual(null, result[1].manifest);
}

test "register_signal: a plugin's signal reaches the bus with the time it gives" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var registry: plugin_signals.Registry = .{};
    var taps: pin_tap.Dispatcher = .{};
    var cleanups: std.ArrayList(models.Cleanup) = .empty;
    const model: models.Model = .{ .name = "plant" };
    var context: HostContext = .{ .build = .{
        .model = &model,
        .arena = arena_state.allocator(),
        .params = undefined,
        .cleanups = &cleanups,
        .taps = &taps,
        .signals = &registry,
    } };
    const signal = HostContext.registerSignal(&context, "il1_mA").?;

    var cycles: u64 = 0;
    var time: @import("../timebase.zig").TimeBase = .init(&cycles, 100_000_000);
    var bus: @import("../trace.zig").Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    try registry.connect(testing.allocator, &bus);
    var buffer: [4]@import("../trace.zig").Event = undefined;
    var ring: @import("../trace.zig").Ring = .init(&buffer);
    try bus.subscribe(testing.allocator, .{ .ring = &ring, .patterns = &.{"plant.*"} });
    try bus.begin(testing.allocator);
    cycles = 1000;
    signal.publish(signal.ctx, .{ .cycle = 40, .ps = 400_000 }, -3);
    const events = ring.readable();
    try testing.expectEqual(1, events.len);
    try testing.expectEqual(400_000, events[0].time_ps);
    try testing.expectEqual(40, events[0].cycle);
    try testing.expectEqual(-3, @as(i64, @bitCast(events[0].value)));
    try testing.expectEqualStrings("plant", bus.signals.items[events[0].signal].scope);
}

/// Plugin state of the CAN tests: sends a frame (id + 1) after each frame it
/// receives and counts what the tap sees.
const CanPluginState = struct {
    pending: ?c2k.CanFrame = null,
    done: u32 = 0,
    last_acked: bool = false,
    tapped: u32 = 0,
    tapped_unacked: u32 = 0,

    fn cast(instance: *anyopaque) *CanPluginState {
        return @ptrCast(@alignCast(instance));
    }

    fn nextTx(instance: *anyopaque, frame: *c2k.CanFrame, ready_ps: *u64) callconv(.c) bool {
        const self = cast(instance);
        frame.* = self.pending orelse return false;
        ready_ps.* = 1_000_000;
        return true;
    }

    fn onTxDone(instance: *anyopaque, _: c2k.Time, acked: bool) callconv(.c) void {
        const self = cast(instance);
        self.done += 1;
        self.last_acked = acked;
        if (acked) self.pending = null;
    }

    fn onRx(instance: *anyopaque, _: c2k.Time, frame: *const c2k.CanFrame) callconv(.c) void {
        var answer = frame.*;
        answer.id += 1;
        cast(instance).pending = answer;
    }

    fn onFrame(instance: *anyopaque, _: c2k.Time, _: *const c2k.CanFrame, acked: bool) callconv(.c) void {
        const self = cast(instance);
        self.tapped += 1;
        if (!acked) self.tapped_unacked += 1;
    }

    const node_ops: c2k.CanNodeOps = .{ .next_tx = nextTx, .on_tx_done = onTxDone, .on_rx = onRx };
    const tap_ops: c2k.CanTapOps = .{ .on_frame = onFrame };
    const descriptor: c2k.Plugin = .{
        .abi_version = c2k.abi_version,
        .name = "can_test",
        .create = noCreate,
        .can_node = &node_ops,
        .can_tap = &tap_ops,
    };
};

test "CAN roles: a plugin node answers frames, a plugin tap sees them" {
    var state: CanPluginState = .{};
    var dispatcher: pin_tap.Dispatcher = .{};
    var instance: Instance = .{ .descriptor = &CanPluginState.descriptor, .handle = &state, .taps = &dispatcher };
    var node_adapter: CanNodeAdapter = .{ .instance = &instance };
    var tap_adapter: CanTapAdapter = .{ .instance = &instance };

    var bus: can.Bus = .init("MCANA", .{ .bit_rate = 1_000_000 });
    defer bus.deinit(testing.allocator);
    const Sender = struct {
        frame: can.Frame,
        sent: bool = false,
        pub fn nextTx(self: *@This()) ?can.TxRequest {
            return if (self.sent) null else .{ .frame = &self.frame, .ready_ps = 0 };
        }
        pub fn onTxDone(self: *@This(), _: can.Time, _: *const can.Frame, acked: bool) void {
            self.sent = acked;
        }
        pub fn onRx(_: *@This(), _: can.Time, _: *const can.Frame) void {}
    };
    var sender: Sender = .{ .frame = .classic(0x100, false, &.{ 1, 2, 3 }) };
    _ = try bus.attach(testing.allocator, .of(Sender, &sender));
    _ = try bus.attach(testing.allocator, .of(CanNodeAdapter, &node_adapter));
    try bus.attachTap(testing.allocator, .of(CanTapAdapter, &tap_adapter));
    bus.advance(.{ .cycle = 0, .ps = 1_000_000_000 });
    try testing.expect(sender.sent);
    try testing.expectEqual(1, state.done);
    try testing.expect(state.last_acked);
    // The request and the answer.
    try testing.expectEqual(2, state.tapped);
    try testing.expectEqual(0, state.tapped_unacked);
}

test "CAN roles: frames cross the ABI intact, out-of-range values are brought back" {
    var frame: can.Frame = .classic(0x1ABCDEF, true, &.{ 0xDE, 0xAD });
    const converted = frameToC(&frame);
    try testing.expectEqual(2, converted.length);
    try testing.expect(frameFromC(&converted).eql(&frame));

    var fd: can.Frame = .{ .id = 0x55, .fd = true, .bit_rate_switch = true, .dlc = 9 };
    fd.data[11] = 7;
    try testing.expect(frameFromC(&frameToC(&fd)).eql(&fd));

    var odd = frameToC(&frame);
    odd.extended = false;
    odd.id = 0xFFFF_FFFF;
    odd.dlc = 200;
    odd.fd = true;
    odd.remote = true;
    odd.bit_rate_switch = true;
    const fixed = frameFromC(&odd);
    try testing.expectEqual(0x7FF, fixed.id);
    try testing.expectEqual(15, fixed.dlc);
    try testing.expect(!fixed.remote);
    try testing.expectEqual(64, fixed.len());
}
