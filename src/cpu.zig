//! C28x CPU core: register file, addressing modes and instruction execution.
//!
//! Executes one instruction per `step`, against an emulated `Memory`, and keeps
//! the elapsed cycle count. Timing is instruction-cycle accurate as documented
//! in the C28x instruction set reference, assuming zero-wait-state memory: no
//! pipeline model, so the delay slots of FPU instructions cost nothing extra
//! (FPU instructions count 1 cycle each).
//!
//! Scope is the subset of C28x + FPU used by `examples/led_blink` (see
//! `decode.zig`). Not modelled yet: interrupts, C2xLP addressing (AMODE = 1,
//! PAGE0 = 1), C27x object mode (OBJMODE = 0, always decoded as C28x), EALLOW
//! protection, FPU64 double-precision registers.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const memory = @import("memory.zig");
const decode_mod = @import("decode.zig");

const Memory = memory.Memory;
const Address = memory.Address;
const Instruction = decode_mod.Instruction;
const Op = decode_mod.Op;

pub const Error = error{
    UnknownOpcode,
    /// Addressing modes outside the C28x indirect/direct set (C2xLP modes, or
    /// AMODE/PAGE0 set), or a register mode invalid for the operand size.
    UnsupportedAddressingMode,
} || memory.Error;

/// Status register 0: flags and arithmetic modes.
pub const St0 = packed struct(u16) {
    sxm: bool = false,
    ovm: bool = false,
    tc: bool = false,
    c: bool = false,
    z: bool = false,
    n: bool = false,
    v: bool = false,
    /// Product shift mode, see `Cpu.productShifted`.
    pm: u3 = 0,
    /// Overflow counter.
    ovc: i6 = 0,
};

/// Status register 1: CPU modes.
pub const St1 = packed struct(u16) {
    intm: bool = true,
    dbgm: bool = true,
    page0: bool = false,
    vmap: bool = true,
    spa: bool = false,
    loop: bool = false,
    eallow: bool = false,
    idlestat: bool = false,
    amode: bool = false,
    objmode: bool = false,
    _reserved: u1 = 0,
    m0m1map: bool = true,
    xf: bool = false,
    arp: u3 = 0,
};

/// FPU status register (STF).
pub const Stf = packed struct(u32) {
    lvf: bool = false,
    luf: bool = false,
    nf: bool = false,
    zf: bool = false,
    ni: bool = false,
    zi: bool = false,
    tf: bool = false,
    _reserved0: u2 = 0,
    rndf32: bool = false,
    rndf64: bool = false,
    _reserved1: u20 = 0,
    shdws: bool = false,
};

/// Why `step` returned without error.
pub const Event = enum {
    none,
    /// ESTOP0 software breakpoint. PC already points past it, so execution can
    /// be resumed.
    software_breakpoint,
};

/// 16-bit register reachable through a loc16 register addressing mode.
const Reg16 = enum { ar0, ar1, ar2, ar3, ar4, ar5, ar6, ar7, ah, al, ph, pl, th, sp };
/// 32-bit register reachable through a loc32 register addressing mode.
const Reg32 = enum { xar0, xar1, xar2, xar3, xar4, xar5, xar6, xar7, acc, p, xt };

/// Resolved loc16/loc32 operand.
const Operand = union(enum) {
    mem: Address,
    reg16: Reg16,
    reg32: Reg32,

    fn isAx(self: Operand) bool {
        return self == .reg16 and (self.reg16 == .ah or self.reg16 == .al);
    }

    fn isAcc(self: Operand) bool {
        return self == .reg32 and self.reg32 == .acc;
    }
};

const Width = enum { w16, w32 };

pub const Cpu = struct {
    mem: *Memory,

    acc: u32 = 0,
    p: u32 = 0,
    /// T is the high half.
    xt: u32 = 0,
    xar: [8]u32 = @splat(0),
    pc: Address = 0,
    rpc: Address = 0,
    sp: u16 = 0x400,
    dp: u16 = 0,
    st0: St0 = .{},
    st1: St1 = .{},
    ier: u16 = 0,
    ifr: u16 = 0,
    dbgier: u16 = 0,

    /// FPU result registers R0H..R7H, as raw IEEE-754 single-precision bits.
    rh: [8]u32 = @splat(0),
    stf: Stf = .{},

    /// Remaining repeat count loaded by RPT, applied to the next instruction.
    rptc: ?u8 = null,

    /// Elapsed CPU cycles.
    cycles: u64 = 0,

    /// CPU in its reset state (register values from the C28x reference), about
    /// to execute from `entry`.
    pub fn init(mem: *Memory, entry: Address) Cpu {
        return .{ .mem = mem, .pc = entry };
    }

    // Register halves.

    pub fn al(self: *const Cpu) u16 {
        return @truncate(self.acc);
    }

    pub fn ah(self: *const Cpu) u16 {
        return @truncate(self.acc >> 16);
    }

    pub fn setAl(self: *Cpu, v: u16) void {
        self.acc = (self.acc & 0xFFFF_0000) | v;
    }

    pub fn setAh(self: *Cpu, v: u16) void {
        self.acc = (self.acc & 0x0000_FFFF) | @as(u32, v) << 16;
    }

    pub fn t(self: *const Cpu) u16 {
        return @truncate(self.xt >> 16);
    }

    /// AL (`ax` = 0) or AH (`ax` = 1).
    fn getAx(self: *const Cpu, ax: u3) u16 {
        return if (ax == 0) self.al() else self.ah();
    }

    fn setAx(self: *Cpu, ax: u3, v: u16) void {
        if (ax == 0) self.setAl(v) else self.setAh(v);
    }

    fn ar(self: *const Cpu, n: u3) u16 {
        return @truncate(self.xar[n]);
    }

    fn setAr(self: *Cpu, n: u3, v: u16) void {
        self.xar[n] = (self.xar[n] & 0xFFFF_0000) | v;
    }

    // Flags.

    fn setNz16(self: *Cpu, v: u16) void {
        self.st0.n = v & 0x8000 != 0;
        self.st0.z = v == 0;
    }

    fn setNz32(self: *Cpu, v: u32) void {
        self.st0.n = v & 0x8000_0000 != 0;
        self.st0.z = v == 0;
    }

    /// Evaluates a branch/move condition code. Testing V (NOV, OV) clears it.
    fn condition(self: *Cpu, cond: u4) bool {
        const s = self.st0;
        return switch (cond) {
            0x0 => !s.z, // NEQ
            0x1 => s.z, // EQ
            0x2 => !s.z and !s.n, // GT
            0x3 => !s.n, // GEQ
            0x4 => s.n, // LT
            0x5 => s.z or s.n, // LEQ
            0x6 => s.c and !s.z, // HI
            0x7 => s.c, // HIS
            0x8 => !s.c, // LO
            0x9 => !s.c or s.z, // LOS
            0xA, 0xB => blk: {
                const v = s.v;
                self.st0.v = false;
                break :blk if (cond == 0xA) !v else v; // NOV, OV
            },
            0xC => !s.tc, // NTC
            0xD => s.tc, // TC
            // NBIO: the BIO input pin is not emulated and reads high.
            0xE => false,
            0xF => true, // UNC
        };
    }

    /// 32-bit add/subtract on ACC-like values: sets N, Z, C, V, and handles the
    /// overflow counter or saturation depending on OVM.
    fn addSub32(self: *Cpu, a: u32, b: u32, carry_in: u1, subtract: bool) u32 {
        const wide: i64 = if (subtract)
            @as(i64, @as(i32, @bitCast(a))) - @as(i32, @bitCast(b))
        else
            @as(i64, @as(i32, @bitCast(a))) + @as(i32, @bitCast(b)) + carry_in;
        var result: u32 = if (subtract) a -% b else a +% b +% carry_in;
        self.st0.c = if (subtract) a >= b else @as(u64, a) + b + carry_in > 0xFFFF_FFFF;

        const positive_overflow = wide > std.math.maxInt(i32);
        const negative_overflow = wide < std.math.minInt(i32);
        if (positive_overflow or negative_overflow) {
            self.st0.v = true;
            if (self.st0.ovm) {
                result = if (positive_overflow) 0x7FFF_FFFF else 0x8000_0000;
            } else {
                self.st0.ovc +%= if (positive_overflow) 1 else -1;
            }
        }
        self.setNz32(result);
        return result;
    }

    /// 16-bit add/subtract: sets N, Z, C and V (V only set, never cleared).
    fn addSub16(self: *Cpu, a: u16, b: u16, subtract: bool) u16 {
        const wide: i32 = if (subtract)
            @as(i32, @as(i16, @bitCast(a))) - @as(i16, @bitCast(b))
        else
            @as(i32, @as(i16, @bitCast(a))) + @as(i16, @bitCast(b));
        const result: u16 = if (subtract) a -% b else a +% b;
        self.st0.c = if (subtract) a >= b else @as(u32, a) + b > 0xFFFF;
        if (wide > std.math.maxInt(i16) or wide < std.math.minInt(i16)) self.st0.v = true;
        self.setNz16(result);
        return result;
    }

    /// Compare flags: N from the infinite-precision signed difference, Z on
    /// equality, C cleared on unsigned borrow.
    fn compare(self: *Cpu, a: i64, b: i64, a_unsigned: u32, b_unsigned: u32) void {
        self.st0.n = a - b < 0;
        self.st0.z = a == b;
        self.st0.c = a_unsigned >= b_unsigned;
    }

    /// Sign- or zero-extends a 16-bit value depending on SXM.
    fn extend16(self: *const Cpu, v: u16) u32 {
        return if (self.st0.sxm) @bitCast(@as(i32, @as(i16, @bitCast(v)))) else v;
    }

    /// P shifted by the product shift mode: PM = 0 shifts left by 1, PM = 1 is
    /// unshifted, PM = 2..7 shift right arithmetically by 1..6 (PM = 5 is -4 in
    /// C28x addressing mode).
    fn productShifted(self: *const Cpu) u32 {
        const pm = self.st0.pm;
        if (pm == 0) return self.p << 1;
        const signed: i32 = @bitCast(self.p);
        return @bitCast(signed >> @intCast(pm - 1));
    }

    // Addressing modes.

    /// Resolves a loc16/loc32 addressing-mode byte, applying its pointer
    /// pre/post-modification. Only the C28x modes of AMODE = 0 are supported.
    fn resolve(self: *Cpu, loc: u8, width: Width) Error!Operand {
        if (self.st1.amode) return error.UnsupportedAddressingMode;
        const increment: u32 = if (width == .w32) 2 else 1;
        const n: u3 = @truncate(loc);
        return switch (loc >> 6) {
            // @6bit: direct, relative to DP.
            0b00 => blk: {
                if (self.st1.page0) return error.UnsupportedAddressingMode;
                break :blk .{ .mem = @truncate(@as(u32, self.dp) << 6 | (loc & 0x3F)) };
            },
            // *-SP[6bit]
            0b01 => .{ .mem = self.sp -% (loc & 0x3F) },
            // *+XARn[3bit]
            0b11 => .{ .mem = @truncate(self.xar[n] +% ((loc >> 3) & 7)) },
            0b10 => switch ((loc >> 3) & 7) {
                0b000 => blk: { // *XARn++
                    const addr: Address = @truncate(self.xar[n]);
                    self.xar[n] +%= increment;
                    break :blk .{ .mem = addr };
                },
                0b001 => blk: { // *--XARn
                    self.xar[n] -%= increment;
                    break :blk .{ .mem = @truncate(self.xar[n]) };
                },
                0b010 => .{ .mem = @truncate(self.xar[n] +% self.ar(0)) }, // *+XARn[AR0]
                0b011 => .{ .mem = @truncate(self.xar[n] +% self.ar(1)) }, // *+XARn[AR1]
                0b100 => switch (width) { // @ARn / @XARn
                    .w16 => .{ .reg16 = @fromBackingInt(@intCast(n)) },
                    .w32 => .{ .reg32 = @fromBackingInt(@intCast(n)) },
                },
                0b101 => switch (width) {
                    .w16 => .{ .reg16 = switch (n) {
                        0 => .ah,
                        1 => .al,
                        2 => .ph,
                        3 => .pl,
                        4 => .th,
                        5 => .sp,
                        else => return error.UnsupportedAddressingMode,
                    } },
                    .w32 => .{ .reg32 = switch (n) {
                        1 => .acc,
                        3 => .p,
                        4 => .xt,
                        else => return error.UnsupportedAddressingMode,
                    } },
                },
                0b111 => switch (n) {
                    0b101 => blk: { // *SP++
                        const addr = self.sp;
                        self.sp +%= @intCast(increment);
                        break :blk .{ .mem = addr };
                    },
                    0b110 => blk: { // *--SP
                        self.sp -%= @intCast(increment);
                        break :blk .{ .mem = self.sp };
                    },
                    else => error.UnsupportedAddressingMode,
                },
                else => error.UnsupportedAddressingMode,
            },
            else => unreachable,
        };
    }

    fn read16(self: *Cpu, op: Operand) Error!u16 {
        return switch (op) {
            .mem => |addr| self.mem.read16(addr),
            .reg16 => |r| switch (r) {
                .ah => self.ah(),
                .al => self.al(),
                .ph => @truncate(self.p >> 16),
                .pl => @truncate(self.p),
                .th => self.t(),
                .sp => self.sp,
                else => self.ar(@intCast(@backingInt(r))),
            },
            .reg32 => unreachable,
        };
    }

    fn write16(self: *Cpu, op: Operand, v: u16) Error!void {
        switch (op) {
            .mem => |addr| try self.mem.write16(addr, v),
            .reg16 => |r| switch (r) {
                .ah => self.setAh(v),
                .al => self.setAl(v),
                .ph => self.p = (self.p & 0x0000_FFFF) | @as(u32, v) << 16,
                .pl => self.p = (self.p & 0xFFFF_0000) | v,
                .th => self.xt = (self.xt & 0x0000_FFFF) | @as(u32, v) << 16,
                .sp => self.sp = v,
                else => self.setAr(@intCast(@backingInt(r)), v),
            },
            .reg32 => unreachable,
        }
    }

    fn read32(self: *Cpu, op: Operand) Error!u32 {
        return switch (op) {
            .mem => |addr| self.mem.read32(addr),
            .reg32 => |r| switch (r) {
                .acc => self.acc,
                .p => self.p,
                .xt => self.xt,
                else => self.xar[@backingInt(r)],
            },
            .reg16 => unreachable,
        };
    }

    fn write32(self: *Cpu, op: Operand, v: u32) Error!void {
        switch (op) {
            .mem => |addr| try self.mem.write32(addr, v),
            .reg32 => |r| switch (r) {
                .acc => self.acc = v,
                .p => self.p = v,
                .xt => self.xt = v,
                else => self.xar[@backingInt(r)] = v,
            },
            .reg16 => unreachable,
        }
    }

    fn readLoc16(self: *Cpu, loc: u8) Error!u16 {
        return self.read16(try self.resolve(loc, .w16));
    }

    fn readLoc32(self: *Cpu, loc: u8) Error!u32 {
        return self.read32(try self.resolve(loc, .w32));
    }

    /// Plain 16-bit store: sets N and Z only when the destination is AH or AL.
    fn store16(self: *Cpu, op: Operand, v: u16) Error!void {
        try self.write16(op, v);
        if (op.isAx()) self.setNz16(v);
    }

    /// Plain 32-bit store: sets N and Z only when the destination is ACC.
    fn store32(self: *Cpu, op: Operand, v: u32) Error!void {
        try self.write32(op, v);
        if (op.isAcc()) self.setNz32(v);
    }

    fn push16(self: *Cpu, v: u16) Error!void {
        try self.mem.write16(self.sp, v);
        self.sp +%= 1;
    }

    fn pop16(self: *Cpu) Error!u16 {
        self.sp -%= 1;
        return self.mem.read16(self.sp);
    }

    // Execution.

    /// Fetches, decodes and executes one instruction. An instruction following
    /// RPT runs all its repetitions in a single step.
    pub fn step(self: *Cpu) Error!Event {
        const w0 = try self.mem.read16(self.pc);
        // The second word may legitimately be unmapped for one-word instructions.
        const w1 = self.mem.read16(self.pc +% 1) catch 0;
        const instr = decode_mod.decode(w0, w1) orelse return error.UnknownOpcode;

        var extra_cycles: u64 = 0;
        if (self.rptc) |count| {
            self.rptc = null;
            if (instr.op.repeatable()) {
                // N+1 executions: the first costs the instruction's cycle count,
                // each repetition one more cycle.
                for (0..count) |_| _ = try self.execute(instr);
                extra_cycles = count;
            }
        }
        const outcome = try self.execute(instr);
        const spent = outcome.cycles + extra_cycles;
        self.pc = outcome.pc;
        self.cycles += spent;
        self.mem.advance(spent);
        return outcome.event;
    }

    /// Steps until PC reaches `target` or `max_cycles` have elapsed (checked
    /// between instructions). Returns the event that stopped execution early, or
    /// `.none`.
    pub fn runUntil(self: *Cpu, target: Address, max_cycles: u64) Error!Event {
        while (self.pc != target and self.cycles < max_cycles) {
            const event = try self.step();
            if (event != .none) return event;
        }
        return .none;
    }

    /// Steps until `max_cycles` have elapsed (checked between instructions).
    /// Returns the event that stopped execution early, or `.none`.
    pub fn run(self: *Cpu, max_cycles: u64) Error!Event {
        while (self.cycles < max_cycles) {
            const event = try self.step();
            if (event != .none) return event;
        }
        return .none;
    }

    const Outcome = struct { pc: Address, cycles: u64, event: Event = .none };

    /// Executes a decoded instruction located at PC. Leaves PC and the cycle
    /// counter untouched: returns the next PC and the cycles spent instead.
    fn execute(self: *Cpu, i: Instruction) Error!Outcome {
        const next: Address = self.pc +% i.size;
        var new_pc = next;
        var cyc: u64 = 1;
        var event: Event = .none;

        switch (i.op) {
            // ACC arithmetic.
            .add_acc_imm16_shift => self.acc = self.addSub32(self.acc, self.extend16(@truncate(i.imm)) << i.shift, 0, false),
            .addb_acc_imm8 => self.acc = self.addSub32(self.acc, i.imm, 0, false),
            .subb_acc_imm8 => self.acc = self.addSub32(self.acc, i.imm, 0, true),
            .addl_acc_loc32 => self.acc = self.addSub32(self.acc, try self.readLoc32(i.loc), 0, false),
            .subl_acc_loc32 => self.acc = self.addSub32(self.acc, try self.readLoc32(i.loc), 0, true),
            .subl_loc32_acc => {
                const op = try self.resolve(i.loc, .w32);
                try self.write32(op, self.addSub32(try self.read32(op), self.acc, 0, true));
            },
            .addu_acc_loc16 => self.acc = self.addSub32(self.acc, try self.readLoc16(i.loc), 0, false),
            .addcu_acc_loc16 => self.acc = self.addSub32(self.acc, try self.readLoc16(i.loc), @intFromBool(self.st0.c), false),
            .subu_acc_loc16 => self.acc = self.addSub32(self.acc, try self.readLoc16(i.loc), 0, true),
            .subcu_acc_loc16 => {
                // Conditional subtract step of unsigned division. The reference
                // writes the condition as "temp > 0"; the subtraction is kept when
                // it does not borrow (temp >= 0), which is what the documented C
                // flag and the division algorithm require.
                const den = @as(u64, try self.readLoc16(i.loc)) << 16;
                const shifted = @as(u64, self.acc) << 1;
                if (shifted >= den) {
                    self.acc = @as(u32, @truncate(shifted - den)) +% 1;
                    self.st0.c = true;
                } else {
                    self.acc = @truncate(shifted);
                    self.st0.c = false;
                }
                self.setNz32(self.acc);
            },
            .cmpl_acc_loc32 => {
                const v = try self.readLoc32(i.loc);
                self.compare(@as(i32, @bitCast(self.acc)), @as(i32, @bitCast(v)), self.acc, v);
            },
            .mov_acc_imm16_shift => {
                self.acc = self.extend16(@truncate(i.imm)) << i.shift;
                self.setNz32(self.acc);
            },
            .mov_acc_loc16_shift => {
                const v = self.extend16(try self.readLoc16(i.loc));
                self.acc = v << i.shift;
                self.setNz32(self.acc);
            },
            .movb_acc_imm8 => {
                self.acc = i.imm;
                self.setNz32(self.acc);
            },
            .movu_acc_loc16 => {
                self.acc = try self.readLoc16(i.loc);
                self.st0.n = false;
                self.st0.z = self.acc == 0;
            },
            .movl_acc_loc32 => {
                self.acc = try self.readLoc32(i.loc);
                self.setNz32(self.acc);
            },
            .movl_loc32_acc => try self.store32(try self.resolve(i.loc, .w32), self.acc),
            .mpyu_acc_t_loc16 => {
                const x = try self.readLoc16(i.loc);
                self.acc = @as(u32, self.t()) * x;
                self.setNz32(self.acc);
            },
            .lsl_acc_imm => {
                const s: u5 = @intCast(i.shift - 1);
                self.st0.c = (self.acc << s) & 0x8000_0000 != 0;
                self.acc = (self.acc << s) << 1;
                self.setNz32(self.acc);
            },
            .sfr_acc_imm => {
                const s: u5 = @intCast(i.shift - 1);
                self.st0.c = (self.acc >> s) & 1 != 0;
                self.acc = if (self.st0.sxm)
                    @bitCast((@as(i32, @bitCast(self.acc)) >> s) >> 1)
                else
                    (self.acc >> s) >> 1;
                self.setNz32(self.acc);
            },
            .lsll_acc_t, .lsrl_acc_t => {
                const s: u5 = @truncate(self.t());
                if (s == 0) {
                    self.st0.c = false;
                } else if (i.op == .lsll_acc_t) {
                    self.st0.c = (self.acc << (s - 1)) & 0x8000_0000 != 0;
                    self.acc <<= s;
                } else {
                    self.st0.c = (self.acc >> (s - 1)) & 1 != 0;
                    self.acc >>= s;
                }
                self.setNz32(self.acc);
            },
            .neg_acc => {
                if (self.acc == 0x8000_0000) {
                    self.st0.v = true;
                    if (self.st0.ovm) self.acc = 0x7FFF_FFFF;
                } else {
                    self.acc = 0 -% self.acc;
                }
                self.st0.c = self.acc == 0;
                self.setNz32(self.acc);
            },
            .not_acc => {
                self.acc = ~self.acc;
                self.setNz32(self.acc);
            },
            .sat_acc => {
                const ovc = self.st0.ovc;
                if (ovc > 0) self.acc = 0x7FFF_FFFF;
                if (ovc < 0) self.acc = 0x8000_0000;
                self.st0.v = ovc != 0;
                self.st0.ovc = 0;
                self.st0.c = false;
                self.setNz32(self.acc);
            },
            .test_acc => self.setNz32(self.acc),
            .norm_acc_xarn => {
                const top = self.acc >> 30;
                if (self.acc != 0 and (top == 0 or top == 3)) {
                    self.acc <<= 1;
                    self.st0.tc = false;
                    if (i.imm == 1) self.xar[i.reg] +%= 1 else self.xar[i.reg] -%= 1;
                } else {
                    self.st0.tc = true;
                }
                self.setNz32(self.acc);
                cyc = 4;
            },

            // AX.
            .add_ax_loc16 => self.setAx(i.reg, self.addSub16(self.getAx(i.reg), try self.readLoc16(i.loc), false)),
            .sub_ax_loc16 => self.setAx(i.reg, self.addSub16(self.getAx(i.reg), try self.readLoc16(i.loc), true)),
            .and_ax_loc16, .or_ax_loc16, .xor_ax_loc16 => {
                const x = try self.readLoc16(i.loc);
                const v = self.getAx(i.reg);
                const r = switch (i.op) {
                    .and_ax_loc16 => v & x,
                    .or_ax_loc16 => v | x,
                    else => v ^ x,
                };
                self.setAx(i.reg, r);
                self.setNz16(r);
            },
            .cmp_ax_loc16 => {
                const x = try self.readLoc16(i.loc);
                const v = self.getAx(i.reg);
                self.compare(@as(i16, @bitCast(v)), @as(i16, @bitCast(x)), v, x);
            },
            .mov_ax_loc16 => {
                const x = try self.readLoc16(i.loc);
                self.setAx(i.reg, x);
                self.setNz16(x);
            },
            .and_ax_loc16_imm16 => {
                const x = try self.readLoc16(i.loc);
                const r = x & @as(u16, @truncate(i.imm));
                self.setAx(i.reg, r);
                self.setNz16(r);
            },
            .addb_ax_imm8s => {
                const imm: u16 = @bitCast(@as(i16, @as(i8, @bitCast(@as(u8, @truncate(i.imm))))));
                self.setAx(i.reg, self.addSub16(self.getAx(i.reg), imm, false));
            },
            .andb_ax_imm8, .orb_ax_imm8 => {
                const v = self.getAx(i.reg);
                const r = if (i.op == .andb_ax_imm8) v & @as(u16, @truncate(i.imm)) else v | @as(u16, @truncate(i.imm));
                self.setAx(i.reg, r);
                self.setNz16(r);
            },
            .cmpb_ax_imm8 => {
                const v = self.getAx(i.reg);
                self.compare(@as(i16, @bitCast(v)), i.imm, v, i.imm);
            },
            .movb_ax_imm8 => {
                self.setAx(i.reg, @truncate(i.imm));
                self.st0.n = false;
                self.st0.z = i.imm == 0;
            },
            .lsl_ax_imm => {
                const v: u32 = self.getAx(i.reg);
                const shifted = v << i.shift;
                self.st0.c = shifted & 0x1_0000 != 0;
                self.setAx(i.reg, @truncate(shifted));
                self.setNz16(@truncate(shifted));
            },
            .lsr_ax_imm => {
                const v: u32 = self.getAx(i.reg);
                self.st0.c = (v >> (i.shift - 1)) & 1 != 0;
                const r: u16 = @truncate(v >> i.shift);
                self.setAx(i.reg, r);
                self.setNz16(r);
            },

            // loc16 destination.
            .mov_loc16_ax => try self.store16(try self.resolve(i.loc, .w16), self.getAx(i.reg)),
            .and_loc16_ax, .or_loc16_ax => {
                const op = try self.resolve(i.loc, .w16);
                const x = try self.read16(op);
                const r = if (i.op == .and_loc16_ax) x & self.getAx(i.reg) else x | self.getAx(i.reg);
                try self.write16(op, r);
                self.setNz16(r);
            },
            .add_loc16_imm16s => {
                const op = try self.resolve(i.loc, .w16);
                // V is cleared when there is no overflow, unlike other 16-bit adds.
                self.st0.v = false;
                try self.write16(op, self.addSub16(try self.read16(op), @truncate(i.imm), false));
            },
            .and_loc16_imm16, .or_loc16_imm16, .xor_loc16_imm16 => {
                const op = try self.resolve(i.loc, .w16);
                const x = try self.read16(op);
                const imm: u16 = @truncate(i.imm);
                const r = switch (i.op) {
                    .and_loc16_imm16 => x & imm,
                    .or_loc16_imm16 => x | imm,
                    else => x ^ imm,
                };
                try self.write16(op, r);
                self.setNz16(r);
            },
            .mov_loc16_imm16 => try self.store16(try self.resolve(i.loc, .w16), @truncate(i.imm)),
            .mov_loc16_zero => try self.store16(try self.resolve(i.loc, .w16), 0),
            .inc_loc16 => {
                const op = try self.resolve(i.loc, .w16);
                try self.write16(op, self.addSub16(try self.read16(op), 1, false));
            },
            .tbit_loc16_bit => {
                const v = try self.readLoc16(i.loc);
                self.st0.tc = (v >> @intCast(i.imm)) & 1 != 0;
            },
            .mov_loc16_arn => try self.store16(try self.resolve(i.loc, .w16), self.ar(i.reg)),
            .movb_loc16_imm8_cond => {
                // The addressing mode is applied whether the condition holds or not.
                const op = try self.resolve(i.loc, .w16);
                if (self.condition(i.cond)) try self.store16(op, @truncate(i.imm));
            },
            .mov_loc16_acc_shift => try self.store16(try self.resolve(i.loc, .w16), @truncate(self.acc << i.shift)),
            .movh_loc16_p => try self.store16(try self.resolve(i.loc, .w16), @truncate(self.productShifted() >> 16)),
            .mov_abs16_loc16 => {
                const v = try self.readLoc16(i.loc);
                try self.mem.write16(@truncate(i.imm), v);
                cyc = 2;
            },
            .mov_loc16_abs16 => {
                const op = try self.resolve(i.loc, .w16);
                try self.write16(op, try self.mem.read16(@truncate(i.imm)));
                cyc = 2;
            },

            // Auxiliary registers.
            .movl_xarn_loc32 => self.xar[i.reg] = try self.readLoc32(i.loc),
            .movl_loc32_xarn => try self.store32(try self.resolve(i.loc, .w32), self.xar[i.reg]),
            .movl_xarn_imm22, .movb_xarn_imm8 => self.xar[i.reg] = i.imm,
            .movb_arn_imm8 => self.setAr(i.reg, @truncate(i.imm)),
            .movz_arn_loc16 => self.xar[i.reg] = try self.readLoc16(i.loc),
            .addb_xarn_imm7 => self.xar[i.reg] +%= i.imm,
            .subb_xarn_imm7 => self.xar[i.reg] -%= i.imm,

            // P, XT.
            .mov_pl_loc16 => try self.write16(.{ .reg16 = .pl }, try self.readLoc16(i.loc)),
            .mov_ph_loc16 => try self.write16(.{ .reg16 = .ph }, try self.readLoc16(i.loc)),
            .mov_t_loc16 => try self.write16(.{ .reg16 = .th }, try self.readLoc16(i.loc)),
            .movl_p_loc32 => self.p = try self.readLoc32(i.loc),
            .movl_loc32_p => try self.store32(try self.resolve(i.loc, .w32), self.p),
            .movl_p_acc => self.p = self.acc,

            // SP, DP.
            .addb_sp_imm7 => self.sp +%= @intCast(i.imm),
            .subb_sp_imm7 => self.sp -%= @intCast(i.imm),
            .asp => {
                self.st1.spa = self.sp & 1 != 0;
                if (self.st1.spa) self.sp +%= 1;
            },
            .movw_dp_imm16 => self.dp = @truncate(i.imm),
            .movz_dp_imm10 => self.dp = @truncate(i.imm),

            // Status and modes.
            .setc_mode, .clrc_mode => {
                const set = i.op == .setc_mode;
                const mask: u8 = @truncate(i.imm);
                var st0: u16 = @bitCast(self.st0);
                var st1: u16 = @bitCast(self.st1);
                // Mode bits 0-3: SXM, OVM, TC, C (ST0 bits 0-3).
                // Mode bits 4-7: INTM, DBGM, PAGE0, VMAP (ST1 bits 0-3).
                const st0_mask: u16 = mask & 0xF;
                const st1_mask: u16 = mask >> 4;
                if (set) {
                    st0 |= st0_mask;
                    st1 |= st1_mask;
                } else {
                    st0 &= ~st0_mask;
                    st1 &= ~st1_mask;
                }
                self.st0 = @bitCast(st0);
                self.st1 = @bitCast(st1);
                // Touching INTM or DBGM costs one more cycle.
                if (mask & 0x30 != 0) cyc = 2;
            },
            .clrc_amode => self.st1.amode = false,
            .setc_objmode => {
                self.st1.objmode = true;
                cyc = 5;
            },
            .setc_m0m1map => {
                self.st1.m0m1map = true;
                cyc = 5;
            },
            .spm => self.st0.pm = @truncate(i.imm),
            .eallow, .edis => {
                self.st1.eallow = i.op == .eallow;
                cyc = 4;
            },

            // Program flow.
            .lb_imm22 => {
                new_pc = @truncate(i.imm);
                cyc = 4;
            },
            .lcr_imm22, .lcr_xarn => {
                try self.push16(@truncate(self.rpc));
                try self.push16(@truncate(self.rpc >> 16));
                self.rpc = next;
                new_pc = if (i.op == .lcr_imm22) @truncate(i.imm) else @truncate(self.xar[i.reg]);
                cyc = 4;
            },
            .lretr => {
                new_pc = self.rpc;
                const high = try self.pop16();
                const low = try self.pop16();
                self.rpc = @truncate(@as(u32, high) << 16 | low);
                cyc = 4;
            },
            .b_cond, .bf_cond => {
                const taken = self.condition(i.cond);
                if (taken) new_pc = self.relative(@as(i16, @bitCast(@as(u16, @truncate(i.imm)))));
                // BF always costs 4 cycles; B costs 7 when taken, 4 otherwise.
                cyc = if (i.op == .b_cond and taken) 7 else 4;
            },
            .sb_cond => {
                const taken = self.condition(i.cond);
                if (taken) new_pc = self.relative(@as(i8, @bitCast(@as(u8, @truncate(i.imm)))));
                // The reference gives 7 cycles for a taken branch, except for UNC (4).
                cyc = if (taken and i.cond != 0xF) 7 else 4;
            },
            .banz => {
                const taken = self.ar(i.reg) != 0;
                if (taken) new_pc = self.relative(@as(i16, @bitCast(@as(u16, @truncate(i.imm)))));
                self.setAr(i.reg, self.ar(i.reg) -% 1);
                cyc = if (taken) 4 else 2;
            },
            .rpt_imm8 => self.rptc = @truncate(i.imm),
            .nop => _ = try self.resolve(i.loc, .w16),
            .estop0 => {
                event = .software_breakpoint;
                cyc = 4;
            },

            // FPU.
            .mov32_rah_mem32 => {
                const v = try self.readLoc32(i.loc);
                // UNC and UNCF are unconditional; only UNCF updates the flags.
                if (self.fpuCondition(i.cond)) {
                    self.rh[i.reg] = v;
                    if (i.cond == 0xF) self.setFpuMoveFlags(v);
                }
            },
            .mov32_mem32_rah => try self.write32(try self.resolve(i.loc, .w32), self.rh[i.reg]),
            .mov32_rah_reg => self.rh[i.reg] = try self.readLoc32(i.loc),
            .mov32_reg_rah => try self.store32(try self.resolve(i.loc, .w32), self.rh[i.reg]),
            .ui32tof32_rah_mem32 => {
                const v = try self.readLoc32(i.loc);
                self.rh[i.reg] = self.finishF32(@floatFromInt(v), @floatFromInt(v));
            },
            .f32toui32 => {
                // Truncates toward zero, saturating at 0 and 0xFFFFFFFF.
                const f = flushDenormal(self.rh[i.reg2]);
                self.rh[i.reg] = if (std.math.isNan(f) or f <= 0)
                    0
                else if (f >= 4294967296.0)
                    0xFFFF_FFFF
                else
                    @intFromFloat(@trunc(f));
            },
            .addf32_imm => self.rh[i.reg] = self.arithF32(.add, flushDenormal(self.rh[i.reg2]), floatHi(i.imm)),
            .mpyf32_imm => self.rh[i.reg] = self.arithF32(.mul, flushDenormal(self.rh[i.reg2]), floatHi(i.imm)),
            .mpyf32 => self.rh[i.reg] = self.arithF32(.mul, flushDenormal(self.rh[i.reg2]), flushDenormal(self.rh[i.reg3])),
            .subf32 => self.rh[i.reg] = self.arithF32(.sub, flushDenormal(self.rh[i.reg2]), flushDenormal(self.rh[i.reg3])),
            .cmpf32_imm => self.compareF32(flushDenormal(self.rh[i.reg]), floatHi(i.imm)),
            .cmpf32 => self.compareF32(flushDenormal(self.rh[i.reg]), flushDenormal(self.rh[i.reg2])),
            .moviz => self.rh[i.reg] = i.imm << 16,
            .movst0 => {
                // Mask bits: LVF, LUF, NF, NI, ZF, ZI, -, TF.
                const mask: u8 = @truncate(i.imm);
                const f = self.stf;
                if (mask & 0x80 != 0) self.st0.tc = f.tf;
                if (mask & 0x10 != 0) self.st0.z = f.zf;
                if (mask & 0x04 != 0) self.st0.n = f.nf;
                if (mask & 0x20 != 0) self.st0.z = f.zi;
                if (mask & 0x08 != 0) self.st0.n = f.ni;
                if (mask & 0x03 != 0 and (f.lvf or f.luf)) self.st0.v = true;
            },
            .setflg => {
                const mask: u32 = i.imm >> 16;
                const value: u32 = i.imm & 0xFFFF;
                const stf: u32 = @bitCast(self.stf);
                self.stf = @bitCast((stf & ~mask) | (value & mask));
            },
        }

        return .{ .pc = new_pc, .cycles = cyc, .event = event };
    }

    fn relative(self: *const Cpu, offset: i32) Address {
        return @truncate(@as(u32, self.pc) +% @as(u32, @bitCast(offset)));
    }

    // FPU helpers.

    fn fpuCondition(self: *const Cpu, cond: u4) bool {
        const f = self.stf;
        return switch (cond) {
            0x0 => !f.zf, // NEQ
            0x1 => f.zf, // EQ
            0x2 => !f.zf and !f.nf, // GT
            0x3 => !f.nf, // GEQ
            0x4 => f.nf, // LT
            0x5 => f.zf or f.nf, // LEQ
            0xA => f.tf, // TF
            0xB => !f.tf, // NTF
            0xC => f.luf, // LU
            0xD => f.lvf, // LV
            0xE, 0xF => true, // UNC, UNCF
            else => false,
        };
    }

    /// Flags set by moves into RaH with UNCF: NF/ZF from the float view (zero
    /// exponent counts as zero), NI/ZI from the integer view.
    fn setFpuMoveFlags(self: *Cpu, v: u32) void {
        const zero_exp = v & 0x7F80_0000 == 0;
        self.stf.zf = zero_exp;
        self.stf.nf = !zero_exp and v & 0x8000_0000 != 0;
        self.stf.ni = v & 0x8000_0000 != 0;
        self.stf.zi = v == 0;
    }

    fn compareF32(self: *Cpu, a: f32, b: f32) void {
        self.stf.zf = a == b;
        self.stf.nf = a < b;
    }

    fn arithF32(self: *Cpu, comptime op: enum { add, sub, mul }, a: f32, b: f32) u32 {
        const wa: f64 = a;
        const wb: f64 = b;
        return switch (op) {
            .add => self.finishF32(a + b, wa + wb),
            .sub => self.finishF32(a - b, wa - wb),
            .mul => self.finishF32(a * b, wa * wb),
        };
    }

    /// Final rounding of an FPU result. `nearest` is the result rounded to
    /// nearest even, `wide` the same operation in double precision (exact for
    /// products and conversions, very close for sums). With RNDF32 = 0 the
    /// result is rounded toward zero instead. Denormal results are flushed to
    /// zero (LUF set), overflows set LVF.
    fn finishF32(self: *Cpu, nearest: f32, wide: f64) u32 {
        var f = nearest;
        if (!self.stf.rndf32 and @abs(@as(f64, f)) > @abs(wide)) {
            f = std.math.nextAfter(f32, f, 0);
        }
        if (@abs(wide) > std.math.floatMax(f32)) self.stf.lvf = true;
        var bits: u32 = @bitCast(f);
        if (bits & 0x7F80_0000 == 0 and wide != 0) {
            self.stf.luf = true;
            bits &= 0x8000_0000;
        }
        return bits;
    }
};

fn flushDenormal(bits: u32) f32 {
    const v = if (bits & 0x7F80_0000 == 0) bits & 0x8000_0000 else bits;
    return @bitCast(v);
}

/// Float whose upper 16 bits are `imm` (the #16FHi immediate form).
fn floatHi(imm: u32) f32 {
    return flushDenormal(imm << 16);
}
