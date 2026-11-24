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

extern var c2k_test_taps_zig_live: u32;
extern var c2k_test_taps_zig_edges: u32;
extern var c2k_test_taps_zig_edge_cycle: [32]u64;
extern var c2k_test_taps_zig_edge_ps: [32]u64;
extern var c2k_test_taps_zig_edge_pin: [32]u32;
extern var c2k_test_taps_zig_edge_level: [32]u8;
extern var c2k_test_taps_zig_values: u32;
extern var c2k_test_taps_zig_value_cycle: [32]u64;
extern var c2k_test_taps_zig_value_ps: [32]u64;
extern var c2k_test_taps_zig_value_pin: [32][8]u8;
extern var c2k_test_taps_zig_value_uv: [32]i64;
extern var c2k_test_taps_c_live: u32;
extern var c2k_test_taps_c_edges: u32;
extern var c2k_test_taps_c_edge_cycle: [32]u64;
extern var c2k_test_taps_c_edge_ps: [32]u64;
extern var c2k_test_taps_c_edge_pin: [32]u32;
extern var c2k_test_taps_c_edge_level: [32]u8;
extern var c2k_test_taps_c_values: u32;
extern var c2k_test_taps_c_value_cycle: [32]u64;
extern var c2k_test_taps_c_value_ps: [32]u64;
extern var c2k_test_taps_c_value_pin: [32][8]u8;
extern var c2k_test_taps_c_value_uv: [32]i64;
extern var c2k_test_taps_cpp_live: u32;
extern var c2k_test_taps_cpp_edges: u32;
extern var c2k_test_taps_cpp_edge_cycle: [32]u64;
extern var c2k_test_taps_cpp_edge_ps: [32]u64;
extern var c2k_test_taps_cpp_edge_pin: [32]u32;
extern var c2k_test_taps_cpp_edge_level: [32]u8;
extern var c2k_test_taps_cpp_values: u32;
extern var c2k_test_taps_cpp_value_cycle: [32]u64;
extern var c2k_test_taps_cpp_value_ps: [32]u64;
extern var c2k_test_taps_cpp_value_pin: [32][8]u8;
extern var c2k_test_taps_cpp_value_uv: [32]i64;

/// What a tap plugin recorded.
const TapLog = struct {
    model: []const u8,
    live: *u32,
    edges: *u32,
    edge_cycle: *[32]u64,
    edge_ps: *[32]u64,
    edge_pin: *[32]u32,
    edge_level: *[32]u8,
    values: *u32,
    value_cycle: *[32]u64,
    value_ps: *[32]u64,
    value_pin: *[32][8]u8,
    value_uv: *[32]i64,
};

const tap_logs = [_]TapLog{
    .{ .model = "test_taps_zig", .live = &c2k_test_taps_zig_live, .edges = &c2k_test_taps_zig_edges, .edge_cycle = &c2k_test_taps_zig_edge_cycle, .edge_ps = &c2k_test_taps_zig_edge_ps, .edge_pin = &c2k_test_taps_zig_edge_pin, .edge_level = &c2k_test_taps_zig_edge_level, .values = &c2k_test_taps_zig_values, .value_cycle = &c2k_test_taps_zig_value_cycle, .value_ps = &c2k_test_taps_zig_value_ps, .value_pin = &c2k_test_taps_zig_value_pin, .value_uv = &c2k_test_taps_zig_value_uv },
    .{ .model = "test_taps_c", .live = &c2k_test_taps_c_live, .edges = &c2k_test_taps_c_edges, .edge_cycle = &c2k_test_taps_c_edge_cycle, .edge_ps = &c2k_test_taps_c_edge_ps, .edge_pin = &c2k_test_taps_c_edge_pin, .edge_level = &c2k_test_taps_c_edge_level, .values = &c2k_test_taps_c_values, .value_cycle = &c2k_test_taps_c_value_cycle, .value_ps = &c2k_test_taps_c_value_ps, .value_pin = &c2k_test_taps_c_value_pin, .value_uv = &c2k_test_taps_c_value_uv },
    .{ .model = "test_taps_cpp", .live = &c2k_test_taps_cpp_live, .edges = &c2k_test_taps_cpp_edges, .edge_cycle = &c2k_test_taps_cpp_edge_cycle, .edge_ps = &c2k_test_taps_cpp_edge_ps, .edge_pin = &c2k_test_taps_cpp_edge_pin, .edge_level = &c2k_test_taps_cpp_edge_level, .values = &c2k_test_taps_cpp_values, .value_cycle = &c2k_test_taps_cpp_value_cycle, .value_ps = &c2k_test_taps_cpp_value_ps, .value_pin = &c2k_test_taps_cpp_value_pin, .value_uv = &c2k_test_taps_cpp_value_uv },
};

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

        bus.reset(.{ .cycle = 0, .ps = 0 }, .power_on);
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

const analog_models = [_][]const u8{ "test_analog_zig", "test_analog_c", "test_analog_cpp" };

fn loadAnalog(allocator: std.mem.Allocator, models: board.models.Registry, text: []const u8) !*board.Board {
    var diag: board.Diagnostic = .{};
    return board.Board.load(allocator, text, models, &diag) catch |err| {
        std.debug.print("{f}\n", .{diag});
        return err;
    };
}

test "analog plugins of each language match the scripted ramp, with exact slope" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const models = try registry(arena);

    const scripted = try loadAnalog(testing.allocator, models,
        \\preset = "LAUNCHXL-F28P65X"
        \\[analog]
        \\A0 = { from_mv = 100, to_mv = 3200, period = "1ms" }
    );
    defer scripted.destroy();

    for (analog_models) |model| {
        const text = try std.fmt.allocPrint(arena,
            \\preset = "LAUNCHXL-F28P65X"
            \\[analog]
            \\A0 = {{ source = "plugin", model = "{s}", params = {{ shape = "ramp", from_uv = 100000, to_uv = 3200000, period_us = 1000 }} }}
        , .{model});
        const loaded = try loadAnalog(testing.allocator, models, text);
        defer loaded.destroy();
        var ps: u64 = 0;
        while (ps < 3_500_000_000) : (ps += 7_919_003) {
            try testing.expectEqual(scripted.analog.microvolts(0, 0, ps), loaded.analog.microvolts(0, 0, ps));
            const expected = emu.analog.trend(scripted.analog.entries[0].source, ps);
            const actual = emu.analog.trend(loaded.analog.entries[0].source, ps);
            try testing.expectEqual(expected.slope, actual.slope);
            try testing.expectEqual(expected.until_ps, actual.until_ps);
        }
    }
}

test "analog plugins: constant, step invalidating its slope, no slope, noise on top" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const models = try registry(arena);

    for (analog_models) |model| {
        const text = try std.fmt.allocPrint(arena,
            \\preset = "LAUNCHXL-F28P65X"
            \\[analog]
            \\A0 = {{ source = "plugin", model = "{0s}", params = {{ from_uv = 1500000 }} }}
            \\A1 = {{ source = "plugin", model = "{0s}", params = {{ shape = "step", from_uv = 1000000, to_uv = 2000000, step_at_us = 50 }} }}
            \\A2 = {{ source = "plugin", model = "{0s}", params = {{ shape = "noslope", to_uv = 3300000, period_us = 1000 }} }}
            \\A3 = {{ source = "plugin", model = "{0s}", noise_mv = 4, params = {{ from_uv = 1000000 }} }}
        , .{model});
        const loaded = try loadAnalog(testing.allocator, models, text);
        defer loaded.destroy();
        const inputs = loaded.analog;
        const us: u64 = 1_000_000;

        try testing.expectEqual(1_500_000, inputs.microvolts(0, 0, 123 * us));
        const constant = emu.analog.trend(inputs.entries[0].source, 5 * us);
        try testing.expectEqual(0.0, constant.slope);
        try testing.expectEqual(null, constant.until_ps);

        try testing.expectEqual(1_000_000, inputs.microvolts(0, 1, 49 * us));
        try testing.expectEqual(2_000_000, inputs.microvolts(0, 1, 50 * us));
        const before = emu.analog.trend(inputs.entries[1].source, 10 * us);
        try testing.expectEqual(0.0, before.slope);
        try testing.expectEqual(50 * us, before.until_ps.?);
        try testing.expectEqual(null, emu.analog.trend(inputs.entries[1].source, 60 * us).until_ps);

        const blind = emu.analog.trend(inputs.entries[2].source, 10 * us);
        try testing.expectEqual(0.0, blind.slope);
        try testing.expectEqual(10 * us + 1, blind.until_ps.?);
        try testing.expectEqual(1_650_000, inputs.microvolts(0, 2, 500 * us));

        var distinct = false;
        for (0..50) |i| {
            const uv = inputs.microvolts(0, 3, i * us);
            try testing.expect(uv >= 996_000 and uv <= 1_004_000);
            if (uv != 1_000_000) distinct = true;
        }
        try testing.expect(distinct);
    }
}

test "analog plugin entries reject bad parameters and models that cannot drive a pin" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const models = try registry(arena);

    const cases = [_]struct { entry: []const u8, line: u32, message: []const u8 }{
        .{ .entry = "{ source = \"plugin\", model = \"test_analog_c\", params = { shape = \"saw\" } }", .line = 3, .message = "unknown shape" },
        .{ .entry = "{ source = \"plugin\", model = \"test_button_c\" }", .line = 3, .message = "model 'test_button_c' cannot drive an analog pin" },
        .{ .entry = "{ source = \"plugin\", model = \"nope\" }", .line = 3, .message = "unknown model 'nope'" },
        .{ .entry = "{ source = \"plugin\" }", .line = 3, .message = "analog.A0: missing 'model'" },
        .{ .entry = "{ source = \"script\", model = \"test_analog_c\" }", .line = 3, .message = "analog.A0.source: unknown source 'script' (plugin)" },
    };
    for (cases) |case| {
        const text = try std.fmt.allocPrint(arena, "preset = \"LAUNCHXL-F28P65X\"\n[analog]\nA0 = {s}\n", .{case.entry});
        var diag: board.Diagnostic = .{};
        try testing.expectError(error.InvalidInput, board.Board.load(testing.allocator, text, models, &diag));
        try testing.expectEqual(case.line, diag.line);
        try testing.expect(std.mem.startsWith(u8, diag.message, case.message) or std.mem.indexOf(u8, diag.message, case.message) != null);
    }
}

/// Trace bus on 100 MHz cycles (10 ns each) with the pins of `pins`, the
/// board's taps connected.
const PinFixture = struct {
    cycles: u64 = 0,
    time: emu.timebase.TimeBase = undefined,
    bus: emu.trace.Bus = undefined,
    pins: emu.gpio.Gpio = .{},
    ring_buffer: [64]emu.trace.Event = undefined,
    ring: emu.trace.Ring = undefined,

    fn start(self: *PinFixture, loaded: *board.Board) !void {
        self.time = .init(&self.cycles, 100_000_000);
        self.bus = .init(&self.time);
        try self.pins.connect(testing.allocator, &self.bus);
        try loaded.taps.connect(testing.allocator, &self.bus);
        // What an export (VCD) receives.
        self.ring = .init(&self.ring_buffer);
        try self.bus.subscribe(testing.allocator, .{ .ring = &self.ring, .patterns = &.{"gpio.*"} });
        try self.bus.begin(testing.allocator);
    }

    fn deinit(self: *PinFixture, loaded: *board.Board) void {
        loaded.taps.deinit(testing.allocator);
        self.bus.deinit(testing.allocator);
    }
};

test "pin taps of each language see the edges of their pins with the trace time stamps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const models = try registry(arena);

    for (tap_logs) |log| {
        log.edges.* = 0;
        const text = try std.fmt.allocPrint(arena,
            \\preset = "LAUNCHXL-F28P65X"
            \\[[participant]]
            \\bus = "gpio"
            \\pins = ["GPIO12", "GPIO40"]
            \\role = "tap"
            \\model = "{s}"
        , .{log.model});
        const loaded = try loadAnalog(testing.allocator, models, text);
        defer loaded.destroy();
        try testing.expectEqual(1, log.live.*);
        var f: PinFixture = .{};
        try f.start(loaded);
        defer f.deinit(loaded);

        // Pin 13 is not tapped.
        const changes = [_]struct { cycle: u64, pin: u8, level: bool }{
            .{ .cycle = 3, .pin = 12, .level = true },
            .{ .cycle = 3, .pin = 13, .level = true },
            .{ .cycle = 7, .pin = 40, .level = true },
            .{ .cycle = 9, .pin = 12, .level = false },
        };
        for (changes) |change| {
            f.cycles = change.cycle;
            f.pins.setExternalLevel(change.pin, change.level, null);
        }
        f.cycles = 20;
        // Delivered when the run flushes the taps, not before.
        try testing.expectEqual(0, log.edges.*);
        loaded.taps.flush();
        try testing.expectEqual(3, log.edges.*);
        const expected = [_]struct { cycle: u64, pin: u32, level: u8 }{
            .{ .cycle = 3, .pin = 12, .level = 1 },
            .{ .cycle = 7, .pin = 40, .level = 1 },
            .{ .cycle = 9, .pin = 12, .level = 0 },
        };
        for (expected, 0..) |edge, i| {
            try testing.expectEqual(edge.cycle, log.edge_cycle[i]);
            try testing.expectEqual(edge.cycle * 10_000, log.edge_ps[i]);
            try testing.expectEqual(edge.pin, log.edge_pin[i]);
            try testing.expectEqual(edge.level, log.edge_level[i]);
        }
        // The same stamps as the export of the pins.
        var exported: usize = 0;
        for (f.ring.readable()) |event| {
            if (event.signal != f.pins.pinSignal(12).? and event.signal != f.pins.pinSignal(40).?) continue;
            try testing.expectEqual(event.cycle, log.edge_cycle[exported]);
            try testing.expectEqual(event.time_ps, log.edge_ps[exported]);
            exported += 1;
        }
        try testing.expectEqual(3, exported);
    }
}

test "a model asked for an analog voltage first sees the pin edges before it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const models = try registry(arena);

    c2k_test_taps_c_edges = 0;
    const loaded = try loadAnalog(testing.allocator, models,
        \\preset = "LAUNCHXL-F28P65X"
        \\[analog]
        \\A0 = { source = "plugin", model = "test_analog_c", params = { shape = "constant", from_uv = 1000000 } }
        \\[[participant]]
        \\bus = "gpio.GPIO5"
        \\role = "tap"
        \\model = "test_taps_c"
    );
    defer loaded.destroy();
    var f: PinFixture = .{};
    try f.start(loaded);
    defer f.deinit(loaded);
    f.cycles = 4;
    f.pins.setExternalLevel(5, true, null);
    try testing.expectEqual(0, c2k_test_taps_c_edges);
    _ = loaded.analog.microvolts(0, 0, 50_000);
    try testing.expectEqual(1, c2k_test_taps_c_edges);
    _ = emu.analog.trend(loaded.analog.entries[0].source, 50_000);
    try testing.expectEqual(1, c2k_test_taps_c_edges);
}

test "analog output taps of each language see the DAC voltage with the trace time stamps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const models = try registry(arena);

    for (tap_logs) |log| {
        log.values.* = 0;
        const text = try std.fmt.allocPrint(arena,
            \\preset = "LAUNCHXL-F280049C"
            \\[[participant]]
            \\bus = "analog"
            \\pins = ["DACA"]
            \\role = "tap"
            \\model = "{s}"
        , .{log.model});
        const loaded = try loadAnalog(testing.allocator, models, text);
        defer loaded.destroy();

        const set = loaded.device.peripherals;
        var clock: emu.clocks.Clocks = .init(.f28004x);
        var dacs: emu.dac.Bank = undefined;
        dacs.init(&clock, set.dac.variant, set.dac.modules);
        var cycles: u64 = 0;
        var time: emu.timebase.TimeBase = .init(&cycles, 100_000_000);
        var bus: emu.trace.Bus = .init(&time);
        defer bus.deinit(testing.allocator);
        try dacs.connect(testing.allocator, &bus);
        try loaded.taps.connect(testing.allocator, &bus);
        defer loaded.taps.deinit(testing.allocator);
        // What an export (VCD) receives.
        var buffer: [16]emu.trace.Event = undefined;
        var ring: emu.trace.Ring = .init(&buffer);
        try bus.subscribe(testing.allocator, .{ .ring = &ring, .patterns = &.{"dac.*"} });
        try bus.begin(testing.allocator);

        const ctl = 1;
        const vals = 3;
        const outen = 4;
        const refsel = 1;
        const module_b = emu.dac.module_words;
        // DACA is tapped, DACB is not.
        cycles = 10;
        dacs.tick(10);
        dacs.write(ctl, refsel, .w16);
        dacs.write(vals, 2048, .w16);
        dacs.write(outen, 1, .w16);
        dacs.write(module_b + ctl, refsel, .w16);
        dacs.write(module_b + vals, 100, .w16);
        dacs.write(module_b + outen, 1, .w16);
        cycles = 20;
        dacs.tick(10);
        dacs.write(vals, 1024, .w16);
        loaded.taps.flush();

        try testing.expectEqual(2, log.values.*);
        try testing.expectEqual(10, log.value_cycle[0]);
        try testing.expectEqual(100_000, log.value_ps[0]);
        try testing.expectEqual(1_650_000, log.value_uv[0]);
        try testing.expectEqual(20, log.value_cycle[1]);
        try testing.expectEqual(200_000, log.value_ps[1]);
        try testing.expectEqual(825_000, log.value_uv[1]);
        try testing.expectEqualStrings("DACA", std.mem.sliceTo(&log.value_pin[0], 0));
        var exported: usize = 0;
        for (ring.readable()) |event| {
            if (event.signal != dacs.modules[0].signal) continue;
            try testing.expectEqual(event.cycle, log.value_cycle[exported]);
            try testing.expectEqual(event.time_ps, log.value_ps[exported]);
            try testing.expectEqual(event.value, @as(u64, @intCast(log.value_uv[exported])));
            exported += 1;
        }
        try testing.expectEqual(2, exported);
    }
}

test "a pin high from the start is an edge at time 0 for the taps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const models = try registry(arena);

    for (tap_logs) |log| {
        log.edges.* = 0;
        const text = try std.fmt.allocPrint(arena,
            \\preset = "LAUNCHXL-F28P65X"
            \\[gpio]
            \\GPIO12 = 1
            \\[[participant]]
            \\bus = "gpio"
            \\pins = ["GPIO12", "GPIO13"]
            \\role = "tap"
            \\model = "{s}"
        , .{log.model});
        const loaded = try loadAnalog(testing.allocator, models, text);
        defer loaded.destroy();
        var f: PinFixture = .{};
        // The levels of the board file hold from the start, before the pin signals exist.
        var inputs = loaded.gpioInputs();
        inputs.start(&f.pins);
        try f.start(loaded);
        defer f.deinit(loaded);
        loaded.taps.flush();
        try testing.expectEqual(1, log.edges.*);
        try testing.expectEqual(0, log.edge_ps[0]);
        try testing.expectEqual(12, log.edge_pin[0]);
        try testing.expectEqual(1, log.edge_level[0]);
    }
}
