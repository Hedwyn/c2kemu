//! Plugin tests: the test plugins (`registers.zig`, `.c`, `.cpp`) built into a
//! plugin registry like `-Dplugin` builds, instantiated from a board file on
//! the I2C bus as targets and taps.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const emu = @import("c2kemu");
const plugin_registry = @import("plugin_registry");

const board = emu.board;
const i2c = emu.vbus.i2c;
const testing = std.testing;

extern var c2k_test_zig_live: u32;
extern var c2k_test_zig_tap_events: u32;
extern var c2k_test_zig_persists: u32;
extern var c2k_test_c_live: u32;
extern var c2k_test_c_tap_events: u32;
extern var c2k_test_c_persists: u32;
extern var c2k_test_cpp_live: u32;
extern var c2k_test_cpp_tap_events: u32;
extern var c2k_test_cpp_persists: u32;

const Language = struct {
    model: []const u8,
    live: *u32,
    tap_events: *u32,
    persists: *u32,
};

const languages = [_]Language{
    .{ .model = "test_registers_zig", .live = &c2k_test_zig_live, .tap_events = &c2k_test_zig_tap_events, .persists = &c2k_test_zig_persists },
    .{ .model = "test_registers_c", .live = &c2k_test_c_live, .tap_events = &c2k_test_c_tap_events, .persists = &c2k_test_c_persists },
    .{ .model = "test_registers_cpp", .live = &c2k_test_cpp_live, .tap_events = &c2k_test_cpp_tap_events, .persists = &c2k_test_cpp_persists },
};

fn registry(arena: std.mem.Allocator) !board.models.Registry {
    var diag: board.Diagnostic = .{};
    const plugins = try board.plugins.toModels(arena, plugin_registry.descriptors, board.models.native, &diag);
    return .{ .native = board.models.native, .plugins = plugins };
}

fn timeAt(ps: u64) i2c.Time {
    return .{ .cycle = ps / 1000, .ps = ps };
}

/// Writes `bytes` at `pointer` of the target at `address`, which answers
/// `expected`.
fn writeRegisters(bus: *i2c.Bus, address: i2c.Address, pointer: u8, bytes: []const u8, expected: []const i2c.Response) !void {
    try testing.expectEqual(.ack, bus.start(timeAt(0), address, .write));
    try testing.expectEqual(.ack, bus.writeByte(timeAt(1), pointer));
    for (bytes, expected) |value, response| try testing.expectEqual(response, bus.writeByte(timeAt(2), value));
    bus.stop(timeAt(3));
}

/// Reads `count` bytes from `pointer` of the target at `address`.
fn readRegisters(bus: *i2c.Bus, address: i2c.Address, pointer: u8, buffer: []u8) !void {
    try testing.expectEqual(.ack, bus.start(timeAt(4), address, .write));
    try testing.expectEqual(.ack, bus.writeByte(timeAt(5), pointer));
    try testing.expectEqual(.ack, bus.start(timeAt(6), address, .read));
    for (buffer, 0..) |*value, i| value.* = bus.readByte(timeAt(7), i + 1 < buffer.len).?;
    bus.stop(timeAt(8));
}

test "plugins of each language answer as targets and observe as taps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const models = try registry(arena);

    for (languages) |language| {
        const source = try std.fmt.allocPrint(arena,
            \\preset = "LAUNCHXL-F28P65X"
            \\[[participant]]
            \\bus = "i2c.I2CA"
            \\address = 0x50
            \\model = "{0s}"
            \\params = {{ fill = 0x5A, label = "eeprom" }}
            \\[[participant]]
            \\bus = "i2c.I2CA"
            \\address = 0x51
            \\model = "{0s}"
            \\params = {{ read_only = true }}
            \\[[participant]]
            \\bus = "i2c.I2CA"
            \\role = "tap"
            \\model = "{0s}"
        , .{language.model});
        var diag: board.Diagnostic = .{};
        const loaded = board.Board.load(testing.allocator, source, models, &diag) catch |err| {
            std.debug.print("{s}: {f}\n", .{ language.model, diag });
            return err;
        };
        errdefer loaded.destroy();
        try testing.expectEqual(3, language.live.*);
        const tap_events_before = language.tap_events.*;
        const bus = loaded.i2cBus("I2CA").?;

        try writeRegisters(bus, 0x50, 0x03, &.{ 0x11, 0x22 }, &.{ .ack, .ack });
        var buffer: [3]u8 = undefined;
        try readRegisters(bus, 0x50, 0x03, &buffer);
        try testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x5A }, &buffer);
        try writeRegisters(bus, 0x51, 0x00, &.{0x77}, &.{.nack});

        bus.reset(.power_on);
        try readRegisters(bus, 0x50, 0x03, buffer[0..1]);
        try testing.expectEqual(0x5A, buffer[0]);
        try readRegisters(bus, 0x51, 0x00, buffer[0..1]);
        try testing.expectEqual(0x00, buffer[0]);
        // 5 + 7 + 4 + 2 * 5 bus events.
        try testing.expectEqual(26, language.tap_events.* - tap_events_before);

        const persists_before = language.persists.*;
        try loaded.persist();
        try testing.expectEqual(2, language.persists.* - persists_before);
        loaded.destroy();
        try testing.expectEqual(0, language.live.*);
    }
}

test "plugin parameters checked by the host and by the plugins" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const models = try registry(arena);

    const cases = [_]struct { params: []const u8, line: u32, message: []const u8 }{
        .{ .params = "{ label = 'reject' }", .line = 6, .message = "{s}: label rejected" },
        .{ .params = "{ fill = 300 }", .line = 6, .message = "{s}: fill out of range" },
        .{ .params = "{ fill = 'x' }", .line = 6, .message = "{s}.fill: expected an integer, got a string" },
        .{ .params = "{ speed = 1 }", .line = 6, .message = "{s}: unknown key 'speed'" },
    };
    for (languages) |language| {
        inline for (cases) |case| {
            const source = try std.fmt.allocPrint(arena,
                \\preset = "LAUNCHXL-F28P65X"
                \\[[participant]]
                \\bus = "i2c.I2CA"
                \\address = 0x50
                \\model = "{s}"
                \\params = {s}
            , .{ language.model, case.params });
            var diag: board.Diagnostic = .{};
            try testing.expectError(error.InvalidInput, board.Board.load(testing.allocator, source, models, &diag));
            try testing.expectEqualStrings(try std.fmt.allocPrint(arena, case.message, .{language.model}), diag.message);
            try testing.expectEqual(case.line, diag.line);
            try testing.expectEqual(0, language.live.*);
        }
    }
}

test "a plugin drives a GPIO pin, edges reach GPxDAT" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const models = try registry(arena_state.allocator());

    var diag: board.Diagnostic = .{};
    const loaded = board.Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F28P65X"
        \\[gpio]
        \\GPIO7 = 1
        \\[[participant]]
        \\bus = "gpio.GPIO20"
        \\model = "test_button_c"
        \\params = { press_us = 250 }
    , models, &diag) catch |err| {
        std.debug.print("{f}\n", .{diag});
        return err;
    };
    defer loaded.destroy();

    var pins: emu.gpio.Gpio = .{};
    var inputs = loaded.gpioInputs();
    inputs.start(&pins);
    try testing.expect(pins.pinLevel(7));
    try testing.expect(pins.pinLevel(20));
    try testing.expectEqual(250_000_000, inputs.nextPs());
    inputs.apply(.{ .cycle = 50_000, .ps = 250_000_000 }, &pins);
    try testing.expect(pins.pinLevel(7));
    try testing.expect(!pins.pinLevel(20));
    try testing.expectEqual(null, inputs.nextPs());
}
