//! c2kemu plugin API, Zig side: the types of `c2k_plugin.h`, with the
//! same C ABI layouts (see the header for the rules plugins follow). Zig
//! plugins import it as the `c2k_plugin` module and declare
//! `pub const descriptor: c2k_plugin.Plugin`; the emulator uses it to call
//! plugins of every language.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: MIT

pub const abi_version: u32 = 6;

pub const Time = extern struct {
    /// CPU cycle count.
    cycle: u64,
    /// Emulated time at `cycle`, in picoseconds.
    ps: u64,
};

pub const Role = enum(c_int) {
    i2c_target = 0,
    i2c_tap = 1,
    can_node = 2,
    can_tap = 3,
    gpio_input = 4,
    analog_input = 5,
    pin_tap = 6,
    analog_output_tap = 7,
};

pub const ResetKind = enum(c_int) { power_on = 0, warm = 1 };

pub const ParamStatus = enum(c_int) {
    ok = 0,
    /// Not in the board file: the plugin applies its default.
    absent = 1,
    /// Wrong type, already reported: `create` must return null.
    invalid = 2,
};

/// A named signal of the plugin on the trace bus, to hand to waveform exports
/// and front ends: a quantity of the model (a current, a temperature) that
/// the device cannot show. Values are signed integers in the unit the name
/// states (`il1_mA`).
pub const Signal = extern struct {
    ctx: ?*anyopaque,
    /// `value` applies from `now` on. `now` is usually that of the callback
    /// the plugin is in; it may be earlier than other events already
    /// reported (consumers order them). Ignored while the run is not
    /// recording the signal.
    publish: *const fn (ctx: ?*anyopaque, now: Time, value: i64) callconv(.c) void,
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
    /// Declares a signal shown as `<plugin name>.<name>`. Returns null when it
    /// cannot (out of memory). The signal lives as long as the board: valid
    /// beyond `create`, until `destroy`.
    register_signal: *const fn (ctx: ?*anyopaque, name: [*:0]const u8) callconv(.c) ?*const Signal,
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

pub const I2cEventKind = enum(c_int) { start = 0, byte = 1, stop = 2, abandoned = 3 };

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

/// Analog input callbacks: the plugin drives the voltage of an analog pin the
/// device reads (ADC, comparators). The emulator calls both, plugins never
/// call it back. Times are emulated picoseconds and queries are not made in
/// increasing time order.
pub const AnalogInputOps = extern struct {
    /// Voltage of `pin` at `now_ps`, in microvolts. `pin` is the pin or pin
    /// group of the board file entry (`A0`, `A2/B6`). The ADC asks for the
    /// voltage at the end of the sample window of the SOC, not at its trigger.
    microvolts: *const fn (instance: *anyopaque, now_ps: u64, pin: [*:0]const u8) callconv(.c) i64,
    /// Slope of the voltage at `now_ps`, in microvolts per picosecond, and the
    /// time up to which it holds (`maxInt(u64)` for ever). The comparators
    /// predict their crossings from it; a plugin that cannot predict reports a
    /// slope of 0 valid until `now_ps + 1`, which the emulator polls every
    /// cycle. Null does the same.
    slope: ?*const fn (instance: *anyopaque, now_ps: u64, pin: [*:0]const u8, uv_per_ps: *f64, valid_until_ps: *u64) callconv(.c) void = null,
};

/// Pin tap callbacks: the plugin observes the level the board sees on GPIO
/// pins, after the pin mux (a GPIO output, an ePWM output with its dead band
/// and routing, a level applied by a `gpio_input` plugin). Pins start low: a
/// pin high from the start reports an edge at time 0.
/// Edges are delivered in order, a little after they happen, with their exact
/// time in `now`: `now.ps` may fall inside a CPU slice and is the time of the
/// VCD export of the same run. The callback may not call back into the
/// emulator.
pub const PinTapOps = extern struct {
    /// `pin` is the pin name of the board file (`GPIO12`).
    on_edge: *const fn (instance: *anyopaque, now: Time, pin: [*:0]const u8, level: bool) callconv(.c) void,
};

/// Analog output tap callbacks: the plugin observes the voltage the device
/// drives on an analog output pin (buffered DAC). Delivered as
/// the pin taps are.
pub const AnalogOutputTapOps = extern struct {
    /// New voltage of `pin` (`DACA`, `DACB`) in microvolts. Called for each
    /// change; an output that is not enabled is 0.
    on_value: *const fn (instance: *anyopaque, now: Time, pin: [*:0]const u8, microvolts: i64) callconv(.c) void,
};

/// CAN frame. `length` is the number of data bytes of a frame the emulator
/// gives; for a frame the plugin gives, it is ignored (`dlc` and the format
/// decide).
pub const CanFrame = extern struct {
    /// 11-bit identifier, 29-bit when `extended`.
    id: u32,
    extended: bool,
    remote: bool,
    fd: bool,
    bit_rate_switch: bool,
    error_state_indicator: bool,
    dlc: u8,
    length: u8,
    data: [64]u8,
};

/// CAN node callbacks: the plugin is a node of the virtual CAN bus of a
/// module. `on_reset` may be null.
pub const CanNodeOps = extern struct {
    /// Frame to send next and the earliest time it may start, in picoseconds;
    /// false when there is none. Called often: must not change the node's
    /// state, and keeps returning the same frame until `on_tx_done`.
    next_tx: *const fn (instance: *anyopaque, frame: *CanFrame, ready_ps: *u64) callconv(.c) bool,
    /// End of the transmission of the frame `next_tx` returned.
    on_tx_done: *const fn (instance: *anyopaque, now: Time, acked: bool) callconv(.c) void,
    /// Frame sent by another node, at its end of frame.
    on_rx: *const fn (instance: *anyopaque, now: Time, frame: *const CanFrame) callconv(.c) void,
    /// Device reset.
    on_reset: ?*const fn (instance: *anyopaque, kind: ResetKind) callconv(.c) void = null,
};

/// CAN tap callbacks: observes every frame on the bus.
pub const CanTapOps = extern struct {
    /// End of a frame; `acked` is false for an attempt nobody acknowledged.
    on_frame: *const fn (instance: *anyopaque, now: Time, frame: *const CanFrame, acked: bool) callconv(.c) void,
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
    can_node: ?*const CanNodeOps = null,
    can_tap: ?*const CanTapOps = null,
    gpio_input: ?*const GpioInputOps = null,
    analog_input: ?*const AnalogInputOps = null,
    pin_tap: ?*const PinTapOps = null,
    analog_output_tap: ?*const AnalogOutputTapOps = null,
    /// Manifest: a TOML text embedded in the plugin that tells the UI what the plugin is (name, kind, flows,
    /// ports, signals). Null when absent. Read once at start; it never changes behaviour.
    manifest: ?[*]const u8 = null,
    manifest_len: usize = 0,
};
