//! Command-line entry point: loads a C28x executable into the emulated F28P65x CPU1
//! memory, prints its sections and global symbols, then runs it from its entry
//! point up to `main`, or until a cycle budget is spent.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const Io = std.Io;

const easycli = @import("parser");
const emu = @import("c2000_emulator");

/// Default cycle budget for the run: 0.5 s of emulated time at 200 MHz.
const default_max_cycles: u64 = 100_000_000;

const Args = struct {
    program: []const u8,
};

const Options = struct {
    max_cycles: u64 = default_max_cycles,
};

const arg_doc = [_]easycli.ArgInfo{
    .{ .name = "program", .help = "C28x executable (.out) to load" },
};

const opt_doc = [_]easycli.OptionInfo{
    .{ .name = "max_cycles", .help = "Stops the run after this many CPU cycles if `main` is not reached" },
};

const Parser = easycli.CliParser(.{
    .args = Args,
    .opts = Options,
    .opts_info = &opt_doc,
    .args_info = &arg_doc,
    .welcome_msg = "Loads a C28x executable into emulated F28P65x CPU1 memory and runs it up to `main`.",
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

    const main_symbol = elf.findSymbol("main") orelse {
        try out.print("\nno main symbol, not running\n", .{});
        try out.flush();
        return;
    };
    var cpu = emu.cpu.Cpu.init(&mem, entry);
    const event = try cpu.runUntil(@intCast(main_symbol.value), max_cycles);
    try out.print("\nrun: stopped at 0x{x:0>6} after {d} cycles ({t})\n", .{ cpu.pc, cpu.cycles, event });
    try out.flush();
}
