//! Call stack unwinder: turns the CPU registers into a list of frames, innermost
//! first, for the debugger's backtrace.
//!
//! Frames are rebuilt from the call frame information of `.debug_frame`. A
//! function without it (assembly, ROM, runtime start-up) is unwound by assuming
//! it is still at its entry: the caller's saved return address sits right below
//! SP.
//!
//! C28x specifics: `LCR` keeps the return address in RPC and pushes the previous
//! RPC, so the stack slot at the CFA holds the *caller's* RPC, and a frame's
//! return address is the RPC of the frame below it. Interrupts push the context
//! (14 words, SP re-aligned first) and leave RPC alone. The compiler describes
//! interrupt functions with the same rules as called ones, with the interrupted
//! PC where a return address would be; they are recognised by the leading `ASP`
//! and unwound through the hardware context instead, which yields an extra
//! `interrupted` frame.
//!
//! @date: 13.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const cfi = @import("dwarf/cfi.zig");
const info = @import("dwarf/info.zig");

/// Opcode of `ASP`, first instruction of every `__interrupt` function.
const asp_opcode: u16 = 0x761b;
/// Words pushed by interrupt entry, above the alignment word.
const context_words = 14;
const pc_mask: u32 = 0x3F_FFFF;

pub const Registers = struct {
    pc: u32,
    rpc: u32,
    sp: u16,
    /// ST1.SPA: the last `ASP` added one word of alignment.
    spa: bool = false,
};

pub const Frame = struct {
    pc: u32,
    sp: u16,
    function: ?*const info.Function,
    /// `pc` is a return address (the call is the instruction before it), as
    /// opposed to the exact PC of the innermost frame or of interrupted code.
    return_address: bool,
    /// Interrupt handler; the frame below is the interrupted code.
    interrupt_handler: bool,

    /// Address to use for line and function lookup.
    pub fn lookupPc(self: Frame) u32 {
        return if (self.return_address) self.pc -% 1 else self.pc;
    }
};

pub const Unwinder = struct {
    symbols: *const info.Symbols,
    cfi: *const cfi.Cfi,
    memory_context: *anyopaque,
    /// Word read, null when unreadable.
    read_word: *const fn (context: *anyopaque, address: u32) ?u16,

    /// Frames from `registers`, innermost first, at most `max_frames`. The walk
    /// ends at an unknown caller, a null return address, or a stack pointer that
    /// does not decrease (the stack grows upward).
    pub fn backtrace(self: Unwinder, gpa: std.mem.Allocator, registers: Registers, max_frames: usize) std.mem.Allocator.Error![]Frame {
        var frames: std.ArrayList(Frame) = .empty;
        errdefer frames.deinit(gpa);

        var current = registers;
        var return_address = false;
        while (frames.items.len < max_frames) {
            const lookup = if (return_address) current.pc -% 1 else current.pc;
            const function = self.symbols.functionAt(lookup);
            const unwound = self.step(current, lookup, function);
            try frames.append(gpa, .{
                .pc = current.pc,
                .sp = current.sp,
                .function = function,
                .return_address = return_address,
                .interrupt_handler = if (unwound) |next| next.interrupt else false,
            });
            const next = unwound orelse break;
            if (next.registers.pc == 0 or next.registers.sp >= current.sp) break;
            if (self.symbols.functionAt(if (next.interrupt) next.registers.pc else next.registers.pc -% 1) == null) break;
            current = next.registers;
            return_address = !next.interrupt;
        }
        return frames.toOwnedSlice(gpa);
    }

    const Step = struct {
        registers: Registers,
        interrupt: bool,
    };

    fn step(self: Unwinder, current: Registers, lookup: u32, function: ?*const info.Function) ?Step {
        const known = function orelse return null;
        const interrupt = self.isInterruptHandler(known);
        var cfa: i64 = @as(i64, current.sp) - 2;
        var saved: ?u32 = null;
        var same_rpc = false;

        const maybe_row = self.cfi.rowAt(lookup) catch return null;
        if (maybe_row) |row| {
            if (row.cfa_register != cfi.sp_register) return null;
            cfa = @as(i64, current.sp) + row.cfa_offset;
            switch (row.rules[cfi.rpc_register]) {
                .offset => |offset| saved = self.readLong(cfa + offset) orelse return null,
                .same_value, .unspecified => same_rpc = true,
                else => return null,
            }
        } else {
            saved = self.readLong(cfa) orelse return null;
        }
        const saved_rpc = if (same_rpc) current.rpc else saved.?;

        if (interrupt) {
            // Interrupt entry aligned SP with ASP, which the CFI does not see.
            // The context starts at the interrupted SP rounded up to even; with
            // SPA (odd SP at entry) its last word lies one below the CFA, so
            // the return PC and the interrupted SP both move down by one.
            const aligned = current.spa and lookup > known.low_pc;
            if (aligned) cfa -= 2;
            // Return PC is the last pair of the hardware context.
            const interrupted = self.readLong(cfa) orelse return null;
            const sp = cfa - (context_words - 1) + @intFromBool(aligned);
            if (sp < 0) return null;
            return .{
                .registers = .{ .pc = interrupted & pc_mask, .rpc = current.rpc, .sp = @intCast(sp) },
                .interrupt = true,
            };
        }
        if (cfa < 0 or cfa > std.math.maxInt(u16)) return null;
        return .{
            .registers = .{ .pc = current.rpc & pc_mask, .rpc = saved_rpc & pc_mask, .sp = @intCast(cfa) },
            .interrupt = false,
        };
    }

    fn isInterruptHandler(self: Unwinder, function: *const info.Function) bool {
        const first = self.read_word(self.memory_context, function.low_pc) orelse return false;
        return first == asp_opcode;
    }

    /// 32-bit little-endian word pair at `address`.
    fn readLong(self: Unwinder, address: i64) ?u32 {
        if (address < 0 or address > std.math.maxInt(u32) - 1) return null;
        const at: u32 = @intCast(address);
        const low = self.read_word(self.memory_context, at) orelse return null;
        const high = self.read_word(self.memory_context, at + 1) orelse return null;
        return @as(u32, high) << 16 | low;
    }
};

const testing = std.testing;
const elf = @import("../elf.zig");
const loader = @import("../loader.zig");
const memory = @import("../memory.zig");
const trace = @import("../trace.zig");
const Cpu = @import("../cpu.zig").Cpu;
const Peripherals = @import("../peripherals.zig").Peripherals;
const TimeBase = @import("../timebase.zig").TimeBase;
const test_device = &@import("../device/root.zig").f28p65x;

fn readMemoryWord(context: *anyopaque, address: u32) ?u16 {
    const mem: *memory.Memory = @ptrCast(@alignCast(context));
    return mem.read16(@intCast(address)) catch null;
}

fn frameNames(gpa: std.mem.Allocator, frames: []const Frame) ![]const u8 {
    var names: std.ArrayList(u8) = .empty;
    errdefer names.deinit(gpa);
    for (frames) |frame| {
        if (names.items.len != 0) try names.append(gpa, ' ');
        try names.appendSlice(gpa, if (frame.function) |function| function.name else "?");
    }
    return names.toOwnedSlice(gpa);
}

fn registersOf(cpu: *const Cpu) Registers {
    return .{ .pc = cpu.pc, .rpc = cpu.rpc, .sp = cpu.sp, .spa = cpu.st1.spa };
}

test "led_blink: nested C calls unwind to main" {
    const gpa = testing.allocator;
    var image = try elf.Elf.parse(gpa, @embedFile("led_blink_elf"));
    defer image.deinit(gpa);
    var mem = try memory.Memory.init(gpa, test_device.regions);
    defer mem.deinit(gpa);
    var symbols = try info.Symbols.fromElf(gpa, &image);
    defer symbols.deinit(gpa);
    var frame_info = try cfi.Cfi.fromElf(gpa, &image);
    defer frame_info.deinit(gpa);

    var cpu = Cpu.init(&mem, try loader.load(&mem, &image));
    const inner = symbols.findByName("SysCtl_isPLLValid").?;
    try testing.expectEqual(.none, try cpu.runUntil(@intCast(inner.low_pc + 2), 10_000_000));

    const unwinder: Unwinder = .{ .symbols = &symbols, .cfi = &frame_info, .memory_context = &mem, .read_word = readMemoryWord };
    const frames = try unwinder.backtrace(gpa, registersOf(&cpu), 16);
    defer gpa.free(frames);

    try testing.expect(frames.len >= 3);
    try testing.expectEqualStrings("SysCtl_isPLLValid", frames[0].function.?.name);
    try testing.expectEqualStrings("SysCtl_setClock", frames[1].function.?.name);
    try testing.expectEqualStrings("main", frames[2].function.?.name);
    try testing.expect(!frames[0].return_address);
    try testing.expect(frames[1].return_address);
    // `LCR` at 0xc0e4 in SysCtl_setClock is 2 words long.
    try testing.expectEqual(@as(u32, 0xc0e6), frames[1].pc);
    for (frames) |frame| try testing.expect(!frame.interrupt_handler);
}

test "timer_isr: backtrace inside an ISR shows the interrupted frame" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var image = try elf.Elf.parse(arena, @embedFile("timer_isr_elf"));
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    _ = try loader.load(&mem, &image);
    var cpu = Cpu.init(&mem, try loader.entryPoint(&image, .auto, test_device.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    cpu.lpmcr = test_device.peripherals.lpmcr;
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    var bus: trace.Bus = .init(&time);
    try periph.connect(arena, &bus);
    try cpu.connect(arena, &bus);
    try bus.begin(arena);

    var symbols = try info.Symbols.fromElf(arena, &image);
    var frame_info = try cfi.Cfi.fromElf(arena, &image);
    const unwinder: Unwinder = .{ .symbols = &symbols, .cfi = &frame_info, .memory_context = &mem, .read_word = readMemoryWord };

    const isr = symbols.findByName("timer0Isr").?;
    // Past ASP and the first pushes.
    try testing.expectEqual(.none, try cpu.runUntil(@intCast(isr.low_pc + 6), 100_000_000));
    const frames = try unwinder.backtrace(arena, registersOf(&cpu), 16);

    try testing.expect(frames.len >= 3);
    try testing.expectEqualStrings("timer0Isr", frames[0].function.?.name);
    try testing.expect(frames[0].interrupt_handler);
    try testing.expect(!frames[0].return_address);
    // Interrupted code: exact PC, not a return address.
    try testing.expect(!frames[1].return_address);
    try testing.expect(!frames[1].interrupt_handler);
    try testing.expect(frames[1].function != null);
    var reaches_main = false;
    for (frames[1..]) |frame| {
        if (frame.function) |function| {
            if (std.mem.eql(u8, function.name, "main")) reaches_main = true;
        }
    }
    try testing.expect(reaches_main);
}
