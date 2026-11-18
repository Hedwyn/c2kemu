//! c2kemu plugin API, Zig side: the types of `c2k_plugin.h`, with the
//! same C ABI layouts (see the header for the rules plugins follow). Zig
//! plugins import it as the `c2k_plugin` module and declare
//! `pub const descriptor: c2k_plugin.Plugin`; the emulator uses it to call
//! plugins of every language.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: MIT

pub const abi_version: u32 = 2;

pub const Time = extern struct {
    /// CPU cycle count.
    cycle: u64,
    /// Emulated time at `cycle`, in picoseconds.
    ps: u64,
};

pub const Role = enum(c_int) {
    i2c_target = 0,
    i2c_tap = 1,
    /// Reserved: no CAN bus yet.
    can_node = 2,
    can_tap = 3,
    gpio_input = 4,
};

pub const ResetKind = enum(c_int) { power_on = 0, warm = 1 };

pub const ParamStatus = enum(c_int) {
    ok = 0,
    /// Not in the board file: the plugin applies its default.
    absent = 1,
    /// Wrong type, already reported: `create` must return null.
    invalid = 2,
};

/// Emulator services available during `create`. Parameter getters leave
/// `value` unchanged when the parameter is absent.
pub const Host = extern struct {
    ctx: ?*anyopaque,
    param_int: *const fn (ctx: ?*anyopaque, key: [*:0]const u8, value: *i64) callconv(.c) ParamStatus,
    param_bool: *const fn (ctx: ?*anyopaque, key: [*:0]const u8, value: *bool) callconv(.c) ParamStatus,
    /// The string lives as long as the instance.
    param_string: *const fn (ctx: ?*anyopaque, key: [*:0]const u8, value: *[*:0]const u8) callconv(.c) ParamStatus,
    /// Rejects the parameters with a message; `create` must then return null.
    reject: *const fn (ctx: ?*anyopaque, message: [*:0]const u8) callconv(.c) void,
};

pub const I2cDirection = enum(c_int) { write = 0, read = 1 };

/// I2C target callbacks.
pub const I2cTargetOps = extern struct {
    /// Start or repeated start at the target's address. Returns the ACK.
    on_start: *const fn (instance: *anyopaque, now: Time, direction: I2cDirection) callconv(.c) bool,
    /// Byte written by the controller. Returns the ACK.
    on_write: *const fn (instance: *anyopaque, now: Time, value: u8) callconv(.c) bool,
    /// Byte read by the controller, which ACKs it unless it is the last one.
    on_read: *const fn (instance: *anyopaque, now: Time, controller_ack: bool) callconv(.c) u8,
    /// End of the target's transaction.
    on_stop: ?*const fn (instance: *anyopaque, now: Time) callconv(.c) void = null,
    /// Device reset; off-chip parts usually only react to power-on resets.
    on_reset: ?*const fn (instance: *anyopaque, kind: ResetKind) callconv(.c) void = null,
    /// Saves persistent state (e.g. at the end of the run). 0 on success.
    on_persist: ?*const fn (instance: *anyopaque) callconv(.c) c_int = null,
};

pub const I2cEventKind = enum(c_int) { start = 0, byte = 1, stop = 2 };

pub const I2cResponse = enum(c_int) {
    ack = 0,
    nack = 1,
    /// A target holds the bus.
    stuck = 2,
};

/// Bus event seen by taps.
pub const I2cEvent = extern struct {
    kind: I2cEventKind,
    /// Start and byte events.
    direction: I2cDirection = .write,
    /// Start: 7-bit address, following a start without stop, response.
    address: u8 = 0,
    repeated: bool = false,
    response: I2cResponse = .ack,
    /// Byte: value, ACK by the target (write) or the controller (read).
    value: u8 = 0,
    acked: bool = false,
};

pub const I2cTapOps = extern struct {
    on_event: *const fn (instance: *anyopaque, now: Time, event: *const I2cEvent) callconv(.c) void,
};

/// GPIO input callbacks: the plugin drives the level seen by a pin the device
/// does not drive. The emulator calls both, plugins never call it back.
pub const GpioInputOps = extern struct {
    /// Level of the pin at `now`. Called at the start and after every edge.
    level: *const fn (instance: *anyopaque, now: Time) callconv(.c) bool,
    /// Time in picoseconds of the first level change after `now`, `maxInt(u64)`
    /// for none.
    next_edge_ps: *const fn (instance: *anyopaque, now: Time) callconv(.c) u64,
};

pub const Plugin = extern struct {
    abi_version: u32,
    /// Model name in board files, unique among compiled-in plugins.
    name: [*:0]const u8,
    /// New instance for `role`, null on failure.
    create: *const fn (host: *const Host, role: Role) callconv(.c) ?*anyopaque,
    destroy: ?*const fn (instance: *anyopaque) callconv(.c) void = null,
    /// Callbacks of each role, null for roles the plugin does not support.
    i2c_target: ?*const I2cTargetOps = null,
    i2c_tap: ?*const I2cTapOps = null,
    /// Reserved: no CAN bus yet, must be null.
    can_node: ?*const anyopaque = null,
    can_tap: ?*const anyopaque = null,
    gpio_input: ?*const GpioInputOps = null,
};
