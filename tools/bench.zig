//! Emulator throughput benchmark.
//!
//! Runs each given C28x image for a fixed amount of emulated time, set up as
//! the command-line runner does (peripherals attached, trace bus connected, no
//! export), and prints a Markdown table: executed instructions, wall-clock
//! time, emulated MIPS and speed relative to real time.
//!
//! Usage: `zig build bench [-- [--cycles <n>] <image.out>...]`. Always built
//! in ReleaseFast; without images, runs `default_images`.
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
const default_images = [_][]const u8{
    "examples/led_blink/led_blink.out",
    "examples/flash_blink/flash_blink.out",
    "examples/timer_poll/timer_poll.out",
    "examples/rts_math/rts_math.out",
    "examples/watchdog_reset/watchdog_reset.out",
    "examples/mcan_echo/mcan_echo.out",
    "examples/tick_poll/tick_poll.out",
};

const Result = struct {
    instructions: u64,
    emulated_ps: u64,
    wall_ns: u64,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var out_writer: Io.File.Writer = .init(.stdout(), io, &out_buffer);
    const out = &out_writer.interface;

    var cycles = default_cycles;
    var images: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--cycles") and i + 1 < argv.len) {
            i += 1;
            cycles = try std.fmt.parseInt(u64, argv[i], 10);
        } else try images.append(arena, argv[i]);
    }

    if (images.items.len == 0) try images.appendSlice(arena, &default_images);

    try out.print("| image | emulated | instructions | wall | MIPS | x real time |\n", .{});
    try out.print("|---|---:|---:|---:|---:|---:|\n", .{});
    try out.flush();
    for (images.items) |path| {
        const name = std.fs.path.stem(path);
        const result = runImage(arena, io, path, cycles) catch |err| {
            try out.print("| {s} | {t} | | | | |\n", .{ name, err });
            try out.flush();
            continue;
        };
        const wall_s = @as(f64, @floatFromInt(result.wall_ns)) / 1e9;
        const emulated_s = @as(f64, @floatFromInt(result.emulated_ps)) / 1e12;
        const mips = @as(f64, @floatFromInt(result.instructions)) / wall_s / 1e6;
        try out.print("| {s} | {d:.3} s | {d} | {d:.3} s | {d:.1} | {d:.2} |\n", .{
            name, emulated_s, result.instructions, wall_s, mips, emulated_s / wall_s,
        });
        try out.flush();
    }
}

fn runImage(arena: Allocator, io: Io, path: []const u8, cycles: u64) !Result {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20));
    var elf = try emu.elf.Elf.parse(arena, bytes);
    var mem = try emu.memory.Memory.init(arena, emu.device.default.regions);
    var periph: emu.peripherals.Peripherals = .{};
    try periph.attach(&mem, arena, &emu.device.default.peripherals);
    _ = try emu.loader.load(&mem, &elf);

    var cpu = emu.cpu.Cpu.init(&mem, try emu.loader.entryPoint(&elf, .auto, emu.device.default.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    var time: emu.timebase.TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: emu.trace.Bus = .init(&time);
    try periph.connect(arena, &bus);
    try mem.connect(arena, &bus);
    try bus.begin(arena);

    const start = Io.Clock.awake.now(io);
    _ = try cpu.run(cycles);
    const wall_ns = start.untilNow(io, .awake).toNanoseconds();
    return .{
        .instructions = cpu.instructions,
        .emulated_ps = time.nowPs(),
        .wall_ns = @intCast(wall_ns),
    };
}
