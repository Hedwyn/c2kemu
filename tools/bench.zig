//! Emulator throughput benchmark.
//!
//! Runs each given C28x image for a fixed amount of emulated time, set up as
//! the command-line runner does (peripherals attached, trace bus connected, no
//! export), and prints a Markdown table: executed instructions, wall-clock
//! time, emulated MIPS and speed relative to real time.
//!
//! Usage: `zig build bench [-- [--cycles <n>] [--board <file>] [--stats]
//! [--check] [<image.out>...]]`. Always built in ReleaseFast; without images,
//! runs `default_images`. `--board` applies to the images given on the command
//! line. `--stats` adds the device bookkeeping counters of each run. `--check`
//! fails when an image runs below its floor in `floors_path`.
//!
//! @date: 04.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const emu = @import("c2kemu");

const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Default run length: 2 s of emulated time at 200 MHz.
const default_cycles: u64 = 400_000_000;

/// Busy-wait loops (RAM and flash code), MMIO polling, FPU/RTS code, watchdog
/// resets, MCAN polling (with and without 64-bit tick-to-ms division).
/// Then F28004x firmware bound by device bookkeeping rather than CPU
/// interpretation (ePWM, ADC, CMPSS), run on their board file.
const default_images = [_]Image{
    .{ .path = "examples/led_blink/led_blink.out" },
    .{ .path = "examples/flash_blink/flash_blink.out" },
    .{ .path = "examples/timer_poll/timer_poll.out" },
    .{ .path = "examples/rts_math/rts_math.out" },
    .{ .path = "examples/watchdog_reset/watchdog_reset.out" },
    .{ .path = "examples/mcan_echo/mcan_echo.out" },
    .{ .path = "examples/tick_poll/tick_poll.out" },
    .{ .path = "examples/control_loop/f28004x/control_loop.out", .board = "tools/bench_boards/control_loop.toml" },
    .{ .path = "examples/epwm_soc/f28004x/epwm_soc.out", .board = "tools/bench_boards/launchpad.toml" },
    .{ .path = "examples/adc_isr/f28004x/adc_isr.out", .board = "tools/bench_boards/launchpad.toml" },
};

/// Floors of `--check`, one `<image name> mips|real_time <value>` per line.
const floors_path = "tools/bench_floors.txt";

const Image = struct {
    path: []const u8,
    board: ?[]const u8 = null,
};

const Result = struct {
    instructions: u64,
    emulated_ps: u64,
    wall_ns: u64,
    stats: emu.memory.Stats,
    /// Advances per device, with the device's first address.
    device_ticks: []const DeviceTicks,
};

const DeviceTicks = struct { start: u32, ticks: u64 };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var out_writer: Io.File.Writer = .init(.stdout(), io, &out_buffer);
    const out = &out_writer.interface;

    var cycles = default_cycles;
    var stats = false;
    var check = false;
    var board: ?[]const u8 = null;
    var given: std.ArrayList(Image) = .empty;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--cycles") and i + 1 < argv.len) {
            i += 1;
            cycles = try std.fmt.parseInt(u64, argv[i], 10);
        } else if (std.mem.eql(u8, argv[i], "--board") and i + 1 < argv.len) {
            i += 1;
            board = argv[i];
        } else if (std.mem.eql(u8, argv[i], "--stats")) {
            stats = true;
        } else if (std.mem.eql(u8, argv[i], "--check")) {
            check = true;
        } else try given.append(arena, .{ .path = argv[i], .board = board });
    }
    // `--board` may follow the images it applies to.
    for (given.items) |*image| image.board = board;

    const images: []const Image = if (given.items.len == 0) &default_images else given.items;
    const floors = if (check) try readFloors(arena, io) else &.{};

    try out.print("| image | emulated | instructions | wall | MIPS | x real time |\n", .{});
    try out.print("|---|---:|---:|---:|---:|---:|\n", .{});
    try out.flush();
    var below_floor = false;
    for (images) |image| {
        const name = std.fs.path.stem(image.path);
        const result = runImage(arena, io, image, cycles) catch |err| {
            try out.print("| {s} | {t} | | | | |\n", .{ name, err });
            try out.flush();
            below_floor = true;
            continue;
        };
        const wall_s = @as(f64, @floatFromInt(result.wall_ns)) / 1e9;
        const emulated_s = @as(f64, @floatFromInt(result.emulated_ps)) / 1e12;
        const mips = @as(f64, @floatFromInt(result.instructions)) / wall_s / 1e6;
        try out.print("| {s} | {d:.3} s | {d} | {d:.3} s | {d:.1} | {d:.2} |\n", .{
            name, emulated_s, result.instructions, wall_s, mips, emulated_s / wall_s,
        });
        if (stats) {
            var advances: u64 = 0;
            for (result.device_ticks) |device| advances += device.ticks;
            const per_sync = @as(f64, @floatFromInt(advances)) / @as(f64, @floatFromInt(@max(result.stats.syncs, 1)));
            try out.print("|   | device syncs {d}, register reads {d}, writes {d}, device advances {d} ({d:.1} per sync) | | | | |\n", .{
                result.stats.syncs, result.stats.reads, result.stats.writes, advances, per_sync,
            });
            for (result.device_ticks) |device| {
                if (device.ticks == 0) continue;
                try out.print("|   | device 0x{X:0>6}: {d} advances | | | | |\n", .{ device.start, device.ticks });
            }
        }
        if (check) for (floors) |floor| {
            if (!std.mem.eql(u8, floor.name, name)) continue;
            const measured = switch (floor.metric) {
                .mips => mips,
                .real_time => emulated_s / wall_s,
            };
            if (measured < floor.value) {
                try out.print("| {s} | **below floor**: {d:.2} {s}, floor {d:.2} | | | | |\n", .{ name, measured, @tagName(floor.metric), floor.value });
                below_floor = true;
            }
        };
        try out.flush();
    }
    if (below_floor) std.process.exit(1);
}

const Floor = struct {
    name: []const u8,
    /// MIPS for firmware bound by CPU interpretation, speed relative to real
    /// time for the device-bound ones (the CPU idles there).
    metric: enum { mips, real_time },
    value: f64,
};

fn readFloors(arena: Allocator, io: Io) ![]const Floor {
    const text = try Io.Dir.cwd().readFileAlloc(io, floors_path, arena, .limited(1 << 16));
    var floors: std.ArrayList(Floor) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const name = fields.next() orelse continue;
        const metric = std.meta.stringToEnum(@FieldType(Floor, "metric"), fields.next() orelse return error.InvalidFloor) orelse return error.InvalidFloor;
        const value = try std.fmt.parseFloat(f64, fields.next() orelse return error.InvalidFloor);
        try floors.append(arena, .{ .name = name, .metric = metric, .value = value });
    }
    return floors.items;
}

fn runImage(arena: Allocator, io: Io, image: Image, cycles: u64) !Result {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, image.path, arena, .limited(64 << 20));
    var elf = try emu.elf.Elf.parse(arena, bytes);

    // Board files as the runner sets them up; native models only.
    var board: ?*emu.board.Board = null;
    defer if (board) |b| b.destroy();
    if (image.board) |path| {
        const source = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
        var diag: emu.board.Diagnostic = .{};
        const models: emu.board.models.Registry = .{ .native = emu.board.models.native, .plugins = &.{} };
        board = emu.board.Board.load(arena, source, models, &diag) catch |err| {
            if (err == error.InvalidInput) std.debug.print("board file {s}: {f}\n", .{ path, diag });
            return err;
        };
    }
    const device = if (board) |b| b.device else emu.device.default;

    var mem = try emu.memory.Memory.init(arena, device.regions);
    var periph: emu.peripherals.Peripherals = .{};
    try periph.attach(&mem, arena, &device.peripherals);
    periph.clocks.xtal_hz = emu.board.presetByName(device.default_preset).?.xtal_hz;
    if (board) |b| {
        periph.clocks.xtal_hz = b.xtal_hz;
        periph.analog_inputs = b.analog;
        periph.setIdentity(b.identity);
        for (periph.i2cs(), b.i2c_buses) |*controller, *i2c_bus| controller.bus = i2c_bus;
    }
    _ = try emu.loader.load(&mem, &elf);

    var cpu = emu.cpu.Cpu.init(&mem, try emu.loader.entryPoint(&elf, .auto, device.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    cpu.lpmcr = device.peripherals.lpmcr;
    cpu.extensions = device.cpu_extensions;
    var time: emu.timebase.TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var gpio_inputs: emu.gpio_input.Inputs = if (board) |b| b.gpioInputs() else .{};
    gpio_inputs.start(&periph.gpio);
    var bus: emu.trace.Bus = .init(&time);
    try periph.connect(arena, &bus);
    try mem.connect(arena, &bus);
    try bus.begin(arena);

    const start = Io.Clock.awake.now(io);
    _ = try cpu.run(cycles);
    const wall_ns = start.untilNow(io, .awake).toNanoseconds();
    const device_ticks = try arena.alloc(DeviceTicks, mem.devices.items.len);
    for (device_ticks, mem.devices.items) |*entry, mapping| entry.* = .{ .start = mapping.start, .ticks = mapping.ticks };
    return .{
        .instructions = cpu.instructions,
        .emulated_ps = time.nowPs(),
        .wall_ns = @intCast(wall_ns),
        .stats = mem.stats,
        .device_ticks = device_ticks,
    };
}
