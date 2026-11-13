//! Semantic test table of the ISA sweep: one entry per instruction form, with
//! the encoding, the CPU state before one execution and the state expected after.
//!
//! `isa_semantic_test.zig` executes every entry under `zig build test`, and
//! `zig build isa-sweep` lists the decoded forms that have no entry. Forms are
//! named as the sweep report names them (`ADD ACC,#imm << s`); a form may have
//! several entries.
//!
//! Only the fields that are set are initialized or checked. Code starts at
//! 0x8000; data words used by the entries live in M0 RAM (0x100 with DP = 4,
//! `@0x0` as `loc`), the stack at its reset value 0x400. Data words are written
//! whatever the region kind (high 64K of program space, in boot ROM, included).
//!
//! @date: 12.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

/// One data word, written before the instruction (`init`) or checked after it
/// (`expect`).
pub const Word = struct { addr: u32, value: u16 };

pub const Regs = struct {
    acc: ?u32 = null,
    p: ?u32 = null,
    xt: ?u32 = null,
    xar: [8]?u32 = @splat(null),
    sp: ?u16 = null,
    dp: ?u16 = null,
    /// PC after the instruction (only checked).
    pc: ?u32 = null,
    // ST0.
    sxm: ?bool = null,
    ovm: ?bool = null,
    tc: ?bool = null,
    c: ?bool = null,
    z: ?bool = null,
    n: ?bool = null,
    v: ?bool = null,
    pm: ?u3 = null,
    ovc: ?i6 = null,
    // ST1.
    intm: ?bool = null,
    vmap: ?bool = null,
    amode: ?bool = null,
    objmode: ?bool = null,
    cnf: ?bool = null,
    m0m1map: ?bool = null,
    xf: ?bool = null,
    arp: ?u3 = null,
    loop: ?bool = null,
    /// FPU registers RnH.
    rh: [8]?u32 = @splat(null),
    /// FPU64 registers RnL.
    rl: [8]?u32 = @splat(null),
    /// FPU64 registers Rn = RnH:RnL.
    r64: [8]?u64 = @splat(null),
    /// FPU status register.
    stf: ?u32 = null,
    // CRC unit.
    vcrc: ?u32 = null,
    vcrcpoly: ?u32 = null,
    vcrcsize: ?u32 = null,
    crcmsgflip: ?bool = null,
    mem: []const Word = &.{},
};

pub const Entry = struct {
    /// Form name as printed by the sweep report.
    form: []const u8,
    /// Encoding words, executed from the start of the test code region.
    words: []const u16,
    init: Regs = .{},
    expect: Regs = .{},
    /// CPU cycles of the instruction (SPRU430), when checked.
    cycles: ?u64 = null,
    /// Whether the instruction stops at a software breakpoint.
    breakpoint: bool = false,
    /// Steps executed: 2 for an RPT followed by the instruction it repeats.
    steps: u8 = 1,
    /// Error the last step stops with, instead of an expected state.
    failure: ?anyerror = null,
};

/// Data word at `@0x0` with DP = 4.
const data = 0x100;

/// CRC unit entries: data word 0x3231 at `@0x0`.
const crc_word: []const Word = &.{.{ .addr = data, .value = 0x3231 }};

/// 32-bit value at `@0x0` with DP = 4, low word first.
fn data32(comptime v: u32) []const Word {
    return &.{ .{ .addr = data, .value = v & 0xFFFF }, .{ .addr = data + 1, .value = v >> 16 } };
}

fn xars(comptime n: u3, comptime v: u32) [8]?u32 {
    var regs: [8]?u32 = @splat(null);
    regs[n] = v;
    return regs;
}

/// Program-memory operand of the `*XAR7` forms, in M0 RAM.
const prog = 0x180;

/// Word of the high 64K of program space (`*(pma)`, `*AL` operands) at offset 0x10.
const high_prog = 0x3F_0010;

fn words32(comptime addr: u32, comptime values: []const u32) []const Word {
    var out: [2 * values.len]Word = undefined;
    for (values, 0..) |v, k| {
        out[2 * k] = .{ .addr = addr + 2 * k, .value = v & 0xFFFF };
        out[2 * k + 1] = .{ .addr = addr + 2 * k + 1, .value = v >> 16 };
    }
    const result = out;
    return &result;
}

/// Illegal-instruction vector (19) at 0x26 with VMAP = 0, pointing to 0x9000.
const illegal_vector: []const Word = &.{ .{ .addr = 0x26, .value = 0x9000 }, .{ .addr = 0x27, .value = 0 } };

fn regs8(comptime pairs: anytype) [8]?u32 {
    var regs: [8]?u32 = @splat(null);
    for (pairs) |pair| regs[pair[0]] = pair[1];
    return regs;
}

fn regs64(comptime pairs: anytype) [8]?u64 {
    var regs: [8]?u64 = @splat(null);
    for (pairs) |pair| regs[pair[0]] = pair[1];
    return regs;
}

/// IEEE-754 bits of a double / float.
fn dbl(comptime x: f64) u64 {
    return @bitCast(x);
}

fn flt(comptime x: f32) u32 {
    return @bitCast(x);
}

/// 64-bit value at `@0x0` with DP = 4, low word first.
fn data64(comptime v: u64) []const Word {
    return words32(data, &.{ @truncate(v), @truncate(v >> 32) });
}

// STF bits.
const lvf = 0x1;
const luf = 0x2;
const nf = 0x4;
const zf = 0x8;
const ni = 0x10;
const zi = 0x20;
const tf = 0x40;
const rndf32 = 0x200;
const rndf64 = 0x400;
const shdws = 0x8000_0000;

/// 32-bit two's complement bits of `v`.
fn i32bits(comptime v: i32) u32 {
    return @bitCast(v);
}

/// High and low halves of the 64-bit two's complement bits of `v`.
fn hi64(comptime v: i64) u32 {
    return @truncate(@as(u64, @bitCast(v)) >> 32);
}

fn lo64(comptime v: i64) u32 {
    return @truncate(@as(u64, @bitCast(v)));
}

/// Truncated 32-bit signed division as `cl2000 --idiv_support=idiv0` emits it:
/// ABSI32DIV32, 8 times SUBC4UI32, NEGI32DIV32.
const idiv_i32 = [_]u16{0xE568} ++ @as([8]u16, @splat(0xE564)) ++ [_]u16{0xE56A};

/// Truncated 64-bit signed division: ABSI64DIV64, 32 times SUBC2UI64,
/// NEGI64DIV64.
const idiv_i64 = [_]u16{0xE5B8} ++ @as([32]u16, @splat(0xE565)) ++ [_]u16{0xE5BA};

/// Words of PREDIVF64 R0H,R2,R1,R3, 19 times SUBC3F64 R2,R1,R3 and POSTDIVF64
/// R1,R0H (`__c28xabi_divd`).
const division = [_]u16{0xE5BE} ++ @as([19]u16, @splat(0xE566)) ++ [_]u16{0xE5BF};

pub const entries = [_]Entry{
    .{
        .form = "ADD ACC,#imm << s",
        .words = &.{ 0xFF1A, 0x0003 },
        .init = .{ .acc = 1 },
        .expect = .{ .acc = 0xC01, .n = false, .z = false },
    },
    .{
        .form = "MOV ACC,#imm << s",
        .words = &.{ 0xFF20, 0xFFFF },
        .init = .{ .sxm = true },
        .expect = .{ .acc = 0xFFFF_FFFF, .n = true, .z = false },
    },

    // C28x core forms. `loc` is `@0x0` (data word 0x100) unless the comment
    // names a register (`@AL` = 0xA9, `@AH` = 0xA8, `@P` = 0xAB).

    // ADD/SUB/MOV ACC,loc16 << T: shift by T(3:0).
    .{
        .form = "ADD ACC,loc << s",
        .words = &.{ 0x5623, 0x0000 },
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 3 }}, .xt = 0x0004_0000, .acc = 1 },
        .expect = .{ .acc = 0x31, .n = false, .z = false, .c = false },
        .cycles = 1,
    },
    .{
        .form = "SUB ACC,loc << s",
        .words = &.{ 0x5627, 0x0000 },
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 3 }}, .xt = 0x0004_0000, .acc = 0x100 },
        .expect = .{ .acc = 0xD0, .c = true },
        .cycles = 1,
    },
    .{
        .form = "MOV ACC,loc << s",
        .words = &.{ 0x5606, 0x0000 },
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }}, .xt = 0x0004_0000, .sxm = true },
        .expect = .{ .acc = 0xFFFF_FFF0, .n = true },
        .cycles = 1,
    },
    // ACC,P << PM forms; PM = 0 shifts left by 1, PM = 2 right by 1.
    .{
        .form = "ADDL ACC,P << s",
        .words = &.{0x10AC},
        .init = .{ .acc = 0x10, .p = 8, .pm = 0 },
        .expect = .{ .acc = 0x20, .pc = 0x8001 },
        .cycles = 1,
    },
    .{
        .form = "SUBL ACC,P << s",
        .words = &.{0x11AC},
        .init = .{ .acc = 0x20, .p = 8, .pm = 0 },
        .expect = .{ .acc = 0x10, .c = true },
        .cycles = 1,
    },
    .{
        .form = "MOVL ACC,P << s",
        .words = &.{0x16AC},
        .init = .{ .p = 0xFFFF_FFF0, .pm = 2 },
        .expect = .{ .acc = 0xFFFF_FFF8, .n = true },
        .cycles = 1,
    },
    .{
        .form = "CMPL ACC,P << s",
        .words = &.{0xFF59},
        .init = .{ .acc = 0x10, .p = 8, .pm = 0 },
        .expect = .{ .acc = 0x10, .z = true, .n = false, .c = true },
        .cycles = 1,
    },
    // Unsigned 32-bit add/subtract: OVC counts carries and borrows (`@P`).
    .{
        .form = "ADDUL ACC,loc",
        .words = &.{ 0x5653, 0x00AB },
        .init = .{ .acc = 0xFFFF_FFFF, .p = 1, .ovc = 0 },
        .expect = .{ .acc = 0, .c = true, .z = true, .ovc = 1 },
        .cycles = 1,
    },
    .{
        .form = "SUBUL ACC,loc",
        .words = &.{ 0x5655, 0x00AB },
        .init = .{ .acc = 0, .p = 1, .ovc = 0 },
        .expect = .{ .acc = 0xFFFF_FFFF, .c = false, .n = true, .ovc = -1 },
        .cycles = 1,
    },
    .{
        .form = "SUBRL loc,ACC",
        .words = &.{ 0x5649, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(3), .acc = 10 },
        .expect = .{ .mem = data32(7), .acc = 10, .c = true, .n = false, .z = false },
        .cycles = 1,
    },
    // 32-bit maximum/minimum, and the conditional unsigned low halves.
    .{
        .form = "MAXL ACC,loc",
        .words = &.{ 0x5661, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(0x10), .acc = 5 },
        .expect = .{ .acc = 0x10, .n = true, .z = false, .c = false, .v = true },
        .cycles = 1,
    },
    .{
        .form = "MINL ACC,loc",
        .words = &.{ 0x5650, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(0x10), .acc = 0x20 },
        .expect = .{ .acc = 0x10, .n = false, .z = false, .c = true, .v = true },
        .cycles = 1,
    },
    .{
        .form = "MAXCUL P,loc",
        .words = &.{ 0x5651, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(0x10), .p = 5, .n = false, .z = true, .v = false },
        .expect = .{ .p = 0x10, .v = true },
        .cycles = 1,
    },
    .{
        .form = "MINCUL P,loc",
        .words = &.{ 0x5659, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(0x10), .p = 0x20, .n = false, .z = false, .v = false },
        .expect = .{ .p = 0x10, .v = false },
        .cycles = 1,
    },
    // Logic with a shifted immediate.
    .{
        .form = "AND ACC,#imm",
        .words = &.{ 0x3E00, 0x00F0 },
        .init = .{ .acc = 0xFFFF_FFFF },
        .expect = .{ .acc = 0xF0, .n = false, .z = false, .pc = 0x8002 },
        .cycles = 1,
    },
    .{
        .form = "AND ACC,#imm << s",
        .words = &.{ 0x5608, 0xFF00 },
        .init = .{ .acc = 0xFFFF_FFFF },
        .expect = .{ .acc = 0xFF00_0000, .n = true },
        .cycles = 1,
    },
    .{
        .form = "AND ACC,#imm << s",
        .words = &.{ 0x3E04, 0x00FF },
        .init = .{ .acc = 0xFFFF_FFFF },
        .expect = .{ .acc = 0x0FF0, .n = false },
    },
    .{
        .form = "XOR ACC,#imm",
        .words = &.{ 0x3E20, 0x00FF },
        .init = .{ .acc = 0x0F0F },
        .expect = .{ .acc = 0x0FF0 },
        .cycles = 1,
    },
    .{
        .form = "XOR ACC,#imm << s",
        .words = &.{ 0x564E, 0x8000 },
        .init = .{ .acc = 0 },
        .expect = .{ .acc = 0x8000_0000, .n = true },
        .cycles = 1,
    },
    // Shifts by T(3:0): C takes the last bit out.
    .{
        .form = "LSL ACC,T",
        .words = &.{0xFF50},
        .init = .{ .acc = 0x1000_0001, .xt = 0x0004_0000 },
        .expect = .{ .acc = 0x10, .c = true },
        .cycles = 1,
    },
    .{
        .form = "SFR ACC,T",
        .words = &.{0xFF51},
        .init = .{ .acc = 0x8000_0018, .xt = 0x0004_0000, .sxm = true },
        .expect = .{ .acc = 0xF800_0001, .c = true, .n = true },
        .cycles = 1,
    },
    // NORM ACC,*++ on XAR2 (ARP = 2).
    .{
        .form = "NORM ACC,loc",
        .words = &.{0x565A},
        .init = .{ .acc = 0x2000_0000, .arp = 2, .xar = xars(2, 7) },
        .expect = .{ .acc = 0x4000_0000, .tc = false, .xar = xars(2, 8) },
        .cycles = 4,
    },
    // AX.
    .{
        .form = "SXTB AX",
        .words = &.{0xFF60},
        .init = .{ .acc = 0x1234_0080 },
        .expect = .{ .acc = 0x1234_FF80, .n = true },
        .cycles = 1,
    },
    .{
        .form = "FLIP AX",
        .words = &.{0x5670},
        .init = .{ .acc = 0x0000_0001 },
        .expect = .{ .acc = 0x0000_8000, .n = true },
        .cycles = 1,
    },
    // Auxiliary registers.
    .{
        .form = "MOV XARn,PC",
        .words = &.{0x3E5C},
        .expect = .{ .xar = xars(4, 0x8000) },
        .cycles = 1,
    },
    // CMPR 2: AR[ARP] > AR0; CMPR 1: AR[ARP] < AR0.
    .{
        .form = "CMPR addr",
        .words = &.{0x5618},
        .init = .{ .arp = 1, .xar = .{ 0x1111, 0x2222, null, null, null, null, null, null } },
        .expect = .{ .tc = true },
        .cycles = 1,
    },
    .{
        .form = "CMPR addr",
        .words = &.{0x5619},
        .init = .{ .arp = 1, .xar = .{ 0x1111, 0x2222, null, null, null, null, null, null }, .tc = true },
        .expect = .{ .tc = false },
    },
    // loc16 bit tests: TBIT by T (T = 0 is bit 15), TCLR bit 15, TSET bit 0 (`@AL`).
    .{
        .form = "TBIT loc,T",
        .words = &.{ 0x5625, 0x00A9 },
        .init = .{ .acc = 0x8000, .xt = 0 },
        .expect = .{ .tc = true },
        .cycles = 1,
    },
    .{
        .form = "TCLR loc,#imm",
        .words = &.{ 0x5609, 0x0FA9 },
        .init = .{ .acc = 0x8001 },
        .expect = .{ .tc = true, .acc = 0x0001, .n = false },
        .cycles = 1,
    },
    .{
        .form = "TSET loc,#imm",
        .words = &.{ 0x560D, 0x00A9 },
        .init = .{ .acc = 0 },
        .expect = .{ .tc = false, .acc = 1 },
        .cycles = 1,
    },
    // Stores of the shifted accumulator (`@AH` / `@AL`).
    .{
        .form = "MOV loc,ACC << s",
        .words = &.{0xB1A8},
        .init = .{ .acc = 0x0000_C000 },
        .expect = .{ .acc = 0x8000_C000, .n = true },
        .cycles = 1,
    },
    .{
        .form = "MOVH loc,ACC << s",
        .words = &.{ 0x562F, 0x02A9 },
        .init = .{ .acc = 0x1000_0000 },
        .expect = .{ .acc = 0x1000_8000, .n = true },
        .cycles = 1,
    },
    .{
        .form = "MOVH loc,ACC << s",
        .words = &.{0xB3A9},
        .init = .{ .acc = 0x4000_0000 },
        .expect = .{ .acc = 0x4000_8000 },
    },
    // MOV @AH,AL,UNC, with reserved second-word bits set.
    .{
        .form = "MOV loc,AX,COND",
        .words = &.{ 0x562A, 0x1FA8 },
        .init = .{ .acc = 0x0000_1234 },
        .expect = .{ .acc = 0x1234_1234 },
        .cycles = 1,
    },
    // AH.MSB to the high byte of XAR4 + 0 (odd byte offset 1).
    .{
        .form = "MOVB loc,AX.MSB",
        .words = &.{0xC9CC},
        .init = .{ .acc = 0x1200_0000, .xar = xars(4, data), .mem = &.{.{ .addr = data, .value = 0xABCD }} },
        .expect = .{ .mem = &.{.{ .addr = data, .value = 0x12CD }} },
        .cycles = 1,
    },
    // Overflow counter moves (`@AL`).
    .{
        .form = "MOV loc,OVC",
        .words = &.{ 0x5629, 0x00A9 },
        .init = .{ .acc = 0, .ovc = -1 },
        .expect = .{ .acc = 0xFC00, .n = true },
        .cycles = 1,
    },
    .{
        .form = "MOVU loc,OVC",
        .words = &.{ 0x5628, 0x00A9 },
        .init = .{ .acc = 0xFFFF, .ovc = 5 },
        .expect = .{ .acc = 5 },
        .cycles = 1,
    },
    .{
        .form = "MOVU OVC,loc",
        .words = &.{ 0x5662, 0x00A9 },
        .init = .{ .acc = 0x00FF, .ovc = 0 },
        .expect = .{ .ovc = -1 },
        .cycles = 1,
    },
    // XT, PM, DP.
    .{
        .form = "MOVX TL,loc",
        .words = &.{ 0x5621, 0x00A9 },
        .init = .{ .acc = 0x8001 },
        .expect = .{ .xt = 0xFFFF_8001 },
        .cycles = 1,
    },
    .{
        .form = "MOV TL,#imm",
        .words = &.{0x5656},
        .init = .{ .xt = 0x1234_5678 },
        .expect = .{ .xt = 0x1234_0000 },
        .cycles = 1,
    },
    .{
        .form = "MOV PM,AX",
        .words = &.{0x5639},
        .init = .{ .acc = 0x0005_0000, .pm = 0 },
        .expect = .{ .pm = 5 },
        .cycles = 1,
    },
    .{
        .form = "MOV DP,#imm",
        .words = &.{0xF923},
        .init = .{ .dp = 0xFC00 },
        .expect = .{ .dp = 0xFD23 },
        .cycles = 1,
    },
    // 32 x 32 multiplications: 0x4000_0000 squared is 2^60, upper half 2^28.
    .{
        .form = "QMPYL P,XT,loc",
        .words = &.{ 0x5667, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(0x4000_0000), .xt = 0x4000_0000 },
        .expect = .{ .p = 0x1000_0000 },
        .cycles = 1,
    },
    .{
        .form = "QMPYL ACC,XT,loc",
        .words = &.{ 0x5663, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(0x4000_0000), .xt = 0x4000_0000 },
        .expect = .{ .acc = 0x1000_0000, .n = false, .z = false },
        .cycles = 2,
    },
    .{
        .form = "QMPYAL P,XT,loc",
        .words = &.{ 0x5646, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(0x4000_0000), .xt = 0x4000_0000, .acc = 1, .p = 2, .pm = 1 },
        .expect = .{ .acc = 3, .p = 0x1000_0000 },
        .cycles = 1,
    },
    .{
        .form = "QMPYSL P,XT,loc",
        .words = &.{ 0x5645, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(0x4000_0000), .xt = 0x4000_0000, .acc = 5, .p = 2, .pm = 1 },
        .expect = .{ .acc = 3, .p = 0x1000_0000 },
        .cycles = 1,
    },
    // Signed 2 times unsigned 0xFFFF_FFFF: upper half 1 (-1 if signed).
    .{
        .form = "QMPYXUL P,XT,loc",
        .words = &.{ 0x5642, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(0xFFFF_FFFF), .xt = 2 },
        .expect = .{ .p = 1 },
        .cycles = 1,
    },
    .{
        .form = "IMPYAL P,XT,loc",
        .words = &.{ 0x564C, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(3), .xt = 5, .acc = 10, .p = 7, .pm = 1 },
        .expect = .{ .acc = 17, .p = 15 },
        .cycles = 1,
    },
    .{
        .form = "IMPYSL P,XT,loc",
        .words = &.{ 0x5643, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(3), .xt = 5, .acc = 10, .p = 7, .pm = 1 },
        .expect = .{ .acc = 3, .p = 15, .c = true },
        .cycles = 1,
    },
    // 16 x 16 multiplications by an immediate (`@AL` = 3).
    .{
        .form = "MPY ACC,loc,#imm",
        .words = &.{ 0x34A9, 0xFFFE },
        .init = .{ .acc = 3 },
        .expect = .{ .acc = 0xFFFF_FFFA, .xt = 0x0003_0000, .n = true },
        .cycles = 1,
    },
    .{
        .form = "MPY P,loc,#imm",
        .words = &.{ 0x8CA9, 0x0004 },
        .init = .{ .acc = 3, .xt = 0 },
        .expect = .{ .p = 12, .xt = 0 },
        .cycles = 1,
    },
    .{
        .form = "MPYA P,loc,#imm",
        .words = &.{ 0x15A9, 0x0002 },
        .init = .{ .acc = 3, .p = 10, .pm = 1 },
        .expect = .{ .acc = 13, .xt = 0x0003_0000, .p = 6 },
        .cycles = 1,
    },
    // Squares: data word -3.
    .{
        .form = "SQRA loc",
        .words = &.{ 0x5615, 0x0000 },
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFD }}, .acc = 10, .p = 4, .pm = 1 },
        .expect = .{ .acc = 14, .xt = 0xFFFD_0000, .p = 9 },
        .cycles = 1,
    },
    .{
        .form = "SQRS loc",
        .words = &.{ 0x5611, 0x0000 },
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFD }}, .acc = 10, .p = 4, .pm = 1 },
        .expect = .{ .acc = 6, .xt = 0xFFFD_0000, .p = 9 },
        .cycles = 1,
    },
    // Status bits.
    .{
        .form = "SETC flags",
        .words = &.{0x5626},
        .init = .{ .xf = false },
        .expect = .{ .xf = true },
        .cycles = 1,
    },
    .{
        .form = "SETC flags",
        .words = &.{0x5612},
        .init = .{ .cnf = false },
        .expect = .{ .cnf = true },
        .cycles = 1,
    },
    .{
        .form = "SETC flags",
        .words = &.{0x561E},
        .init = .{ .amode = false },
        .expect = .{ .amode = true },
        .cycles = 1,
    },
    .{
        .form = "CLRC flags",
        .words = &.{0x561B},
        .init = .{ .xf = true },
        .expect = .{ .xf = false },
        .cycles = 1,
    },
    .{
        .form = "CLRC flags",
        .words = &.{0x5637},
        .init = .{ .cnf = true },
        .expect = .{ .cnf = false },
        .cycles = 1,
    },
    .{
        .form = "CLRC flags",
        .words = &.{0x5636},
        .init = .{ .objmode = true },
        .expect = .{ .objmode = false },
        .cycles = 5,
    },
    .{
        .form = "CLRC flags",
        .words = &.{0x563F},
        .init = .{ .m0m1map = true },
        .expect = .{ .m0m1map = false },
        .cycles = 5,
    },
    .{
        .form = "CLRC flags",
        .words = &.{0x565C},
        .init = .{ .ovc = 5 },
        .expect = .{ .ovc = 0 },
        .cycles = 1,
    },
    // Program flow: BAR taken (EQ) and not taken (NEQ) on AR1, AR2.
    .{
        .form = "BAR addr,ARn,ARn,COND",
        .words = &.{ 0x8F8A, 0x0010 },
        .init = .{ .xar = .{ null, 5, 5, null, null, null, null, null } },
        .expect = .{ .pc = 0x8010 },
        .cycles = 4,
    },
    .{
        .form = "BAR addr,ARn,ARn,COND",
        .words = &.{ 0x8FCA, 0x0010 },
        .init = .{ .xar = .{ null, 5, 5, null, null, null, null, null } },
        .expect = .{ .pc = 0x8002 },
        .cycles = 2,
    },
    // LC pushes the return address, low word first; LRET/LRETE pop it.
    .{
        .form = "LC addr",
        .words = &.{ 0x0080, 0x9000 },
        .init = .{ .sp = 0x400 },
        .expect = .{ .pc = 0x9000, .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x8002 }, .{ .addr = 0x401, .value = 0 } } },
        .cycles = 4,
    },
    .{
        .form = "LC loc",
        .words = &.{0x7604},
        .init = .{ .sp = 0x400, .xar = xars(7, 0x9000) },
        .expect = .{ .pc = 0x9000, .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x8001 }, .{ .addr = 0x401, .value = 0 } } },
        .cycles = 4,
    },
    .{
        .form = "LRET",
        .words = &.{0x7614},
        .init = .{ .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x9000 }, .{ .addr = 0x401, .value = 0 } } },
        .expect = .{ .pc = 0x9000, .sp = 0x400 },
        .cycles = 8,
    },
    .{
        .form = "LRETE",
        .words = &.{0x7610},
        .init = .{ .sp = 0x402, .intm = true, .mem = &.{ .{ .addr = 0x400, .value = 0x9000 }, .{ .addr = 0x401, .value = 0 } } },
        .expect = .{ .pc = 0x9000, .sp = 0x400, .intm = false },
        .cycles = 8,
    },
    // INTR EMUINT: vector 17, read from 0x22 with VMAP = 0.
    .{
        .form = "INTR EMU",
        .words = &.{0x761C},
        .init = .{ .vmap = false, .mem = &.{ .{ .addr = 0x22, .value = 0x9000 }, .{ .addr = 0x23, .value = 0 } } },
        .expect = .{ .pc = 0x9000, .intm = true },
        .cycles = 8,
    },
    // Emulation and bus-only instructions.
    .{
        .form = "ESTOP1",
        .words = &.{0x7624},
        .expect = .{ .pc = 0x8001 },
        .cycles = 1,
        .breakpoint = true,
    },
    .{
        .form = "IACK #imm",
        .words = &.{ 0x763F, 0x1234 },
        .expect = .{ .pc = 0x8002 },
        .cycles = 1,
    },
    // CPU core reset: registers to their reset state, PC to the entry point.
    .{
        .form = "RESET",
        .words = &.{0x761E},
        .init = .{ .acc = 5, .sp = 0x500 },
        .expect = .{ .acc = 0, .sp = 0x400, .pc = 0x8000 },
    },

    // C2xLP-era instructions. Program-memory operands: `*XAR7` at 0x180,
    // `*(pma)` / `*AL` at 0x3F0010. PM = 0 shifts P left by 1.
    .{
        .form = "MAC P,loc,addr",
        .words = &.{ 0x1400, prog },
        .init = .{ .dp = 4, .mem = &.{ .{ .addr = data, .value = 3 }, .{ .addr = prog, .value = 0xFFFE } }, .acc = 0x10, .p = 8, .pm = 0 },
        .expect = .{ .acc = 0x20, .xt = 0x0003_0000, .p = 0xFFFF_FFFA, .c = false, .n = false, .z = false },
        .cycles = 2,
    },
    .{
        .form = "MAC P,loc,loc",
        .words = &.{ 0x5607, 0x8700 },
        .init = .{ .dp = 4, .xar = xars(7, prog), .mem = &.{ .{ .addr = data, .value = 3 }, .{ .addr = prog, .value = 4 } }, .acc = 0x10, .p = 8, .pm = 0 },
        .expect = .{ .acc = 0x20, .p = 12, .xar = xars(7, prog + 1) },
        .cycles = 2,
    },
    // MAC P,*XAR7++,*XAR7++: the loc16 update has priority, XAR7 moves once.
    .{
        .form = "MAC P,loc,loc",
        .words = &.{ 0x5607, 0x8787 },
        .init = .{ .xar = xars(7, prog), .mem = &.{.{ .addr = prog, .value = 5 }}, .acc = 0, .p = 0, .pm = 1 },
        .expect = .{ .p = 25, .xt = 0x0005_0000, .xar = xars(7, prog + 1) },
        .cycles = 2,
    },
    // RPT #2 || MAC P,*XAR6++,*XAR7++: 3-tap FIR, 1 + (2 + 2) cycles.
    .{
        .form = "MAC P,loc,loc",
        .words = &.{ 0xF602, 0x5607, 0x8786 },
        .init = .{
            .xar = regs8(.{ .{ 6, data }, .{ 7, prog } }),
            .mem = &.{ .{ .addr = data, .value = 1 }, .{ .addr = data + 1, .value = 2 }, .{ .addr = data + 2, .value = 3 }, .{ .addr = prog, .value = 4 }, .{ .addr = prog + 1, .value = 5 }, .{ .addr = prog + 2, .value = 6 } },
            .acc = 0,
            .p = 0,
            .pm = 1,
        },
        .expect = .{ .acc = 4 + 10, .p = 18, .xar = regs8(.{ .{ 6, data + 3 }, .{ 7, prog + 3 } }), .pc = 0x8003 },
        .cycles = 5,
        .steps = 2,
    },
    // High words into ACC, low words into P, both shifted by PM (1: none).
    .{
        .form = "DMAC ACC:P,loc,loc",
        .words = &.{ 0x564B, 0x8700 },
        .init = .{ .dp = 4, .xar = xars(7, prog), .mem = data32(0x0003_0002) ++ words32(prog, &.{0xFFFF_0005}), .acc = 0x10, .p = 1, .pm = 1 },
        .expect = .{ .acc = 0xD, .p = 11, .xt = 0x0003_0002, .xar = xars(7, prog + 2), .c = true },
        .cycles = 2,
    },
    .{
        .form = "QMACL P,loc,loc",
        .words = &.{ 0x564F, 0xC700 },
        .init = .{ .dp = 4, .xar = xars(7, prog), .mem = data32(0x4000_0000) ++ words32(prog, &.{8}), .acc = 0x10, .p = 8, .pm = 0 },
        .expect = .{ .acc = 0x20, .p = 2, .xar = xars(7, prog) },
        .cycles = 2,
    },
    // ACC += P unsigned (carry counted in OVC), P = low product bits (PM = 1).
    .{
        .form = "IMACL P,loc,loc",
        .words = &.{ 0x564D, 0x8700 },
        .init = .{ .dp = 4, .xar = xars(7, prog), .mem = data32(0x0001_0000) ++ words32(prog, &.{3}), .acc = 0xFFFF_FFFF, .p = 1, .pm = 1, .ovc = 0 },
        .expect = .{ .acc = 0, .p = 0x0003_0000, .c = true, .z = true, .ovc = 1, .xar = xars(7, prog + 2) },
        .cycles = 2,
    },
    .{
        .form = "XMAC P,loc,*(PA)",
        .words = &.{ 0x8400, 0x0010 },
        .init = .{ .dp = 4, .mem = &.{ .{ .addr = data, .value = 3 }, .{ .addr = high_prog, .value = 0xFFFE } }, .acc = 0x10, .p = 8, .pm = 0 },
        .expect = .{ .acc = 0x20, .xt = 0x0003_0000, .p = 0xFFFF_FFFA },
        .cycles = 2,
    },
    // XMACD: also [loc16 + 1] = T.
    .{
        .form = "XMACD P,loc,*(PA)",
        .words = &.{ 0xA400, 0x0010 },
        .init = .{ .dp = 4, .mem = &.{ .{ .addr = data, .value = 3 }, .{ .addr = high_prog, .value = 0xFFFE } }, .acc = 0x10, .p = 8, .pm = 0 },
        .expect = .{ .acc = 0x20, .p = 0xFFFF_FFFA, .mem = &.{.{ .addr = data + 1, .value = 3 }} },
        .cycles = 2,
    },
    .{
        .form = "MOVA T,loc",
        .words = &.{0x1000},
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 5 }}, .acc = 0x10, .p = 8, .pm = 0, .xt = 0 },
        .expect = .{ .acc = 0x20, .xt = 0x0005_0000, .c = false, .n = false, .z = false },
        .cycles = 1,
    },
    .{
        .form = "MOVS T,loc",
        .words = &.{0x1100},
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 5 }}, .acc = 0x20, .p = 8, .pm = 0, .xt = 0 },
        .expect = .{ .acc = 0x10, .xt = 0x0005_0000, .c = true },
        .cycles = 1,
    },
    .{
        .form = "MPYS P,T,loc",
        .words = &.{0x1300},
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFE }}, .xt = 0x0003_0000, .acc = 0x20, .p = 8, .pm = 0 },
        .expect = .{ .acc = 0x10, .p = 0xFFFF_FFFA, .c = true },
        .cycles = 1,
    },
    .{
        .form = "MOVAD T,loc",
        .words = &.{0xA700},
        .init = .{ .dp = 4, .mem = &.{ .{ .addr = data, .value = 7 }, .{ .addr = data + 1, .value = 0 } }, .acc = 1, .p = 2, .pm = 1, .xt = 0 },
        .expect = .{ .acc = 3, .xt = 0x0007_0000, .mem = &.{.{ .addr = data + 1, .value = 7 }} },
        .cycles = 1,
    },
    .{
        .form = "MOVDL XT,loc",
        .words = &.{0xA600},
        .init = .{ .dp = 4, .mem = data32(0x1234_5678) },
        .expect = .{ .xt = 0x1234_5678, .mem = &.{ .{ .addr = data + 2, .value = 0x5678 }, .{ .addr = data + 3, .value = 0x1234 } } },
        .cycles = 1,
    },
    .{
        .form = "DMOV loc",
        .words = &.{0xA500},
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xBEEF }} },
        .expect = .{ .mem = &.{.{ .addr = data + 1, .value = 0xBEEF }} },
        .cycles = 1,
    },
    // DMOV @AL: register modes are illegal instructions (ITRAP, vector 19).
    .{
        .form = "DMOV loc",
        .words = &.{0xA5A9},
        .init = .{ .vmap = false, .mem = illegal_vector },
        .expect = .{ .pc = 0x9000, .intm = true },
        .cycles = 8,
    },
    .{
        .form = "ZALR ACC,loc",
        .words = &.{ 0x5613, 0x0000 },
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8001 }} },
        .expect = .{ .acc = 0x8001_8000, .n = true, .z = false },
        .cycles = 1,
    },
    // ACC - 0:[loc16] - ~C.
    .{
        .form = "SBBU ACC,loc",
        .words = &.{0x1D00},
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 3 }}, .acc = 0x10, .c = false },
        .expect = .{ .acc = 0xC, .c = true },
        .cycles = 1,
    },
    .{
        .form = "ADRK #imm",
        .words = &.{0xFC05},
        .init = .{ .arp = 2, .xar = xars(2, 0x100) },
        .expect = .{ .xar = xars(2, 0x105) },
        .cycles = 1,
    },
    .{
        .form = "SBRK #imm",
        .words = &.{0xFD05},
        .init = .{ .arp = 2, .xar = xars(2, 0x100) },
        .expect = .{ .xar = xars(2, 0xFB) },
        .cycles = 1,
    },
    .{
        .form = "XPREAD loc,*(PA)",
        .words = &.{ 0xAC00, 0x0010 },
        .init = .{ .dp = 4, .mem = &.{.{ .addr = high_prog, .value = 0x1234 }} },
        .expect = .{ .mem = &.{.{ .addr = data, .value = 0x1234 }} },
        .cycles = 2,
    },
    // RPT #1 || XPREAD *XAR4++,*(pma): the program address is post-incremented.
    .{
        .form = "XPREAD loc,*(PA)",
        .words = &.{ 0xF601, 0xAC84, 0x0010 },
        .init = .{ .xar = xars(4, data), .mem = &.{ .{ .addr = high_prog, .value = 0x1234 }, .{ .addr = high_prog + 1, .value = 0x5678 } } },
        .expect = .{ .xar = xars(4, data + 2), .mem = &.{ .{ .addr = data, .value = 0x1234 }, .{ .addr = data + 1, .value = 0x5678 } } },
        .cycles = 1 + 3,
        .steps = 2,
    },
    .{
        .form = "XPREAD loc,*AL",
        .words = &.{ 0x563C, 0x0000 },
        .init = .{ .dp = 4, .acc = 0x10, .mem = &.{.{ .addr = high_prog, .value = 0x1234 }} },
        .expect = .{ .mem = &.{.{ .addr = data, .value = 0x1234 }} },
        .cycles = 4,
    },
    // Program write to the boot ROM: the write is ignored.
    .{
        .form = "XPWRITE *AL,loc",
        .words = &.{ 0x563D, 0x0000 },
        .init = .{ .dp = 4, .acc = 0x10, .mem = &.{ .{ .addr = data, .value = 0x5555 }, .{ .addr = high_prog, .value = 0x1234 } } },
        .expect = .{ .pc = 0x8002, .mem = &.{.{ .addr = high_prog, .value = 0x1234 }} },
        .cycles = 4,
    },
    // No I/O space on the supported devices.
    .{ .form = "IN loc,*(PA)", .words = &.{ 0xB400, 0x0300 }, .failure = error.IoSpaceUnavailable },
    .{ .form = "OUT *(PA),loc", .words = &.{ 0xBC00, 0x0300 }, .failure = error.IoSpaceUnavailable },
    .{ .form = "UOUT *(PA),loc", .words = &.{ 0xB000, 0x0300 }, .failure = error.IoSpaceUnavailable },
    // LOOPZ/LOOPNZ: one test per execution, branching to itself while looping.
    .{
        .form = "LOOPZ loc,#imm",
        .words = &.{ 0x2C00, 0x0004 },
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFB }} },
        .expect = .{ .pc = 0x8000, .loop = true, .z = true, .n = false },
        .cycles = 5,
    },
    .{
        .form = "LOOPZ loc,#imm",
        .words = &.{ 0x2C00, 0x0004 },
        .init = .{ .dp = 4, .loop = true, .mem = &.{.{ .addr = data, .value = 0x0004 }} },
        .expect = .{ .pc = 0x8002, .loop = false, .z = false },
        .cycles = 5,
    },
    .{
        .form = "LOOPNZ loc,#imm",
        .words = &.{ 0x2E00, 0x8000 },
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8000 }} },
        .expect = .{ .pc = 0x8000, .loop = true, .n = true },
        .cycles = 5,
    },
    // C2xLP-compatible flow: targets in the high 64K of program space.
    .{
        .form = "XB *AL",
        .words = &.{0x5614},
        .init = .{ .acc = 0x1234 },
        .expect = .{ .pc = 0x3F_1234 },
        .cycles = 7,
    },
    .{
        .form = "XB addr,COND",
        .words = &.{ 0x56D1, 0x1234 },
        .init = .{ .z = true },
        .expect = .{ .pc = 0x3F_1234 },
        .cycles = 7,
    },
    .{
        .form = "XB addr,COND",
        .words = &.{ 0x56D1, 0x1234 },
        .init = .{ .z = false },
        .expect = .{ .pc = 0x8002 },
        .cycles = 4,
    },
    .{
        .form = "XB addr,loc,ARPn",
        .words = &.{ 0x3E73, 0x1234 },
        .expect = .{ .pc = 0x3F_1234, .arp = 3 },
        .cycles = 4,
    },
    .{
        .form = "XCALL *AL",
        .words = &.{0x5634},
        .init = .{ .acc = 0x1234 },
        .expect = .{ .pc = 0x3F_1234, .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0x8001 }} },
        .cycles = 7,
    },
    .{
        .form = "XCALL addr,COND",
        .words = &.{ 0x56EF, 0x1234 },
        .expect = .{ .pc = 0x3F_1234, .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0x8002 }} },
        .cycles = 7,
    },
    .{
        .form = "XCALL addr,loc,ARPn",
        .words = &.{ 0x3E6D, 0x1234 },
        .expect = .{ .pc = 0x3F_1234, .arp = 5, .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0x8002 }} },
        .cycles = 4,
    },
    .{
        .form = "XRETC COND",
        .words = &.{0x56FF},
        .init = .{ .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0x2000 }} },
        .expect = .{ .pc = 0x3F_2000, .sp = 0x400 },
        .cycles = 7,
    },
    .{
        .form = "XRETC COND",
        .words = &.{0x56F1},
        .init = .{ .z = false, .sp = 0x401 },
        .expect = .{ .pc = 0x8001, .sp = 0x401 },
        .cycles = 4,
    },
    // XBANZ pma,*--: AR[ARP] = 3 taken, then XAR[ARP] decremented.
    .{
        .form = "XBANZ addr,loc",
        .words = &.{ 0x560B, 0x1234 },
        .init = .{ .arp = 2, .xar = xars(2, 3) },
        .expect = .{ .pc = 0x3F_1234, .xar = xars(2, 2) },
        .cycles = 4,
    },
    .{
        .form = "XBANZ addr,loc",
        .words = &.{ 0x560B, 0x1234 },
        .init = .{ .arp = 2, .xar = xars(2, 0x0001_0000) },
        .expect = .{ .pc = 0x8002, .xar = xars(2, 0xFFFF) },
        .cycles = 2,
    },
    // XBANZ pma,*0++,ARP2: XAR1 += AR0, then ARP = 2.
    .{
        .form = "XBANZ addr,loc,ARPn",
        .words = &.{ 0x3E4A, 0x1234 },
        .init = .{ .arp = 1, .xar = regs8(.{ .{ 0, 0x10 }, .{ 1, 5 } }) },
        .expect = .{ .pc = 0x3F_1234, .arp = 2, .xar = xars(1, 0x15) },
        .cycles = 4,
    },
    // MACF32 R7H,R3H,@0x0,*XAR7++: R3H += R2H, R2H = [mem32] * Prog[XAR7++].
    .{
        .form = "MACF32 RnH,RnH,loc,loc",
        .words = &.{ 0xE250, 0x1F00 },
        .init = .{
            .dp = 4,
            .xar = xars(7, prog),
            .rh = regs8(.{ .{ 2, 0x4000_0000 }, .{ 3, 0x3F80_0000 } }),
            .mem = data32(0x4040_0000) ++ words32(prog, &.{0x4080_0000}),
        },
        .expect = .{ .rh = regs8(.{ .{ 2, 0x4140_0000 }, .{ 3, 0x4040_0000 } }), .xar = xars(7, prog + 2) },
    },
    // RPT #1 || MACF32 R7H,R3H,*XAR4++,*XAR7++: the second repetition uses R7H/R6H.
    .{
        .form = "MACF32 RnH,RnH,loc,loc",
        .words = &.{ 0xF601, 0xE250, 0x1F84 },
        .init = .{
            .xar = regs8(.{ .{ 4, data }, .{ 7, prog } }),
            .rh = regs8(.{ .{ 2, 0 }, .{ 3, 0 }, .{ 6, 0 }, .{ 7, 0 } }),
            .mem = words32(data, &.{ 0x4000_0000, 0x4040_0000 }) ++ words32(prog, &.{ 0x4080_0000, 0x40A0_0000 }),
        },
        .expect = .{
            .rh = regs8(.{ .{ 2, 0x4100_0000 }, .{ 3, 0 }, .{ 6, 0x4170_0000 }, .{ 7, 0 } }),
            .xar = regs8(.{ .{ 4, data + 4 }, .{ 7, prog + 4 } }),
        },
        .steps = 2,
    },
    // RPT #2 || MOV *XAR4++,*(0:16bit): block copy, the address post-incremented.
    .{
        .form = "MOV loc,loc",
        .words = &.{ 0xF602, 0xF584, prog },
        .init = .{ .xar = xars(4, data), .mem = &.{ .{ .addr = prog, .value = 1 }, .{ .addr = prog + 1, .value = 2 }, .{ .addr = prog + 2, .value = 3 } } },
        .expect = .{ .xar = xars(4, data + 3), .mem = &.{ .{ .addr = data, .value = 1 }, .{ .addr = data + 1, .value = 2 }, .{ .addr = data + 2, .value = 3 } } },
        .cycles = 1 + 4,
        .steps = 2,
    },

    // FPU32 forms beyond the compiler subset.
    // EINVF32 R1H,R2H: 1/3 truncated to 8 mantissa bits.
    .{
        .form = "EINVF32 RnH,RnH",
        .words = &.{ 0xE693, 0x0011 },
        .init = .{ .rh = regs8(.{.{ 2, flt(3.0) }}) },
        .expect = .{ .rh = regs8(.{.{ 1, 0x3EAA_8000 }}), .stf = 0 },
    },
    .{
        .form = "EINVF32 RnH,RnH",
        .words = &.{ 0xE693, 0x0011 },
        .init = .{ .rh = regs8(.{.{ 2, 0 }}) },
        .expect = .{ .rh = regs8(.{.{ 1, 0x7F80_0000 }}), .stf = lvf },
    },
    .{
        .form = "FRACF32 RnH,RnH",
        .words = &.{ 0xE6F1, 0x0011 },
        .init = .{ .rh = regs8(.{.{ 2, flt(-19.625) }}) },
        .expect = .{ .rh = regs8(.{.{ 1, flt(-0.625) }}) },
    },
    // MOVD32 R1H,@0x0: [@0x2] = [@0x0].
    .{
        .form = "MOVD32 RnH,loc",
        .words = &.{ 0xE223, 0x0100 },
        .init = .{ .dp = 4, .mem = data32(0xC110_0000) },
        .expect = .{ .rh = regs8(.{.{ 1, 0xC110_0000 }}), .stf = nf | ni, .mem = words32(data + 2, &.{0xC110_0000}) },
    },
    // MOVDD32 R1H,@0x0: [@0x4] = [@0x0].
    .{
        .form = "MOVDD32 RnH,loc",
        .words = &.{ 0xE243, 0x0100 },
        .init = .{ .dp = 4, .stf = nf, .mem = data32(0) },
        .expect = .{ .rh = regs8(.{.{ 1, 0 }}), .stf = zf | zi, .mem = words32(data + 4, &.{0}) },
    },
    .{
        .form = "SAVE",
        .words = &.{ 0xE640, 0x0000 },
        .init = .{ .stf = rndf32 | nf },
        .expect = .{ .stf = shdws | rndf32 | nf },
    },
    // SAVE RNDF32=1, ZEROA, RESTORE: the registers and STF as before SAVE
    // changed RNDF32, SHDWS cleared.
    .{
        .form = "SAVE flags",
        .words = &.{ 0xE650, 0x0200, 0xE563, 0xE562 },
        .init = .{ .stf = nf, .rh = regs8(.{ .{ 1, flt(1.5) }, .{ 7, flt(-2.0) } }) },
        .expect = .{ .stf = nf, .rh = regs8(.{ .{ 1, flt(1.5) }, .{ 7, flt(-2.0) } }) },
        .steps = 3,
    },
    .{
        .form = "SAVE flags",
        .words = &.{ 0xE650, 0x0200 },
        .init = .{ .stf = nf },
        .expect = .{ .stf = shdws | rndf32 | nf },
    },
    .{
        .form = "RESTORE",
        .words = &.{ 0xE640, 0x0000, 0xE563, 0xE562 },
        .init = .{ .stf = zf, .rh = regs8(.{.{ 3, flt(3.0) }}) },
        .expect = .{ .stf = zf, .rh = regs8(.{.{ 3, flt(3.0) }}) },
        .steps = 3,
    },
    // Reserved condition: never true.
    .{
        .form = "TESTTF",
        .words = &.{0xE586},
        .init = .{ .stf = tf },
        .expect = .{ .stf = 0 },
    },
    .{
        .form = "TESTTF COND",
        .words = &.{0xE581},
        .init = .{ .stf = zf },
        .expect = .{ .stf = zf | tf },
    },
    .{
        .form = "ZEROA",
        .words = &.{0xE563},
        .init = .{ .r64 = regs64(.{ .{ 0, dbl(1.0) }, .{ 7, dbl(-1.0) } }) },
        .expect = .{ .r64 = regs64(.{ .{ 0, 0 }, .{ 7, 0 } }) },
    },

    // FPU64.
    .{
        .form = "ZERO Rn",
        .words = &.{0xE599},
        .init = .{ .r64 = regs64(.{.{ 1, dbl(1.5) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, 0 }}) },
    },
    .{
        .form = "MOV32 RnH,RnL",
        .words = &.{ 0xE6F4, 0x0011 },
        .init = .{ .rl = regs8(.{.{ 2, 0x1234_5678 }}) },
        .expect = .{ .rh = regs8(.{.{ 1, 0x1234_5678 }}) },
    },
    .{
        .form = "MOV32 RnL,RnH",
        .words = &.{ 0xE6F5, 0x0011 },
        .init = .{ .rh = regs8(.{.{ 2, 0x1234_5678 }}) },
        .expect = .{ .rl = regs8(.{.{ 1, 0x1234_5678 }}) },
    },
    .{
        .form = "MOVIX RnL,#imm",
        .words = &.{ 0xE900, 0x91A1 },
        .init = .{ .rl = regs8(.{.{ 1, 0x0000_5678 }}) },
        .expect = .{ .rl = regs8(.{.{ 1, 0x1234_5678 }}) },
    },
    .{
        .form = "MOVXI RnL,#imm",
        .words = &.{ 0xE90C, 0xD5E1 },
        .init = .{ .rl = regs8(.{.{ 1, 0x1234_0000 }}) },
        .expect = .{ .rl = regs8(.{.{ 1, 0x1234_9ABC }}) },
    },
    // MOV32 R1L,@0x0,UNCF: NF / ZF from R1, ZI cleared by a non-zero R1L.
    .{
        .form = "MOV32 RnL,loc,COND",
        .words = &.{ 0xE29F, 0x0100 },
        .init = .{ .dp = 4, .stf = zi | nf, .rh = regs8(.{.{ 1, 0 }}), .mem = data32(0x1234) },
        .expect = .{ .rl = regs8(.{.{ 1, 0x1234 }}), .stf = zf },
    },
    // MOVDD32 R1L,@0x0: [@0x4] = [@0x0].
    .{
        .form = "MOVDD32 RnL,loc",
        .words = &.{ 0xE242, 0x0100 },
        .init = .{ .dp = 4, .stf = zi, .rh = regs8(.{.{ 1, flt(-2.0) }}), .mem = data32(0x1234_5678) },
        .expect = .{ .rl = regs8(.{.{ 1, 0x1234_5678 }}), .stf = nf, .mem = words32(data + 4, &.{0x1234_5678}) },
    },
    .{
        .form = "MOV64 Rn,Rn,COND",
        .words = &.{ 0xE6DF, 0x0011 },
        .init = .{ .stf = zi, .r64 = regs64(.{.{ 2, dbl(-2.0) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(-2.0) }}), .stf = nf | ni },
    },
    // Reserved condition: no move.
    .{
        .form = "MOV64 Rn,Rn,loc",
        .words = &.{ 0xE6D6, 0x0011 },
        .init = .{ .r64 = regs64(.{ .{ 1, dbl(1.0) }, .{ 2, dbl(2.0) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(1.0) }}) },
    },
    .{
        .form = "NEGF64 Rn,Rn,COND",
        .words = &.{ 0xE6BF, 0x0011 },
        .init = .{ .r64 = regs64(.{.{ 2, dbl(2.5) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(-2.5) }}), .stf = nf },
    },
    // Reserved condition: R1 = R2.
    .{
        .form = "NEGF64 Rn,Rn,loc",
        .words = &.{ 0xE6B6, 0x0011 },
        .init = .{ .r64 = regs64(.{.{ 2, dbl(2.5) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(2.5) }}), .stf = 0 },
    },
    .{
        .form = "SWAPF Rn,Rn,COND",
        .words = &.{ 0xE6E2, 0x0011 },
        .init = .{ .r64 = regs64(.{ .{ 1, dbl(1.0) }, .{ 2, dbl(2.0) } }) },
        .expect = .{ .r64 = regs64(.{ .{ 1, dbl(2.0) }, .{ 2, dbl(1.0) } }) },
    },
    .{
        .form = "SWAPF Rn,Rn,loc",
        .words = &.{ 0xE6E6, 0x0011 },
        .init = .{ .r64 = regs64(.{ .{ 1, dbl(1.0) }, .{ 2, dbl(2.0) } }) },
        .expect = .{ .r64 = regs64(.{ .{ 1, dbl(1.0) }, .{ 2, dbl(2.0) } }) },
    },
    .{
        .form = "ABSF64 Rn,Rn",
        .words = &.{ 0xE699, 0x0011 },
        .init = .{ .stf = nf, .r64 = regs64(.{.{ 2, dbl(-3.0) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(3.0) }}), .stf = 0 },
    },
    .{
        .form = "CMPF64 Rn,Rn",
        .words = &.{ 0xE698, 0x0011 },
        .init = .{ .r64 = regs64(.{ .{ 1, dbl(1.0) }, .{ 2, dbl(2.0) } }) },
        .expect = .{ .stf = nf },
    },
    .{
        .form = "CMPF64 Rn,#imm",
        .words = &.{ 0xE912, 0x0001 },
        .init = .{ .r64 = regs64(.{.{ 1, dbl(2.0) }}) },
        .expect = .{ .stf = zf },
    },
    // CMPF64 R1,#0.0: -0 compares equal.
    .{
        .form = "CMPF64 Rn,#imm",
        .words = &.{0xE5B1},
        .init = .{ .r64 = regs64(.{.{ 1, dbl(-0.0) }}) },
        .expect = .{ .stf = zf },
    },
    .{
        .form = "MAXF64 Rn,Rn",
        .words = &.{ 0xE69A, 0x0011 },
        .init = .{ .r64 = regs64(.{ .{ 1, dbl(1.0) }, .{ 2, dbl(2.0) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(2.0) }}), .stf = nf },
    },
    .{
        .form = "MINF64 Rn,Rn",
        .words = &.{ 0xE69B, 0x0011 },
        .init = .{ .r64 = regs64(.{ .{ 1, dbl(1.0) }, .{ 2, dbl(2.0) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(1.0) }}), .stf = nf },
    },
    .{
        .form = "MAXF64 Rn,#imm",
        .words = &.{ 0xE922, 0x0001 },
        .init = .{ .r64 = regs64(.{.{ 1, dbl(1.0) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(2.0) }}), .stf = nf },
    },
    .{
        .form = "MINF64 Rn,#imm",
        .words = &.{ 0xE932, 0x0001 },
        .init = .{ .r64 = regs64(.{.{ 1, dbl(3.0) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(2.0) }}), .stf = 0 },
    },
    // MAXF64 R1,R2 || MOV64 R3,R4: the move only when R1 takes R2.
    .{
        .form = "MAXF64 Rn,Rn || MOV64 Rn,Rn",
        .words = &.{ 0xE69E, 0x08D1 },
        .init = .{ .r64 = regs64(.{ .{ 1, dbl(1.0) }, .{ 2, dbl(2.0) }, .{ 3, 0 }, .{ 4, dbl(5.0) } }) },
        .expect = .{ .r64 = regs64(.{ .{ 1, dbl(2.0) }, .{ 3, dbl(5.0) } }) },
    },
    .{
        .form = "MINF64 Rn,Rn || MOV64 Rn,Rn",
        .words = &.{ 0xE69F, 0x08D1 },
        .init = .{ .r64 = regs64(.{ .{ 1, dbl(1.0) }, .{ 2, dbl(2.0) }, .{ 3, 0 }, .{ 4, dbl(5.0) } }) },
        .expect = .{ .r64 = regs64(.{ .{ 1, dbl(1.0) }, .{ 3, 0 } }) },
    },
    .{
        .form = "MPYF64 Rn,Rn,Rn",
        .words = &.{ 0xE780, 0x00D1 },
        .init = .{ .stf = rndf64, .r64 = regs64(.{ .{ 2, dbl(1.5) }, .{ 3, dbl(-4.0) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(-6.0) }}), .stf = rndf64 },
    },
    // Overflow: infinity, LVF.
    .{
        .form = "MPYF64 Rn,Rn,Rn",
        .words = &.{ 0xE780, 0x00D1 },
        .init = .{ .stf = rndf64, .r64 = regs64(.{ .{ 2, dbl(1e300) }, .{ 3, dbl(-1e300) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, 0xFFF0_0000_0000_0000 }}), .stf = rndf64 | lvf },
    },
    // Underflow: +0, LUF.
    .{
        .form = "MPYF64 Rn,Rn,Rn",
        .words = &.{ 0xE780, 0x00D1 },
        .init = .{ .stf = rndf64, .r64 = regs64(.{ .{ 2, dbl(1e-300) }, .{ 3, dbl(-1e-300) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, 0 }}), .stf = rndf64 | luf },
    },
    .{
        .form = "ADDF64 Rn,Rn,Rn",
        .words = &.{ 0xE790, 0x00D1 },
        .init = .{ .stf = rndf64, .r64 = regs64(.{ .{ 2, dbl(0.1) }, .{ 3, dbl(0.2) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(@as(f64, 0.1) + @as(f64, 0.2)) }}) },
    },
    // RNDF64 = 0: rounded toward zero, one below the nearest value here.
    .{
        .form = "ADDF64 Rn,Rn,Rn",
        .words = &.{ 0xE790, 0x00D1 },
        .init = .{ .stf = 0, .r64 = regs64(.{ .{ 2, dbl(0.1) }, .{ 3, dbl(0.2) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(@as(f64, 0.1) + @as(f64, 0.2)) - 1 }}) },
    },
    .{
        .form = "SUBF64 Rn,Rn,Rn",
        .words = &.{ 0xE7A0, 0x00D1 },
        .init = .{ .stf = rndf64, .r64 = regs64(.{ .{ 2, dbl(1.0) }, .{ 3, dbl(0.25) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(0.75) }}) },
    },
    // MPYF64 R1,#0.5,R2: the immediate is the upper half of a double.
    .{
        .form = "MPYF64 Rn,#imm,Rn",
        .words = &.{ 0xE94F, 0xF811 },
        .init = .{ .stf = rndf64, .r64 = regs64(.{.{ 2, dbl(2.0) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(1.0) }}) },
    },
    .{
        .form = "ADDF64 Rn,#imm,Rn",
        .words = &.{ 0xE98F, 0xF811 },
        .init = .{ .stf = rndf64, .r64 = regs64(.{.{ 2, dbl(2.0) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(2.5) }}) },
    },
    // SUBF64 R1,#0.5,R2: 0.5 - R2.
    .{
        .form = "SUBF64 Rn,#imm,Rn",
        .words = &.{ 0xE9CF, 0xF811 },
        .init = .{ .stf = rndf64, .r64 = regs64(.{.{ 2, dbl(2.0) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(-1.5) }}) },
    },
    // MPYF64 R1,R2,R3 || ADDF64 R4,R5,R6.
    .{
        .form = "MPYF64 Rn,Rn,Rn || ADDF64 Rn,Rn,Rn",
        .words = &.{ 0xE7C3, 0x58D1 },
        .init = .{ .stf = rndf64, .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) }, .{ 5, dbl(1.5) }, .{ 6, dbl(0.25) } }) },
        .expect = .{ .r64 = regs64(.{ .{ 1, dbl(6.0) }, .{ 4, dbl(1.75) } }) },
    },
    .{
        .form = "MPYF64 Rn,Rn,Rn || SUBF64 Rn,Rn,Rn",
        .words = &.{ 0xE7D3, 0x58D1 },
        .init = .{ .stf = rndf64, .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) }, .{ 5, dbl(1.5) }, .{ 6, dbl(0.25) } }) },
        .expect = .{ .r64 = regs64(.{ .{ 1, dbl(6.0) }, .{ 4, dbl(1.25) } }) },
    },
    // MPYF64 R1,R2,R3 || MOV32 R4H,@0x0.
    .{
        .form = "MPYF64 Rn,Rn,Rn || MOV32 RnH,loc",
        .words = &.{ 0xE346, 0x8C00 },
        .init = .{ .dp = 4, .stf = rndf64, .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) } }), .mem = data32(0xC000_0000) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(6.0) }}), .rh = regs8(.{.{ 4, 0xC000_0000 }}), .stf = rndf64 | nf | ni },
    },
    .{
        .form = "MPYF64 Rn,Rn,Rn || MOV32 RnL,loc",
        .words = &.{ 0xE386, 0x8C00 },
        .init = .{ .dp = 4, .stf = rndf64 | zi, .rh = regs8(.{.{ 4, 0 }}), .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) } }), .mem = data32(0x1234) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(6.0) }}), .rl = regs8(.{.{ 4, 0x1234 }}), .stf = rndf64 | zf },
    },
    .{
        .form = "MPYF64 Rn,Rn,Rn || MOV32 loc,RnH",
        .words = &.{ 0xE046, 0x8C00 },
        .init = .{ .dp = 4, .stf = rndf64, .rh = regs8(.{.{ 4, 0x1234_5678 }}), .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(6.0) }}), .mem = data32(0x1234_5678) },
    },
    .{
        .form = "MPYF64 Rn,Rn,Rn || MOV32 loc,RnL",
        .words = &.{ 0xE086, 0x8C00 },
        .init = .{ .dp = 4, .stf = rndf64, .rl = regs8(.{.{ 4, 0x9ABC_DEF0 }}), .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(6.0) }}), .mem = data32(0x9ABC_DEF0) },
    },
    // ADDF64 R1,R2,R3 || MOV32 R4H,@0x0.
    .{
        .form = "ADDF64 Rn,Rn,Rn || MOV32 RnH,loc",
        .words = &.{ 0xE356, 0x8C00 },
        .init = .{ .dp = 4, .stf = rndf64, .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) } }), .mem = data32(0xC000_0000) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(5.0) }}), .rh = regs8(.{.{ 4, 0xC000_0000 }}), .stf = rndf64 | nf | ni },
    },
    .{
        .form = "ADDF64 Rn,Rn,Rn || MOV32 RnL,loc",
        .words = &.{ 0xE396, 0x8C00 },
        .init = .{ .dp = 4, .stf = rndf64 | zi, .rh = regs8(.{.{ 4, 0 }}), .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) } }), .mem = data32(0x1234) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(5.0) }}), .rl = regs8(.{.{ 4, 0x1234 }}), .stf = rndf64 | zf },
    },
    .{
        .form = "ADDF64 Rn,Rn,Rn || MOV32 loc,RnH",
        .words = &.{ 0xE056, 0x8C00 },
        .init = .{ .dp = 4, .stf = rndf64, .rh = regs8(.{.{ 4, 0x1234_5678 }}), .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(5.0) }}), .mem = data32(0x1234_5678) },
    },
    .{
        .form = "ADDF64 Rn,Rn,Rn || MOV32 loc,RnL",
        .words = &.{ 0xE096, 0x8C00 },
        .init = .{ .dp = 4, .stf = rndf64, .rl = regs8(.{.{ 4, 0x9ABC_DEF0 }}), .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(5.0) }}), .mem = data32(0x9ABC_DEF0) },
    },
    // SUBF64 R1,R2,R3 || MOV32 R4H,@0x0.
    .{
        .form = "SUBF64 Rn,Rn,Rn || MOV32 RnH,loc",
        .words = &.{ 0xE366, 0x8C00 },
        .init = .{ .dp = 4, .stf = rndf64, .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) } }), .mem = data32(0xC000_0000) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(-1.0) }}), .rh = regs8(.{.{ 4, 0xC000_0000 }}), .stf = rndf64 | nf | ni },
    },
    .{
        .form = "SUBF64 Rn,Rn,Rn || MOV32 RnL,loc",
        .words = &.{ 0xE3A6, 0x8C00 },
        .init = .{ .dp = 4, .stf = rndf64 | zi, .rh = regs8(.{.{ 4, 0 }}), .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) } }), .mem = data32(0x1234) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(-1.0) }}), .rl = regs8(.{.{ 4, 0x1234 }}), .stf = rndf64 | zf },
    },
    .{
        .form = "SUBF64 Rn,Rn,Rn || MOV32 loc,RnH",
        .words = &.{ 0xE066, 0x8C00 },
        .init = .{ .dp = 4, .stf = rndf64, .rh = regs8(.{.{ 4, 0x1234_5678 }}), .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(-1.0) }}), .mem = data32(0x1234_5678) },
    },
    .{
        .form = "SUBF64 Rn,Rn,Rn || MOV32 loc,RnL",
        .words = &.{ 0xE0A6, 0x8C00 },
        .init = .{ .dp = 4, .stf = rndf64, .rl = regs8(.{.{ 4, 0x9ABC_DEF0 }}), .r64 = regs64(.{ .{ 2, dbl(2.0) }, .{ 3, dbl(3.0) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(-1.0) }}), .mem = data32(0x9ABC_DEF0) },
    },
    // MACF64 R3,R2,R0,R1,R5 || MOV32 R4H,@0x0.
    .{
        .form = "MACF64 Rn,Rn,Rn,Rn,Rn || MOV32 RnH,loc",
        .words = &.{ 0xE37A, 0x4400 },
        .init = .{ .dp = 4, .stf = rndf64, .r64 = regs64(.{ .{ 3, dbl(1.0) }, .{ 2, dbl(0.5) }, .{ 1, dbl(1.5) }, .{ 5, dbl(0.25) }, .{ 4, 0 } }), .mem = data32(0xC000_0000) },
        .expect = .{ .r64 = regs64(.{ .{ 3, dbl(1.5) }, .{ 0, dbl(0.375) } }), .rh = regs8(.{.{ 4, 0xC000_0000 }}) },
    },
    // MACF64 R3,R2,R0,R1,R5 || MOV32 R4L,@0x0.
    .{
        .form = "MACF64 Rn,Rn,Rn,Rn,Rn || MOV32 RnL,loc",
        .words = &.{ 0xE3BA, 0x4400 },
        .init = .{ .dp = 4, .stf = rndf64, .r64 = regs64(.{ .{ 3, dbl(1.0) }, .{ 2, dbl(0.5) }, .{ 1, dbl(1.5) }, .{ 5, dbl(0.25) }, .{ 4, 0 } }), .mem = data32(0xC000_0000) },
        .expect = .{ .r64 = regs64(.{ .{ 3, dbl(1.5) }, .{ 0, dbl(0.375) } }), .rl = regs8(.{.{ 4, 0xC000_0000 }}) },
    },
    // MACF64 R7,R6,R0,R1,R5 || MOV32 R4H,@0x0.
    .{
        .form = "MACF64 Rn,Rn,Rn,Rn,Rn || MOV32 RnH,loc",
        .words = &.{ 0xE3DA, 0x4400 },
        .init = .{ .dp = 4, .stf = rndf64, .r64 = regs64(.{ .{ 7, dbl(1.0) }, .{ 6, dbl(0.5) }, .{ 1, dbl(1.5) }, .{ 5, dbl(0.25) }, .{ 4, 0 } }), .mem = data32(0xC000_0000) },
        .expect = .{ .r64 = regs64(.{ .{ 7, dbl(1.5) }, .{ 0, dbl(0.375) } }), .rh = regs8(.{.{ 4, 0xC000_0000 }}) },
    },
    // MACF64 R7,R6,R0,R1,R5 || MOV32 R4L,@0x0.
    .{
        .form = "MACF64 Rn,Rn,Rn,Rn,Rn || MOV32 RnL,loc",
        .words = &.{ 0xE3EA, 0x4400 },
        .init = .{ .dp = 4, .stf = rndf64, .r64 = regs64(.{ .{ 7, dbl(1.0) }, .{ 6, dbl(0.5) }, .{ 1, dbl(1.5) }, .{ 5, dbl(0.25) }, .{ 4, 0 } }), .mem = data32(0xC000_0000) },
        .expect = .{ .r64 = regs64(.{ .{ 7, dbl(1.5) }, .{ 0, dbl(0.375) } }), .rl = regs8(.{.{ 4, 0xC000_0000 }}) },
    },
    // Division: 1/3 to nearest.
    .{
        .form = "PREDIVF64 RnH,Rn,Rn,Rn",
        .words = &division,
        .init = .{ .stf = rndf64, .r64 = regs64(.{ .{ 2, dbl(1.0) }, .{ 3, dbl(3.0) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(@as(f64, 1.0) / @as(f64, 3.0)) }}), .stf = rndf64 },
        .steps = division.len,
    },
    // -1/10 toward zero (RNDF64 = 0): one below the nearest value in magnitude.
    .{
        .form = "SUBC3F64 Rn,Rn,Rn",
        .words = &division,
        .init = .{ .stf = 0, .r64 = regs64(.{ .{ 2, dbl(-1.0) }, .{ 3, dbl(10.0) } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(-0.1) - 1 }}), .stf = 0 },
        .steps = division.len,
    },
    // x/0: infinity, LVF.
    .{
        .form = "POSTDIVF64 Rn,RnH",
        .words = &division,
        .init = .{ .stf = rndf64, .r64 = regs64(.{ .{ 2, dbl(-1.0) }, .{ 3, 0 } }) },
        .expect = .{ .r64 = regs64(.{.{ 1, 0xFFF0_0000_0000_0000 }}), .stf = rndf64 | lvf },
        .steps = division.len,
    },
    .{
        .form = "F32TOF64 Rn,RnH",
        .words = &.{ 0xE691, 0x0011 },
        .init = .{ .rh = regs8(.{.{ 2, flt(-1.5) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(-1.5) }}), .stf = nf },
    },
    .{
        .form = "F32TOF64 Rn,loc",
        .words = &.{ 0xE28C, 0x0100 },
        .init = .{ .dp = 4, .mem = data32(flt(1.5)) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(1.5) }}), .stf = 0 },
    },
    // F32DTOF64 R1,@0x0: [@0x2] = [@0x0].
    .{
        .form = "F32DTOF64 Rn,loc",
        .words = &.{ 0xE221, 0x0100 },
        .init = .{ .dp = 4, .mem = data32(0) },
        .expect = .{ .r64 = regs64(.{.{ 1, 0 }}), .stf = zf, .mem = words32(data + 2, &.{0}) },
    },
    .{
        .form = "F64TOF32 RnH,Rn",
        .words = &.{ 0xE690, 0x0011 },
        .init = .{ .stf = rndf32, .r64 = regs64(.{.{ 2, dbl(0.1) }}) },
        .expect = .{ .rh = regs8(.{.{ 1, flt(0.1) }}), .stf = rndf32 },
    },
    // Out of the float range: infinity, no flag.
    .{
        .form = "F64TOF32 RnH,Rn",
        .words = &.{ 0xE690, 0x0011 },
        .init = .{ .stf = rndf32, .r64 = regs64(.{.{ 2, dbl(1e300) }}) },
        .expect = .{ .rh = regs8(.{.{ 1, 0x7F80_0000 }}), .stf = rndf32 },
    },
    .{
        .form = "F64TOI32 RnH,Rn",
        .words = &.{ 0xE684, 0x0011 },
        .init = .{ .r64 = regs64(.{.{ 2, dbl(-7.9) }}) },
        .expect = .{ .rh = regs8(.{.{ 1, 0xFFFF_FFF9 }}) },
    },
    .{
        .form = "F64TOUI32 RnH,Rn",
        .words = &.{ 0xE686, 0x0011 },
        .init = .{ .r64 = regs64(.{.{ 2, dbl(5e9) }}) },
        .expect = .{ .rh = regs8(.{.{ 1, 0xFFFF_FFFF }}) },
    },
    .{
        .form = "F64TOI64 Rn,Rn",
        .words = &.{ 0xE684, 0x8011 },
        .init = .{ .r64 = regs64(.{.{ 2, dbl(-1e10) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, @as(u64, @bitCast(@as(i64, -10_000_000_000))) }}) },
    },
    .{
        .form = "F64TOUI64 Rn,Rn",
        .words = &.{ 0xE686, 0x8011 },
        .init = .{ .r64 = regs64(.{.{ 2, dbl(1.8e19) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, 18_000_000_000_000_000_000 }}) },
    },
    .{
        .form = "I32TOF64 Rn,RnH",
        .words = &.{ 0xE685, 0x0011 },
        .init = .{ .rh = regs8(.{.{ 2, 0xFFFF_FFFB }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(-5.0) }}) },
    },
    .{
        .form = "I32TOF64 Rn,loc",
        .words = &.{ 0xE289, 0x0100 },
        .init = .{ .dp = 4, .mem = data32(0xFFFF_FFF9) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(-7.0) }}) },
    },
    .{
        .form = "UI32TOF64 Rn,RnH",
        .words = &.{ 0xE687, 0x0011 },
        .init = .{ .rh = regs8(.{.{ 2, 0xFFFF_FFFF }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(4294967295.0) }}) },
    },
    .{
        .form = "UI32TOF64 Rn,loc",
        .words = &.{ 0xE285, 0x0100 },
        .init = .{ .dp = 4, .mem = data32(0xFFFF_FFF9) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(4294967289.0) }}) },
    },
    // 2^63 - 1 to nearest: 2^63.
    .{
        .form = "I64TOF64 Rn,Rn",
        .words = &.{ 0xE685, 0x8011 },
        .init = .{ .stf = rndf64, .r64 = regs64(.{.{ 2, 0x7FFF_FFFF_FFFF_FFFF }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(0x1p63) }}) },
    },
    // Toward zero (RNDF64 = 0): the double below 2^63.
    .{
        .form = "I64TOF64 Rn,Rn",
        .words = &.{ 0xE685, 0x8011 },
        .init = .{ .stf = 0, .r64 = regs64(.{.{ 2, 0x7FFF_FFFF_FFFF_FFFF }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(0x1p63) - 1 }}) },
    },
    .{
        .form = "UI64TOF64 Rn,Rn",
        .words = &.{ 0xE687, 0x8011 },
        .init = .{ .stf = rndf64, .r64 = regs64(.{.{ 2, 0xFFFF_FFFF_FFFF_FFFF }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(0x1p64) }}) },
    },
    .{
        .form = "FRACF64 Rn,Rn",
        .words = &.{ 0xE6F1, 0x8011 },
        .init = .{ .r64 = regs64(.{.{ 2, dbl(-19.625) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(-0.625) }}) },
    },
    // 1/3 truncated to 8 mantissa bits.
    .{
        .form = "EINVF64 Rn,Rn",
        .words = &.{ 0xE693, 0x8011 },
        .init = .{ .r64 = regs64(.{.{ 2, dbl(3.0) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, 0x3FD5_5000_0000_0000 }}), .stf = 0 },
    },
    .{
        .form = "EISQRTF64 Rn,Rn",
        .words = &.{ 0xE692, 0x8011 },
        .init = .{ .r64 = regs64(.{.{ 2, dbl(4.0) }}) },
        .expect = .{ .r64 = regs64(.{.{ 1, dbl(0.5) }}), .stf = 0 },
    },
    // TMU type 1.
    .{
        .form = "IEXP2F32 RnH,RnH",
        .words = &.{ 0xE273, 0x0011 },
        .init = .{ .stf = 0, .rh = regs8(.{.{ 2, flt(-3.0) }}) },
        .expect = .{ .rh = regs8(.{.{ 1, flt(0.125) }}), .stf = 0 },
    },
    // Below the smallest normal float: +0, LUF.
    .{
        .form = "IEXP2F32 RnH,RnH",
        .words = &.{ 0xE273, 0x0011 },
        .init = .{ .stf = 0, .rh = regs8(.{.{ 2, flt(200.0) }}) },
        .expect = .{ .rh = regs8(.{.{ 1, 0 }}), .stf = luf },
    },
    .{
        .form = "LOG2F32 RnH,RnH",
        .words = &.{ 0xE272, 0x0011 },
        .init = .{ .stf = 0, .rh = regs8(.{.{ 2, flt(-8.0) }}) },
        .expect = .{ .rh = regs8(.{.{ 1, flt(3.0) }}), .stf = 0 },
    },
    // log2(0): -inf, LVF.
    .{
        .form = "LOG2F32 RnH,RnH",
        .words = &.{ 0xE272, 0x0011 },
        .init = .{ .stf = 0, .rh = regs8(.{.{ 2, 0 }}) },
        .expect = .{ .rh = regs8(.{.{ 1, 0xFF80_0000 }}), .stf = lvf },
    },

    // Fast integer division.
    .{
        .form = "ABSI32DIV32 RnH,RnH,RnH",
        .words = &.{0xE568},
        .init = .{ .stf = 0, .rh = regs8(.{ .{ 1, i32bits(-7) }, .{ 2, 0x1234 }, .{ 3, 2 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, 7 }, .{ 2, 0 }, .{ 3, 2 } }), .stf = ni | tf },
    },
    // Unsigned denominator: left as is, TF = NI.
    .{
        .form = "ABSI32DIV32U RnH,RnH",
        .words = &.{0xE569},
        .init = .{ .stf = 0, .rh = regs8(.{ .{ 1, i32bits(-7) }, .{ 2, 0x1234 }, .{ 3, 0xFFFF_FFFE } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, 7 }, .{ 2, 0 }, .{ 3, 0xFFFF_FFFE } }), .stf = ni | tf },
    },
    .{
        .form = "ABSI64DIV32 RnH,RnH:RnH,RnH",
        .words = &.{0xE5A8},
        .init = .{ .stf = 0, .rh = regs8(.{ .{ 1, hi64(-10) }, .{ 0, lo64(-10) }, .{ 2, 0x1234 }, .{ 3, i32bits(-3) } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, 0 }, .{ 0, 10 }, .{ 2, 0 }, .{ 3, 3 } }), .stf = ni },
    },
    .{
        .form = "ABSI64DIV32U RnH,RnH:RnH",
        .words = &.{0xE5A9},
        .init = .{ .stf = 0, .rh = regs8(.{ .{ 1, 0 }, .{ 0, 10 }, .{ 2, 0x1234 }, .{ 3, 0x8000_0000 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, 0 }, .{ 0, 10 }, .{ 2, 0 }, .{ 3, 0x8000_0000 } }), .stf = 0 },
    },
    .{
        .form = "ABSI64DIV64 RnH:RnH,RnH:RnH,RnH:RnH",
        .words = &.{0xE5B8},
        .init = .{
            .stf = 0,
            .rh = regs8(.{ .{ 1, 0 }, .{ 0, 7 }, .{ 3, hi64(-2) }, .{ 5, lo64(-2) }, .{ 2, 1 }, .{ 4, 1 } }),
        },
        .expect = .{ .rh = regs8(.{ .{ 1, 0 }, .{ 0, 7 }, .{ 3, 0 }, .{ 5, 2 }, .{ 2, 0 }, .{ 4, 0 } }), .stf = tf },
    },
    .{
        .form = "ABSI64DIV64U RnH:RnH,RnH:RnH",
        .words = &.{0xE5B9},
        .init = .{
            .stf = 0,
            .rh = regs8(.{ .{ 1, hi64(-1) }, .{ 0, lo64(-1) }, .{ 3, hi64(-2) }, .{ 5, lo64(-2) }, .{ 2, 1 }, .{ 4, 1 } }),
        },
        .expect = .{
            .rh = regs8(.{ .{ 1, 0 }, .{ 0, 1 }, .{ 3, hi64(-2) }, .{ 5, lo64(-2) }, .{ 2, 0 }, .{ 4, 0 } }),
            .stf = ni | tf,
        },
    },
    // Numerator bits 1111: quotient bits 0101 (by 3), remainder 0 (ZI).
    .{
        .form = "SUBC4UI32 RnH,RnH,RnH",
        .words = &.{0xE564},
        .init = .{ .stf = 0, .rh = regs8(.{ .{ 1, 0xF000_0000 }, .{ 2, 0 }, .{ 3, 3 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, 5 }, .{ 2, 0 }, .{ 3, 3 } }), .stf = zi },
    },
    // Full unsigned division by a denominator above 2^31 (33-bit remainder
    // comparisons): 0xFFFFFFFF / 0x80000001.
    .{
        .form = "SUBC4UI32 RnH,RnH,RnH",
        .words = &@as([8]u16, @splat(0xE564)),
        .init = .{ .stf = zi, .rh = regs8(.{ .{ 1, 0xFFFF_FFFF }, .{ 2, 0 }, .{ 3, 0x8000_0001 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, 1 }, .{ 2, 0x7FFF_FFFE } }), .stf = 0 },
        .steps = 8,
    },
    .{
        .form = "SUBC2UI64 RnH:RnH,RnH:RnH,RnH:RnH",
        .words = &.{0xE565},
        .init = .{ .stf = 0, .rh = regs8(.{ .{ 1, 0xC000_0000 }, .{ 0, 0 }, .{ 2, 0 }, .{ 4, 0 }, .{ 3, 0 }, .{ 5, 3 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, 0 }, .{ 0, 1 }, .{ 2, 0 }, .{ 4, 0 } }), .stf = zi },
    },
    // -1000000000007 / 1000: -1000000000, remainder -7.
    .{
        .form = "SUBC2UI64 RnH:RnH,RnH:RnH,RnH:RnH",
        .words = &idiv_i64,
        .init = .{
            .stf = 0,
            .rh = regs8(.{ .{ 1, hi64(-1000000000007) }, .{ 0, lo64(-1000000000007) }, .{ 3, 0 }, .{ 5, 1000 } }),
        },
        .expect = .{
            .rh = regs8(.{ .{ 1, hi64(-1000000000) }, .{ 0, lo64(-1000000000) }, .{ 2, hi64(-7) }, .{ 4, lo64(-7) } }),
            .stf = ni | tf,
        },
        .steps = idiv_i64.len,
    },
    // -100 / 7: -14, remainder -2.
    .{
        .form = "NEGI32DIV32 RnH,RnH",
        .words = &idiv_i32,
        .init = .{ .stf = 0, .rh = regs8(.{ .{ 1, i32bits(-100) }, .{ 3, 7 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, i32bits(-14) }, .{ 2, i32bits(-2) }, .{ 3, 7 } }), .stf = ni | tf },
        .steps = idiv_i32.len,
    },
    .{
        .form = "NEGI32DIV32 RnH,RnH",
        .words = &.{0xE56A},
        .init = .{ .stf = ni | tf, .rh = regs8(.{ .{ 1, 3 }, .{ 2, 1 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, i32bits(-3) }, .{ 2, i32bits(-1) } }), .stf = ni | tf },
    },
    // Euclidean -7 / 2 from 7 / 2 (3, remainder 1): -4, remainder 1.
    .{
        .form = "ENEGI32DIV32 RnH,RnH,RnH",
        .words = &.{0xE56B},
        .init = .{ .stf = ni | tf, .rh = regs8(.{ .{ 1, 3 }, .{ 2, 1 }, .{ 3, 2 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, i32bits(-4) }, .{ 2, 1 } }), .stf = ni | tf },
    },
    // Floored 7 / -2 from 7 / 2: -4, remainder -1.
    .{
        .form = "MNEGI32DIV32 RnH,RnH,RnH",
        .words = &.{0xE56C},
        .init = .{ .stf = tf, .rh = regs8(.{ .{ 1, 3 }, .{ 2, 1 }, .{ 3, 2 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, i32bits(-4) }, .{ 2, i32bits(-1) } }), .stf = tf },
    },
    .{
        .form = "NEGI64DIV32 RnH:RnH,RnH",
        .words = &.{0xE5AA},
        .init = .{ .stf = tf, .rh = regs8(.{ .{ 1, 0 }, .{ 0, 3 }, .{ 2, 1 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, hi64(-3) }, .{ 0, lo64(-3) }, .{ 2, 1 } }) },
    },
    // Euclidean -7 / -2: 4, remainder 1.
    .{
        .form = "ENEGI64DIV32 RnH:RnH,RnH,RnH",
        .words = &.{0xE5AB},
        .init = .{ .stf = ni, .rh = regs8(.{ .{ 1, 0 }, .{ 0, 3 }, .{ 2, 1 }, .{ 3, 2 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, 0 }, .{ 0, 4 }, .{ 2, 1 } }) },
    },
    // Floored -6 / 2, no remainder (ZI): -3, remainder 0.
    .{
        .form = "MNEGI64DIV32 RnH:RnH,RnH,RnH",
        .words = &.{0xE5AC},
        .init = .{ .stf = ni | tf | zi, .rh = regs8(.{ .{ 1, 0 }, .{ 0, 3 }, .{ 2, 0 }, .{ 3, 2 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, hi64(-3) }, .{ 0, lo64(-3) }, .{ 2, 0 } }) },
    },
    .{
        .form = "NEGI64DIV64 RnH:RnH,RnH:RnH",
        .words = &.{0xE5BA},
        .init = .{ .stf = ni, .rh = regs8(.{ .{ 1, 0 }, .{ 0, 5 }, .{ 2, 0 }, .{ 4, 2 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, 0 }, .{ 0, 5 }, .{ 2, hi64(-2) }, .{ 4, lo64(-2) } }) },
    },
    // Euclidean -7 / 2: -4, remainder 1.
    .{
        .form = "ENEGI64DIV64 RnH:RnH,RnH:RnH,RnH:RnH",
        .words = &.{0xE5BB},
        .init = .{ .stf = ni | tf, .rh = regs8(.{ .{ 1, 0 }, .{ 0, 3 }, .{ 2, 0 }, .{ 4, 1 }, .{ 3, 0 }, .{ 5, 2 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, hi64(-4) }, .{ 0, lo64(-4) }, .{ 2, 0 }, .{ 4, 1 } }) },
    },
    // Floored -7 / 2: -4, remainder 1.
    .{
        .form = "MNEGI64DIV64 RnH:RnH,RnH:RnH,RnH:RnH",
        .words = &.{0xE5BC},
        .init = .{ .stf = ni | tf, .rh = regs8(.{ .{ 1, 0 }, .{ 0, 3 }, .{ 2, 0 }, .{ 4, 1 }, .{ 3, 0 }, .{ 5, 2 } }) },
        .expect = .{ .rh = regs8(.{ .{ 1, hi64(-4) }, .{ 0, lo64(-4) }, .{ 2, 0 }, .{ 4, 1 } }) },
    },
    // CRC unit. Data word 0x3231 ("1" low byte, "2" high byte); expected values
    // from a host bitwise CRC (`cpu_test.zig` checks whole messages).
    .{
        .form = "VCRC8L_1 loc",
        .words = &.{ 0xE2CB, 0x0000 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0x1234_5600, .crcmsgflip = false },
        .expect = .{ .vcrc = 0x97 },
        .cycles = 1,
    },
    // CRCMSGFLIP: byte taken least significant bit first.
    .{
        .form = "VCRC8L_1 loc",
        .words = &.{ 0xE2CB, 0x0000 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0, .crcmsgflip = true },
        .expect = .{ .vcrc = 0xAD },
    },
    .{
        .form = "VCRC8H_1 loc",
        .words = &.{ 0xE2CC, 0x0000 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0, .crcmsgflip = false },
        .expect = .{ .vcrc = 0x9E },
    },
    .{
        .form = "VCRC16P1L_1 loc",
        .words = &.{ 0xE2CE, 0x0000 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xABCD_FFFF, .crcmsgflip = false },
        .expect = .{ .vcrc = 0x7DA7 },
    },
    .{
        .form = "VCRC16P1L_1 loc",
        .words = &.{ 0xE2CE, 0x0000 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF, .crcmsgflip = true },
        .expect = .{ .vcrc = 0x7E29 },
    },
    .{
        .form = "VCRC16P1H_1 loc",
        .words = &.{ 0xE2CF, 0x0000 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF, .crcmsgflip = false },
        .expect = .{ .vcrc = 0x7DAD },
    },
    .{
        .form = "VCRC16P2L_1 loc",
        .words = &.{ 0xE2CE, 0x1000 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF, .crcmsgflip = false },
        .expect = .{ .vcrc = 0xC782 },
    },
    .{
        .form = "VCRC16P2L_1 loc",
        .words = &.{ 0xE2CE, 0x1000 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF, .crcmsgflip = true },
        .expect = .{ .vcrc = 0xB1F4 },
    },
    .{
        .form = "VCRC16P2H_1 loc",
        .words = &.{ 0xE2CF, 0x1000 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF, .crcmsgflip = false },
        .expect = .{ .vcrc = 0xF7E1 },
    },
    .{
        .form = "VCRC24L_1 loc",
        .words = &.{ 0xE2CB, 0x0100 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xABFF_FFFF, .crcmsgflip = false },
        .expect = .{ .vcrc = 0x65_D595 },
    },
    .{
        .form = "VCRC24L_1 loc",
        .words = &.{ 0xE2CB, 0x0100 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFF_FFFF, .crcmsgflip = true },
        .expect = .{ .vcrc = 0x97_EDD4 },
    },
    .{
        .form = "VCRC24H_1 loc",
        .words = &.{ 0xE2CB, 0x0200 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFF_FFFF, .crcmsgflip = false },
        .expect = .{ .vcrc = 0x82_63C8 },
    },
    .{
        .form = "VCRC32L_1 loc",
        .words = &.{ 0xE2C1, 0x0000 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF_FFFF, .crcmsgflip = false },
        .expect = .{ .vcrc = 0x9EFB_CF93 },
    },
    .{
        .form = "VCRC32L_1 loc",
        .words = &.{ 0xE2C1, 0x0000 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF_FFFF, .crcmsgflip = true },
        .expect = .{ .vcrc = 0x1208_C43E },
    },
    .{
        .form = "VCRC32H_1 loc",
        .words = &.{ 0xE2C2, 0x0000 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF_FFFF, .crcmsgflip = false },
        .expect = .{ .vcrc = 0x93B8_E94A },
    },
    .{
        .form = "VCRC32P2L_1 loc",
        .words = &.{ 0xE2CB, 0x0300 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF_FFFF, .crcmsgflip = false },
        .expect = .{ .vcrc = 0x601A_EC46 },
    },
    .{
        .form = "VCRC32P2L_1 loc",
        .words = &.{ 0xE2CB, 0x0300 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF_FFFF, .crcmsgflip = true },
        .expect = .{ .vcrc = 0x3866_50F6 },
    },
    .{
        .form = "VCRC32P2H_1 loc",
        .words = &.{ 0xE2CB, 0x0400 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF_FFFF, .crcmsgflip = false },
        .expect = .{ .vcrc = 0x437E_5D85 },
    },
    // Configurable polynomial, CRCMSGFLIP = 1: CRC-16 0x1021 of the byte, most
    // significant bit first (as VCRC16P2L_1 without CRCMSGFLIP).
    .{
        .form = "VCRCL loc",
        .words = &.{ 0xE2CB, 0x0600 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF, .vcrcpoly = 0x1021, .vcrcsize = 0x000F_0007, .crcmsgflip = true },
        .expect = .{ .vcrc = 0xC782 },
        .cycles = 1,
    },
    // CRCMSGFLIP = 0: least significant bit first (as VCRC16P1L_1 with CRCMSGFLIP).
    .{
        .form = "VCRCL loc",
        .words = &.{ 0xE2CB, 0x0600 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF, .vcrcpoly = 0x8005, .vcrcsize = 0x000F_0007, .crcmsgflip = false },
        .expect = .{ .vcrc = 0x7E29 },
    },
    // 3 data bits (0b001), 32-bit polynomial, least significant bit first.
    .{
        .form = "VCRCL loc",
        .words = &.{ 0xE2CB, 0x0600 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFFF_FFFF, .vcrcpoly = 0x1EDC_6F41, .vcrcsize = 0x001F_0002, .crcmsgflip = false },
        .expect = .{ .vcrc = 0xDC9B_4E3B },
    },
    // 5 data bits of the high byte (0b10010), 4-bit polynomial 0x3, most
    // significant bit first.
    .{
        .form = "VCRCH loc",
        .words = &.{ 0xE2CB, 0x0700 },
        .init = .{ .dp = 4, .mem = crc_word, .vcrc = 0xFFF5, .vcrcpoly = 0x3, .vcrcsize = 0x0003_0004, .crcmsgflip = true },
        .expect = .{ .vcrc = 0xE },
    },
    .{
        .form = "VCRCCLR",
        .words = &.{0xE524},
        .init = .{ .vcrc = 0x1234_5678 },
        .expect = .{ .vcrc = 0 },
    },
    .{
        .form = "VSWAPCRC",
        .words = &.{0xE52E},
        .init = .{ .vcrc = 0x1234_5678 },
        .expect = .{ .vcrc = 0x1234_7856 },
    },
    .{
        .form = "VSETCRCMSGFLIP",
        .words = &.{0xE52C},
        .init = .{ .crcmsgflip = false },
        .expect = .{ .crcmsgflip = true },
    },
    .{
        .form = "VCLRCRCMSGFLIP",
        .words = &.{0xE52D},
        .init = .{ .crcmsgflip = true },
        .expect = .{ .crcmsgflip = false },
    },
    // VSETCRCSIZE #31:#7.
    .{
        .form = "VSETCRCSIZE #imm",
        .words = &.{ 0xE756, 0x071F },
        .init = .{ .vcrcsize = 0 },
        .expect = .{ .vcrcsize = 0x001F_0007 },
    },
    .{
        .form = "VMOVZI VCRCPOLY,#imm",
        .words = &.{ 0xE754, 0x1DB7 },
        .init = .{ .vcrcpoly = 0xFFFF_FFFF },
        .expect = .{ .vcrcpoly = 0x1DB7 },
    },
    .{
        .form = "VMOVIX VCRCPOLY,#imm",
        .words = &.{ 0xE755, 0x04C1 },
        .init = .{ .vcrcpoly = 0x1DB7 },
        .expect = .{ .vcrcpoly = 0x04C1_1DB7 },
    },
    .{
        .form = "VMOV16 VCRCDSIZE,loc",
        .words = &.{ 0xE2CB, 0x0500 },
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 3 }}, .vcrcsize = 0x001F_0007 },
        .expect = .{ .vcrcsize = 0x001F_0003 },
    },
    .{
        .form = "VMOV16 VCRCPSIZE,loc",
        .words = &.{ 0xE2CB, 0x0800 },
        .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x10 }}, .vcrcsize = 0x001F_0007 },
        .expect = .{ .vcrcsize = 0x0010_0007 },
    },
    .{
        .form = "VMOV32 VCRC,loc",
        .words = &.{ 0xE3F2, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(0x1234_5678) },
        .expect = .{ .vcrc = 0x1234_5678 },
    },
    .{
        .form = "VMOV32 loc,VCRC",
        .words = &.{ 0xE206, 0x0000 },
        .init = .{ .dp = 4, .vcrc = 0x1234_5678 },
        .expect = .{ .mem = data32(0x1234_5678) },
    },
    .{
        .form = "VMOV32 VCRCPOLY,loc",
        .words = &.{ 0xE3F2, 0x0100 },
        .init = .{ .dp = 4, .mem = data32(0x04C1_1DB7), .vcrc = 0 },
        .expect = .{ .vcrcpoly = 0x04C1_1DB7, .vcrc = 0 },
    },
    .{
        .form = "VMOV32 loc,VCRCPOLY",
        .words = &.{ 0xE206, 0x0100 },
        .init = .{ .dp = 4, .vcrcpoly = 0x1EDC_6F41 },
        .expect = .{ .mem = data32(0x1EDC_6F41) },
    },
    // Reserved bits read as zero.
    .{
        .form = "VMOV32 VCRCSIZE,loc",
        .words = &.{ 0xE3F2, 0x0200 },
        .init = .{ .dp = 4, .mem = data32(0xFFFF_FFFF) },
        .expect = .{ .vcrcsize = 0x001F_0007 },
    },
    .{
        .form = "VMOV32 loc,VCRCSIZE",
        .words = &.{ 0xE206, 0x0200 },
        .init = .{ .dp = 4, .vcrcsize = 0x0010_0003 },
        .expect = .{ .mem = data32(0x0010_0003) },
    },
    .{
        .form = "VMOV32 VSTATUS,loc",
        .words = &.{ 0xE2B0, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(0x8000_0000), .crcmsgflip = false },
        .expect = .{ .crcmsgflip = true },
    },
    .{
        .form = "VMOV32 loc,VSTATUS",
        .words = &.{ 0xE20D, 0x0000 },
        .init = .{ .dp = 4, .mem = data32(0xFFFF), .crcmsgflip = true },
        .expect = .{ .mem = data32(0x8000_0000) },
    },
};
