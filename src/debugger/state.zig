//! CPU registers and disassembly as the debugger shows them: register access
//! by name, and decoding of the instructions in an address range (text from
//! `disasm.zig`).
//!
//! Only used while the CPU is stopped (see `control.zig`). Memory is read with
//! `Memory.peek16`, which has no side effects on devices, and written with
//! `Memory.poke16`.
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const cpu_mod = @import("../cpu.zig");
const memory = @import("../memory.zig");
const decode_mod = @import("../decode.zig");
const disasm = @import("../disasm.zig");

const Cpu = cpu_mod.Cpu;
const Memory = memory.Memory;
const Address = memory.Address;

/// CPU registers, FPU ones included.
pub const Register = enum {
    acc,
    p,
    xt,
    xar0,
    xar1,
    xar2,
    xar3,
    xar4,
    xar5,
    xar6,
    xar7,
    pc,
    rpc,
    sp,
    dp,
    st0,
    st1,
    ier,
    ifr,
    dbgier,
    /// Read only.
    rb,
    r0h,
    r1h,
    r2h,
    r3h,
    r4h,
    r5h,
    r6h,
    r7h,
    /// FPU64 low halves (zero on FPU32 devices).
    r0l,
    r1l,
    r2l,
    r3l,
    r4l,
    r5l,
    r6l,
    r7l,
    stf,

    /// Width in bits.
    pub fn bits(self: Register) u6 {
        return switch (self) {
            .pc, .rpc => 22,
            .sp, .dp, .st0, .st1, .ier, .ifr, .dbgier => 16,
            else => 32,
        };
    }

    fn xarIndex(self: Register) ?u3 {
        const index = @intFromEnum(self) -% @intFromEnum(Register.xar0);
        return if (index < 8) @intCast(index) else null;
    }

    fn rhIndex(self: Register) ?u3 {
        const index = @intFromEnum(self) -% @intFromEnum(Register.r0h);
        return if (index < 8) @intCast(index) else null;
    }

    fn rlIndex(self: Register) ?u3 {
        const index = @intFromEnum(self) -% @intFromEnum(Register.r0l);
        return if (index < 8) @intCast(index) else null;
    }
};

pub fn get(cpu: *const Cpu, reg: Register) u32 {
    if (reg.xarIndex()) |i| return cpu.xar[i];
    if (reg.rhIndex()) |i| return cpu.rh[i];
    if (reg.rlIndex()) |i| return cpu.rl[i];
    return switch (reg) {
        .acc => cpu.acc,
        .p => cpu.p,
        .xt => cpu.xt,
        .pc => cpu.pc,
        .rpc => cpu.rpc,
        .sp => cpu.sp,
        .dp => cpu.dp,
        .st0 => @as(u16, @bitCast(cpu.st0)),
        .st1 => @as(u16, @bitCast(cpu.st1)),
        .ier => cpu.ier,
        .ifr => cpu.ifr,
        .dbgier => cpu.dbgier,
        .rb => cpu.rbValue(),
        .stf => @bitCast(cpu.stf),
        else => unreachable,
    };
}

pub const SetError = error{
    /// RB: its repeat block state is not rebuilt from a value.
    ReadOnly,
    /// The value does not fit the register.
    OutOfRange,
};

/// Writes `value` to `reg`. Interrupt state (IER, IFR, ST1) is looked at
/// again once execution resumes.
pub fn set(cpu: *Cpu, reg: Register, value: u32) SetError!void {
    if (reg == .rb) return error.ReadOnly;
    if (reg.bits() < 32 and value >> @intCast(reg.bits()) != 0) return error.OutOfRange;
    cpu.attention = true;
    if (reg.xarIndex()) |i| {
        cpu.xar[i] = value;
        return;
    }
    if (reg.rhIndex()) |i| {
        cpu.rh[i] = value;
        return;
    }
    if (reg.rlIndex()) |i| {
        cpu.rl[i] = value;
        return;
    }
    switch (reg) {
        .acc => cpu.acc = value,
        .p => cpu.p = value,
        .xt => cpu.xt = value,
        .pc => cpu.pc = @intCast(value),
        .rpc => cpu.rpc = @intCast(value),
        .sp => cpu.sp = @intCast(value),
        .dp => cpu.dp = @intCast(value),
        .st0 => cpu.st0 = @bitCast(@as(u16, @intCast(value))),
        .st1 => cpu.st1 = @bitCast(@as(u16, @intCast(value))),
        .ier => cpu.ier = @intCast(value),
        .ifr => cpu.ifr = @intCast(value),
        .dbgier => cpu.dbgier = @intCast(value),
        .stf => cpu.stf = @bitCast(value),
        else => unreachable,
    }
}

/// One decoded instruction.
pub const Line = struct {
    addr: Address,
    /// The instruction words; the second one is only part of it when `size`
    /// is 2.
    words: [2]u16,
    size: u2,
    /// Null for an invalid encoding (one word).
    instr: ?decode_mod.Instruction,

    pub fn mnemonic(self: Line) []const u8 {
        return if (self.instr) |instr| instr.op.mnemonic() else ".word";
    }

    /// Instruction text (`disasm.zig`), branch targets named by `symbolizer`
    /// when given; `.word 0x....` for an invalid encoding.
    pub fn write(self: Line, w: *std.Io.Writer, symbolizer: ?disasm.Symbolizer) std.Io.Writer.Error!void {
        const instr = self.instr orelse return w.print(".word 0x{x:0>4}", .{self.words[0]});
        try disasm.write(w, instr, .{ .pc = self.addr, .symbolizer = symbolizer });
    }

    /// Branch or call target, if any (`disasm.branchTarget`).
    pub fn target(self: Line) ?Address {
        const instr = self.instr orelse return null;
        return @intCast(disasm.branchTarget(instr, self.addr) orelse return null);
    }
};

/// Decodes the instructions from `addr` on into `lines`, up to the first
/// unmapped address. Returns how many were decoded. Breakpoints do not show:
/// the code in memory is decoded.
pub fn disassemble(mem: *Memory, addr: Address, lines: []Line) usize {
    var at = addr;
    for (lines, 0..) |*line, n| {
        const w0 = mem.peek16(at) catch return n;
        const w1 = mem.peek16(at +% 1) catch 0;
        const instr = decode_mod.decode(w0, w1);
        const size: u2 = if (instr) |i| i.size else 1;
        line.* = .{ .addr = at, .words = .{ w0, w1 }, .size = size, .instr = instr };
        at +%= size;
    }
    return lines.len;
}

const testing = std.testing;
const test_device = @import("../device/root.zig").f28p65x;

test "registers: get and set by name, width checked" {
    var mem = try Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    var cpu = Cpu.init(&mem, 0x8000);
    try set(&cpu, .xar3, 0x1234_5678);
    try set(&cpu, .r2h, 0x3F80_0000);
    try set(&cpu, .pc, 0x8010);
    try testing.expectEqual(0x1234_5678, get(&cpu, .xar3));
    try testing.expectEqual(0x3F80_0000, cpu.rh[2]);
    try testing.expectEqual(0x8010, get(&cpu, .pc));
    try testing.expectEqual(0x400, get(&cpu, .sp));
    try testing.expectError(error.OutOfRange, set(&cpu, .sp, 0x1_0000));
    try testing.expectError(error.ReadOnly, set(&cpu, .rb, 0));
}

test "disassemble: sizes and mnemonics, stops at unmapped memory" {
    var mem = try Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    // LCR #0x8100 (2 words), NOP, ESTOP0.
    const code = [_]u16{ 0x7640, 0x8100, 0x7700, 0x7625 };
    for (code, 0..) |word, i| try mem.write16(@intCast(0x8000 + i), word);
    var lines: [3]Line = undefined;
    try testing.expectEqual(3, disassemble(&mem, 0x8000, &lines));
    try testing.expectEqualStrings("LCR", lines[0].mnemonic());
    try testing.expectEqual(2, lines[0].size);
    try testing.expectEqual(0x8002, lines[1].addr);
    try testing.expectEqualStrings("NOP", lines[1].mnemonic());
    try testing.expectEqualStrings("ESTOP0", lines[2].mnemonic());
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try lines[0].write(&w, null);
    try testing.expectEqualStrings("LCR 0x008100", w.buffered());
    try testing.expectEqual(0x8100, lines[0].target());
    try testing.expectEqual(0, disassemble(&mem, 0x026000, &lines));
}
