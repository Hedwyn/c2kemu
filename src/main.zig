//! Command-line entry point: loads a C28x executable into the emulated F28P65x CPU1
//! memory, prints its sections and global symbols, then runs it from its entry
//! point until a cycle budget is spent, an `ESTOP0` is hit, or optionally a given
//! symbol is reached. GPIO pin changes can be printed as they happen, with their
//! cycle count and emulated time.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const Io = std.Io;

const easycli = @import("parser");
const emu = @import("c2000_emulator");

/// Default cycle budget for the run: 2 s of emulated time at 200 MHz.
const default_max_cycles: u64 = 400_000_000;

/// The run is split in chunks of this many cycles; trace output is written
/// between chunks (5 ms of emulated time at 200 MHz).
const slice_cycles: u64 = 1_000_000;

const Args = struct {
    program: []const u8,
};

const Options = struct {
    max_cycles: u64 = default_max_cycles,
    stop_at: ?[]const u8 = null,
    log_pins: bool = false,
};

const arg_doc = [_]easycli.ArgInfo{
    .{ .name = "program", .help = "C28x executable (.out) to load" },
};

const opt_doc = [_]easycli.OptionInfo{
    .{ .name = "max_cycles", .help = "Stops the run after this many CPU cycles" },
    .{ .name = "stop_at", .help = "Stops the run when execution reaches this symbol (e.g. main)" },
    .{ .name = "log_pins", .help = "Prints GPIO pin changes as they happen" },
};

const Parser = easycli.CliParser(.{
    .args = Args,
    .opts = Options,
    .opts_info = &opt_doc,
    .args_info = &arg_doc,
    .welcome_msg = "Loads a C28x executable into emulated F28P65x CPU1 memory and runs it.",
});

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    const params = if (try Parser.runStandalone(init)) |p| p else return;
    const max_cycles = params.options.max_cycles;

    const bytes = try Io.Dir.cwd().readFileAlloc(io, params.args.program, arena, .limited(64 << 20));
    var elf = try emu.elf.Elf.parse(arena, bytes);
    var mem = try emu.memory.Memory.init(arena, &emu.memory.f28p65x_cpu1);
    var periph: emu.peripherals.Peripherals = .{};
    try periph.attach(&mem, arena);
    const entry = try emu.loader.load(&mem, &elf);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    try out.print("entry point: 0x{x:0>6}\n\nsections (words):\n", .{entry});
    for (elf.sections) |section| {
        if (!section.isAlloc() or section.size_bytes == 0) continue;
        const region = if (mem.regionAt(@intCast(section.addr))) |reg| reg.name else "<unmapped>";
        try out.print("  {s:<16} 0x{x:0>6} 0x{x:0>6}  {s}\n", .{ section.name, section.addr, section.sizeWords(), region });
    }

    try out.print("\nglobal symbols:\n", .{});
    for (elf.symbols) |symbol| {
        if (symbol.binding == .local) continue;
        if (symbol.isUndefined()) {
            try out.print("  {s:>8} {s}\n", .{ "UNDEFED", symbol.name });
        } else {
            try out.print("  0x{x:0>6} {s}{s}\n", .{ symbol.value, symbol.name, if (symbol.isAbsolute()) " (abs)" else "" });
        }
    }

    var stop_at: ?emu.memory.Address = null;
    if (params.options.stop_at) |name| {
        const symbol = elf.findSymbol(name) orelse {
            try out.print("\nno symbol named {s}, not running\n", .{name});
            try out.flush();
            return;
        };
        stop_at = @intCast(symbol.value);
    }

    try out.print("\nrun:\n", .{});
    var cpu = emu.cpu.Cpu.init(&mem, entry);
    var time: emu.timebase.TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: emu.trace.Bus = .init(&time);
    try periph.gpio.connect(arena, &bus);
    var log_buffer: [256]emu.trace.Event = undefined;
    var pin_log: emu.trace.LogSubscriber = .init(out, bus.signals.items, &log_buffer);
    const log_pins = params.options.log_pins;
    if (log_pins) try bus.subscribe(arena, pin_log.registration(&.{"gpio.*"}));
    try bus.begin(arena);

    var event: emu.cpu.Event = .none;
    while (cpu.cycles < max_cycles) {
        const slice_end = @min(cpu.cycles + slice_cycles, max_cycles);
        event = if (stop_at) |target| try cpu.runUntil(target, slice_end) else try cpu.run(slice_end);
        if (log_pins) try pin_log.flush();
        if (event != .none or cpu.pc == stop_at) break;
    }
    if (bus.firstError()) |err| return err;
    try out.print("stopped at 0x{x:0>6} after {d} cycles, ", .{ cpu.pc, cpu.cycles });
    try emu.timebase.formatSeconds(time.nowPs(), out);
    try out.print(" ({t})\n", .{event});
    try out.flush();
}
