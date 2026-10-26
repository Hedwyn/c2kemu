//! C28x instruction decoder.
//!
//! Turns one or two opcode words into an `Instruction`: the operation and its
//! fields (addressing-mode byte, register selectors, immediates, condition).
//! Decoding is pure: addressing modes are resolved, and memory accessed, only at
//! execution time (`cpu.zig`).
//!
//! Coverage is the subset emitted for `examples/led_blink` (C28x + FPU32 part of
//! FPU64), decoded as in C28x object mode (OBJMODE = 1). Encodings come from the
//! C28x instruction set reference (SPRU430); FPU encodings, which are not in that
//! document, were derived from the TI assembler output (`cl2000`/`dis2000`).
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");

pub const Op = enum {
    // ACC (32-bit) arithmetic and moves.
    add_acc_imm16_shift, // ADD ACC,#16bit<<#0..15
    addb_acc_imm8, // ADDB ACC,#8bit
    subb_acc_imm8, // SUBB ACC,#8bit
    addl_acc_loc32, // ADDL ACC,loc32
    subl_acc_loc32, // SUBL ACC,loc32
    subl_loc32_acc, // SUBL loc32,ACC
    addu_acc_loc16, // ADDU ACC,loc16
    addcu_acc_loc16, // ADDCU ACC,loc16
    subu_acc_loc16, // SUBU ACC,loc16
    subcu_acc_loc16, // SUBCU ACC,loc16
    cmpl_acc_loc32, // CMPL ACC,loc32
    mov_acc_imm16_shift, // MOV ACC,#16bit<<#0..15
    mov_acc_loc16_shift, // MOV ACC,loc16<<#0..16
    movb_acc_imm8, // MOVB ACC,#8bit
    movu_acc_loc16, // MOVU ACC,loc16
    movl_acc_loc32, // MOVL ACC,loc32
    movl_loc32_acc, // MOVL loc32,ACC
    mpyu_acc_t_loc16, // MPYU ACC,T,loc16
    lsl_acc_imm, // LSL ACC,#1..16
    sfr_acc_imm, // SFR ACC,#1..16
    lsll_acc_t, // LSLL ACC,T
    lsrl_acc_t, // LSRL ACC,T
    neg_acc, // NEG ACC
    not_acc, // NOT ACC
    sat_acc, // SAT ACC
    test_acc, // TEST ACC
    norm_acc_xarn, // NORM ACC,XARn++/-- (imm = 1 for ++, 0 for --)

    // AX (AH or AL, selected by `reg`).
    add_ax_loc16, // ADD AX,loc16
    sub_ax_loc16, // SUB AX,loc16
    and_ax_loc16, // AND AX,loc16
    or_ax_loc16, // OR AX,loc16
    xor_ax_loc16, // XOR AX,loc16
    cmp_ax_loc16, // CMP AX,loc16
    mov_ax_loc16, // MOV AX,loc16
    and_ax_loc16_imm16, // AND AX,loc16,#16bit
    addb_ax_imm8s, // ADDB AX,#8bitSigned
    andb_ax_imm8, // ANDB AX,#8bit
    orb_ax_imm8, // ORB AX,#8bit
    cmpb_ax_imm8, // CMPB AX,#8bit
    movb_ax_imm8, // MOVB AX,#8bit
    lsl_ax_imm, // LSL AX,#1..16
    lsr_ax_imm, // LSR AX,#1..16

    // loc16 destination.
    mov_loc16_ax, // MOV loc16,AX
    and_loc16_ax, // AND loc16,AX
    or_loc16_ax, // OR loc16,AX
    add_loc16_imm16s, // ADD loc16,#16bitSigned
    and_loc16_imm16, // AND loc16,#16bitSigned
    or_loc16_imm16, // OR loc16,#16bit
    xor_loc16_imm16, // XOR loc16,#16bit
    mov_loc16_imm16, // MOV loc16,#16bit
    mov_loc16_zero, // MOV loc16,#0
    inc_loc16, // INC loc16
    tbit_loc16_bit, // TBIT loc16,#bit
    mov_loc16_arn, // MOV loc16,ARn
    movb_loc16_imm8_cond, // MOVB loc16,#8bit,COND
    mov_loc16_acc_shift, // MOV loc16,ACC<<#1..8
    movh_loc16_p, // MOVH loc16,P
    mov_abs16_loc16, // MOV *(0:16bit),loc16
    mov_loc16_abs16, // MOV loc16,*(0:16bit)

    // Auxiliary registers.
    movl_xarn_loc32, // MOVL XARn,loc32
    movl_loc32_xarn, // MOVL loc32,XARn
    movl_xarn_imm22, // MOVL XARn,#22bit
    movb_xarn_imm8, // MOVB XARn,#8bit
    movb_arn_imm8, // MOVB AR6/7,#8bit
    movz_arn_loc16, // MOVZ ARn,loc16
    addb_xarn_imm7, // ADDB XARn,#7bit
    subb_xarn_imm7, // SUBB XARn,#7bit

    // P, XT.
    mov_pl_loc16, // MOV PL,loc16
    mov_ph_loc16, // MOV PH,loc16
    mov_t_loc16, // MOV T,loc16
    movl_p_loc32, // MOVL P,loc32
    movl_loc32_p, // MOVL loc32,P
    movl_p_acc, // MOVL P,ACC

    // SP, DP.
    addb_sp_imm7, // ADDB SP,#7bit
    subb_sp_imm7, // SUBB SP,#7bit
    asp, // ASP
    movw_dp_imm16, // MOVW DP,#16bit
    movz_dp_imm10, // MOVZ DP,#10bit

    // Status and modes.
    setc_mode, // SETC mode (imm = ST0/ST1 bit mask)
    clrc_mode, // CLRC mode
    clrc_amode, // CLRC AMODE
    setc_objmode, // SETC OBJMODE
    setc_m0m1map, // SETC M0M1MAP
    spm, // SPM shift (imm = PM field)
    eallow, // EALLOW
    edis, // EDIS

    // Program flow.
    lb_imm22, // LB 22bit
    lcr_imm22, // LCR #22bit
    lcr_xarn, // LCR *XARn
    lretr, // LRETR
    b_cond, // B 16bitOffset,COND
    bf_cond, // BF 16bitOffset,COND
    sb_cond, // SB 8bitOffset,COND
    banz, // BANZ 16bitOffset,ARn--
    rpt_imm8, // RPT #8bit
    nop, // NOP {*ind}
    estop0, // ESTOP0

    // FPU (single precision subset of FPU64).
    mov32_rah_mem32, // MOV32 RaH,mem32{,CNDF}
    mov32_mem32_rah, // MOV32 mem32,RaH
    mov32_rah_reg, // MOV32 RaH,ACC/XARn/XT
    mov32_reg_rah, // MOV32 ACC/XARn/XT,RaH
    ui32tof32_rah_mem32, // UI32TOF32 RaH,mem32
    f32toui32, // F32TOUI32 RaH,RbH
    addf32_imm, // ADDF32 RaH,#16FHi,RbH
    mpyf32_imm, // MPYF32 RaH,#16FHi,RbH
    mpyf32, // MPYF32 RaH,RbH,RcH
    subf32, // SUBF32 RaH,RbH,RcH
    cmpf32_imm, // CMPF32 RaH,#16FHi
    cmpf32, // CMPF32 RaH,RbH
    moviz, // MOVIZ RaH,#16FHi
    movst0, // MOVST0 FLAG (imm = flag mask)
    setflg, // SETFLG FLAG,VALUE (imm = mask << 16 | value)

    /// TI mnemonic, as printed by `dis2000`.
    pub fn mnemonic(op: Op) []const u8 {
        return switch (op) {
            .add_acc_imm16_shift, .add_ax_loc16, .add_loc16_imm16s => "ADD",
            .addb_acc_imm8, .addb_ax_imm8s, .addb_xarn_imm7, .addb_sp_imm7 => "ADDB",
            .subb_acc_imm8, .subb_xarn_imm7, .subb_sp_imm7 => "SUBB",
            .addl_acc_loc32 => "ADDL",
            .subl_acc_loc32, .subl_loc32_acc => "SUBL",
            .addu_acc_loc16 => "ADDU",
            .addcu_acc_loc16 => "ADDCU",
            .subu_acc_loc16 => "SUBU",
            .subcu_acc_loc16 => "SUBCU",
            .cmpl_acc_loc32 => "CMPL",
            .mov_acc_imm16_shift,
            .mov_acc_loc16_shift,
            .mov_ax_loc16,
            .mov_loc16_ax,
            .mov_loc16_imm16,
            .mov_loc16_zero,
            .mov_loc16_arn,
            .mov_loc16_acc_shift,
            .mov_abs16_loc16,
            .mov_loc16_abs16,
            .mov_pl_loc16,
            .mov_ph_loc16,
            .mov_t_loc16,
            => "MOV",
            .movb_acc_imm8, .movb_ax_imm8, .movb_loc16_imm8_cond, .movb_xarn_imm8, .movb_arn_imm8 => "MOVB",
            .movu_acc_loc16 => "MOVU",
            .movl_acc_loc32,
            .movl_loc32_acc,
            .movl_xarn_loc32,
            .movl_loc32_xarn,
            .movl_xarn_imm22,
            .movl_p_loc32,
            .movl_loc32_p,
            .movl_p_acc,
            => "MOVL",
            .mpyu_acc_t_loc16 => "MPYU",
            .lsl_acc_imm, .lsl_ax_imm => "LSL",
            .sfr_acc_imm => "SFR",
            .lsll_acc_t => "LSLL",
            .lsrl_acc_t => "LSRL",
            .neg_acc => "NEG",
            .not_acc => "NOT",
            .sat_acc => "SAT",
            .test_acc => "TEST",
            .norm_acc_xarn => "NORM",
            .sub_ax_loc16 => "SUB",
            .and_ax_loc16, .and_ax_loc16_imm16, .and_loc16_ax, .and_loc16_imm16 => "AND",
            .or_ax_loc16, .or_loc16_ax, .or_loc16_imm16 => "OR",
            .xor_ax_loc16, .xor_loc16_imm16 => "XOR",
            .cmp_ax_loc16 => "CMP",
            .andb_ax_imm8 => "ANDB",
            .orb_ax_imm8 => "ORB",
            .cmpb_ax_imm8 => "CMPB",
            .lsr_ax_imm => "LSR",
            .inc_loc16 => "INC",
            .tbit_loc16_bit => "TBIT",
            .movh_loc16_p => "MOVH",
            .movz_arn_loc16, .movz_dp_imm10 => "MOVZ",
            .asp => "ASP",
            .movw_dp_imm16 => "MOVW",
            .setc_mode, .setc_objmode, .setc_m0m1map => "SETC",
            .clrc_mode, .clrc_amode => "CLRC",
            .spm => "SPM",
            .eallow => "EALLOW",
            .edis => "EDIS",
            .lb_imm22 => "LB",
            .lcr_imm22, .lcr_xarn => "LCR",
            .lretr => "LRETR",
            .b_cond => "B",
            .bf_cond => "BF",
            .sb_cond => "SB",
            .banz => "BANZ",
            .rpt_imm8 => "RPT",
            .nop => "NOP",
            .estop0 => "ESTOP0",
            .mov32_rah_mem32, .mov32_mem32_rah, .mov32_rah_reg, .mov32_reg_rah => "MOV32",
            .ui32tof32_rah_mem32 => "UI32TOF32",
            .f32toui32 => "F32TOUI32",
            .addf32_imm => "ADDF32",
            .mpyf32_imm, .mpyf32 => "MPYF32",
            .subf32 => "SUBF32",
            .cmpf32_imm, .cmpf32 => "CMPF32",
            .moviz => "MOVIZ",
            .movst0 => "MOVST0",
            .setflg => "SETFLG",
        };
    }

    /// Whether the operation can follow `RPT`. Other operations execute once and
    /// cancel the repeat.
    pub fn repeatable(op: Op) bool {
        return switch (op) {
            .addl_acc_loc32,
            .addu_acc_loc16,
            .subu_acc_loc16,
            .subcu_acc_loc16,
            .lsl_acc_imm,
            .sfr_acc_imm,
            .norm_acc_xarn,
            .mov_loc16_ax,
            .mov_loc16_imm16,
            .mov_loc16_zero,
            .mov_loc16_acc_shift,
            .movh_loc16_p,
            .mov_abs16_loc16,
            .mov_loc16_abs16,
            .nop,
            => true,
            else => false,
        };
    }
};

pub const Instruction = struct {
    op: Op,
    /// Length in 16-bit words.
    size: u2 = 1,
    /// loc16/loc32 addressing-mode byte.
    loc: u8 = 0,
    /// First register selector: AX (0 = AL, 1 = AH), ARn/XARn index or RaH index.
    reg: u3 = 0,
    /// Second FPU register (RbH).
    reg2: u3 = 0,
    /// Third FPU register (RcH).
    reg3: u3 = 0,
    /// Immediate value, absolute address or raw branch offset, as encoded.
    imm: u32 = 0,
    shift: u5 = 0,
    cond: u4 = 0,
};

/// Decodes the instruction starting with word `w0`. `w1` is the following word,
/// only used by two-word instructions. Returns null for opcodes outside the
/// supported subset.
pub fn decode(w0: u16, w1: u16) ?Instruction {
    const hi: u8 = @truncate(w0 >> 8);
    const lo: u8 = @truncate(w0);
    const a: u3 = @truncate(hi & 1);
    const n: u3 = @truncate(hi);

    return switch (hi) {
        0x00 => switch (lo) {
            0x06 => .{ .op = .lretr },
            0x08...0x0F => .{ .op = .banz, .size = 2, .reg = @truncate(lo), .imm = w1 },
            0x40...0x7F => .{ .op = .lb_imm22, .size = 2, .imm = imm22(lo, w1) },
            else => null,
        },
        0x01 => .{ .op = .subu_acc_loc16, .loc = lo },
        0x02 => .{ .op = .movb_acc_imm8, .imm = lo },
        0x03 => .{ .op = .subl_acc_loc32, .loc = lo },
        0x06 => .{ .op = .movl_acc_loc32, .loc = lo },
        0x07 => .{ .op = .addl_acc_loc32, .loc = lo },
        0x08 => .{ .op = .add_loc16_imm16s, .size = 2, .loc = lo, .imm = w1 },
        0x09 => .{ .op = .addb_acc_imm8, .imm = lo },
        0x0A => .{ .op = .inc_loc16, .loc = lo },
        0x0C => .{ .op = .addcu_acc_loc16, .loc = lo },
        0x0D => .{ .op = .addu_acc_loc16, .loc = lo },
        0x0E => .{ .op = .movu_acc_loc16, .loc = lo },
        0x0F => .{ .op = .cmpl_acc_loc32, .loc = lo },
        0x18 => .{ .op = .and_loc16_imm16, .size = 2, .loc = lo, .imm = w1 },
        0x19 => .{ .op = .subb_acc_imm8, .imm = lo },
        0x1A => .{ .op = .or_loc16_imm16, .size = 2, .loc = lo, .imm = w1 },
        0x1C => .{ .op = .xor_loc16_imm16, .size = 2, .loc = lo, .imm = w1 },
        0x1E => .{ .op = .movl_loc32_acc, .loc = lo },
        0x1F => .{ .op = .subcu_acc_loc16, .loc = lo },
        0x25 => .{ .op = .mov_acc_loc16_shift, .loc = lo, .shift = 16 },
        0x27 => .{ .op = .mov_pl_loc16, .loc = lo },
        0x28 => .{ .op = .mov_loc16_imm16, .size = 2, .loc = lo, .imm = w1 },
        0x29 => .{ .op = .clrc_mode, .imm = lo },
        0x2B => .{ .op = .mov_loc16_zero, .loc = lo },
        0x2D => .{ .op = .mov_t_loc16, .loc = lo },
        0x2F => .{ .op = .mov_ph_loc16, .loc = lo },
        0x36 => .{ .op = .mpyu_acc_t_loc16, .loc = lo },
        0x3B => .{ .op = .setc_mode, .imm = lo },
        0x3E => switch (lo) {
            0x60...0x67 => .{ .op = .lcr_xarn, .reg = @truncate(lo) },
            else => null,
        },
        0x40...0x4F => .{ .op = .tbit_loc16_bit, .loc = lo, .imm = hi & 0xF },
        0x50, 0x51 => .{ .op = .orb_ax_imm8, .reg = a, .imm = lo },
        0x52, 0x53 => .{ .op = .cmpb_ax_imm8, .reg = a, .imm = lo },
        0x54, 0x55 => .{ .op = .cmp_ax_loc16, .reg = a, .loc = lo },
        0x56 => decode56(lo, w1),
        0x57 => .{ .op = .movh_loc16_p, .loc = lo },
        0x58...0x5D => .{ .op = .movz_arn_loc16, .reg = n, .loc = lo },
        0x60...0x6F => .{ .op = .sb_cond, .cond = @truncate(hi), .imm = lo },
        0x70, 0x71 => .{ .op = .xor_ax_loc16, .reg = a, .loc = lo },
        0x76 => switch (lo) {
            0x1A => .{ .op = .edis },
            0x1B => .{ .op = .asp },
            0x1F => .{ .op = .movw_dp_imm16, .size = 2, .imm = w1 },
            0x22 => .{ .op = .eallow },
            0x25 => .{ .op = .estop0 },
            0x40...0x7F => .{ .op = .lcr_imm22, .size = 2, .imm = imm22(lo, w1) },
            0x80...0xFF => .{ .op = .movl_xarn_imm22, .size = 2, .reg = if (lo & 0x40 == 0) 6 else 7, .imm = imm22(lo, w1) },
            else => null,
        },
        0x77 => .{ .op = .nop, .loc = lo },
        0x78...0x7F => .{ .op = .mov_loc16_arn, .reg = n, .loc = lo },
        0x80 => .{ .op = .movz_arn_loc16, .reg = 7, .loc = lo },
        0x88 => .{ .op = .movz_arn_loc16, .reg = 6, .loc = lo },
        0x82, 0x83, 0x86, 0x8A, 0x8B, 0x8E, 0xC4, 0xC5 => .{ .op = .movl_xarn_loc32, .reg = movlLoadReg(hi), .loc = lo },
        0x3A, 0xA0, 0xA2, 0xA8, 0xAA, 0xB2, 0xC2, 0xC3 => .{ .op = .movl_loc32_xarn, .reg = movlStoreReg(hi), .loc = lo },
        0x8D => .{ .op = .movl_xarn_imm22, .size = 2, .reg = @truncate(lo >> 6), .imm = imm22(lo, w1) },
        0x8F => switch (lo >> 6) {
            0, 1 => .{ .op = .movl_xarn_imm22, .size = 2, .reg = @as(u3, 4) + @as(u3, @truncate(lo >> 6)), .imm = imm22(lo, w1) },
            else => null,
        },
        0x90, 0x91 => .{ .op = .andb_ax_imm8, .reg = a, .imm = lo },
        0x92, 0x93 => .{ .op = .mov_ax_loc16, .reg = a, .loc = lo },
        0x94, 0x95 => .{ .op = .add_ax_loc16, .reg = a, .loc = lo },
        0x96, 0x97 => .{ .op = .mov_loc16_ax, .reg = a, .loc = lo },
        0x98, 0x99 => .{ .op = .or_loc16_ax, .reg = a, .loc = lo },
        0x9A, 0x9B => .{ .op = .movb_ax_imm8, .reg = a, .imm = lo },
        0x9C, 0x9D => .{ .op = .addb_ax_imm8s, .reg = a, .imm = lo },
        0x9E, 0x9F => .{ .op = .sub_ax_loc16, .reg = a, .loc = lo },
        0xA3 => .{ .op = .movl_p_loc32, .loc = lo },
        0xA9 => .{ .op = .movl_loc32_p, .loc = lo },
        0xAD => .{ .op = .movst0, .imm = lo },
        0xB6 => .{ .op = .movb_xarn_imm8, .reg = 7, .imm = lo },
        0xB8...0xBB => .{ .op = .movz_dp_imm10, .imm = w0 & 0x3FF },
        0xBD, 0xBF => blk: {
            // Second word: 0000 1111 00RR RR10, RRRR = 4 + a for R0H..R7H.
            const r = (w1 >> 2) & 0xF;
            if (w1 & 0xFFC3 != 0x0F02 or r < 4) break :blk null;
            const op: Op = if (hi == 0xBD) .mov32_rah_reg else .mov32_reg_rah;
            break :blk .{ .op = op, .size = 2, .loc = lo, .reg = @intCast(r - 4) };
        },
        0xBE => .{ .op = .movb_xarn_imm8, .reg = 6, .imm = lo },
        0xC0, 0xC1 => .{ .op = .and_loc16_ax, .reg = a, .loc = lo },
        0xCA, 0xCB => .{ .op = .or_ax_loc16, .reg = a, .loc = lo },
        0xCC, 0xCD => .{ .op = .and_ax_loc16_imm16, .size = 2, .reg = a, .loc = lo, .imm = w1 },
        0xCE, 0xCF => .{ .op = .and_ax_loc16, .reg = a, .loc = lo },
        0xD0...0xD5 => .{ .op = .movb_xarn_imm8, .reg = n, .imm = lo },
        0xD6, 0xD7 => .{ .op = .movb_arn_imm8, .reg = n, .imm = lo },
        0xD8...0xDF => .{ .op = if (lo & 0x80 == 0) .addb_xarn_imm7 else .subb_xarn_imm7, .reg = n, .imm = lo & 0x7F },
        0xE2 => switch (lo) {
            0x03 => .{ .op = .mov32_mem32_rah, .size = 2, .reg = @truncate(w1 >> 8), .loc = @truncate(w1) },
            0x84 => .{ .op = .ui32tof32_rah_mem32, .size = 2, .reg = @truncate(w1 >> 8), .loc = @truncate(w1) },
            0xA0...0xAF => .{ .op = .mov32_rah_mem32, .size = 2, .reg = @truncate(w1 >> 8), .loc = @truncate(w1), .cond = @truncate(lo) },
            else => null,
        },
        0xE6 => switch (lo) {
            // Mask bits 10:5 in w0, mask bits 4:0 in w1(15:11), values in w1(10:0).
            0x00...0x3F => .{ .op = .setflg, .size = 2, .imm = (@as(u32, lo) << 5 | w1 >> 11) << 16 | (w1 & 0x7FF) },
            0x8A => fpuRegs(.f32toui32, w1),
            0x94 => fpuRegs(.cmpf32, w1),
            else => null,
        },
        0xE7 => switch (lo) {
            0x00 => fpuRegs(.mpyf32, w1),
            0x20 => fpuRegs(.subf32, w1),
            else => null,
        },
        0xE8 => switch (lo) {
            // 16-bit float immediate split as w0(2:0):w1(15:3), register in w1(2:0).
            0x00...0x07 => .{ .op = .moviz, .size = 2, .reg = @truncate(w1), .imm = (@as(u32, lo & 7) << 13) | (w1 >> 3) },
            0x10...0x17 => .{ .op = .cmpf32_imm, .size = 2, .reg = @truncate(w1), .imm = (@as(u32, lo & 7) << 13) | (w1 >> 3) },
            // 16-bit float immediate split as w0(5:0):w1(15:6), RbH in w1(5:3), RaH in w1(2:0).
            0x40...0x7F => .{ .op = .mpyf32_imm, .size = 2, .reg = @truncate(w1), .reg2 = @truncate(w1 >> 3), .imm = (@as(u32, lo & 0x3F) << 10) | (w1 >> 6) },
            0x80...0xBF => .{ .op = .addf32_imm, .size = 2, .reg = @truncate(w1), .reg2 = @truncate(w1 >> 3), .imm = (@as(u32, lo & 0x3F) << 10) | (w1 >> 6) },
            else => null,
        },
        0xF4 => .{ .op = .mov_abs16_loc16, .size = 2, .loc = lo, .imm = w1 },
        0xF5 => .{ .op = .mov_loc16_abs16, .size = 2, .loc = lo, .imm = w1 },
        0xF6 => .{ .op = .rpt_imm8, .imm = lo },
        0xFE => .{ .op = if (lo & 0x80 == 0) .addb_sp_imm7 else .subb_sp_imm7, .imm = lo & 0x7F },
        0xFF => decodeFF(lo, w1),
        else => null,
    };
}

fn decode56(lo: u8, w1: u16) ?Instruction {
    const loc: u8 = @truncate(w1);
    return switch (lo) {
        0x03 => .{ .op = .mov_acc_loc16_shift, .size = 2, .loc = loc, .shift = @truncate(w1 >> 8) },
        0x16 => .{ .op = .clrc_amode },
        0x1A => .{ .op = .setc_m0m1map },
        0x1F => .{ .op = .setc_objmode },
        0x22 => .{ .op = .lsrl_acc_t },
        0x2D => .{ .op = .mov_loc16_acc_shift, .size = 2, .loc = loc, .shift = @as(u5, @truncate((w1 >> 8) & 7)) + 1 },
        0x3B => .{ .op = .lsll_acc_t },
        0x41 => .{ .op = .subl_loc32_acc, .size = 2, .loc = loc },
        0xB0...0xBF => .{ .op = .movb_loc16_imm8_cond, .size = 2, .loc = loc, .imm = w1 >> 8, .cond = @truncate(lo) },
        0xC0...0xCF => .{ .op = .bf_cond, .size = 2, .cond = @truncate(lo), .imm = w1 },
        else => null,
    };
}

fn decodeFF(lo: u8, w1: u16) ?Instruction {
    const low4: u5 = @truncate(lo & 0xF);
    const a: u3 = @truncate((lo >> 4) & 1);
    return switch (lo) {
        0x10...0x1F => .{ .op = .add_acc_imm16_shift, .size = 2, .shift = low4, .imm = w1 },
        0x20...0x2F => .{ .op = .mov_acc_imm16_shift, .size = 2, .shift = low4, .imm = w1 },
        0x30...0x3F => .{ .op = .lsl_acc_imm, .shift = low4 + 1 },
        0x40...0x4F => .{ .op = .sfr_acc_imm, .shift = low4 + 1 },
        0x54 => .{ .op = .neg_acc },
        0x55 => .{ .op = .not_acc },
        0x57 => .{ .op = .sat_acc },
        0x58 => .{ .op = .test_acc },
        0x5A => .{ .op = .movl_p_acc },
        0x68...0x6F => .{ .op = .spm, .imm = lo & 7 },
        0x70...0x7F => .{ .op = .norm_acc_xarn, .reg = @truncate(lo), .imm = (lo >> 3) & 1 },
        0x80...0x9F => .{ .op = .lsl_ax_imm, .reg = a, .shift = low4 + 1 },
        0xC0...0xDF => .{ .op = .lsr_ax_imm, .reg = a, .shift = low4 + 1 },
        0xE0...0xEF => .{ .op = .b_cond, .size = 2, .cond = @truncate(lo), .imm = w1 },
        else => null,
    };
}

fn imm22(lo: u8, w1: u16) u32 {
    return @as(u32, lo & 0x3F) << 16 | w1;
}

/// Three-register FPU operations: RcH in w1(8:6), RbH in w1(5:3), RaH in w1(2:0).
fn fpuRegs(op: Op, w1: u16) Instruction {
    return .{ .op = op, .size = 2, .reg = @truncate(w1), .reg2 = @truncate(w1 >> 3), .reg3 = @truncate(w1 >> 6) };
}

/// XARn selected by the opcode byte of MOVL XARn,loc32.
fn movlLoadReg(hi: u8) u3 {
    return switch (hi) {
        0x8E => 0,
        0x8B => 1,
        0x86 => 2,
        0x82 => 3,
        0x8A => 4,
        0x83 => 5,
        0xC4 => 6,
        0xC5 => 7,
        else => unreachable,
    };
}

/// XARn selected by the opcode byte of MOVL loc32,XARn.
fn movlStoreReg(hi: u8) u3 {
    return switch (hi) {
        0x3A => 0,
        0xB2 => 1,
        0xAA => 2,
        0xA2 => 3,
        0xA8 => 4,
        0xA0 => 5,
        0xC2 => 6,
        0xC3 => 7,
        else => unreachable,
    };
}

test "decode fields" {
    const t = std.testing;
    // MOVL XAR4,#0x05d310
    const movl = decode(0x8F05, 0xD310).?;
    try t.expectEqual(Op.movl_xarn_imm22, movl.op);
    try t.expectEqual(4, movl.reg);
    try t.expectEqual(0x05D310, movl.imm);
    // ADDF32 R0H,#0x4120,R0H
    const addf = decode(0xE890, 0x4800).?;
    try t.expectEqual(Op.addf32_imm, addf.op);
    try t.expectEqual(0x4120, addf.imm);
    // MOVIZ R0H,#0x4496
    try t.expectEqual(0x4496, decode(0xE802, 0x24B0).?.imm);
    // MOV32 ACC,R7H
    try t.expectEqual(7, decode(0xBFA9, 0x0F2E).?.reg);
    // SETFLG NF=1
    try t.expectEqual(0x0004_0004, decode(0xE600, 0x2004).?.imm);
    // MOV AR4,ACC<<8
    try t.expectEqual(8, decode(0x562D, 0x07A4).?.shift);
    try t.expectEqual(null, decode(0x0000, 0));
}

test "every instruction of led_blink decodes as in the dis2000 listing" {
    const t = std.testing;
    const listing = @embedFile("led_blink_dis");

    // Code words by address, from the TEXT sections of the listing.
    var words: std.AutoHashMapUnmanaged(u32, u16) = .empty;
    defer words.deinit(t.allocator);
    // Instruction start addresses and their mnemonics.
    var starts: std.ArrayList(struct { u32, []const u8 }) = .empty;
    defer starts.deinit(t.allocator);

    var in_text = false;
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "TEXT Section")) in_text = true;
        if (std.mem.startsWith(u8, line, "DATA Section")) in_text = false;
        if (!in_text) continue;
        // "<addr>   <word>   <mnemonic> ..." or "<addr>   <word> ||<mnemonic> ...";
        // continuation words have no mnemonic, labels have no word.
        var tokens = std.mem.tokenizeAny(u8, line, " \t");
        const addr_text = tokens.next() orelse continue;
        const word_text = tokens.next() orelse continue;
        if (addr_text.len != 8 or word_text.len != 4) continue;
        const addr = std.fmt.parseInt(u32, addr_text, 16) catch continue;
        const word = std.fmt.parseInt(u16, word_text, 16) catch continue;
        try words.put(t.allocator, addr, word);
        if (tokens.next()) |mnemonic| {
            try starts.append(t.allocator, .{ addr, std.mem.trimStart(u8, mnemonic, "|") });
        }
    }
    try t.expect(starts.items.len > 1000);

    for (starts.items, 0..) |start, idx| {
        const addr, const expected = start;
        const w1 = words.get(addr + 1) orelse 0;
        const instr = decode(words.get(addr).?, w1) orelse {
            std.debug.print("unknown opcode at 0x{x:0>6}: {s}\n", .{ addr, expected });
            return error.TestUnknownOpcode;
        };
        try t.expectEqualStrings(expected, instr.op.mnemonic());
        // Size: words up to the next instruction (or the end of the section).
        var size: u32 = 1;
        while (words.contains(addr + size) and
            (idx + 1 == starts.items.len or starts.items[idx + 1][0] != addr + size)) size += 1;
        try t.expectEqual(size, instr.size);
    }
}
