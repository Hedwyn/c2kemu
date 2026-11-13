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
    ier: ?u16 = null,
    ifr: ?u16 = null,
    dbgier: ?u16 = null,
    /// Return PC register (LCR / LRETR).
    rpc: ?u32 = null,
    /// RPTB block registers (RA, RSIZE, RE, RC), as PUSH RB / POP RB move them.
    rb: ?u32 = null,
    // ST1.
    intm: ?bool = null,
    dbgm: ?bool = null,
    page0: ?bool = null,
    spa: ?bool = null,
    eallow: ?bool = null,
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

pub const entries = blk: {
    // The entry helpers loop at compile time.
    @setEvalBranchQuota(100_000);
    break :blk [_]Entry{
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
        // C28x forms backfilled with the decoder strictness pass: `loc` is `@0x0`
        // (data word 0x100) unless the comment names a register.
        .{
            .form = "ABORTI",
            .words = &.{0x0001},
            .expect = .{ .pc = 0x8001 },
        },
        .{
            .form = "ABS ACC",
            .words = &.{0xFF56},
            .init = .{ .acc = 0xFFFF_FFFB },
            .expect = .{ .acc = 5, .n = false, .z = false },
        },
        .{
            .form = "ABS ACC",
            .words = &.{0xFF56},
            .init = .{ .acc = 0x8000_0000, .ovm = true, .v = false },
            .expect = .{ .acc = 0x7FFF_FFFF, .v = true },
        },
        .{
            .form = "ABSTC ACC",
            .words = &.{0x565F},
            .init = .{ .acc = 0xFFFF_FFFB, .tc = false },
            .expect = .{ .acc = 5, .tc = true, .n = false },
        },
        .{
            .form = "ABSTC ACC",
            .words = &.{0x565F},
            .init = .{ .acc = 5, .tc = true },
            .expect = .{ .acc = 5, .tc = true },
        },
        .{
            .form = "ADD ACC,#imm",
            .words = &.{ 0xFF10, 0xFFFF },
            .init = .{ .acc = 5, .sxm = true },
            .expect = .{ .acc = 4, .c = true, .n = false, .z = false, .pc = 0x8002 },
        },
        .{
            .form = "ADD ACC,#imm",
            .words = &.{ 0xFF10, 0xFFFF },
            .init = .{ .acc = 5, .sxm = false },
            .expect = .{ .acc = 0x1_0004, .c = false },
        },
        .{
            .form = "ADD ACC,loc",
            .words = &.{ 0x5604, 0x0000 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8000 }}, .sxm = true, .acc = 0x1_0000 },
            .expect = .{ .acc = 0x8000, .c = true, .n = false, .z = false },
        },
        .{
            .form = "ADD AX,loc",
            .words = &.{0x9400},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 1 }}, .acc = 0x1234_7FFF, .v = false },
            .expect = .{ .acc = 0x1234_8000, .v = true, .n = true, .z = false, .c = false },
        },
        .{
            .form = "ADD loc,#imm",
            .words = &.{ 0x0800, 0x0001 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }} },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0 }}, .z = true, .c = true, .n = false },
        },
        .{
            .form = "ADD loc,AX",
            .words = &.{0x7200},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 5 }}, .acc = 0xFFFE },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 3 }}, .c = true, .n = false, .z = false },
        },
        .{
            .form = "ADDB ACC,#imm",
            .words = &.{0x0902},
            .init = .{ .acc = 0xFFFF_FFFF },
            .expect = .{ .acc = 1, .c = true, .z = false },
        },
        .{
            .form = "ADDB AX,#imm",
            .words = &.{0x9C01},
            .init = .{ .acc = 0x0001_7FFF, .v = false },
            .expect = .{ .acc = 0x0001_8000, .v = true, .n = true },
        },
        .{
            .form = "ADDB SP,#imm",
            .words = &.{0xFE05},
            .init = .{ .sp = 0x400 },
            .expect = .{ .sp = 0x405 },
        },
        // ADDB XAR5,#0x10.
        .{
            .form = "ADDB XARn,#imm",
            .words = &.{0xDD10},
            .init = .{ .xar = xars(5, 0x3F_FFF8) },
            .expect = .{ .xar = xars(5, 0x40_0008) },
        },
        .{
            .form = "ADDCL ACC,loc",
            .words = &.{ 0x5640, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(0x1000_0000), .acc = 1, .c = true },
            .expect = .{ .acc = 0x1000_0002, .c = false },
        },
        .{
            .form = "ADDCU ACC,loc",
            .words = &.{0x0C00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }}, .acc = 0xFFFF_0000, .c = true, .sxm = true },
            .expect = .{ .acc = 0, .c = true, .z = true },
        },
        .{
            .form = "ADDL ACC,loc",
            .words = &.{0x0700},
            .init = .{ .dp = 4, .mem = data32(1), .acc = 0x7FFF_FFFF, .ovm = false, .v = false },
            .expect = .{ .acc = 0x8000_0000, .v = true, .n = true, .c = false },
        },
        .{
            .form = "ADDL ACC,loc",
            .words = &.{0x0700},
            .init = .{ .dp = 4, .mem = data32(1), .acc = 0x7FFF_FFFF, .ovm = true, .v = false },
            .expect = .{ .acc = 0x7FFF_FFFF, .v = true },
        },
        .{
            .form = "ADDL loc,ACC",
            .words = &.{ 0x5601, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(0x0001_FFFF), .acc = 1 },
            .expect = .{ .mem = data32(0x0002_0000), .acc = 1, .c = false, .n = false },
        },
        .{
            .form = "ADDU ACC,loc",
            .words = &.{0x0D00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8000 }}, .acc = 0x10, .sxm = true },
            .expect = .{ .acc = 0x8010, .n = false },
        },
        .{
            .form = "ADDUL P,loc",
            .words = &.{ 0x5657, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(0x20), .p = 0xFFFF_FFF0 },
            .expect = .{ .p = 0x10 },
        },
        .{
            .form = "AND ACC,loc",
            .words = &.{0x8900},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8F0F }}, .acc = 0xFFFF_FFFF },
            .expect = .{ .acc = 0x8F0F, .n = false, .z = false },
        },
        .{
            .form = "AND AX,loc",
            .words = &.{0xCE00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x3C3C }}, .acc = 0xABCD_F0F0 },
            .expect = .{ .acc = 0xABCD_3030, .n = false, .z = false },
        },
        .{
            .form = "AND AX,loc,#imm",
            .words = &.{ 0xCC00, 0x8001 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }}, .acc = 0x1234_0000 },
            .expect = .{ .acc = 0x1234_8001, .n = true, .z = false },
        },
        .{
            .form = "AND IER,#imm",
            .words = &.{ 0x7626, 0x00F0 },
            .init = .{ .ier = 0xFFFF },
            .expect = .{ .ier = 0x00F0, .pc = 0x8002 },
        },
        .{
            .form = "AND IFR,#imm",
            .words = &.{ 0x762F, 0xFF0F },
            .init = .{ .ifr = 0x0FFF },
            .expect = .{ .ifr = 0x0F0F },
        },
        .{
            .form = "AND loc,#imm",
            .words = &.{ 0x1800, 0x0FF0 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xF0F0 }} },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x00F0 }}, .n = false, .z = false },
        },
        .{
            .form = "AND loc,AX",
            .words = &.{0xC000},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFF00 }}, .acc = 0x8F0F },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x8F00 }}, .n = true, .z = false },
        },
        .{
            .form = "ANDB AX,#imm",
            .words = &.{0x90F0},
            .init = .{ .acc = 0x1234_ABCD },
            .expect = .{ .acc = 0x1234_00C0, .n = false },
        },
        .{
            .form = "ASP",
            .words = &.{0x761B},
            .init = .{ .sp = 0x401, .spa = false },
            .expect = .{ .sp = 0x402, .spa = true },
        },
        .{
            .form = "ASP",
            .words = &.{0x761B},
            .init = .{ .sp = 0x400, .spa = true },
            .expect = .{ .sp = 0x400, .spa = false },
        },
        .{
            .form = "ASR AX,T",
            .words = &.{0xFF64},
            .init = .{ .acc = 0x0000_8006, .xt = 0x0002_0000 },
            .expect = .{ .acc = 0x0000_E001, .c = true, .n = true },
        },
        // ASR AL,3.
        .{
            .form = "ASR AX,addr",
            .words = &.{0xFFA2},
            .init = .{ .acc = 0x0000_8006 },
            .expect = .{ .acc = 0x0000_F000, .c = true, .n = true },
        },
        .{
            .form = "ASR64 ACC:P,T",
            .words = &.{0x562C},
            .init = .{ .acc = 0x8000_0000, .p = 0x18, .xt = 0x0004_0000 },
            .expect = .{ .acc = 0xF800_0000, .p = 1, .c = true, .n = true, .z = false },
        },
        // ASR64 ACC:P,8.
        .{
            .form = "ASR64 ACC:P,addr",
            .words = &.{0x5687},
            .init = .{ .acc = 0xFFFF_1234, .p = 0x5678_9ABC },
            .expect = .{ .acc = 0xFFFF_FF12, .p = 0x3456_789A, .c = true, .n = true },
        },
        .{
            .form = "ASRL ACC,T",
            .words = &.{0x5610},
            .init = .{ .acc = 0x8000_0010, .xt = 0x0005_0000 },
            .expect = .{ .acc = 0xFC00_0000, .c = true, .n = true },
        },
        // B 0x10,EQ.
        .{
            .form = "B addr,COND",
            .words = &.{ 0xFFE1, 0x0010 },
            .init = .{ .z = true },
            .expect = .{ .pc = 0x8010 },
        },
        .{
            .form = "B addr,COND",
            .words = &.{ 0xFFE1, 0x0010 },
            .init = .{ .z = false },
            .expect = .{ .pc = 0x8002 },
        },
        // BANZ 0x20,AR3--.
        .{
            .form = "BANZ addr,ARn--",
            .words = &.{ 0x000B, 0x0020 },
            .init = .{ .xar = xars(3, 2) },
            .expect = .{ .pc = 0x8020, .xar = xars(3, 1) },
        },
        .{
            .form = "BANZ addr,ARn--",
            .words = &.{ 0x000B, 0x0020 },
            .init = .{ .xar = xars(3, 0x0001_0000) },
            .expect = .{ .pc = 0x8002, .xar = xars(3, 0x0001_FFFF) },
        },
        // BF -0x10,TC.
        .{
            .form = "BF addr,COND",
            .words = &.{ 0x56CD, 0xFFF0 },
            .init = .{ .tc = true },
            .expect = .{ .pc = 0x7FF0 },
        },
        .{
            .form = "BF addr,COND",
            .words = &.{ 0x56CD, 0xFFF0 },
            .init = .{ .tc = false },
            .expect = .{ .pc = 0x8002 },
        },
        .{
            .form = "CMP AX,loc",
            .words = &.{0x5400},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 7 }}, .acc = 0x1234_0005 },
            .expect = .{ .acc = 0x1234_0005, .n = true, .z = false, .c = false },
        },
        .{
            .form = "CMP loc,#imm",
            .words = &.{ 0x1B00, 0x0005 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 5 }} },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 5 }}, .z = true, .c = true, .n = false },
        },
        .{
            .form = "CMP64 ACC:P",
            .words = &.{0x565E},
            .init = .{ .acc = 0, .p = 0, .v = false },
            .expect = .{ .z = true, .n = false, .acc = 0, .p = 0 },
        },
        .{
            .form = "CMP64 ACC:P",
            .words = &.{0x565E},
            .init = .{ .acc = 0x8000_0000, .p = 0, .v = false },
            .expect = .{ .z = false, .n = true },
        },
        .{
            .form = "CMPB AX,#imm",
            .words = &.{0x5220},
            .init = .{ .acc = 0x0000_0010 },
            .expect = .{ .acc = 0x10, .n = true, .z = false, .c = false },
        },
        .{
            .form = "CMPL ACC,loc",
            .words = &.{0x0F00},
            .init = .{ .dp = 4, .mem = data32(5), .acc = 5 },
            .expect = .{ .acc = 5, .z = true, .c = true, .n = false },
        },
        .{
            .form = "CMPL ACC,loc",
            .words = &.{0x0F00},
            .init = .{ .dp = 4, .mem = data32(2), .acc = 1 },
            .expect = .{ .acc = 1, .z = false, .c = false, .n = true },
        },
        .{
            .form = "CSB ACC",
            .words = &.{0x5635},
            .init = .{ .acc = 0x00FF_FFFF, .xt = 0x0000_1234, .tc = true },
            .expect = .{ .xt = 0x0007_1234, .tc = false, .acc = 0x00FF_FFFF },
        },
        .{
            .form = "CSB ACC",
            .words = &.{0x5635},
            .init = .{ .acc = 0xFFFF_0000, .xt = 0, .tc = false },
            .expect = .{ .xt = 0x000F_0000, .tc = true },
        },
        .{
            .form = "DEC loc",
            .words = &.{0x0B00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0 }} },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0xFFFF }}, .n = true, .z = false, .c = false },
        },
        .{
            .form = "DEC loc",
            .words = &.{0x0B00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8000 }}, .v = false },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x7FFF }}, .v = true, .n = false, .c = true },
        },
        .{
            .form = "EALLOW",
            .words = &.{0x7622},
            .init = .{ .eallow = false },
            .expect = .{ .eallow = true, .pc = 0x8001 },
        },
        .{
            .form = "EDIS",
            .words = &.{0x761A},
            .init = .{ .eallow = true },
            .expect = .{ .eallow = false, .pc = 0x8001 },
        },
        .{
            .form = "ESTOP0",
            .words = &.{0x7625},
            .breakpoint = true,
        },
        .{
            .form = "FFC XARn,addr",
            .words = &.{ 0x00C0, 0x9000 },
            .expect = .{ .pc = 0x9000, .xar = xars(7, 0x8002) },
        },
        // A pending enabled interrupt ends IDLE; with INTM = 1 execution goes on.
        .{
            .form = "IDLE",
            .words = &.{0x7621},
            .init = .{ .intm = true, .ier = 0x0001, .ifr = 0x0001 },
            .expect = .{ .pc = 0x8001, .intm = true, .ifr = 0x0001 },
        },
        // -3 * 0x10001.
        .{
            .form = "IMPYL ACC,XT,loc",
            .words = &.{ 0x5644, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(0x0001_0001), .xt = 0xFFFF_FFFD },
            .expect = .{ .acc = 0xFFFC_FFFD, .n = true, .z = false },
        },
        .{
            .form = "IMPYL P,XT,loc",
            .words = &.{ 0x5605, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(0x0001_0003), .xt = 0x0001_0000, .pm = 1 },
            .expect = .{ .p = 0x0003_0000 },
        },
        // -1 times unsigned 0xFFFF_FFFF: low half 1.
        .{
            .form = "IMPYXUL P,XT,loc",
            .words = &.{ 0x5665, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(0xFFFF_FFFF), .xt = 0xFFFF_FFFF, .pm = 1 },
            .expect = .{ .p = 1 },
        },
        .{
            .form = "INC loc",
            .words = &.{0x0A00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x7FFF }}, .v = false },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x8000 }}, .v = true, .n = true, .z = false, .c = false },
        },
        .{
            .form = "INC loc",
            .words = &.{0x0A00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }} },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0 }}, .z = true, .c = true },
        },
        // Interrupt context save from SP = 0x400: SP + 1, then T:ST0, AH:AL, PH:PL,
        // AR1:AR0, DP:ST1, DBGSTAT:IER and the return PC at even addresses.
        // DLOGINT: vector 15 at 0x1E, IER/IFR bit 14.
        .{
            .form = "INTR DLOGINT",
            .words = &.{0x001E},
            .init = .{ .vmap = false, .intm = false, .ier = 0x4001, .ifr = 0x4000, .mem = &.{ .{ .addr = 0x1E, .value = 0x9000 }, .{ .addr = 0x1F, .value = 0 } } },
            .expect = .{
                .pc = 0x9000,
                .sp = 0x40F,
                .intm = true,
                .dbgm = true,
                .ier = 0x0001,
                .ifr = 0,
                .mem = &.{ .{ .addr = 0x40A, .value = 0x4001 }, .{ .addr = 0x40C, .value = 0x8001 }, .{ .addr = 0x40D, .value = 0 } },
            },
            .cycles = 8,
        },
        // INT3: vector 3 at 0x6, IER/IFR bit 2.
        .{
            .form = "INTR INTn",
            .words = &.{0x0012},
            .init = .{
                .vmap = false,
                .intm = false,
                .ier = 0x0005,
                .ifr = 0x0004,
                .acc = 0x1234_5678,
                .p = 0x9ABC_DEF0,
                .xt = 0xABCD_0000,
                .xar = .{ 0x1111, 0x2222, null, null, null, null, null, null },
                .dp = 4,
                .c = true,
                .mem = &.{ .{ .addr = 0x6, .value = 0x9000 }, .{ .addr = 0x7, .value = 0 } },
            },
            .expect = .{
                .pc = 0x9000,
                .sp = 0x40F,
                .intm = true,
                .ier = 0x0001,
                .ifr = 0,
                .mem = &.{
                    .{ .addr = 0x400, .value = 0x0008 },
                    .{ .addr = 0x401, .value = 0xABCD },
                    .{ .addr = 0x402, .value = 0x5678 },
                    .{ .addr = 0x403, .value = 0x1234 },
                    .{ .addr = 0x404, .value = 0xDEF0 },
                    .{ .addr = 0x405, .value = 0x9ABC },
                    .{ .addr = 0x406, .value = 0x1111 },
                    .{ .addr = 0x407, .value = 0x2222 },
                    .{ .addr = 0x409, .value = 4 },
                    .{ .addr = 0x40A, .value = 0x0005 },
                    .{ .addr = 0x40C, .value = 0x8001 },
                    .{ .addr = 0x40D, .value = 0 },
                },
            },
            .cycles = 8,
        },
        // NMI: vector 18 at 0x24, IER untouched.
        .{
            .form = "INTR NMI",
            .words = &.{0x7616},
            .init = .{ .vmap = false, .intm = false, .ier = 0x0003, .mem = &.{ .{ .addr = 0x24, .value = 0x9000 }, .{ .addr = 0x25, .value = 0 } } },
            .expect = .{ .pc = 0x9000, .sp = 0x40F, .intm = true, .ier = 0x0003, .mem = &.{ .{ .addr = 0x40C, .value = 0x8001 }, .{ .addr = 0x40D, .value = 0 } } },
            .cycles = 8,
        },
        // RTOSINT: vector 16 at 0x20, IER/IFR bit 15.
        .{
            .form = "INTR RTOSINT",
            .words = &.{0x001F},
            .init = .{ .vmap = false, .intm = false, .ier = 0x8002, .ifr = 0x8000, .mem = &.{ .{ .addr = 0x20, .value = 0x9000 }, .{ .addr = 0x21, .value = 0 } } },
            .expect = .{ .pc = 0x9000, .sp = 0x40F, .intm = true, .ier = 0x0002, .ifr = 0, .mem = &.{ .{ .addr = 0x40A, .value = 0x8002 }, .{ .addr = 0x40C, .value = 0x8001 } } },
            .cycles = 8,
        },
        // Context restore from SP = 0x40F (the INTR layout); ST0 = C | Z,
        // ST1 = OBJMODE | M0M1MAP.
        .{
            .form = "IRET",
            .words = &.{0x7602},
            .init = .{
                .sp = 0x40F,
                .intm = true,
                .dbgm = true,
                .xt = 0x0000_5555,
                .xar = .{ 0, 0, null, null, null, null, null, null },
                .mem = &.{
                    .{ .addr = 0x400, .value = 0x0018 },
                    .{ .addr = 0x401, .value = 0xABCD },
                    .{ .addr = 0x402, .value = 0x5678 },
                    .{ .addr = 0x403, .value = 0x1234 },
                    .{ .addr = 0x404, .value = 0xDEF0 },
                    .{ .addr = 0x405, .value = 0x9ABC },
                    .{ .addr = 0x406, .value = 0x1111 },
                    .{ .addr = 0x407, .value = 0x2222 },
                    .{ .addr = 0x408, .value = 0x0A00 },
                    .{ .addr = 0x409, .value = 4 },
                    .{ .addr = 0x40A, .value = 0x0005 },
                    .{ .addr = 0x40B, .value = 0 },
                    .{ .addr = 0x40C, .value = 0x9000 },
                    .{ .addr = 0x40D, .value = 0 },
                },
            },
            .expect = .{
                .pc = 0x9000,
                .sp = 0x400,
                .acc = 0x1234_5678,
                .p = 0x9ABC_DEF0,
                .xt = 0xABCD_5555,
                .xar = .{ 0x1111, 0x2222, null, null, null, null, null, null },
                .dp = 4,
                .ier = 0x0005,
                .c = true,
                .z = true,
                .n = false,
                .intm = false,
                .dbgm = false,
                .objmode = true,
                .m0m1map = true,
            },
            .cycles = 8,
        },
        .{
            .form = "ITRAP0",
            .words = &.{0x0000},
            .init = .{ .vmap = false, .intm = false, .mem = illegal_vector },
            .expect = .{ .pc = 0x9000, .intm = true, .sp = 0x40F },
        },
        .{
            .form = "ITRAP1",
            .words = &.{0xFFFF},
            .init = .{ .vmap = false, .intm = false, .mem = illegal_vector },
            .expect = .{ .pc = 0x9000, .intm = true, .sp = 0x40F },
        },
        .{
            .form = "LB addr",
            .words = &.{ 0x0040, 0x9000 },
            .expect = .{ .pc = 0x9000 },
            .cycles = 4,
        },
        // LB *XAR7.
        .{
            .form = "LB loc",
            .words = &.{0x7620},
            .init = .{ .xar = xars(7, 0x9123) },
            .expect = .{ .pc = 0x9123 },
        },
        // LCR pushes RPC, low word first, and loads it with the return address.
        .{
            .form = "LCR addr",
            .words = &.{ 0x7640, 0x9000 },
            .init = .{ .sp = 0x400, .rpc = 0x8888 },
            .expect = .{ .pc = 0x9000, .rpc = 0x8002, .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x8888 }, .{ .addr = 0x401, .value = 0 } } },
        },
        // LCR *XAR0.
        .{
            .form = "LCR loc",
            .words = &.{0x3E60},
            .init = .{ .sp = 0x400, .rpc = 0x8888, .xar = xars(0, 0x9000) },
            .expect = .{ .pc = 0x9000, .rpc = 0x8001, .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x8888 }, .{ .addr = 0x401, .value = 0 } } },
        },
        .{
            .form = "LRETR",
            .words = &.{0x0006},
            .init = .{ .sp = 0x402, .rpc = 0x9000, .mem = &.{ .{ .addr = 0x400, .value = 0x8888 }, .{ .addr = 0x401, .value = 0 } } },
            .expect = .{ .pc = 0x9000, .rpc = 0x8888, .sp = 0x400 },
        },
        // LSL ACC,4.
        .{
            .form = "LSL ACC,addr",
            .words = &.{0xFF33},
            .init = .{ .acc = 0x1234_5678 },
            .expect = .{ .acc = 0x2345_6780, .c = true, .n = false },
        },
        .{
            .form = "LSL AX,T",
            .words = &.{0xFF66},
            .init = .{ .acc = 0x0000_1234, .xt = 0x0004_0000 },
            .expect = .{ .acc = 0x0000_2340, .c = true, .n = false },
        },
        // LSL AL,4.
        .{
            .form = "LSL AX,addr",
            .words = &.{0xFF83},
            .init = .{ .acc = 0x0000_1234 },
            .expect = .{ .acc = 0x0000_2340, .c = true },
        },
        .{
            .form = "LSL64 ACC:P,T",
            .words = &.{0x5652},
            .init = .{ .acc = 0x0000_0001, .p = 0x8000_0000, .xt = 0x0020_0000 },
            .expect = .{ .acc = 0x8000_0000, .p = 0, .c = true, .n = true, .z = false },
        },
        // LSL64 ACC:P,4.
        .{
            .form = "LSL64 ACC:P,addr",
            .words = &.{0x56A3},
            .init = .{ .acc = 0x1000_0001, .p = 0xF000_0000 },
            .expect = .{ .acc = 0x0000_001F, .p = 0, .c = true, .n = false },
        },
        .{
            .form = "LSLL ACC,T",
            .words = &.{0x563B},
            .init = .{ .acc = 0x8000_0001, .xt = 0x0001_0000 },
            .expect = .{ .acc = 2, .c = true, .n = false },
        },
        .{
            .form = "LSR AX,T",
            .words = &.{0xFF62},
            .init = .{ .acc = 0x0000_8001, .xt = 0x0001_0000 },
            .expect = .{ .acc = 0x0000_4000, .c = true, .n = false },
        },

        // LSR AL,#4.
        .{
            .form = "LSR AX,addr",
            .words = &.{0xFFC3},
            .init = .{ .acc = 0x1234_8018 },
            .expect = .{ .acc = 0x1234_0801, .c = true, .n = false, .z = false },
        },
        .{
            .form = "LSR64 ACC:P,T",
            .words = &.{0x565B},
            .init = .{ .acc = 0x8000_0000, .p = 0x10, .xt = 0x0005_0000 },
            .expect = .{ .acc = 0x0400_0000, .p = 0, .c = true, .n = false, .z = false },
        },
        // LSR64 ACC:P,#4.
        .{
            .form = "LSR64 ACC:P,addr",
            .words = &.{0x5693},
            .init = .{ .acc = 1, .p = 8 },
            .expect = .{ .acc = 0, .p = 0x1000_0000, .c = true, .n = false, .z = false },
        },
        .{
            .form = "LSRL ACC,T",
            .words = &.{0x5622},
            .init = .{ .acc = 0x8000_0018, .xt = 0x0004_0000 },
            .expect = .{ .acc = 0x0800_0001, .c = true, .n = false },
        },
        .{
            .form = "MAX AX,loc",
            .words = &.{ 0x5672, 0x0000 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 3 }}, .acc = 0x5555_FFFE },
            .expect = .{ .acc = 0x5555_0003, .n = true, .z = false, .c = true },
        },
        .{
            .form = "MAX AX,loc",
            .words = &.{ 0x5672, 0x0000 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }}, .acc = 0x5555_0005 },
            .expect = .{ .acc = 0x5555_0005, .n = false, .z = false, .c = false },
        },
        .{
            .form = "MIN AX,loc",
            .words = &.{ 0x5674, 0x0000 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFE }}, .acc = 0x5555_0003 },
            .expect = .{ .acc = 0x5555_FFFE, .n = false, .z = false, .c = false },
        },
        .{
            .form = "MOV ACC,#imm",
            .words = &.{ 0xFF20, 0x8001 },
            .init = .{ .sxm = false, .acc = 0xFFFF_FFFF },
            .expect = .{ .acc = 0x0000_8001, .n = false, .z = false },
        },
        .{
            .form = "MOV ACC,#imm",
            .words = &.{ 0xFF20, 0x8001 },
            .init = .{ .sxm = true },
            .expect = .{ .acc = 0xFFFF_8001, .n = true },
        },
        .{
            .form = "MOV ACC,loc",
            .words = &.{ 0x5603, 0x0000 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8000 }}, .sxm = true },
            .expect = .{ .acc = 0xFFFF_8000, .n = true, .z = false },
        },
        // Shift 4.
        .{
            .form = "MOV ACC,loc",
            .words = &.{ 0x5603, 0x0400 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8001 }}, .sxm = true },
            .expect = .{ .acc = 0xFFF8_0010, .n = true },
        },
        .{
            .form = "MOV ARn,loc",
            .words = &.{0x5E00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xBEEF }}, .xar = .{ null, null, null, null, null, null, 0x0012_3456, null } },
            .expect = .{ .xar = .{ null, null, null, null, null, null, 0x0012_BEEF, null } },
        },
        .{
            .form = "MOV AX,loc",
            .words = &.{0x9200},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8000 }}, .acc = 0x1234_0000 },
            .expect = .{ .acc = 0x1234_8000, .n = true, .z = false },
        },
        .{
            .form = "MOV AX,loc",
            .words = &.{0x9300},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0 }}, .acc = 0x1234_5678 },
            .expect = .{ .acc = 0x0000_5678, .n = false, .z = true },
        },
        .{
            .form = "MOV IER,loc",
            .words = &.{0x2300},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x1234 }}, .ier = 0 },
            .expect = .{ .ier = 0x1234 },
        },
        .{
            .form = "MOV OVC,loc",
            .words = &.{ 0x5602, 0x0000 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x7C3F }}, .ovc = 0 },
            .expect = .{ .ovc = 31 },
        },
        .{
            .form = "MOV PH,loc",
            .words = &.{0x2F00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xABCD }}, .p = 0x1111_2222 },
            .expect = .{ .p = 0xABCD_2222 },
        },
        .{
            .form = "MOV PL,loc",
            .words = &.{0x2700},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xABCD }}, .p = 0x1111_2222 },
            .expect = .{ .p = 0x1111_ABCD },
        },
        .{
            .form = "MOV T,loc",
            .words = &.{0x2D00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xABCD }}, .xt = 0x1111_2222 },
            .expect = .{ .xt = 0xABCD_2222 },
        },
        .{
            .form = "MOV loc,#imm",
            .words = &.{ 0x2800, 0xBEEF },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x1234 }} },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0xBEEF }}, .pc = 0x8002 },
        },
        // AR3.
        .{
            .form = "MOV loc,ARn",
            .words = &.{0x7B00},
            .init = .{ .dp = 4, .xar = .{ null, null, null, 0xABCD_1234, null, null, null, null } },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x1234 }} },
        },
        .{
            .form = "MOV loc,AX",
            .words = &.{0x9700},
            .init = .{ .dp = 4, .acc = 0x1234_5678 },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x1234 }} },
        },
        .{
            .form = "MOV loc,IER",
            .words = &.{0x2000},
            .init = .{ .dp = 4, .ier = 0x4321 },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x4321 }} },
        },
        .{
            .form = "MOV loc,P",
            .words = &.{0x3F00},
            .init = .{ .dp = 4, .p = 0x0001_4321, .pm = 0 },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x8642 }} },
        },
        .{
            .form = "MOV loc,P",
            .words = &.{0x3F00},
            .init = .{ .dp = 4, .p = 0x0001_4321, .pm = 2 },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0xA190 }} },
        },
        .{
            .form = "MOV loc,T",
            .words = &.{0x2100},
            .init = .{ .dp = 4, .xt = 0x9876_5432 },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x9876 }} },
        },
        .{
            .form = "MOVB ACC,#imm",
            .words = &.{0x02FF},
            .init = .{ .acc = 0xFFFF_0000 },
            .expect = .{ .acc = 0xFF, .n = false, .z = false },
        },
        .{
            .form = "MOVB ARn,#imm",
            .words = &.{0xD6AB},
            .init = .{ .xar = .{ null, null, null, null, null, null, 0x0012_3456, null } },
            .expect = .{ .xar = .{ null, null, null, null, null, null, 0x0012_00AB, null } },
        },
        .{
            .form = "MOVB AX,#imm",
            .words = &.{0x9AFF},
            .init = .{ .acc = 0x1234_8000 },
            .expect = .{ .acc = 0x1234_00FF, .n = false, .z = false },
        },
        .{
            .form = "MOVB AX.LSB,loc",
            .words = &.{0xC600},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x1280 }}, .acc = 0xFFFF_FFFF },
            .expect = .{ .acc = 0xFFFF_0080, .n = false, .z = false },
        },
        .{
            .form = "MOVB AX.MSB,loc",
            .words = &.{0x3800},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x1280 }}, .acc = 0x0000_3456 },
            .expect = .{ .acc = 0x0000_8056, .n = true, .z = false },
        },
        .{
            .form = "MOVB XARn,#imm",
            .words = &.{0xB6AB},
            .init = .{ .xar = .{ null, null, null, null, null, null, null, 0x0012_3456 } },
            .expect = .{ .xar = .{ null, null, null, null, null, null, null, 0xAB } },
        },
        .{
            .form = "MOVB loc,#imm,COND",
            .words = &.{ 0x56B0, 0xAB00 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x1234 }}, .z = false },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x00AB }} },
        },
        .{
            .form = "MOVB loc,#imm,COND",
            .words = &.{ 0x56B0, 0xAB00 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x1234 }}, .z = true },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x1234 }} },
        },
        .{
            .form = "MOVB loc,AX.LSB",
            .words = &.{0x3C00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xABCD }}, .acc = 0x1234 },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0xAB34 }} },
        },
        .{
            .form = "MOVH loc,P",
            .words = &.{0x5700},
            .init = .{ .dp = 4, .p = 0x1234_8000, .pm = 0 },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x2469 }} },
        },
        .{
            .form = "MOVL ACC,loc",
            .words = &.{0x0600},
            .init = .{ .dp = 4, .mem = data32(0x8000_0001) },
            .expect = .{ .acc = 0x8000_0001, .n = true, .z = false },
        },
        .{
            .form = "MOVL P,ACC",
            .words = &.{0xFF5A},
            .init = .{ .acc = 0x1234_5678, .p = 0 },
            .expect = .{ .p = 0x1234_5678 },
        },
        .{
            .form = "MOVL P,loc",
            .words = &.{0xA300},
            .init = .{ .dp = 4, .mem = data32(0x8765_4321) },
            .expect = .{ .p = 0x8765_4321 },
        },
        .{
            .form = "MOVL XARn,#imm",
            .words = &.{ 0x7692, 0x3456 },
            .init = .{ .xar = .{ null, null, null, null, null, null, 0xFFFF_FFFF, null } },
            .expect = .{ .xar = .{ null, null, null, null, null, null, 0x0012_3456, null }, .pc = 0x8002 },
        },
        .{
            .form = "MOVL XARn,loc",
            .words = &.{0x8200},
            .init = .{ .dp = 4, .mem = data32(0x8765_4321) },
            .expect = .{ .xar = .{ null, null, null, 0x8765_4321, null, null, null, null } },
        },
        .{
            .form = "MOVL XT,loc",
            .words = &.{0x8700},
            .init = .{ .dp = 4, .mem = data32(0x8765_4321) },
            .expect = .{ .xt = 0x8765_4321 },
        },
        .{
            .form = "MOVL loc,ACC",
            .words = &.{0x1E00},
            .init = .{ .dp = 4, .acc = 0x8765_4321 },
            .expect = .{ .mem = data32(0x8765_4321) },
        },
        .{
            .form = "MOVL loc,ACC,COND",
            .words = &.{ 0x5648, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(0x1111_2222), .acc = 0x8765_4321, .z = false },
            .expect = .{ .mem = data32(0x8765_4321) },
        },
        .{
            .form = "MOVL loc,ACC,COND",
            .words = &.{ 0x5648, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(0x1111_2222), .acc = 0x8765_4321, .z = true },
            .expect = .{ .mem = data32(0x1111_2222) },
        },
        .{
            .form = "MOVL loc,P",
            .words = &.{0xA900},
            .init = .{ .dp = 4, .p = 0x8765_4321 },
            .expect = .{ .mem = data32(0x8765_4321) },
        },
        .{
            .form = "MOVL loc,XARn",
            .words = &.{0x3A00},
            .init = .{ .dp = 4, .xar = .{ 0x0012_3456, null, null, null, null, null, null, null } },
            .expect = .{ .mem = data32(0x0012_3456) },
        },
        .{
            .form = "MOVL loc,XT",
            .words = &.{0xAB00},
            .init = .{ .dp = 4, .xt = 0x8765_4321 },
            .expect = .{ .mem = data32(0x8765_4321) },
        },
        .{
            .form = "MOVP T,loc",
            .words = &.{0x1600},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x1234 }}, .xt = 0x0000_5678, .p = 0x4000_0001, .pm = 0 },
            .expect = .{ .xt = 0x1234_5678, .acc = 0x8000_0002, .n = true, .z = false },
        },
        // All STF flags selected.
        .{
            .form = "MOVST0 flags",
            .words = &.{0xADFF},
            .init = .{ .stf = tf | zf | zi | lvf, .tc = false, .z = false, .n = true, .v = false, .c = true },
            .expect = .{ .tc = true, .z = true, .n = false, .v = true, .c = true },
        },
        // LVF only.
        .{
            .form = "MOVST0 flags",
            .words = &.{0xAD01},
            .init = .{ .stf = tf | zf | lvf, .tc = false, .z = false, .v = false },
            .expect = .{ .tc = false, .z = false, .v = true },
        },
        .{
            .form = "MOVU ACC,loc",
            .words = &.{0x0E00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8000 }}, .sxm = true, .acc = 0xFFFF_FFFF },
            .expect = .{ .acc = 0x0000_8000, .n = false, .z = false },
        },
        .{
            .form = "MOVW DP,#imm",
            .words = &.{ 0x761F, 0x1234 },
            .init = .{ .dp = 0 },
            .expect = .{ .dp = 0x1234, .pc = 0x8002 },
        },
        .{
            .form = "MOVZ ARn,loc",
            .words = &.{0x5800},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8001 }}, .xar = .{ 0xFFFF_FFFF, null, null, null, null, null, null, null } },
            .expect = .{ .xar = .{ 0x8001, null, null, null, null, null, null, null } },
        },
        .{
            .form = "MOVZ DP,#imm",
            .words = &.{0xB9FF},
            .init = .{ .dp = 0xFC00 },
            .expect = .{ .dp = 0x01FF },
        },
        .{
            .form = "MPY ACC,T,loc",
            .words = &.{0x1200},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 5 }}, .xt = 0xFFFD_0000 },
            .expect = .{ .acc = 0xFFFF_FFF1, .n = true, .z = false },
        },
        .{
            .form = "MPY P,T,loc",
            .words = &.{0x3300},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x7FFF }}, .xt = 0xFFFD_0000 },
            .expect = .{ .p = 0xFFFE_8003 },
        },
        .{
            .form = "MPYA P,T,loc",
            .words = &.{0x1700},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }}, .xt = 0x0002_0000, .acc = 10, .p = 4, .pm = 1 },
            .expect = .{ .acc = 14, .p = 0xFFFF_FFFE },
        },
        .{
            .form = "MPYB ACC,T,#imm",
            .words = &.{0x3580},
            .init = .{ .xt = 0xFFFE_0000 },
            .expect = .{ .acc = 0xFFFF_FF00, .n = true, .z = false },
        },
        .{
            .form = "MPYB P,T,#imm",
            .words = &.{0x31FF},
            .init = .{ .xt = 0x0100_0000 },
            .expect = .{ .p = 0xFF00 },
        },
        .{
            .form = "MPYU ACC,T,loc",
            .words = &.{0x3600},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }}, .xt = 0xFFFF_0000 },
            .expect = .{ .acc = 0xFFFE_0001, .n = true, .z = false },
        },
        .{
            .form = "MPYU P,T,loc",
            .words = &.{0x3700},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }}, .xt = 0xFFFF_0000 },
            .expect = .{ .p = 0xFFFE_0001 },
        },
        .{
            .form = "MPYXU ACC,T,loc",
            .words = &.{0x3000},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }}, .xt = 0xFFFF_0000 },
            .expect = .{ .acc = 0xFFFF_0001, .n = true, .z = false },
        },
        .{
            .form = "MPYXU P,T,loc",
            .words = &.{0x3200},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }}, .xt = 0xFFFF_0000 },
            .expect = .{ .p = 0xFFFF_0001 },
        },
        .{
            .form = "NASP",
            .words = &.{0x7617},
            .init = .{ .sp = 0x402, .spa = true },
            .expect = .{ .sp = 0x401, .spa = false },
        },
        .{
            .form = "NASP",
            .words = &.{0x7617},
            .init = .{ .sp = 0x402, .spa = false },
            .expect = .{ .sp = 0x402, .spa = false },
        },
        .{
            .form = "NEG ACC",
            .words = &.{0xFF54},
            .init = .{ .acc = 5 },
            .expect = .{ .acc = 0xFFFF_FFFB, .n = true, .z = false, .c = false },
        },
        .{
            .form = "NEG ACC",
            .words = &.{0xFF54},
            .init = .{ .acc = 0x8000_0000, .ovm = true, .v = false },
            .expect = .{ .acc = 0x7FFF_FFFF, .v = true },
        },
        .{
            .form = "NEG AX",
            .words = &.{0xFF5C},
            .init = .{ .acc = 0x1234_0003 },
            .expect = .{ .acc = 0x1234_FFFD, .n = true, .z = false, .c = false },
        },
        .{
            .form = "NEG64 ACC:P",
            .words = &.{0x5658},
            .init = .{ .acc = 0, .p = 1 },
            .expect = .{ .acc = 0xFFFF_FFFF, .p = 0xFFFF_FFFF, .n = true, .z = false },
        },
        .{
            .form = "NEGTC ACC",
            .words = &.{0x5632},
            .init = .{ .acc = 7, .tc = true },
            .expect = .{ .acc = 0xFFFF_FFF9, .n = true },
        },
        .{
            .form = "NEGTC ACC",
            .words = &.{0x5632},
            .init = .{ .acc = 7, .tc = false },
            .expect = .{ .acc = 7 },
        },
        .{
            .form = "NOP",
            .words = &.{0x7700},
            .init = .{ .acc = 0x1234_5678 },
            .expect = .{ .acc = 0x1234_5678, .pc = 0x8001 },
        },
        // loc = *XAR2++.
        .{
            .form = "NOP loc",
            .words = &.{0x7782},
            .init = .{ .xar = .{ null, null, 7, null, null, null, null, null } },
            .expect = .{ .xar = .{ null, null, 8, null, null, null, null, null }, .pc = 0x8001 },
        },
        // XAR2.
        .{
            .form = "NORM ACC,XARn++",
            .words = &.{0xFF7A},
            .init = .{ .acc = 0x2000_0000, .xar = .{ null, null, 7, null, null, null, null, null } },
            .expect = .{ .acc = 0x4000_0000, .tc = false, .xar = .{ null, null, 8, null, null, null, null, null } },
        },
        .{
            .form = "NORM ACC,XARn++",
            .words = &.{0xFF7A},
            .init = .{ .acc = 0x4000_0000, .xar = .{ null, null, 7, null, null, null, null, null }, .tc = false },
            .expect = .{ .acc = 0x4000_0000, .tc = true, .xar = .{ null, null, 7, null, null, null, null, null } },
        },
        // XAR3.
        .{
            .form = "NORM ACC,XARn--",
            .words = &.{0xFF73},
            .init = .{ .acc = 0xE000_0000, .xar = .{ null, null, null, 5, null, null, null, null } },
            .expect = .{ .acc = 0xC000_0000, .tc = false, .n = true, .xar = .{ null, null, null, 4, null, null, null, null } },
        },
        .{
            .form = "NOT ACC",
            .words = &.{0xFF55},
            .init = .{ .acc = 0x0F0F_00FF },
            .expect = .{ .acc = 0xF0F0_FF00, .n = true, .z = false },
        },
        .{
            .form = "NOT AX",
            .words = &.{0xFF5E},
            .init = .{ .acc = 0x1234_00FF },
            .expect = .{ .acc = 0x1234_FF00, .n = true, .z = false },
        },
        .{
            .form = "OR ACC,#imm",
            .words = &.{ 0x3E10, 0x00F0 },
            .init = .{ .acc = 0x8000_0000 },
            .expect = .{ .acc = 0x8000_00F0, .n = true, .z = false, .pc = 0x8002 },
        },
        .{
            .form = "OR ACC,#imm << s",
            .words = &.{ 0x3E1C, 0xF00F },
            .init = .{ .acc = 1 },
            .expect = .{ .acc = 0x0F00_F001, .n = false },
        },
        .{
            .form = "OR ACC,loc",
            .words = &.{0xAF00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8001 }}, .acc = 0x1000_0000, .sxm = true },
            .expect = .{ .acc = 0x1000_8001, .n = false, .z = false },
        },

        .{
            .form = "OR AX,loc",
            .words = &.{0xCA00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8001 }}, .acc = 0x1234_0010 },
            .expect = .{ .acc = 0x1234_8011, .n = true, .z = false },
        },
        .{
            .form = "OR IER,#imm",
            .words = &.{ 0x7623, 0x0110 },
            .init = .{ .ier = 0x0001 },
            .expect = .{ .ier = 0x0111, .pc = 0x8002 },
        },
        .{
            .form = "OR IFR,#imm",
            .words = &.{ 0x7627, 0x0400 },
            .init = .{ .ifr = 0x0002 },
            .expect = .{ .ifr = 0x0402, .pc = 0x8002 },
        },
        .{
            .form = "OR loc,#imm",
            .words = &.{ 0x1A00, 0x0034 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x8200 }} },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x8234 }}, .n = true, .z = false },
        },
        .{
            .form = "OR loc,AX",
            .words = &.{0x9800},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x00F0 }}, .acc = 0xFFFF_0F00 },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x0FF0 }}, .acc = 0xFFFF_0F00, .n = false, .z = false },
        },
        .{
            .form = "ORB AX,#imm",
            .words = &.{0x5081},
            .init = .{ .acc = 0x5678_1200 },
            .expect = .{ .acc = 0x5678_1281 },
        },
        // Stack pops: 16-bit from SP - 1, 32-bit from SP - 2 (low word first).
        .{
            .form = "POP ARn:ARn",
            .words = &.{0x7605},
            .init = .{ .sp = 0x402, .xar = .{ null, null, 0xAAAA_0000, 0xBBBB_0000, null, null, null, null }, .mem = &.{ .{ .addr = 0x400, .value = 0x1111 }, .{ .addr = 0x401, .value = 0x2222 } } },
            .expect = .{ .sp = 0x400, .xar = .{ null, null, 0xAAAA_1111, 0xBBBB_2222, null, null, null, null } },
        },
        .{
            .form = "POP ARnH:ARnH",
            .words = &.{0x0003},
            .init = .{ .sp = 0x402, .xar = .{ 0x0000_1234, 0x0000_5678, null, null, null, null, null, null }, .mem = &.{ .{ .addr = 0x400, .value = 0x1111 }, .{ .addr = 0x401, .value = 0x2222 } } },
            .expect = .{ .sp = 0x400, .xar = .{ 0x1111_1234, 0x2222_5678, null, null, null, null, null, null } },
        },
        .{
            .form = "POP DBGIER",
            .words = &.{0x7612},
            .init = .{ .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0x1234 }} },
            .expect = .{ .sp = 0x400, .dbgier = 0x1234 },
        },
        .{
            .form = "POP DP",
            .words = &.{0x7603},
            .init = .{ .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0x0123 }} },
            .expect = .{ .sp = 0x400, .dp = 0x0123 },
        },
        // ST1 = 0x181B: INTM, DBGM, VMAP, SPA, M0M1MAP, XF.
        .{
            .form = "POP DP:STn",
            .words = &.{0x7601},
            .init = .{ .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x181B }, .{ .addr = 0x401, .value = 0x0123 } } },
            .expect = .{ .sp = 0x400, .dp = 0x0123, .spa = true, .xf = true, .intm = true, .vmap = true },
        },
        .{
            .form = "POP IFR",
            .words = &.{0x0002},
            .init = .{ .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0x0101 }} },
            .expect = .{ .sp = 0x400, .ifr = 0x0101 },
        },
        .{
            .form = "POP P",
            .words = &.{0x7611},
            .init = .{ .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x5678 }, .{ .addr = 0x401, .value = 0x1234 } } },
            .expect = .{ .sp = 0x400, .p = 0x1234_5678 },
        },
        // RB with RA clear: no repeat block armed.
        .{
            .form = "POP RB",
            .words = &.{0xFFF1},
            .init = .{ .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x4567 }, .{ .addr = 0x401, .value = 0x0123 } } },
            .expect = .{ .sp = 0x400, .rb = 0x0123_4567 },
        },
        .{
            .form = "POP RPC",
            .words = &.{0x0007},
            .init = .{ .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x1234 }, .{ .addr = 0x401, .value = 0x0003 } } },
            .expect = .{ .sp = 0x400, .rpc = 0x3_1234 },
        },
        .{
            .form = "POP STn",
            .words = &.{0x7600},
            .init = .{ .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0x181B }} },
            .expect = .{ .sp = 0x400, .spa = true, .xf = true, .intm = true },
        },
        // ST0 = 0x0D39: SXM, C, Z, N, PM = 2, OVC = 3.
        .{
            .form = "POP T:STn",
            .words = &.{0x7615},
            .init = .{ .sp = 0x402, .xt = 0x0000_5678, .mem = &.{ .{ .addr = 0x400, .value = 0x0D39 }, .{ .addr = 0x401, .value = 0xABCD } } },
            .expect = .{ .sp = 0x400, .xt = 0xABCD_5678, .sxm = true, .ovm = false, .tc = false, .c = true, .z = true, .n = true, .v = false, .pm = 2, .ovc = 3 },
        },
        .{
            .form = "POP loc",
            .words = &.{0x2A00},
            .init = .{ .dp = 4, .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0xBEEF }} },
            .expect = .{ .sp = 0x400, .mem = &.{.{ .addr = data, .value = 0xBEEF }} },
        },
        .{
            .form = "PREAD loc,loc",
            .words = &.{0x2400},
            .init = .{ .dp = 4, .xar = xars(7, prog), .mem = &.{.{ .addr = prog, .value = 0x1234 }} },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x1234 }}, .xar = xars(7, prog) },
        },
        // Stack pushes: 16-bit to SP, 32-bit to SP and SP + 1 (low word first).
        .{
            .form = "PUSH ARn:ARn",
            .words = &.{0x760C},
            .init = .{ .sp = 0x400, .xar = .{ null, null, null, null, 0xAAAA_1111, 0xBBBB_2222, null, null } },
            .expect = .{ .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x1111 }, .{ .addr = 0x401, .value = 0x2222 } } },
        },
        .{
            .form = "PUSH ARnH:ARnH",
            .words = &.{0x0005},
            .init = .{ .sp = 0x400, .xar = .{ 0x1111_AAAA, 0x2222_BBBB, null, null, null, null, null, null } },
            .expect = .{ .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x1111 }, .{ .addr = 0x401, .value = 0x2222 } } },
        },
        .{
            .form = "PUSH DBGIER",
            .words = &.{0x760E},
            .init = .{ .sp = 0x400, .dbgier = 0x1234 },
            .expect = .{ .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0x1234 }} },
        },
        .{
            .form = "PUSH DP",
            .words = &.{0x760B},
            .init = .{ .sp = 0x400, .dp = 0x0123 },
            .expect = .{ .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0x0123 }} },
        },
        // ST1 = 0x081B: reset value (INTM, DBGM, VMAP, M0M1MAP) with SPA.
        .{
            .form = "PUSH DP:STn",
            .words = &.{0x7609},
            .init = .{ .sp = 0x400, .dp = 0x0123, .spa = true },
            .expect = .{ .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x081B }, .{ .addr = 0x401, .value = 0x0123 } } },
        },
        .{
            .form = "PUSH IFR",
            .words = &.{0x760A},
            .init = .{ .sp = 0x400, .ifr = 0x0101 },
            .expect = .{ .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0x0101 }} },
        },
        .{
            .form = "PUSH P",
            .words = &.{0x761D},
            .init = .{ .sp = 0x400, .p = 0x1234_5678 },
            .expect = .{ .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x5678 }, .{ .addr = 0x401, .value = 0x1234 } } },
        },
        .{
            .form = "PUSH RB",
            .words = &.{0xFFF0},
            .init = .{ .sp = 0x400, .rb = 0x0123_4567 },
            .expect = .{ .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x4567 }, .{ .addr = 0x401, .value = 0x0123 } } },
        },
        .{
            .form = "PUSH RPC",
            .words = &.{0x0004},
            .init = .{ .sp = 0x400, .rpc = 0x3_1234 },
            .expect = .{ .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x1234 }, .{ .addr = 0x401, .value = 0x0003 } } },
        },
        // ST1 = 0x180B: reset value with XF.
        .{
            .form = "PUSH STn",
            .words = &.{0x7608},
            .init = .{ .sp = 0x400, .xf = true },
            .expect = .{ .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0x180B }} },
        },
        // ST0 = 0x0109: SXM, C, PM = 2.
        .{
            .form = "PUSH T:STn",
            .words = &.{0x7619},
            .init = .{ .sp = 0x400, .xt = 0xABCD_5678, .sxm = true, .c = true, .pm = 2 },
            .expect = .{ .sp = 0x402, .mem = &.{ .{ .addr = 0x400, .value = 0x0109 }, .{ .addr = 0x401, .value = 0xABCD } } },
        },
        .{
            .form = "PUSH loc",
            .words = &.{0x2200},
            .init = .{ .dp = 4, .sp = 0x400, .mem = &.{.{ .addr = data, .value = 0xBEEF }} },
            .expect = .{ .sp = 0x401, .mem = &.{.{ .addr = 0x400, .value = 0xBEEF }} },
        },
        .{
            .form = "PWRITE loc,loc",
            .words = &.{0x2600},
            .init = .{ .dp = 4, .xar = xars(7, prog), .mem = &.{.{ .addr = data, .value = 0x1234 }} },
            .expect = .{ .mem = &.{.{ .addr = prog, .value = 0x1234 }}, .xar = xars(7, prog) },
        },
        // Unsigned 0xFFFF_FFFF times 2: upper half 1 (-1 if signed).
        .{
            .form = "QMPYUL P,XT,loc",
            .words = &.{ 0x5647, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(2), .xt = 0xFFFF_FFFF },
            .expect = .{ .p = 1, .xt = 0xFFFF_FFFF },
        },
        .{
            .form = "ROL ACC",
            .words = &.{0xFF53},
            .init = .{ .acc = 0x8000_0001, .c = false },
            .expect = .{ .acc = 0x0000_0002, .c = true, .n = false, .z = false },
        },
        .{
            .form = "ROR ACC",
            .words = &.{0xFF52},
            .init = .{ .acc = 0x0000_0001, .c = true },
            .expect = .{ .acc = 0x8000_0000, .c = true, .n = true, .z = false },
        },
        // RPT #3 || ROL ACC: 4 rotations.
        .{
            .form = "RPT #imm",
            .words = &.{ 0xF603, 0xFF53 },
            .init = .{ .acc = 1, .c = false },
            .expect = .{ .acc = 0x10, .c = false, .pc = 0x8002 },
            .steps = 2,
        },
        .{
            .form = "RPT loc",
            .words = &.{ 0xF700, 0xFF53 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 3 }}, .acc = 1, .c = false },
            .expect = .{ .acc = 0x10, .c = false, .pc = 0x8002 },
            .steps = 2,
        },
        // RPTB over a 9-word block of ADDB ACC,#1 with RC = 1: two passes, then falls through.
        .{
            .form = "RPTB #imm,#imm",
            .words = &[_]u16{ 0xB589, 0x0001 } ++ @as([9]u16, @splat(0x0901)),
            .init = .{ .acc = 0 },
            .expect = .{ .acc = 18, .pc = 0x800B },
            .steps = 19,
        },
        .{
            .form = "RPTB #imm,loc",
            .words = &[_]u16{ 0xB509, 0x0000 } ++ @as([9]u16, @splat(0x0901)),
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 1 }}, .acc = 0 },
            .expect = .{ .acc = 18, .pc = 0x800B },
            .steps = 19,
        },
        .{
            .form = "SAT ACC",
            .words = &.{0xFF57},
            .init = .{ .acc = 0x1234, .ovc = 2 },
            .expect = .{ .acc = 0x7FFF_FFFF, .v = true, .ovc = 0, .n = false },
        },
        .{
            .form = "SAT ACC",
            .words = &.{0xFF57},
            .init = .{ .acc = 0x1234, .ovc = -1 },
            .expect = .{ .acc = 0x8000_0000, .v = true, .ovc = 0, .n = true },
        },
        .{
            .form = "SAT64 ACC:P",
            .words = &.{0x563E},
            .init = .{ .acc = 0x1234, .p = 0x5678, .ovc = 1 },
            .expect = .{ .acc = 0x7FFF_FFFF, .p = 0xFFFF_FFFF, .v = true, .ovc = 0 },
        },
        .{
            .form = "SAT64 ACC:P",
            .words = &.{0x563E},
            .init = .{ .acc = 0x1234, .p = 0x5678, .ovc = -2 },
            .expect = .{ .acc = 0x8000_0000, .p = 0, .v = true, .ovc = 0 },
        },
        // SB 5,EQ taken and not taken.
        .{
            .form = "SB addr,COND",
            .words = &.{0x6105},
            .init = .{ .z = true },
            .expect = .{ .pc = 0x8005 },
        },
        .{
            .form = "SB addr,COND",
            .words = &.{0x6105},
            .init = .{ .z = false },
            .expect = .{ .pc = 0x8001 },
        },
        // SFR ACC,4.
        .{
            .form = "SFR ACC,addr",
            .words = &.{0xFF43},
            .init = .{ .acc = 0x8000_0018, .sxm = false },
            .expect = .{ .acc = 0x0800_0001, .c = true, .n = false },
        },
        .{
            .form = "SFR ACC,addr",
            .words = &.{0xFF43},
            .init = .{ .acc = 0x8000_0018, .sxm = true },
            .expect = .{ .acc = 0xF800_0001, .c = true, .n = true },
        },
        // SPM -5: PM = 6.
        .{
            .form = "SPM #imm",
            .words = &.{0xFF6E},
            .init = .{ .pm = 0 },
            .expect = .{ .pm = 6 },
        },
        .{
            .form = "SUB ACC,#imm",
            .words = &.{ 0xFF00, 0x0005 },
            .init = .{ .acc = 3 },
            .expect = .{ .acc = 0xFFFF_FFFE, .c = false, .n = true, .z = false, .pc = 0x8002 },
        },
        .{
            .form = "SUB ACC,#imm",
            .words = &.{ 0xFF00, 0x0001 },
            .init = .{ .acc = 0x8000_0000, .ovm = false },
            .expect = .{ .acc = 0x7FFF_FFFF, .c = true, .v = true, .n = false },
        },
        .{
            .form = "SUB ACC,#imm << s",
            .words = &.{ 0xFF04, 0x0001 },
            .init = .{ .acc = 0x100 },
            .expect = .{ .acc = 0xF0, .c = true, .n = false },
        },
        .{
            .form = "SUB ACC,loc",
            .words = &.{ 0x5600, 0x0000 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }}, .acc = 0x10, .sxm = true },
            .expect = .{ .acc = 0x11, .c = false },
        },
        .{
            .form = "SUB AX,loc",
            .words = &.{0x9E00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 7 }}, .acc = 0x1234_0005 },
            .expect = .{ .acc = 0x1234_FFFE, .c = false, .n = true, .z = false },
        },
        .{
            .form = "SUB loc,AX",
            .words = &.{0x7400},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 7 }}, .acc = 0x1234_0005 },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 2 }}, .acc = 0x1234_0005, .c = true, .n = false },
        },
        .{
            .form = "SUBB ACC,#imm",
            .words = &.{0x1905},
            .init = .{ .acc = 3 },
            .expect = .{ .acc = 0xFFFF_FFFE, .c = false, .n = true },
        },
        .{
            .form = "SUBB SP,#imm",
            .words = &.{0xFE85},
            .init = .{ .sp = 0x410 },
            .expect = .{ .sp = 0x40B },
        },
        // SUBB XAR2,#5.
        .{
            .form = "SUBB XARn,#imm",
            .words = &.{0xDA85},
            .init = .{ .xar = xars(2, 0x0001_0002) },
            .expect = .{ .xar = xars(2, 0x0000_FFFD) },
        },
        // ACC - [loc32] - ~C.
        .{
            .form = "SUBBL ACC,loc",
            .words = &.{ 0x5654, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(3), .acc = 0x10, .c = false },
            .expect = .{ .acc = 0xC, .c = true, .n = false },
        },
        // Division step: subtract [loc16] << 15 if it fits, quotient bit in ACC(0).
        .{
            .form = "SUBCU ACC,loc",
            .words = &.{0x1F00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 2 }}, .acc = 0x0004_0000 },
            .expect = .{ .acc = 0x0006_0001 },
        },
        .{
            .form = "SUBCU ACC,loc",
            .words = &.{0x1F00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 2 }}, .acc = 0x0000_8000 },
            .expect = .{ .acc = 0x0001_0000 },
        },
        // ACC:P shifted left by one; [loc32] subtracted from ACC if it fits, P(0) = 1.
        .{
            .form = "SUBCUL ACC,loc",
            .words = &.{ 0x5617, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(0x15), .acc = 0x10, .p = 0x8000_0001 },
            .expect = .{ .acc = 0xC, .p = 3 },
        },
        .{
            .form = "SUBCUL ACC,loc",
            .words = &.{ 0x5617, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(0x30), .acc = 0x10, .p = 0x8000_0001 },
            .expect = .{ .acc = 0x21, .p = 2 },
        },
        .{
            .form = "SUBL ACC,loc",
            .words = &.{0x0300},
            .init = .{ .dp = 4, .mem = data32(1), .acc = 0x0001_0000 },
            .expect = .{ .acc = 0xFFFF, .c = true, .v = false, .n = false },
        },
        .{
            .form = "SUBL ACC,loc",
            .words = &.{0x0300},
            .init = .{ .dp = 4, .mem = data32(1), .acc = 0x8000_0000, .ovm = false },
            .expect = .{ .acc = 0x7FFF_FFFF, .c = true, .v = true, .n = false },
        },
        .{
            .form = "SUBL loc,ACC",
            .words = &.{ 0x5641, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(0x0001_0000), .acc = 1 },
            .expect = .{ .mem = data32(0xFFFF), .acc = 1, .c = true, .n = false, .z = false },
        },
        .{
            .form = "SUBU ACC,loc",
            .words = &.{0x0100},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }}, .acc = 0x0001_0000, .sxm = true },
            .expect = .{ .acc = 1, .c = true, .n = false },
        },
        .{
            .form = "SUBUL P,loc",
            .words = &.{ 0x565D, 0x0000 },
            .init = .{ .dp = 4, .mem = data32(3), .p = 0x10 },
            .expect = .{ .p = 0xD, .c = true },
        },
        // TBIT @0x0,#3.
        .{
            .form = "TBIT loc,#imm",
            .words = &.{0x4300},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x0008 }}, .tc = false },
            .expect = .{ .tc = true },
        },
        .{
            .form = "TBIT loc,#imm",
            .words = &.{0x4300},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFF7 }}, .tc = true },
            .expect = .{ .tc = false },
        },
        .{
            .form = "TEST ACC",
            .words = &.{0xFF58},
            .init = .{ .acc = 0, .z = false, .n = true },
            .expect = .{ .acc = 0, .z = true, .n = false },
        },
        .{
            .form = "TEST ACC",
            .words = &.{0xFF58},
            .init = .{ .acc = 0x8000_0000, .z = true },
            .expect = .{ .acc = 0x8000_0000, .z = false, .n = true },
        },
        // TRAP #20 (USER1): vector at 0x28 with VMAP = 0. SP + 1, then context save
        // from 0x400 (32-bit aligned):
        // T:ST0, AH:AL, PH:PL, AR1:AR0, DP:ST1, DBGSTAT:IER, return PC.
        .{
            .form = "TRAP #imm",
            .words = &.{0x0034},
            .init = .{
                .vmap = false,
                .intm = false,
                .sp = 0x400,
                .xt = 0xABCD_0000,
                .acc = 0x1111_2222,
                .p = 0x3333_4444,
                .dp = 0x0123,
                .mem = &.{ .{ .addr = 0x28, .value = 0x9000 }, .{ .addr = 0x29, .value = 0 } },
            },
            .expect = .{
                .pc = 0x9000,
                .sp = 0x40F,
                .intm = true,
                .mem = &.{
                    .{ .addr = 0x401, .value = 0xABCD },
                    .{ .addr = 0x402, .value = 0x2222 },
                    .{ .addr = 0x403, .value = 0x1111 },
                    .{ .addr = 0x404, .value = 0x4444 },
                    .{ .addr = 0x405, .value = 0x3333 },
                    .{ .addr = 0x409, .value = 0x0123 },
                    .{ .addr = 0x40C, .value = 0x8001 },
                    .{ .addr = 0x40D, .value = 0 },
                },
            },
        },
        // MOVL *(0:0x0200),@0x0 and MOVL @0x0,*(0:0x0200).
        .{
            .form = "VMOV32 loc,loc",
            .words = &.{ 0xBD00, 0x0200 },
            .init = .{ .dp = 4, .mem = data32(0x1234_5678) },
            .expect = .{ .mem = &.{ .{ .addr = 0x200, .value = 0x5678 }, .{ .addr = 0x201, .value = 0x1234 } }, .pc = 0x8002 },
        },
        .{
            .form = "VMOV32 loc,loc",
            .words = &.{ 0xBF00, 0x0200 },
            .init = .{ .dp = 4, .mem = &.{ .{ .addr = 0x200, .value = 0x5678 }, .{ .addr = 0x201, .value = 0x1234 } } },
            .expect = .{ .mem = data32(0x1234_5678), .pc = 0x8002 },
        },
        .{
            .form = "XOR ACC,loc",
            .words = &.{0xB700},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x0F0F }}, .acc = 0x1234_00FF },
            .expect = .{ .acc = 0x1234_0FF0, .n = false, .z = false },
        },
        .{
            .form = "XOR AX,loc",
            .words = &.{0x7000},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x80FF }}, .acc = 0x1234_00FF },
            .expect = .{ .acc = 0x1234_8000, .n = true, .z = false },
        },
        .{
            .form = "XOR loc,#imm",
            .words = &.{ 0x1C00, 0x0F0F },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0x00FF }} },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0x0FF0 }}, .n = false, .z = false },
        },
        .{
            .form = "XOR loc,AX",
            .words = &.{0xF200},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }}, .acc = 0x0000_FFFF },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 0 }}, .z = true, .n = false },
        },
        .{
            .form = "XORB AX,#imm",
            .words = &.{0xF0FF},
            .init = .{ .acc = 0x5678_12F0 },
            .expect = .{ .acc = 0x5678_120F },
        },
        .{
            .form = "ZAPA",
            .words = &.{0x5633},
            .init = .{ .acc = 5, .p = 7, .ovc = 3, .z = false, .n = true },
            .expect = .{ .acc = 0, .p = 0, .ovc = 0, .z = true, .n = false },
        },
        // [loc16] = AL - [loc16].
        .{
            .form = "SUBR loc,AX",
            .words = &.{0xEA00},
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 3 }}, .acc = 10 },
            .expect = .{ .mem = &.{.{ .addr = data, .value = 7 }}, .acc = 10, .c = true, .n = false },
        },

        // FPU32 and TMU0 forms.
        .{
            .form = "ABSF32 RnH,RnH",
            .words = &.{ 0xE695, 0x0011 },
            .init = .{ .stf = nf, .rh = regs8(.{.{ 2, flt(-3.0) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(3.0) }}), .stf = 0 },
        },
        // ADDF32 R1H,#0.5,R2H.
        .{
            .form = "ADDF32 RnH,#imm,RnH",
            .words = &.{ 0xE88F, 0xC011 },
            .init = .{ .stf = rndf32, .rh = regs8(.{.{ 2, flt(2.0) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(2.5) }}), .stf = rndf32 },
        },
        // R1H = R2H + R3H.
        .{
            .form = "ADDF32 RnH,RnH,RnH",
            .words = &.{ 0xE710, 0x00D1 },
            .init = .{ .stf = rndf32, .rh = regs8(.{ .{ 2, flt(1.5) }, .{ 3, flt(0.25) } }) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(1.75) }}), .stf = rndf32 },
        },
        // ADDF32 R1H,R2H,R3H || MOV32 R4H,@0x0.
        .{
            .form = "ADDF32 RnH,RnH,RnH || MOV32 RnH,loc",
            .words = &.{ 0xE316, 0x8C00 },
            .init = .{ .dp = 4, .stf = rndf32, .rh = regs8(.{ .{ 2, flt(2.0) }, .{ 3, flt(3.0) } }), .mem = data32(flt(1.5)) },
            .expect = .{ .rh = regs8(.{ .{ 1, flt(5.0) }, .{ 4, flt(1.5) } }), .stf = rndf32 },
        },
        .{
            .form = "ADDF32 RnH,RnH,RnH || MOV32 loc,RnH",
            .words = &.{ 0xE016, 0x8C00 },
            .init = .{ .dp = 4, .stf = rndf32, .rh = regs8(.{ .{ 2, flt(2.0) }, .{ 3, flt(3.0) }, .{ 4, 0x1234_5678 } }) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(5.0) }}), .mem = data32(0x1234_5678) },
        },
        // CMPF32 R1H,#0.0.
        .{
            .form = "CMPF32 RnH,#imm",
            .words = &.{0xE5A1},
            .init = .{ .stf = zf, .rh = regs8(.{.{ 1, flt(-1.5) }}) },
            .expect = .{ .stf = nf },
        },
        // CMPF32 R1H,#2.0.
        .{
            .form = "CMPF32 RnH,#imm",
            .words = &.{ 0xE812, 0x0001 },
            .init = .{ .stf = nf, .rh = regs8(.{.{ 1, flt(2.0) }}) },
            .expect = .{ .stf = zf },
        },
        .{
            .form = "CMPF32 RnH,RnH",
            .words = &.{ 0xE694, 0x0011 },
            .init = .{ .stf = 0, .rh = regs8(.{ .{ 1, flt(1.0) }, .{ 2, flt(2.0) } }) },
            .expect = .{ .stf = nf },
        },
        .{
            .form = "EISQRTF32 RnH,RnH",
            .words = &.{ 0xE692, 0x0011 },
            .init = .{ .stf = 0, .rh = regs8(.{.{ 2, flt(4.0) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(0.5) }}), .stf = 0 },
        },
        .{
            .form = "F32TOI16 RnH,RnH",
            .words = &.{ 0xE68C, 0x0011 },
            .init = .{ .rh = regs8(.{.{ 2, flt(-2.5) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, i32bits(-2) }}) },
        },
        .{
            .form = "F32TOI16R RnH,RnH",
            .words = &.{ 0xE68C, 0x8011 },
            .init = .{ .rh = regs8(.{.{ 2, flt(-2.75) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, i32bits(-3) }}) },
        },
        .{
            .form = "F32TOI32 RnH,RnH",
            .words = &.{ 0xE688, 0x0011 },
            .init = .{ .rh = regs8(.{.{ 2, flt(-7.5) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, i32bits(-7) }}) },
        },
        .{
            .form = "F32TOUI16 RnH,RnH",
            .words = &.{ 0xE68E, 0x0011 },
            .init = .{ .rh = regs8(.{ .{ 1, 0xFFFF_FFFF }, .{ 2, flt(5.75) } }) },
            .expect = .{ .rh = regs8(.{.{ 1, 5 }}) },
        },
        .{
            .form = "F32TOUI16R RnH,RnH",
            .words = &.{ 0xE68E, 0x8011 },
            .init = .{ .rh = regs8(.{ .{ 1, 0xFFFF_FFFF }, .{ 2, flt(5.75) } }) },
            .expect = .{ .rh = regs8(.{.{ 1, 6 }}) },
        },
        .{
            .form = "F32TOUI32 RnH,RnH",
            .words = &.{ 0xE68A, 0x0011 },
            .init = .{ .rh = regs8(.{.{ 2, flt(3.0e9) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, 3_000_000_000 }}) },
        },
        .{
            .form = "I16TOF32 RnH,RnH",
            .words = &.{ 0xE68D, 0x0011 },
            .init = .{ .rh = regs8(.{.{ 2, 0x1234_FFFE }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(-2.0) }}) },
        },
        .{
            .form = "I16TOF32 RnH,loc",
            .words = &.{ 0xE2C8, 0x0100 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFE }} },
            .expect = .{ .rh = regs8(.{.{ 1, flt(-2.0) }}) },
        },
        .{
            .form = "I32TOF32 RnH,RnH",
            .words = &.{ 0xE689, 0x0011 },
            .init = .{ .rh = regs8(.{.{ 2, i32bits(-5) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(-5.0) }}) },
        },
        .{
            .form = "I32TOF32 RnH,loc",
            .words = &.{ 0xE288, 0x0100 },
            .init = .{ .dp = 4, .mem = data32(i32bits(-5)) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(-5.0) }}) },
        },
        // MACF32 R3H,R2H,R0H,R1H,R5H || MOV32 R4H,@0x0: R3H += R2H, R0H = R1H * R5H.
        .{
            .form = "MACF32 RnH,RnH,RnH,RnH,RnH || MOV32 RnH,loc",
            .words = &.{ 0xE33A, 0x4400 },
            .init = .{ .dp = 4, .stf = rndf32, .rh = regs8(.{ .{ 3, flt(1.0) }, .{ 2, flt(0.5) }, .{ 1, flt(1.5) }, .{ 5, flt(0.25) }, .{ 4, 0 } }), .mem = data32(flt(3.0)) },
            .expect = .{ .rh = regs8(.{ .{ 3, flt(1.5) }, .{ 0, flt(0.375) }, .{ 4, flt(3.0) } }), .stf = rndf32 },
        },
        // MACF32 R7H,R6H,R0H,R1H,R5H || MOV32 R4H,@0x0: R7H += R6H, R0H = R1H * R5H.
        .{
            .form = "MACF32 RnH,RnH,RnH,RnH,RnH || MOV32 RnH,loc",
            .words = &.{ 0xE3CA, 0x4400 },
            .init = .{ .dp = 4, .stf = rndf32, .rh = regs8(.{ .{ 7, flt(1.0) }, .{ 6, flt(0.5) }, .{ 1, flt(1.5) }, .{ 5, flt(0.25) }, .{ 4, 0 } }), .mem = data32(flt(3.0)) },
            .expect = .{ .rh = regs8(.{ .{ 7, flt(1.5) }, .{ 0, flt(0.375) }, .{ 4, flt(3.0) } }), .stf = rndf32 },
        },
        // MAXF32 R1H,#2.0.
        .{
            .form = "MAXF32 RnH,#imm",
            .words = &.{ 0xE822, 0x0001 },
            .init = .{ .stf = 0, .rh = regs8(.{.{ 1, flt(1.0) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(2.0) }}), .stf = nf },
        },
        .{
            .form = "MAXF32 RnH,RnH",
            .words = &.{ 0xE696, 0x0011 },
            .init = .{ .stf = 0, .rh = regs8(.{ .{ 1, flt(1.0) }, .{ 2, flt(2.0) } }) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(2.0) }}), .stf = nf },
        },
        // MAXF32 R1H,R2H || MOV32 R3H,R4H: the move only when R1H takes R2H.
        .{
            .form = "MAXF32 RnH,RnH || MOV32 RnH,RnH",
            .words = &.{ 0xE69C, 0x08D1 },
            .init = .{ .rh = regs8(.{ .{ 1, flt(1.0) }, .{ 2, flt(2.0) }, .{ 3, 0 }, .{ 4, flt(5.0) } }) },
            .expect = .{ .rh = regs8(.{ .{ 1, flt(2.0) }, .{ 3, flt(5.0) } }) },
        },
        // MINF32 R1H,#2.0.
        .{
            .form = "MINF32 RnH,#imm",
            .words = &.{ 0xE832, 0x0001 },
            .init = .{ .stf = nf, .rh = regs8(.{.{ 1, flt(3.0) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(2.0) }}), .stf = 0 },
        },
        .{
            .form = "MINF32 RnH,RnH",
            .words = &.{ 0xE697, 0x0011 },
            .init = .{ .stf = 0, .rh = regs8(.{ .{ 1, flt(1.0) }, .{ 2, flt(2.0) } }) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(1.0) }}), .stf = nf },
        },
        // MINF32 R1H,R2H || MOV32 R3H,R4H: R1H kept, no move.
        .{
            .form = "MINF32 RnH,RnH || MOV32 RnH,RnH",
            .words = &.{ 0xE69D, 0x08D1 },
            .init = .{ .rh = regs8(.{ .{ 1, flt(1.0) }, .{ 2, flt(2.0) }, .{ 3, 0 }, .{ 4, flt(5.0) } }) },
            .expect = .{ .rh = regs8(.{ .{ 1, flt(1.0) }, .{ 3, 0 } }) },
        },
        .{
            .form = "MOV16 loc,RnH",
            .words = &.{ 0xE213, 0x0100 },
            .init = .{ .dp = 4, .rh = regs8(.{.{ 1, 0x1234_5678 }}), .mem = data32(0xFFFF_0000) },
            .expect = .{ .mem = data32(0xFFFF_5678) },
        },
        .{
            .form = "MOV32 RnH,RnH,COND",
            .words = &.{ 0xE6C0, 0x0011 },
            .init = .{ .stf = 0, .rh = regs8(.{ .{ 1, flt(1.0) }, .{ 2, flt(-2.0) } }) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(-2.0) }}), .stf = 0 },
        },
        // EQ with ZF = 0: no move.
        .{
            .form = "MOV32 RnH,RnH,COND",
            .words = &.{ 0xE6C1, 0x0011 },
            .init = .{ .stf = 0, .rh = regs8(.{ .{ 1, flt(1.0) }, .{ 2, flt(-2.0) } }) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(1.0) }}), .stf = 0 },
        },
        .{
            .form = "MOV32 RnH,RnH,COND",
            .words = &.{ 0xE6CF, 0x0011 },
            .init = .{ .stf = zi, .rh = regs8(.{ .{ 1, flt(1.0) }, .{ 2, flt(-2.0) } }) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(-2.0) }}), .stf = nf | ni },
        },
        // Reserved condition: no move.
        .{
            .form = "MOV32 RnH,RnH,loc",
            .words = &.{ 0xE6C6, 0x0011 },
            .init = .{ .rh = regs8(.{ .{ 1, flt(1.0) }, .{ 2, flt(2.0) } }) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(1.0) }}) },
        },
        // MOV32 R1H,@0x0,UNCF.
        .{
            .form = "MOV32 RnH,loc,COND",
            .words = &.{ 0xE2AF, 0x0100 },
            .init = .{ .dp = 4, .stf = zi, .mem = data32(flt(-2.0)) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(-2.0) }}), .stf = nf | ni },
        },
        // MOV32 R1H,@0x0,EQ with ZF = 0: no move.
        .{
            .form = "MOV32 RnH,loc,COND",
            .words = &.{ 0xE2A1, 0x0100 },
            .init = .{ .dp = 4, .stf = 0, .rh = regs8(.{.{ 1, flt(1.0) }}), .mem = data32(flt(-2.0)) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(1.0) }}), .stf = 0 },
        },
        // Reserved condition: no move.
        .{
            .form = "MOV32 RnH,loc,loc",
            .words = &.{ 0xE2A6, 0x0100 },
            .init = .{ .dp = 4, .rh = regs8(.{.{ 1, flt(1.0) }}), .mem = data32(flt(-2.0)) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(1.0) }}) },
        },
        .{
            .form = "MOV32 STF,loc",
            .words = &.{ 0xE280, 0x0000 },
            .init = .{ .dp = 4, .stf = 0, .mem = data32(rndf32 | nf | lvf) },
            .expect = .{ .stf = rndf32 | nf | lvf },
        },
        .{
            .form = "MOV32 loc,RnH",
            .words = &.{ 0xE203, 0x0100 },
            .init = .{ .dp = 4, .rh = regs8(.{.{ 1, 0x1234_5678 }}) },
            .expect = .{ .mem = data32(0x1234_5678) },
        },
        .{
            .form = "MOV32 loc,STF",
            .words = &.{ 0xE200, 0x0000 },
            .init = .{ .dp = 4, .stf = rndf32 | nf },
            .expect = .{ .mem = data32(rndf32 | nf) },
        },
        // MOVXI R1H,#0x9ABC.
        .{
            .form = "MOVXI RnH,#imm",
            .words = &.{ 0xE80C, 0xD5E1 },
            .init = .{ .rh = regs8(.{.{ 1, 0x1234_0000 }}) },
            .expect = .{ .rh = regs8(.{.{ 1, 0x1234_9ABC }}) },
        },
        // MPYF32 R1H,#0.5,R2H.
        .{
            .form = "MPYF32 RnH,#imm,RnH",
            .words = &.{ 0xE84F, 0xC011 },
            .init = .{ .stf = rndf32, .rh = regs8(.{.{ 2, flt(3.0) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(1.5) }}), .stf = rndf32 },
        },
        // R1H = R2H * R3H.
        .{
            .form = "MPYF32 RnH,RnH,RnH",
            .words = &.{ 0xE700, 0x00D1 },
            .init = .{ .stf = rndf32, .rh = regs8(.{ .{ 2, flt(1.5) }, .{ 3, flt(-4.0) } }) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(-6.0) }}), .stf = rndf32 },
        },
        // Overflow: infinity, LVF.
        .{
            .form = "MPYF32 RnH,RnH,RnH",
            .words = &.{ 0xE700, 0x00D1 },
            .init = .{ .stf = rndf32, .rh = regs8(.{ .{ 2, flt(0x1p100) }, .{ 3, flt(0x1p100) } }) },
            .expect = .{ .rh = regs8(.{.{ 1, 0x7F80_0000 }}), .stf = rndf32 | lvf },
        },
        // MPYF32 R1H,R2H,R3H || ADDF32 R4H,R5H,R6H.
        .{
            .form = "MPYF32 RnH,RnH,RnH || ADDF32 RnH,RnH,RnH",
            .words = &.{ 0xE743, 0x58D1 },
            .init = .{ .stf = rndf32, .rh = regs8(.{ .{ 2, flt(2.0) }, .{ 3, flt(3.0) }, .{ 5, flt(1.5) }, .{ 6, flt(0.25) } }) },
            .expect = .{ .rh = regs8(.{ .{ 1, flt(6.0) }, .{ 4, flt(1.75) } }), .stf = rndf32 },
        },
        // MPYF32 R1H,R2H,R3H || MOV32 R4H,@0x0.
        .{
            .form = "MPYF32 RnH,RnH,RnH || MOV32 RnH,loc",
            .words = &.{ 0xE306, 0x8C00 },
            .init = .{ .dp = 4, .stf = rndf32, .rh = regs8(.{ .{ 2, flt(2.0) }, .{ 3, flt(3.0) } }), .mem = data32(flt(1.5)) },
            .expect = .{ .rh = regs8(.{ .{ 1, flt(6.0) }, .{ 4, flt(1.5) } }), .stf = rndf32 },
        },
        .{
            .form = "MPYF32 RnH,RnH,RnH || MOV32 loc,RnH",
            .words = &.{ 0xE006, 0x8C00 },
            .init = .{ .dp = 4, .stf = rndf32, .rh = regs8(.{ .{ 2, flt(2.0) }, .{ 3, flt(3.0) }, .{ 4, 0x1234_5678 } }) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(6.0) }}), .mem = data32(0x1234_5678) },
        },
        // MPYF32 R1H,R2H,R3H || SUBF32 R4H,R5H,R6H.
        .{
            .form = "MPYF32 RnH,RnH,RnH || SUBF32 RnH,RnH,RnH",
            .words = &.{ 0xE753, 0x58D1 },
            .init = .{ .stf = rndf32, .rh = regs8(.{ .{ 2, flt(2.0) }, .{ 3, flt(3.0) }, .{ 5, flt(1.5) }, .{ 6, flt(0.25) } }) },
            .expect = .{ .rh = regs8(.{ .{ 1, flt(6.0) }, .{ 4, flt(1.25) } }), .stf = rndf32 },
        },
        .{
            .form = "NEGF32 RnH,RnH,COND",
            .words = &.{ 0xE6AF, 0x0011 },
            .init = .{ .stf = 0, .rh = regs8(.{.{ 2, flt(2.5) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(-2.5) }}), .stf = nf },
        },
        // EQ with ZF = 0: R1H = R2H.
        .{
            .form = "NEGF32 RnH,RnH,COND",
            .words = &.{ 0xE6A1, 0x0011 },
            .init = .{ .stf = 0, .rh = regs8(.{.{ 2, flt(2.5) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(2.5) }}), .stf = 0 },
        },
        // Reserved condition: R1H = R2H.
        .{
            .form = "NEGF32 RnH,RnH,loc",
            .words = &.{ 0xE6A6, 0x0011 },
            .init = .{ .stf = 0, .rh = regs8(.{.{ 2, flt(2.5) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(2.5) }}), .stf = 0 },
        },
        // SBF 5,EQ.
        .{
            .form = "SBF addr,COND",
            .words = &.{0xEC05},
            .init = .{ .z = true },
            .expect = .{ .pc = 0x8005 },
        },
        .{
            .form = "SBF addr,COND",
            .words = &.{0xEC05},
            .init = .{ .z = false },
            .expect = .{ .pc = 0x8001 },
        },
        // Empty mask: STF unchanged.
        .{
            .form = "SETFLG",
            .words = &.{ 0xE600, 0x0000 },
            .init = .{ .stf = zf | rndf32 },
            .expect = .{ .stf = zf | rndf32 },
        },
        // SETFLG NF=1,ZF=0,RNDF32=1.
        .{
            .form = "SETFLG flags",
            .words = &.{ 0xE610, 0x6204 },
            .init = .{ .stf = zf | lvf },
            .expect = .{ .stf = lvf | nf | rndf32 },
        },
        // SUBF32 R1H,#0.5,R2H: 0.5 - R2H.
        .{
            .form = "SUBF32 RnH,#imm,RnH",
            .words = &.{ 0xE8CF, 0xC011 },
            .init = .{ .stf = rndf32, .rh = regs8(.{.{ 2, flt(2.0) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(-1.5) }}), .stf = rndf32 },
        },
        // R1H = R2H - R3H.
        .{
            .form = "SUBF32 RnH,RnH,RnH",
            .words = &.{ 0xE720, 0x00D1 },
            .init = .{ .stf = rndf32, .rh = regs8(.{ .{ 2, flt(1.0) }, .{ 3, flt(0.25) } }) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(0.75) }}), .stf = rndf32 },
        },
        // SUBF32 R1H,R2H,R3H || MOV32 R4H,@0x0.
        .{
            .form = "SUBF32 RnH,RnH,RnH || MOV32 RnH,loc",
            .words = &.{ 0xE326, 0x8C00 },
            .init = .{ .dp = 4, .stf = rndf32, .rh = regs8(.{ .{ 2, flt(2.0) }, .{ 3, flt(3.0) } }), .mem = data32(flt(1.5)) },
            .expect = .{ .rh = regs8(.{ .{ 1, flt(-1.0) }, .{ 4, flt(1.5) } }), .stf = rndf32 },
        },
        .{
            .form = "SUBF32 RnH,RnH,RnH || MOV32 loc,RnH",
            .words = &.{ 0xE026, 0x8C00 },
            .init = .{ .dp = 4, .stf = rndf32, .rh = regs8(.{ .{ 2, flt(2.0) }, .{ 3, flt(3.0) }, .{ 4, 0x1234_5678 } }) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(-1.0) }}), .mem = data32(0x1234_5678) },
        },
        .{
            .form = "UI16TOF32 RnH,RnH",
            .words = &.{ 0xE68F, 0x0011 },
            .init = .{ .rh = regs8(.{.{ 2, 0x1234_FFFF }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(65535.0) }}) },
        },
        .{
            .form = "UI16TOF32 RnH,loc",
            .words = &.{ 0xE2C4, 0x0100 },
            .init = .{ .dp = 4, .mem = &.{.{ .addr = data, .value = 0xFFFF }} },
            .expect = .{ .rh = regs8(.{.{ 1, flt(65535.0) }}) },
        },
        .{
            .form = "UI32TOF32 RnH,RnH",
            .words = &.{ 0xE68B, 0x0011 },
            .init = .{ .rh = regs8(.{.{ 2, 0x8000_0000 }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(2147483648.0) }}) },
        },
        .{
            .form = "UI32TOF32 RnH,loc",
            .words = &.{ 0xE284, 0x0100 },
            .init = .{ .dp = 4, .mem = data32(0x8000_0000) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(2147483648.0) }}) },
        },
        // Reserved condition: no move.
        .{
            .form = "MOV32 RnL,loc,loc",
            .words = &.{ 0xE296, 0x0100 },
            .init = .{ .dp = 4, .rl = regs8(.{.{ 1, 0x1111_1111 }}), .mem = data32(0x1234_5678) },
            .expect = .{ .rl = regs8(.{.{ 1, 0x1111_1111 }}) },
        },
        .{
            .form = "MOV32 loc,RnL",
            .words = &.{ 0xE202, 0x0100 },
            .init = .{ .dp = 4, .rl = regs8(.{.{ 1, 0x9ABC_DEF0 }}) },
            .expect = .{ .mem = data32(0x9ABC_DEF0) },
        },
        // MOVIZ R1H,#0x1234.
        .{
            .form = "MOVIZ Rn,#imm",
            .words = &.{ 0xE800, 0x91A1 },
            .init = .{ .rh = regs8(.{.{ 1, 0xFFFF_FFFF }}) },
            .expect = .{ .rh = regs8(.{.{ 1, 0x1234_0000 }}) },
        },
        // atan(1) = 1/8 turn.
        .{
            .form = "ATANPUF32 RnH,RnH",
            .words = &.{ 0xE27A, 0x0011 },
            .init = .{ .stf = rndf32, .rh = regs8(.{.{ 2, flt(1.0) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(0.125) }}), .stf = rndf32 },
        },
        .{
            .form = "COSPUF32 RnH,RnH",
            .words = &.{ 0xE279, 0x0011 },
            .init = .{ .stf = rndf32, .rh = regs8(.{.{ 2, flt(0.5) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(-1.0) }}), .stf = rndf32 },
        },
        // 2pi rounded to float, divided by 2pi: 1.0.
        .{
            .form = "DIV2PIF32 RnH,RnH",
            .words = &.{ 0xE271, 0x0011 },
            .init = .{ .stf = rndf32, .rh = regs8(.{.{ 2, 0x40C9_0FDB }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(1.0) }}), .stf = rndf32 },
        },
        // R1H = R2H / R3H.
        .{
            .form = "DIVF32 RnH,RnH,RnH",
            .words = &.{ 0xE274, 0x00D1 },
            .init = .{ .stf = rndf32, .rh = regs8(.{ .{ 2, flt(-3.0) }, .{ 3, flt(0.5) } }) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(-6.0) }}), .stf = rndf32 },
        },
        // Division by zero: infinity, LVF.
        .{
            .form = "DIVF32 RnH,RnH,RnH",
            .words = &.{ 0xE274, 0x00D1 },
            .init = .{ .stf = rndf32, .rh = regs8(.{ .{ 2, flt(1.0) }, .{ 3, 0 } }) },
            .expect = .{ .rh = regs8(.{.{ 1, 0x7F80_0000 }}), .stf = rndf32 | lvf },
        },
        // 2pi rounded to float.
        .{
            .form = "MPY2PIF32 RnH,RnH",
            .words = &.{ 0xE270, 0x0011 },
            .init = .{ .stf = rndf32, .rh = regs8(.{.{ 2, flt(1.0) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, 0x40C9_0FDB }}), .stf = rndf32 },
        },
        // QUADF32 R1H,R2H,R3H,R4H: Y = R3H = 1, X = R4H = -2: quadrant 0.5, Y/X.
        .{
            .form = "QUADF32 RnH,RnH,RnH,RnH",
            .words = &.{ 0xE27C, 0x08D1 },
            .init = .{ .stf = rndf32, .rh = regs8(.{ .{ 3, flt(1.0) }, .{ 4, flt(-2.0) } }) },
            .expect = .{ .rh = regs8(.{ .{ 1, flt(0.5) }, .{ 2, flt(-0.5) } }), .stf = rndf32 },
        },
        // Y = -4, X = 1: quadrant -0.25, -X/Y.
        .{
            .form = "QUADF32 RnH,RnH,RnH,RnH",
            .words = &.{ 0xE27C, 0x08D1 },
            .init = .{ .stf = rndf32, .rh = regs8(.{ .{ 3, flt(-4.0) }, .{ 4, flt(1.0) } }) },
            .expect = .{ .rh = regs8(.{ .{ 1, flt(-0.25) }, .{ 2, flt(0.25) } }), .stf = rndf32 },
        },
        .{
            .form = "SINPUF32 RnH,RnH",
            .words = &.{ 0xE278, 0x0011 },
            .init = .{ .stf = rndf32, .rh = regs8(.{.{ 2, flt(0.25) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(1.0) }}), .stf = rndf32 },
        },
        .{
            .form = "SQRTF32 RnH,RnH",
            .words = &.{ 0xE277, 0x0011 },
            .init = .{ .stf = rndf32, .rh = regs8(.{.{ 2, flt(2.25) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, flt(1.5) }}), .stf = rndf32 },
        },
        // Negative input: 0, LVF.
        .{
            .form = "SQRTF32 RnH,RnH",
            .words = &.{ 0xE277, 0x0011 },
            .init = .{ .stf = rndf32, .rh = regs8(.{.{ 2, flt(-4.0) }}) },
            .expect = .{ .rh = regs8(.{.{ 1, 0 }}), .stf = rndf32 | lvf },
        },
    };
};
