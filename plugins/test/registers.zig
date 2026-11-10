//! Test plugin, also the reference for Zig plugins: 16-byte register file as
//! I2C target (the first byte written after a start sets the register pointer,
//! the next ones are stored), event counter as I2C tap. C and C++ versions sit
//! next to it. Counters are exported for the plugin tests.
//!
//! Parameters: `fill` (initial and power-on value, default 0), `read_only`
//! (NACKs data bytes), `label` (`reject` makes creation fail).
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const c2k = @import("c2k_plugin");

export var c2k_test_zig_live: u32 = 0;
export var c2k_test_zig_tap_events: u32 = 0;
export var c2k_test_zig_persists: u32 = 0;

const Registers = struct {
    data: [16]u8,
    fill: u8,
    read_only: bool,
    pointer: u8 = 0,
    pointer_set: bool = false,

    fn cast(instance: *anyopaque) *Registers {
        return @ptrCast(@alignCast(instance));
    }
};

fn create(host: *const c2k.Host, role: c2k.Role) callconv(.c) ?*anyopaque {
    _ = role;
    var fill: i64 = 0;
    var read_only = false;
    var label: [*:0]const u8 = "";
    if (host.param_int(host.ctx, "fill", &fill) == .invalid) return null;
    if (host.param_bool(host.ctx, "read_only", &read_only) == .invalid) return null;
    if (host.param_string(host.ctx, "label", &label) == .invalid) return null;
    const fill_byte = std.math.cast(u8, fill) orelse {
        host.reject(host.ctx, "fill out of range");
        return null;
    };
    if (std.mem.eql(u8, std.mem.span(label), "reject")) {
        host.reject(host.ctx, "label rejected");
        return null;
    }
    const self = std.heap.page_allocator.create(Registers) catch return null;
    self.* = .{ .data = @splat(fill_byte), .fill = fill_byte, .read_only = read_only };
    c2k_test_zig_live += 1;
    return self;
}

fn destroy(instance: *anyopaque) callconv(.c) void {
    std.heap.page_allocator.destroy(Registers.cast(instance));
    c2k_test_zig_live -= 1;
}

fn onStart(instance: *anyopaque, _: c2k.Time, _: c2k.I2cDirection) callconv(.c) bool {
    Registers.cast(instance).pointer_set = false;
    return true;
}

fn onWrite(instance: *anyopaque, _: c2k.Time, value: u8) callconv(.c) bool {
    const self = Registers.cast(instance);
    if (!self.pointer_set) {
        self.pointer = value % @as(u8, self.data.len);
        self.pointer_set = true;
        return true;
    }
    if (self.read_only) return false;
    self.data[self.pointer] = value;
    self.pointer = (self.pointer + 1) % @as(u8, self.data.len);
    return true;
}

fn onRead(instance: *anyopaque, _: c2k.Time, _: bool) callconv(.c) u8 {
    const self = Registers.cast(instance);
    defer self.pointer = (self.pointer + 1) % @as(u8, self.data.len);
    return self.data[self.pointer];
}

fn onReset(instance: *anyopaque, kind: c2k.ResetKind) callconv(.c) void {
    const self = Registers.cast(instance);
    if (kind == .power_on) self.data = @splat(self.fill);
}

fn onPersist(_: *anyopaque) callconv(.c) c_int {
    c2k_test_zig_persists += 1;
    return 0;
}

fn onEvent(_: *anyopaque, _: c2k.Time, _: *const c2k.I2cEvent) callconv(.c) void {
    c2k_test_zig_tap_events += 1;
}

pub const descriptor: c2k.Plugin = .{
    .abi_version = c2k.abi_version,
    .name = "test_registers_zig",
    .create = create,
    .destroy = destroy,
    .i2c_target = &.{
        .on_start = onStart,
        .on_write = onWrite,
        .on_read = onRead,
        .on_reset = onReset,
        .on_persist = onPersist,
    },
    .i2c_tap = &.{ .on_event = onEvent },
};
