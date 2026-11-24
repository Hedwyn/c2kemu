//! EEPROM plugin tests: the `i2c_eeprom` firmware and its interrupt-driven
//! variant `i2c_eeprom_isr` against the plugin instantiated from a board file
//! (page write, ack polling, read-back, persistence across runs, absent
//! device), and the 24xx protocol details at bus level.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const emu = @import("c2kemu");
const plugin_registry = @import("plugin_registry");

const board = emu.board;
const Io = std.Io;
const i2c = emu.vbus.i2c;
const testing = std.testing;

/// `EepromStatus` of the firmware.
const Status = enum(u16) { running, pass, err_nack, err_timeout, err_write_cycle, err_mismatch, _ };

const Outcome = struct {
    status: Status,
    run_count: u16,
    ack_polls: u16,
    /// Interrupts taken by `i2c_eeprom_isr` (basic, FIFO), 0 for the polled firmware.
    interrupts: [2]u32 = .{ 0, 0 },
};

fn loadBoard(participant: []const u8) !*board.Board {
    return loadBoardOn("LAUNCHXL-F28P65X", participant);
}

fn loadBoardOn(preset: []const u8, participant: []const u8) !*board.Board {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: board.Diagnostic = .{};
    const plugins = try board.plugins.toModels(arena, plugin_registry.descriptors, board.models.native, &diag);
    const source = try std.fmt.allocPrint(arena,
        \\preset = "{s}"
        \\[[participant]]
        \\bus = "i2c.I2CA"
        \\address = 0x50
        \\model = "eeprom_24xx"
        \\{s}
    , .{ preset, participant });
    return board.Board.load(testing.allocator, source, .{ .native = board.models.native, .plugins = plugins }, &diag) catch |err| {
        std.debug.print("board: {f}\n", .{diag});
        return err;
    };
}

/// Firmware images under test.
const Firmware = enum {
    polled,
    isr,

    fn image(self: Firmware) []const u8 {
        return switch (self) {
            .polled => @embedFile("i2c_eeprom_elf"),
            .isr => @embedFile("i2c_eeprom_isr_elf"),
        };
    }
};

/// Image run to its result: memory and symbols are kept for reading it.
const Run = struct {
    elf: emu.elf.Elf,
    mem: emu.memory.Memory,

    fn deinit(self: *Run) void {
        self.elf.deinit(testing.allocator);
        self.mem.deinit(testing.allocator);
    }

    fn read16(self: *Run, symbol: []const u8) !u16 {
        return self.mem.read16(@intCast(self.elf.findSymbol(symbol).?.value));
    }

    fn read32(self: *Run, symbol: []const u8) !u32 {
        return self.mem.read32(@intCast(self.elf.findSymbol(symbol).?.value));
    }
};

/// Runs `image` on I2CA of `loaded` until `status_symbol` becomes non-zero
/// (`max_cycles` CPU cycles at most), then persists the board.
fn runImage(loaded: *board.Board, device: *const emu.device.Device, image: []const u8, status_symbol: []const u8, max_cycles: u64) !Run {
    var run: Run = .{
        .elf = try emu.elf.Elf.parse(testing.allocator, image),
        .mem = try emu.memory.Memory.init(testing.allocator, device.regions),
    };
    errdefer run.deinit();
    var periph: emu.peripherals.Peripherals = .{};
    try periph.attach(&run.mem, testing.allocator, &device.peripherals);
    periph.clocks.xtal_hz = loaded.xtal_hz;
    periph.i2cByName("I2CA").?.bus = loaded.i2cBus("I2CA");

    var cpu = emu.cpu.Cpu.init(&run.mem, try emu.loader.entryPoint(&run.elf, .auto, device.flash_entry));
    _ = try emu.loader.load(&run.mem, &run.elf);
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    cpu.lpmcr = device.peripherals.lpmcr;
    var time: emu.timebase.TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;

    const status_address: emu.memory.Address = @intCast(run.elf.findSymbol(status_symbol).?.value);
    while (try run.mem.read16(status_address) == 0 and cpu.cycles < max_cycles) {
        try testing.expectEqual(.none, try cpu.run(cpu.cycles + 100_000));
    }
    try loaded.persist();
    return run;
}

/// Runs `firmware` on I2CA of `loaded` until it reports a result (100 ms of
/// emulated time at most), then persists the board.
fn runFirmware(loaded: *board.Board, firmware: Firmware) !Outcome {
    var run = try runImage(loaded, &emu.device.f28p65x, firmware.image(), "eeprom_status", 20_000_000);
    defer run.deinit();
    var outcome: Outcome = .{
        .status = @enumFromInt(try run.read16("eeprom_status")),
        .run_count = try run.read16("eeprom_run_count"),
        .ack_polls = try run.read16("eeprom_ack_polls"),
    };
    if (firmware == .isr) {
        for (&outcome.interrupts, [_][]const u8{ "i2c_basic_isr_count", "i2c_fifo_isr_count" }) |*count, name| {
            count.* = try run.read32(name);
        }
    }
    return outcome;
}

fn timeAt(us: u64) i2c.Time {
    return .{ .cycle = us * 200, .ps = us * 1_000_000 };
}

fn writeBytes(bus: *i2c.Bus, now: i2c.Time, address: u16, bytes: []const u8) !void {
    try testing.expectEqual(.ack, bus.start(now, 0x50, .write));
    try testing.expectEqual(.ack, bus.writeByte(now, @truncate(address >> 8)));
    try testing.expectEqual(.ack, bus.writeByte(now, @truncate(address)));
    for (bytes) |value| try testing.expectEqual(.ack, bus.writeByte(now, value));
    bus.stop(now);
}

fn readBytes(bus: *i2c.Bus, now: i2c.Time, address: u16, buffer: []u8) !void {
    try testing.expectEqual(.ack, bus.start(now, 0x50, .write));
    try testing.expectEqual(.ack, bus.writeByte(now, @truncate(address >> 8)));
    try testing.expectEqual(.ack, bus.writeByte(now, @truncate(address)));
    try testing.expectEqual(.ack, bus.start(now, 0x50, .read));
    for (buffer, 0..) |*value, i| value.* = bus.readByte(now, i + 1 < buffer.len).?;
    bus.stop(now);
}

test "i2c_eeprom writes and reads back a page, data persists across runs" {
    try checkPersistence(.polled);
}

test "i2c_eeprom_isr: same page write and read-back through FIFO interrupts" {
    try checkPersistence(.isr);
}

fn checkPersistence(firmware: Firmware) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const params = "params = { file = \".zig-cache/tmp/" ++ tmp.sub_path ++ "/eeprom.bin\" }";

    var previous_run_count: u16 = 0xFF;
    for (0..2) |_| {
        const loaded = try loadBoard(params);
        defer loaded.destroy();
        const outcome = try runFirmware(loaded, firmware);
        try testing.expectEqual(Status.pass, outcome.status);
        // Seeded by the previous run's page, virgin (0xFF) the first time.
        try testing.expectEqual((previous_run_count + 1) & 0xFF, outcome.run_count);
        // Address-only polls during the 5 ms write cycle: ~110 us each.
        try testing.expect(outcome.ack_polls > 10 and outcome.ack_polls < 60);
        // Data moved by the FIFO interrupts: 64 bytes read twice in FIFO
        // loads of 16, the page written in loads of up to 16.
        if (firmware == .isr) try testing.expect(outcome.interrupts[0] > outcome.ack_polls and outcome.interrupts[1] >= 8);
        previous_run_count = outcome.run_count;
    }

    var contents: [0x8000]u8 = undefined;
    const file_bytes = try tmp.dir.readFile(testing.io, "eeprom.bin", &contents);
    try testing.expectEqual(contents.len, file_bytes.len);
    for (0..64) |i| try testing.expectEqual(@as(u8, @truncate(1 + i * 13)), contents[0x100 + i]);
    try testing.expectEqual(0xFF, contents[0]);
}

/// `RepeatStatus` and results of the `i2c_repeat` firmware.
const RepeatOutcome = struct {
    status: u16,
    rounds_done: u16,
    ack_polls: u16,
    worst_percent: u16,
    /// Bus transactions that ended without a stop.
    abandoned: usize,
    /// Transactions on the bus log.
    transactions: usize,
};

fn runRepeat(preset: []const u8, device: *const emu.device.Device, image: []const u8) !RepeatOutcome {
    const loaded = try loadBoardOn(preset, "");
    defer loaded.destroy();
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    var log: emu.vbus.i2c_taps.LogTap = .init(testing.allocator, &text.writer, "i2c.I2CA");
    defer log.deinit();
    // The board does not free taps attached by the test.
    var tap_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer tap_arena.deinit();
    try loaded.i2cBus("I2CA").?.attachTap(tap_arena.allocator(), .of(emu.vbus.i2c_taps.LogTap, &log));

    var run = try runImage(loaded, device, image, "repeat_status", 60_000_000);
    defer run.deinit();
    try log.flush();
    const lines = text.writer.buffered();
    return .{
        .status = try run.read16("repeat_status"),
        .rounds_done = try run.read16("repeat_rounds_done"),
        .ack_polls = try run.read16("repeat_ack_polls"),
        .worst_percent = try run.read16("repeat_worst_percent"),
        .abandoned = std.mem.count(u8, lines, "abandoned"),
        .transactions = std.mem.count(u8, lines, "\n"),
    };
}

test "i2c_repeat: repeat mode sequences back to back at 100 kHz and 400 kHz, on both device families" {
    const Case = struct { preset: []const u8, device: *const emu.device.Device, image: []const u8 };
    for ([_]Case{
        .{ .preset = "LAUNCHXL-F28P65X", .device = &emu.device.f28p65x, .image = @embedFile("i2c_repeat_elf") },
        .{ .preset = "LAUNCHXL-F280049C", .device = &emu.device.f280049, .image = @embedFile("i2c_repeat_f28004x_elf") },
    }) |case| {
        const outcome = try runRepeat(case.preset, case.device, case.image);
        // 1 = pass; 2 rates x 3 rounds.
        try testing.expectEqual(1, outcome.status);
        try testing.expectEqual(6, outcome.rounds_done);
        // Ack polling waited out the write cycles (5 ms each, 4 per rate x round pair).
        try testing.expect(outcome.ack_polls > 24);
        // No poll loop reached its timeout, and none nearly did.
        try testing.expect(outcome.worst_percent < 90);
        try testing.expectEqual(0, outcome.abandoned);
        // Per round: 2 writes, 2 reads, 2 ack-poll series (each NACKed attempt is a transaction).
        try testing.expect(outcome.transactions > 6 * 6);
    }
}

test "absent device: the firmware takes its NACK error path" {
    for ([_]Firmware{ .polled, .isr }) |firmware| {
        const loaded = try loadBoard("fault = \"absent\"");
        defer loaded.destroy();
        try testing.expectEqual(Status.err_nack, (try runFirmware(loaded, firmware)).status);
    }
}

test "page roll-over, sequential read, write cycle and write protection" {
    const loaded = try loadBoard("params = { part = \"24LC256\", write_cycle_us = 1000 }");
    defer loaded.destroy();
    const bus = loaded.i2cBus("I2CA").?;

    // Starts 2 bytes before the end of page 0x40: the last 2 bytes roll over.
    try writeBytes(bus, timeAt(0), 0x7E, &.{ 1, 2, 3, 4 });
    try testing.expectEqual(.nack, bus.start(timeAt(999), 0x50, .write));
    bus.stop(timeAt(999));
    var buffer: [4]u8 = undefined;
    try readBytes(bus, timeAt(1000), 0x40, buffer[0..2]);
    try testing.expectEqualSlices(u8, &.{ 3, 4 }, buffer[0..2]);
    try readBytes(bus, timeAt(1000), 0x7E, buffer[0..2]);
    try testing.expectEqualSlices(u8, &.{ 1, 2 }, buffer[0..2]);
    // Sequential read rolls over at the end of the memory.
    try readBytes(bus, timeAt(1000), 0x7FFF, buffer[0..2]);
    try testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF }, buffer[0..2]);
    // Address-only write: no write cycle.
    try writeBytes(bus, timeAt(1000), 0x0000, &.{});
    try testing.expectEqual(.ack, bus.start(timeAt(1000), 0x50, .read));
    bus.stop(timeAt(1000));

    const protected = try loadBoard("params = { write_protect = true }");
    defer protected.destroy();
    const protected_bus = protected.i2cBus("I2CA").?;
    try writeBytes(protected_bus, timeAt(0), 0x0000, &.{0x12});
    try readBytes(protected_bus, timeAt(0), 0x0000, buffer[0..1]);
    try testing.expectEqual(0xFF, buffer[0]);
}

test "24AA256UID factory area: board file values, read-only" {
    const loaded = try loadBoard("params = { eui48 = 0x0004A3123456, eui64 = 0x0004A30102030405, serial = 0xCAFE0001 }");
    defer loaded.destroy();
    const bus = loaded.i2cBus("I2CA").?;

    var buffer: [8]u8 = undefined;
    try readBytes(bus, timeAt(0), 0x7F7A, buffer[0..6]);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x04, 0xA3, 0x12, 0x34, 0x56 }, buffer[0..6]);
    try readBytes(bus, timeAt(0), 0x7FB8, &buffer);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x04, 0xA3, 0x01, 0x02, 0x03, 0x04, 0x05 }, &buffer);
    try readBytes(bus, timeAt(0), 0x7FFA, buffer[0..6]);
    try testing.expectEqualSlices(u8, &.{ 0x29, 0x41, 0xCA, 0xFE, 0x00, 0x01 }, buffer[0..6]);

    // Writes to the upper eighth are ACKed, ignored, and start no write cycle.
    try writeBytes(bus, timeAt(0), 0x7F7A, &.{ 0, 0 });
    try readBytes(bus, timeAt(0), 0x7F7A, buffer[0..2]);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x04 }, buffer[0..2]);
    try writeBytes(bus, timeAt(0), 0x7000, &.{0});
    try readBytes(bus, timeAt(0), 0x7000, buffer[0..1]);
    try testing.expectEqual(0xFF, buffer[0]);
    try writeBytes(bus, timeAt(0), 0x6FFF, &.{0});
    try readBytes(bus, timeAt(5000), 0x6FFF, buffer[0..1]);
    try testing.expectEqual(0x00, buffer[0]);
}

test "rejected parameters" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: board.Diagnostic = .{};
    const plugins = try board.plugins.toModels(arena, plugin_registry.descriptors, board.models.native, &diag);
    const cases = [_]struct { params: []const u8, message: []const u8 }{
        .{ .params = "{ part = '24C01' }", .message = "eeprom_24xx: unknown part (24LC64, 24LC256, 24LC512, 24AA256UID)" },
        .{ .params = "{ part = '24LC256', serial = 1 }", .message = "eeprom_24xx: eui48, eui64 and serial need a part with factory values (24AA256UID)" },
        .{ .params = "{ eui48 = 0x1000000000000 }", .message = "eeprom_24xx: eui48 out of range" },
        .{ .params = "{ write_cycle_us = -1 }", .message = "eeprom_24xx: write_cycle_us must not be negative" },
    };
    for (cases) |case| {
        const source = try std.fmt.allocPrint(arena,
            \\preset = "LAUNCHXL-F28P65X"
            \\[[participant]]
            \\bus = "i2c.I2CA"
            \\address = 0x50
            \\model = "eeprom_24xx"
            \\params = {s}
        , .{case.params});
        try testing.expectError(error.InvalidInput, board.Board.load(testing.allocator, source, .{ .native = board.models.native, .plugins = plugins }, &diag));
        try testing.expectEqualStrings(case.message, diag.message);
    }
}
