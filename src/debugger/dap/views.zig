//! Views of a stopped target, as DAP response bodies: CPU registers
//! (`variables`, `setVariable` on the `Registers` scope), memory (`readMemory`,
//! `writeMemory`), disassembly (`disassemble`) and call stack with source
//! positions (`stackTrace`).
//!
//! These functions read the CPU and memory directly: the server calls them
//! with exclusive access to the target (`Control.exclusive`). Memory is read
//! with `Memory.peek16`, without side effects on peripheral registers.
//!
//! Addresses: the C28x addresses 16-bit words, and memory references
//! (`0x8000`) are word addresses, as in TI's tools. DAP memory requests count
//! bytes: word `a` is bytes `2a` (low byte) and `2a + 1` (high byte).
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const cpu_mod = @import("../../cpu.zig");
const memory = @import("../../memory.zig");
const state = @import("../state.zig");
const unwind = @import("../unwind.zig");
const program_mod = @import("../program.zig");
const sources = @import("sources.zig");

const Cpu = cpu_mod.Cpu;
const Memory = memory.Memory;
const Address = memory.Address;
const Program = program_mod.Program;
const Allocator = std.mem.Allocator;

/// Largest `readMemory` / `writeMemory` transfer, in bytes.
pub const max_transfer_bytes = 1 << 16;
/// Deepest stack trace.
pub const max_frames = 64;

pub fn formatAddress(arena: Allocator, addr: u32) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "0x{x:0>6}", .{addr});
}

// Registers.

/// `variablesReference` of the register groups and of the flags of the status
/// registers.
pub const Group = enum(u32) {
    core = 1,
    status,
    fpu,
    st0,
    st1,
    stf,
    /// The `Registers` scope: the three groups above.
    registers,

    pub fn of(reference: u32) ?Group {
        return std.enums.fromInt(Group, reference);
    }
};

pub const Scope = struct {
    name: []const u8,
    presentationHint: ?[]const u8 = null,
    variablesReference: u32,
    expensive: bool = false,
};

/// Scope of the registers, innermost frame only: the unwinder does not
/// recover the registers of outer frames.
pub const registers_scope: Scope = .{ .name = "Registers", .presentationHint = "registers", .variablesReference = @intFromEnum(Group.registers) };

pub const Variable = struct {
    name: []const u8,
    value: []const u8,
    type: ?[]const u8 = null,
    variablesReference: u32 = 0,
    /// Pointers: the address they hold; objects in memory: their address.
    memoryReference: ?[]const u8 = null,
    /// Expression that evaluates to this variable (watches).
    evaluateName: ?[]const u8 = null,
    /// Arrays: number of elements, which the client may ask for in pages.
    indexedVariables: ?u32 = null,
};

const core_registers = [_]state.Register{
    .acc, .p, .xt, .xar0, .xar1, .xar2, .xar3, .xar4, .xar5, .xar6, .xar7, .pc, .rpc, .sp, .dp, .ier, .ifr, .dbgier, .rb,
};
const fpu_registers = [_]state.Register{
    .r0h, .r1h, .r2h, .r3h, .r4h, .r5h, .r6h, .r7h, .r0l, .r1l, .r2l, .r3l, .r4l, .r5l, .r6l, .r7l,
};

/// Variables of `group`.
pub fn variables(arena: Allocator, cpu: *const Cpu, group: Group) Allocator.Error![]const Variable {
    var list: std.ArrayList(Variable) = .empty;
    switch (group) {
        .core => for (core_registers) |reg| try list.append(arena, try registerVariable(arena, cpu, reg)),
        .status => {
            try list.append(arena, .{ .name = "ST0", .value = try hex(arena, state.get(cpu, .st0), 16), .variablesReference = @intFromEnum(Group.st0) });
            try list.append(arena, .{ .name = "ST1", .value = try hex(arena, state.get(cpu, .st1), 16), .variablesReference = @intFromEnum(Group.st1) });
        },
        .fpu => {
            for (fpu_registers) |reg| try list.append(arena, try registerVariable(arena, cpu, reg));
            try list.append(arena, .{ .name = "STF", .value = try hex(arena, state.get(cpu, .stf), 32), .variablesReference = @intFromEnum(Group.stf) });
        },
        .registers => {
            try list.append(arena, .{ .name = "Core", .value = "", .variablesReference = @intFromEnum(Group.core) });
            try list.append(arena, .{ .name = "Status", .value = "", .variablesReference = @intFromEnum(Group.status) });
            try list.append(arena, .{ .name = "FPU", .value = "", .variablesReference = @intFromEnum(Group.fpu) });
        },
        .st0 => try appendFields(arena, &list, cpu.st0),
        .st1 => try appendFields(arena, &list, cpu.st1),
        .stf => try appendFields(arena, &list, cpu.stf),
    }
    return list.items;
}

fn registerVariable(arena: Allocator, cpu: *const Cpu, reg: state.Register) Allocator.Error!Variable {
    const value = state.get(cpu, reg);
    const name = try std.ascii.allocUpperString(arena, @tagName(reg));
    return switch (reg) {
        .r0h, .r1h, .r2h, .r3h, .r4h, .r5h, .r6h, .r7h => .{
            .name = name,
            .value = try std.fmt.allocPrint(arena, "{e} (0x{x:0>8})", .{ @as(f32, @bitCast(value)), value }),
            .type = "float",
        },
        .xar0, .xar1, .xar2, .xar3, .xar4, .xar5, .xar6, .xar7, .sp, .pc, .rpc => .{
            .name = name,
            .value = try hex(arena, value, reg.bits()),
            .memoryReference = try formatAddress(arena, value & 0x3F_FFFF),
        },
        else => .{ .name = name, .value = try hex(arena, value, reg.bits()) },
    };
}

fn hex(arena: Allocator, value: u32, bits: u6) Allocator.Error![]const u8 {
    return switch (bits) {
        16 => std.fmt.allocPrint(arena, "0x{x:0>4}", .{value}),
        22 => std.fmt.allocPrint(arena, "0x{x:0>6}", .{value}),
        else => std.fmt.allocPrint(arena, "0x{x:0>8}", .{value}),
    };
}

/// One variable per field of a status register (reserved fields left out).
fn appendFields(arena: Allocator, list: *std.ArrayList(Variable), register: anytype) Allocator.Error!void {
    const info = @typeInfo(@TypeOf(register)).@"struct";
    inline for (info.field_names) |name| {
        if (name[0] == '_') continue;
        const value = @field(register, name);
        const text = switch (@TypeOf(value)) {
            bool => if (value) "1" else "0",
            else => try std.fmt.allocPrint(arena, "{d}", .{value}),
        };
        try list.append(arena, .{ .name = try std.ascii.allocUpperString(arena, name), .value = text });
    }
}

pub const SetError = state.SetError || error{
    /// Not a register of the group, or a field of a status register.
    NotWritable,
    InvalidValue,
} || Allocator.Error;

/// Writes register `name` of `group` (`setVariable`): an integer
/// (`0x`-prefixed hex or decimal), or a float literal for RnH. Returns the
/// variable as it now reads.
pub fn setVariable(arena: Allocator, cpu: *Cpu, group: Group, name: []const u8, text: []const u8) SetError!Variable {
    const reg = findRegister(group, name) orelse return error.NotWritable;
    const trimmed = std.mem.trim(u8, text, " ");
    const value = program_mod.parseNumber(trimmed) orelse switch (reg) {
        .r0h, .r1h, .r2h, .r3h, .r4h, .r5h, .r6h, .r7h => @as(u32, @bitCast(std.fmt.parseFloat(f32, trimmed) catch return error.InvalidValue)),
        else => return error.InvalidValue,
    };
    try state.set(cpu, reg, value);
    if (group == .status) return .{
        .name = name,
        .value = try hex(arena, state.get(cpu, reg), 16),
        .variablesReference = @intFromEnum(if (reg == .st0) Group.st0 else Group.st1),
    };
    return registerVariable(arena, cpu, reg);
}

fn findRegister(group: Group, name: []const u8) ?state.Register {
    const candidates: []const state.Register = switch (group) {
        .core => &core_registers,
        .status => &.{ .st0, .st1 },
        .fpu => &(fpu_registers ++ [_]state.Register{.stf}),
        else => return null,
    };
    for (candidates) |reg| if (std.ascii.eqlIgnoreCase(@tagName(reg), name)) return reg;
    return null;
}

// Memory.

pub const ReadMemoryBody = struct {
    /// Word address of the first byte.
    address: []const u8,
    unreadableBytes: ?u32 = null,
    data: ?[]const u8 = null,
};

/// `count` bytes from byte address `first_byte`, base64-encoded, up to the
/// first unmapped word.
pub fn readMemory(arena: Allocator, mem: *Memory, first_byte: u64, count: u32) Allocator.Error!ReadMemoryBody {
    const bytes = try arena.alloc(u8, count);
    var read: u32 = 0;
    while (read < count) : (read += 1) {
        const byte = first_byte + read;
        if (byte >> 1 >= memory.address_space_words) break;
        const word = mem.peek16(@intCast(byte >> 1)) catch break;
        bytes[read] = @truncate(if (byte & 1 == 0) word else word >> 8);
    }
    const encoder = std.base64.standard.Encoder;
    const data = try arena.alloc(u8, encoder.calcSize(read));
    return .{
        .address = try formatAddress(arena, @intCast(@min(first_byte >> 1, memory.address_space_words - 1))),
        .unreadableBytes = if (read < count) count - read else null,
        .data = if (read > 0) encoder.encode(data, bytes[0..read]) else null,
    };
}

/// Writes `bytes` from byte address `first_byte`; a byte alone in its word
/// keeps the other half. Stops at the first unmapped word, returns the bytes
/// written.
pub fn writeMemory(mem: *Memory, first_byte: u64, bytes: []const u8) usize {
    var written: usize = 0;
    while (written < bytes.len) {
        const byte = first_byte + written;
        if (byte >> 1 >= memory.address_space_words) break;
        const addr: Address = @intCast(byte >> 1);
        const low = byte & 1 == 0;
        const both = low and written + 1 < bytes.len;
        const word: u16 = if (both)
            @as(u16, bytes[written + 1]) << 8 | bytes[written]
        else blk: {
            const old = mem.peek16(addr) catch break;
            break :blk if (low) (old & 0xFF00) | bytes[written] else (old & 0x00FF) | @as(u16, bytes[written]) << 8;
        };
        mem.poke16(addr, word) catch break;
        written += if (both) 2 else 1;
    }
    return written;
}

// Disassembly.

pub const Instruction = struct {
    address: []const u8,
    /// Instruction words, hex.
    instructionBytes: ?[]const u8 = null,
    instruction: []const u8,
    /// Function or label starting at this address.
    symbol: ?[]const u8 = null,
    presentationHint: ?[]const u8 = null,
    /// Source line the instruction belongs to, when the program has line information for it.
    location: ?sources.Source = null,
    line: ?u32 = null,
};

/// Adds the source position of each instruction of `list` (editor paths).
pub fn locate(arena: Allocator, program: *const Program, paths: sources.PathMap, list: []Instruction) Allocator.Error!void {
    for (list) |*item| {
        const addr = std.fmt.parseInt(u32, item.address[2..], 16) catch continue;
        const where = program.locate(addr) orelse continue;
        item.location = try sources.sourceOf(arena, program, paths, where.source);
        item.line = where.line;
    }
}

/// `count` instructions around `base`: from the `instruction_offset`-th
/// instruction after it (before it when negative). Unmapped words read as
/// invalid one-word instructions.
pub fn disassemble(arena: Allocator, mem: *Memory, program: *const Program, base: Address, instruction_offset: i64, count: u32) Allocator.Error![]const Instruction {
    var result: std.ArrayList(Instruction) = .empty;
    var at: Address = base;
    if (instruction_offset < 0) {
        const wanted: u32 = @intCast(@min(-instruction_offset, max_back));
        const before = try boundariesBefore(arena, mem, program, base, wanted);
        // Too close to the start of the address space: leading padding.
        const first: u32 = if (before.len > 0) before[0] else base;
        var missing = wanted - @as(u32, @intCast(before.len));
        while (missing > 0 and result.items.len < count) : (missing -= 1) {
            try result.append(arena, .{ .address = try formatAddress(arena, first -| missing), .instruction = "??", .presentationHint = "invalid" });
        }
        for (before) |addr| {
            if (result.items.len == count) break;
            try result.append(arena, try instructionAt(arena, mem, program, addr, null));
        }
    } else {
        var skip: i64 = instruction_offset;
        while (skip > 0) : (skip -= 1) at +%= lineAt(mem, at).size;
    }
    while (result.items.len < count) {
        var size: u2 = 1;
        try result.append(arena, try instructionAt(arena, mem, program, at, &size));
        at +%= size;
    }
    return result.items;
}

/// Farthest backwards `disassemble` decodes.
const max_back = 4096;

/// Decoded line at `addr`; an unmapped word as a one-word `.word`.
fn lineAt(mem: *Memory, addr: Address) state.Line {
    var line: [1]state.Line = undefined;
    if (state.disassemble(mem, addr, &line) == 0) return .{ .addr = addr, .words = .{ 0, 0 }, .size = 1, .instr = null };
    return line[0];
}

fn instructionAt(arena: Allocator, mem: *Memory, program: *const Program, addr: Address, size: ?*u2) Allocator.Error!Instruction {
    var line: [1]state.Line = undefined;
    const address = try formatAddress(arena, addr);
    if (state.disassemble(mem, addr, &line) == 0) {
        if (size) |s| s.* = 1;
        return .{ .address = address, .instruction = "??", .presentationHint = "invalid" };
    }
    if (size) |s| s.* = line[0].size;
    var text: std.Io.Writer.Allocating = .init(arena);
    line[0].write(&text.writer, program.symbolizer()) catch return error.OutOfMemory;
    const words = line[0].words;
    return .{
        .address = address,
        .instructionBytes = if (line[0].size == 2)
            try std.fmt.allocPrint(arena, "{x:0>4} {x:0>4}", .{ words[0], words[1] })
        else
            try std.fmt.allocPrint(arena, "{x:0>4}", .{words[0]}),
        .instruction = text.written(),
        .symbol = if (program.labelAt(addr)) |label| label.name else if (program.functionAt(addr)) |f| (if (f.low_pc == addr) f.name else null) else null,
        .presentationHint = if (line[0].instr == null) "invalid" else null,
    };
}

/// Addresses of the (at most) `wanted` instructions right before `base`, in
/// order. Instructions are one or two words long, so decoding has to start
/// from a known instruction boundary: the start of the enclosing function, or
/// the first of a few starting points before `base` whose decoding lands on
/// `base`.
fn boundariesBefore(arena: Allocator, mem: *Memory, program: *const Program, base: Address, wanted: u32) Allocator.Error![]const Address {
    if (base == 0 or wanted == 0) return &.{};
    var starts: std.ArrayList(Address) = .empty;
    if (program.functionAt(base - 1)) |function| {
        if (base - function.low_pc <= max_back) try starts.append(arena, @intCast(function.low_pc));
    }
    const far = @min(base, 2 * wanted);
    var back = far;
    while (back > 0) : (back -= 1) {
        if (far - back > wanted) break;
        try starts.append(arena, base - @as(Address, @intCast(back)));
    }
    var addresses: std.ArrayList(Address) = .empty;
    for (starts.items) |start| {
        addresses.clearRetainingCapacity();
        var at = start;
        while (at < base) {
            try addresses.append(arena, at);
            at += lineAt(mem, at).size;
        }
        if (at == base) break;
    } else {
        // No alignment lands on `base`: one word per instruction.
        addresses.clearRetainingCapacity();
        var at = base - far;
        while (at < base) : (at += 1) try addresses.append(arena, at);
    }
    const items = addresses.items;
    return items[items.len - @min(items.len, wanted) ..];
}

// Call stack.

pub const StackFrame = struct {
    id: u32,
    name: []const u8,
    source: ?sources.Source = null,
    line: u32 = 0,
    column: u32 = 0,
    instructionPointerReference: []const u8,
    presentationHint: ?[]const u8 = null,
};

pub const StackTraceBody = struct {
    stackFrames: []const StackFrame,
    totalFrames: u32,
};

/// Frames of the stopped CPU, innermost first, from the call frame
/// information when the program has some for PC; else PC alone.
pub fn backtrace(arena: Allocator, cpu: *Cpu, program: *const Program) Allocator.Error![]const unwind.Frame {
    const registers: unwind.Registers = .{ .pc = cpu.pc, .rpc = cpu.rpc, .sp = cpu.sp, .spa = cpu.st1.spa };
    if (program.unwinder(cpu.pc, cpu.mem, readWord)) |unwinder| return unwinder.backtrace(arena, registers, max_frames);
    const frames = try arena.alloc(unwind.Frame, 1);
    frames[0] = .{ .pc = cpu.pc, .sp = cpu.sp, .function = null, .return_address = false, .interrupt_handler = false };
    return frames;
}

/// Frames of the stopped CPU, innermost first (frame ids from 1), from the
/// call frame information when the program has some for PC; else PC alone.
/// Frames in code with line information carry their source position (of the
/// call, for callers), with the editor path of `paths`.
pub fn stackTrace(arena: Allocator, cpu: *Cpu, program: *const Program, paths: sources.PathMap, start: u32, levels: u32) Allocator.Error!StackTraceBody {
    const frames = try backtrace(arena, cpu, program);

    const first = @min(start, frames.len);
    const last = if (levels == 0) frames.len else @min(frames.len, first + levels);
    const result = try arena.alloc(StackFrame, last - first);
    for (result, frames[first..last], first..) |*out, frame, index| {
        const location = program.locate(frame.lookupPc());
        var name: std.Io.Writer.Allocating = .init(arena);
        // With a source line, the function name alone (the line tells where);
        // else `function+offset`.
        const named = if (location != null and frame.function != null) blk: {
            name.writer.writeAll(frame.function.?.name) catch return error.OutOfMemory;
            break :blk true;
        } else program.writeName(&name.writer, frame.lookupPc()) catch return error.OutOfMemory;
        if (!named) name.writer.print("0x{x:0>6}", .{frame.pc}) catch return error.OutOfMemory;
        if (frame.interrupt_handler) name.writer.writeAll(" (interrupt)") catch return error.OutOfMemory;
        out.* = .{
            .id = @intCast(index + 1),
            .name = name.written(),
            .instructionPointerReference = try formatAddress(arena, frame.pc),
            .presentationHint = if (frame.function == null) "subtle" else null,
        };
        if (location) |where| {
            out.source = try sources.sourceOf(arena, program, paths, where.source);
            out.line = where.line;
            out.column = @max(1, where.column);
        }
    }
    return .{ .stackFrames = result, .totalFrames = @intCast(frames.len) };
}

/// Word reader of the unwinder, over a `Memory`.
pub fn readWord(context: *anyopaque, address: u32) ?u16 {
    const mem: *Memory = @ptrCast(@alignCast(context));
    if (address >= memory.address_space_words) return null;
    return mem.peek16(@intCast(address)) catch null;
}

// Tests.

const testing = std.testing;
const test_device = @import("../../device/root.zig").f28p65x;

test "memory: bytes of words, little-endian, partial words kept" {
    var mem = try Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try mem.write16(0x8000, 0x1234);
    try mem.write16(0x8001, 0xABCD);
    const body = try readMemory(arena, &mem, 0x8000 * 2, 4);
    try testing.expectEqualStrings("0x008000", body.address);
    try testing.expectEqualStrings("NBLNqw==", body.data.?);
    // Odd byte: the high half of 0x8000 only.
    try testing.expectEqual(1, writeMemory(&mem, 0x8000 * 2 + 1, &.{0x56}));
    try testing.expectEqual(0x5634, try mem.read16(0x8000));
    try testing.expectEqual(4, writeMemory(&mem, 0x8000 * 2, &.{ 1, 2, 3, 4 }));
    try testing.expectEqual(0x0201, try mem.read16(0x8000));
    try testing.expectEqual(0x0403, try mem.read16(0x8001));
}

test "disassemble: backwards from a known boundary, padding at the start" {
    var mem = try Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // NOP, LCR #0x8100 (2 words), NOP, ESTOP0.
    for ([_]u16{ 0x7700, 0x7640, 0x8100, 0x7700, 0x7625 }, 0..) |word, i| try mem.write16(@intCast(0x8000 + i), word);
    const program: Program = .{};
    const lines = try disassemble(arena, &mem, &program, 0x8004, -2, 3);
    try testing.expectEqualStrings("0x008001", lines[0].address);
    try testing.expectEqualStrings("LCR 0x008100", lines[0].instruction);
    try testing.expectEqualStrings("7640 8100", lines[0].instructionBytes.?);
    try testing.expectEqualStrings("NOP", lines[1].instruction);
    try testing.expectEqualStrings("ESTOP0", lines[2].instruction);
    const forward = try disassemble(arena, &mem, &program, 0x8000, 1, 2);
    try testing.expectEqualStrings("0x008001", forward[0].address);
    try testing.expectEqualStrings("0x008003", forward[1].address);
}

test "registers: groups, flags, set by name" {
    var mem = try Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    var cpu = Cpu.init(&mem, 0x8000);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const core = try variables(arena, &cpu, .core);
    try testing.expectEqualStrings("ACC", core[0].name);
    try testing.expectEqualStrings("PC", core[11].name);
    try testing.expectEqualStrings("0x008000", core[11].value);
    const st1 = try variables(arena, &cpu, .st1);
    try testing.expectEqualStrings("INTM", st1[0].name);
    try testing.expectEqualStrings("1", st1[0].value);
    const r1h = try setVariable(arena, &cpu, .fpu, "R1H", "1.5");
    try testing.expectEqual(0x3FC0_0000, cpu.rh[1]);
    try testing.expectEqualStrings("1.5e0 (0x3fc00000)", r1h.value);
    _ = try setVariable(arena, &cpu, .core, "xar2", "0x1234");
    try testing.expectEqual(0x1234, cpu.xar[2]);
    try testing.expectError(error.NotWritable, setVariable(arena, &cpu, .st0, "TC", "1"));
}
