//! C28x instruction decoder.
//!
//! Turns one or two opcode words into an `Instruction`: the operation and its
//! fields (addressing-mode byte, register selectors, immediates, condition).
//! Decoding is pure: addressing modes are resolved, and memory accessed, only at
//! execution time (`cpu.zig`).
//!
//! Coverage: the C28x integer instruction set, including the instructions kept
//! for C2xLP source compatibility (MAC/XMAC family, program and I/O space moves,
//! LOOPZ/LOOPNZ, XB/XCALL/XRETC/XBANZ); the FPU32, FPU64, TMU (types 0 and 1)
//! and fast integer division (IDIV) extensions, and the CRC unit (VCRC: fixed
//! and configurable polynomials); the rest of the VCU (VCU0 / VCU2) is on none
//! of the supported devices. Decoded as in C28x
//! object mode (OBJMODE = 1). Extensions a device lacks are decoded all the
//! same; the CPU turns them into illegal instructions (`Op.extension`).
//! Encodings `dis2000` rejects, reserved bits included, decode as null (illegal
//! instruction trap).
//! `zig build isa-sweep` measures the coverage against the whole encoding space,
//! `tools/isa_audit.zig` reports what is missing for a given image. Encodings come from the C28x instruction set
//! reference (SPRU430); FPU, TMU and RPTB encodings, which are not in that
//! document, were derived from the TI assembler output (`cl2000`/`dis2000`).
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

/// CPU vector number of NMI, the operand of `INTR NMI`.
pub const nmi_vector = 18;
/// CPU vector number of EMUINT, the operand of `INTR EMUINT`.
pub const emuint_vector = 17;

/// ST1 bits set or cleared by `SETC`/`CLRC` with a single-bit operand.
pub const st1_amode: u16 = 1 << 8;
pub const st1_objmode: u16 = 1 << 9;
pub const st1_cnf: u16 = 1 << 10;
pub const st1_m0m1map: u16 = 1 << 11;
pub const st1_xf: u16 = 1 << 12;

/// Optional instruction set extensions, absent from some devices.
pub const Extension = enum {
    /// TMU type 1: IEXP2F32, LOG2F32.
    tmu1,
    /// Fast integer division (FINTDIV).
    idiv,
};

pub const Extensions = std.EnumSet(Extension);

/// Pointer update of `NORM ACC,*ind` (the `imm` of `Op.norm_acc_arp`).
pub const NormStep = enum(u3) {
    none, // *
    inc, // *++
    dec, // *--
    inc_ar0, // *0++
    dec_ar0, // *0--
};

pub const Op = enum {
    /// Not an instruction: a hooked function entry, `Instruction.imm` is the hook index.
    hook,
    /// Not an instruction: the entry point of a compiler run-time support
    /// routine run natively, `Instruction.imm` is its slot in `Cpu.rts_matches`.
    native_call,
    /// Not an instruction: a debugger breakpoint, in place of the instruction at
    /// its address.
    breakpoint,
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
    addcl_acc_loc32, // ADDCL ACC,loc32
    addl_loc32_acc, // ADDL loc32,ACC
    subbl_acc_loc32, // SUBBL ACC,loc32
    subcul_acc_loc32, // SUBCUL ACC,loc32
    sub_acc_imm16_shift, // SUB ACC,#16bit<<#0..15
    or_acc_loc16, // OR ACC,loc16
    xor_acc_loc16, // XOR ACC,loc16
    abs_acc, // ABS ACC
    abstc_acc, // ABSTC ACC
    negtc_acc, // NEGTC ACC
    csb_acc, // CSB ACC
    rol_acc, // ROL ACC
    ror_acc, // ROR ACC
    asrl_acc_t, // ASRL ACC,T
    movl_loc32_acc_cond, // MOVL loc32,ACC,COND
    add_acc_loc16_shift, // ADD ACC,loc16<<#0..16
    sub_acc_loc16_shift, // SUB ACC,loc16<<#0..16
    or_acc_imm16_shift, // OR ACC,#16bit<<#0..16
    and_acc_loc16, // AND ACC,loc16
    and_acc_imm16_shift, // AND ACC,#16bit<<#0..16
    xor_acc_imm16_shift, // XOR ACC,#16bit<<#0..16
    add_acc_loc16_t, // ADD ACC,loc16<<T
    sub_acc_loc16_t, // SUB ACC,loc16<<T
    mov_acc_loc16_t, // MOV ACC,loc16<<T
    addl_acc_p_pm, // ADDL ACC,P<<PM
    subl_acc_p_pm, // SUBL ACC,P<<PM
    movl_acc_p_pm, // MOVL ACC,P<<PM
    cmpl_acc_p_pm, // CMPL ACC,P<<PM
    addul_acc_loc32, // ADDUL ACC,loc32
    subul_acc_loc32, // SUBUL ACC,loc32
    subrl_loc32_acc, // SUBRL loc32,ACC
    maxl_acc_loc32, // MAXL ACC,loc32
    minl_acc_loc32, // MINL ACC,loc32
    lsl_acc_t, // LSL ACC,T
    sfr_acc_t, // SFR ACC,T
    // NORM ACC,*ind on the XARn selected by ARP (imm = `NormStep`).
    norm_acc_arp,

    // ACC:P (64-bit).
    asr64_imm, // ASR64 ACC:P,#1..16
    asr64_t, // ASR64 ACC:P,T
    lsl64_imm, // LSL64 ACC:P,#1..16
    lsl64_t, // LSL64 ACC:P,T
    lsr64_imm, // LSR64 ACC:P,#1..16
    lsr64_t, // LSR64 ACC:P,T
    neg64, // NEG64 ACC:P
    sat64, // SAT64 ACC:P
    mov_ovc_loc16, // MOV OVC,loc16
    cmp64, // CMP64 ACC:P
    zapa, // ZAPA

    // AX (AH or AL, selected by `reg`).
    add_ax_loc16, // ADD AX,loc16
    sub_ax_loc16, // SUB AX,loc16
    and_ax_loc16, // AND AX,loc16
    or_ax_loc16, // OR AX,loc16
    xor_ax_loc16, // XOR AX,loc16
    cmp_ax_loc16, // CMP AX,loc16
    mov_ax_loc16, // MOV AX,loc16
    movb_ax_lsb_loc16, // MOVB AX.LSB,loc16 (byte select from *+XARn[offset])
    movb_ax_msb_loc16, // MOVB AX.MSB,loc16 (byte select from *+XARn[offset])
    movb_loc16_ax_lsb, // MOVB loc16,AX.LSB (byte select from *+XARn[offset])
    and_ax_loc16_imm16, // AND AX,loc16,#16bit
    addb_ax_imm8s, // ADDB AX,#8bitSigned
    andb_ax_imm8, // ANDB AX,#8bit
    orb_ax_imm8, // ORB AX,#8bit
    cmpb_ax_imm8, // CMPB AX,#8bit
    movb_ax_imm8, // MOVB AX,#8bit
    lsl_ax_imm, // LSL AX,#1..16
    lsr_ax_imm, // LSR AX,#1..16
    neg_ax, // NEG AX
    xorb_ax_imm8, // XORB AX,#8bit
    asr_ax_imm, // ASR AX,#1..16
    asr_ax_t, // ASR AX,T
    lsl_ax_t, // LSL AX,T
    lsr_ax_t, // LSR AX,T
    not_ax, // NOT AX
    min_ax_loc16, // MIN AX,loc16
    max_ax_loc16, // MAX AX,loc16
    sxtb_ax, // SXTB AX
    flip_ax, // FLIP AX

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
    dec_loc16, // DEC loc16
    cmp_loc16_imm16s, // CMP loc16,#16bitSigned
    tbit_loc16_bit, // TBIT loc16,#bit
    tbit_loc16_t, // TBIT loc16,T
    tset_loc16_bit, // TSET loc16,#bit
    tclr_loc16_bit, // TCLR loc16,#bit
    movb_loc16_ax_msb, // MOVB loc16,AX.MSB (byte select from *+XARn[offset])
    movh_loc16_acc_shift, // MOVH loc16,ACC<<#1..8
    mov_loc16_ovc, // MOV loc16,OVC
    movu_loc16_ovc, // MOVU loc16,OVC
    movu_ovc_loc16, // MOVU OVC,loc16
    mov_loc16_arn, // MOV loc16,ARn
    mov_loc16_ax_cond, // MOV loc16,AX,COND
    subr_loc16_ax, // SUBR loc16,AX
    movb_loc16_imm8_cond, // MOVB loc16,#8bit,COND
    mov_loc16_acc_shift, // MOV loc16,ACC<<#1..8
    movh_loc16_p, // MOVH loc16,P
    mov_abs16_loc16, // MOV *(0:16bit),loc16
    mov_loc16_abs16, // MOV loc16,*(0:16bit)
    mov_loc16_p, // MOV loc16,P
    mov_loc16_t, // MOV loc16,T
    add_loc16_ax, // ADD loc16,AX
    sub_loc16_ax, // SUB loc16,AX
    xor_loc16_ax, // XOR loc16,AX
    push_loc16, // PUSH loc16
    pop_loc16, // POP loc16
    pread, // PREAD loc16,*XAR7
    pwrite, // PWRITE *XAR7,loc16

    // loc32 to/from *(0:16bit). `dis2000` prints these as VMOV32.
    movl_abs16_loc32, // MOVL *(0:16bit),loc32
    movl_loc32_abs16, // MOVL loc32,*(0:16bit)

    // Auxiliary registers.
    movl_xarn_loc32, // MOVL XARn,loc32
    movl_loc32_xarn, // MOVL loc32,XARn
    movl_xarn_imm22, // MOVL XARn,#22bit
    movb_xarn_imm8, // MOVB XARn,#8bit
    movb_arn_imm8, // MOVB AR6/7,#8bit
    movz_arn_loc16, // MOVZ ARn,loc16
    mov_arn_loc16, // MOV AR6/7,loc16 (upper half of XARn kept)
    addb_xarn_imm7, // ADDB XARn,#7bit
    subb_xarn_imm7, // SUBB XARn,#7bit
    mov_xarn_pc, // MOV XARn,PC
    cmpr, // CMPR 0/1/2/3 (imm = comparison)

    // P, XT.
    mov_pl_loc16, // MOV PL,loc16
    mov_ph_loc16, // MOV PH,loc16
    mov_t_loc16, // MOV T,loc16
    movl_p_loc32, // MOVL P,loc32
    movl_loc32_p, // MOVL loc32,P
    movl_p_acc, // MOVL P,ACC
    movl_xt_loc32, // MOVL XT,loc32
    movl_loc32_xt, // MOVL loc32,XT
    movp_t_loc16, // MOVP T,loc16
    push_p, // PUSH P
    pop_p, // POP P
    addul_p_loc32, // ADDUL P,loc32
    subul_p_loc32, // SUBUL P,loc32
    maxcul_p_loc32, // MAXCUL P,loc32
    mincul_p_loc32, // MINCUL P,loc32
    movx_tl_loc16, // MOVX TL,loc16
    mov_tl_zero, // MOV TL,#0
    mov_pm_ax, // MOV PM,AX

    // Multiplications.
    mpy_acc_t_loc16, // MPY ACC,T,loc16
    mpyb_p_t_imm8, // MPYB P,T,#8bit
    mpyu_p_t_loc16, // MPYU P,T,loc16
    mpy_p_t_loc16, // MPY P,T,loc16
    mpya_p_t_loc16, // MPYA P,T,loc16
    mpyb_acc_t_imm8, // MPYB ACC,T,#8bit
    mpyxu_acc_t_loc16, // MPYXU ACC,T,loc16
    mpyxu_p_t_loc16, // MPYXU P,T,loc16
    impyl_acc_xt_loc32, // IMPYL ACC,XT,loc32
    impyl_p_xt_loc32, // IMPYL P,XT,loc32
    impyxul_p_xt_loc32, // IMPYXUL P,XT,loc32
    qmpyul_p_xt_loc32, // QMPYUL P,XT,loc32
    qmpyl_p_xt_loc32, // QMPYL P,XT,loc32
    qmpyl_acc_xt_loc32, // QMPYL ACC,XT,loc32
    qmpyal_p_xt_loc32, // QMPYAL P,XT,loc32
    qmpysl_p_xt_loc32, // QMPYSL P,XT,loc32
    qmpyxul_p_xt_loc32, // QMPYXUL P,XT,loc32
    impyal_p_xt_loc32, // IMPYAL P,XT,loc32
    impysl_p_xt_loc32, // IMPYSL P,XT,loc32
    mpy_acc_loc16_imm16, // MPY ACC,loc16,#16bit
    mpy_p_loc16_imm16, // MPY P,loc16,#16bit
    mpya_p_loc16_imm16, // MPYA P,loc16,#16bit
    sqra_loc16, // SQRA loc16
    sqrs_loc16, // SQRS loc16

    // SP, DP.
    addb_sp_imm7, // ADDB SP,#7bit
    subb_sp_imm7, // SUBB SP,#7bit
    asp, // ASP
    nasp, // NASP
    push_dp, // PUSH DP
    pop_dp, // POP DP
    movw_dp_imm16, // MOVW DP,#16bit
    movz_dp_imm10, // MOVZ DP,#10bit
    mov_dp_imm10, // MOV DP,#10bit (DP(15:10) kept)

    // Status and modes.
    setc_mode, // SETC mode (imm = ST0/ST1 bit mask)
    clrc_mode, // CLRC mode
    setc_st1, // SETC AMODE/OBJMODE/M0M1MAP/CNF/XF (imm = ST1 bit mask)
    clrc_st1, // CLRC AMODE/OBJMODE/M0M1MAP/CNF/XF (imm = ST1 bit mask)
    clrc_ovc, // CLRC OVC
    spm, // SPM shift (imm = PM field)
    eallow, // EALLOW
    edis, // EDIS
    push_st0, // PUSH ST0
    push_st1, // PUSH ST1
    pop_st0, // POP ST0
    pop_st1, // POP ST1
    push_ar1h_ar0h, // PUSH AR1H:AR0H
    pop_ar1h_ar0h, // POP AR1H:AR0H
    push_t_st0, // PUSH T:ST0
    pop_t_st0, // POP T:ST0
    push_dp_st1, // PUSH DP:ST1
    pop_dp_st1, // POP DP:ST1
    push_arn_arm, // PUSH AR1:AR0/AR3:AR2/AR5:AR4 (reg = ARm, the even one)
    pop_arn_arm, // POP AR1:AR0/AR3:AR2/AR5:AR4 (reg = ARm, the even one)
    push_rb, // PUSH RB
    pop_rb, // POP RB

    // Interrupts.
    mov_loc16_ier, // MOV loc16,IER
    mov_ier_loc16, // MOV IER,loc16
    and_ier_imm16, // AND IER,#16bit
    or_ier_imm16, // OR IER,#16bit
    and_ifr_imm16, // AND IFR,#16bit
    or_ifr_imm16, // OR IFR,#16bit
    intr, // INTR INTx/DLOGINT/RTOSINT/NMI (imm = CPU vector number)
    trap, // TRAP #VectorNumber (imm = CPU vector number)
    iret, // IRET
    push_ifr, // PUSH IFR
    pop_ifr, // POP IFR
    push_dbgier, // PUSH DBGIER
    pop_dbgier, // POP DBGIER
    itrap0, // ITRAP0 (opcode 0x0000)
    itrap1, // ITRAP1 (opcode 0xFFFF)
    aborti, // ABORTI
    idle, // IDLE
    iack_imm16, // IACK #16bit
    // RESET: not in SPRU430, known to `dis2000`. Run as a CPU core reset.
    reset,

    // Program flow.
    lb_imm22, // LB 22bit
    lcr_imm22, // LCR #22bit
    lcr_xarn, // LCR *XARn
    ffc_imm22, // FFC XAR7,22bit
    lb_xar7, // LB *XAR7
    lretr, // LRETR
    push_rpc, // PUSH RPC
    pop_rpc, // POP RPC
    b_cond, // B 16bitOffset,COND
    bf_cond, // BF 16bitOffset,COND
    sb_cond, // SB 8bitOffset,COND
    sbf_cond, // SBF 8bitOffset,EQ/NEQ/TC/NTC (cond as the generic condition code)
    rptb_loc16, // RPTB label,loc16 (imm = block size in words; count read from loc16)
    rptb_imm16, // RPTB label,#16bit (imm = count << 8 | block size in words)
    banz, // BANZ 16bitOffset,ARn--
    rpt_imm8, // RPT #8bit
    rpt_loc16, // RPT loc16
    nop, // NOP {*ind}
    estop0, // ESTOP0
    estop1, // ESTOP1
    lc_imm22, // LC 22bit
    lc_xar7, // LC *XAR7
    lret, // LRET
    lrete, // LRETE
    // BAR 16bitOffset,ARn,ARm,EQ/NEQ (reg = n, reg2 = m, cond = EQ or NEQ code).
    bar,

    // Instructions kept for C2xLP source compatibility, valid C28x code. Program
    // memory operands: `0:pma` addresses the low 64K, `*(pma)` and `*AL` the high
    // 64K (0x3F0000 + address), `*XAR7/++` the whole space (reg = 1 for `*XAR7++`).
    mac_p_loc16_pma, // MAC P,loc16,0:pma (imm = pma)
    mac_p_loc16_xar7, // MAC P,loc16,*XAR7/++
    dmac_loc32_xar7, // DMAC ACC:P,loc32,*XAR7/++
    qmacl_loc32_xar7, // QMACL P,loc32,*XAR7/++
    imacl_loc32_xar7, // IMACL P,loc32,*XAR7/++
    xmac_loc16_pma, // XMAC P,loc16,*(pma) (imm = pma)
    xmacd_loc16_pma, // XMACD P,loc16,*(pma) (imm = pma)
    mova_t_loc16, // MOVA T,loc16
    movs_t_loc16, // MOVS T,loc16
    movad_t_loc16, // MOVAD T,loc16
    movdl_xt_loc32, // MOVDL XT,loc32
    mpys_p_t_loc16, // MPYS P,T,loc16
    dmov_loc16, // DMOV loc16
    zalr_acc_loc16, // ZALR ACC,loc16
    sbbu_acc_loc16, // SBBU ACC,loc16
    adrk_imm8, // ADRK #8bit
    sbrk_imm8, // SBRK #8bit
    xpread_loc16_pma, // XPREAD loc16,*(pma) (imm = pma)
    xpread_loc16_al, // XPREAD loc16,*AL
    xpwrite_al_loc16, // XPWRITE *AL,loc16
    in_loc16_pa, // IN loc16,*(PA) (imm = PA)
    out_pa_loc16, // OUT *(PA),loc16 (imm = PA)
    uout_pa_loc16, // UOUT *(PA),loc16 (imm = PA)
    loopz_loc16_imm16, // LOOPZ loc16,#16bit
    loopnz_loc16_imm16, // LOOPNZ loc16,#16bit
    xb_al, // XB *AL
    xb_pma_arpn, // XB pma,*,ARPn (imm = pma, reg = n)
    xb_pma_cond, // XB pma,COND (imm = pma)
    xcall_al, // XCALL *AL
    xcall_pma_arpn, // XCALL pma,*,ARPn (imm = pma, reg = n)
    xcall_pma_cond, // XCALL pma,COND (imm = pma)
    xretc_cond, // XRETC COND
    xbanz, // XBANZ pma,*ind (imm = pma, shift = `NormStep` of *ind)
    xbanz_arpn, // XBANZ pma,*ind,ARPn (imm = pma, shift = `NormStep` of *ind, reg = n)

    // FPU (single precision subset of FPU64).
    mov32_rah_mem32, // MOV32 RaH,mem32{,CNDF}
    mov32_mem32_rah, // MOV32 mem32,RaH
    mov32_rah_reg, // MOV32 RaH,ACC/XARn/XT
    mov32_reg_rah, // MOV32 ACC/XARn/XT,RaH
    ui32tof32_rah_mem32, // UI32TOF32 RaH,mem32
    f32toui32, // F32TOUI32 RaH,RbH
    addf32_imm, // ADDF32 RaH,#16FHi,RbH
    subf32_imm, // SUBF32 RaH,#16FHi,RbH
    mpyf32_imm, // MPYF32 RaH,#16FHi,RbH
    mpyf32, // MPYF32 RaH,RbH,RcH
    subf32, // SUBF32 RaH,RbH,RcH
    cmpf32_imm, // CMPF32 RaH,#16FHi
    cmpf32, // CMPF32 RaH,RbH
    moviz, // MOVIZ RaH,#16FHi
    movst0, // MOVST0 FLAG (imm = flag mask)
    setflg, // SETFLG FLAG,VALUE (imm = mask << 16 | value)
    mov32_rah_rbh, // MOV32 RaH,RbH{,CNDF}
    movxi, // MOVXI RaH,#16bit
    absf32, // ABSF32 RaH,RbH
    negf32, // NEGF32 RaH,RbH{,CNDF}
    addf32, // ADDF32 RaH,RbH,RcH
    maxf32, // MAXF32 RaH,RbH
    minf32, // MINF32 RaH,RbH
    cmpf32_zero, // CMPF32 RaH,#0.0
    zero_rah, // ZERO RaH
    f32toi16, // F32TOI16 RaH,RbH
    f32toi32, // F32TOI32 RaH,RbH
    i32tof32, // I32TOF32 RaH,RbH
    i32tof32_rah_mem32, // I32TOF32 RaH,mem32
    ui32tof32, // UI32TOF32 RaH,RbH
    eisqrtf32, // EISQRTF32 RaH,RbH
    i16tof32, // I16TOF32 RaH,RbH
    i16tof32_rah_mem16, // I16TOF32 RaH,mem16
    ui16tof32, // UI16TOF32 RaH,RbH
    ui16tof32_rah_mem16, // UI16TOF32 RaH,mem16
    f32toi16r, // F32TOI16R RaH,RbH
    f32toui16, // F32TOUI16 RaH,RbH
    f32toui16r, // F32TOUI16R RaH,RbH
    mov16_mem16_rah, // MOV16 mem16,RaH
    maxf32_imm, // MAXF32 RaH,#16FHi
    minf32_imm, // MINF32 RaH,#16FHi

    // Parallel FPU arithmetic with a MOV32 load (RdH = mem32) or store (mem32 = RdH).
    mpyf32_mov32_load, // MPYF32 RaH,RbH,RcH || MOV32 RdH,mem32
    addf32_mov32_load, // ADDF32 RaH,RbH,RcH || MOV32 RdH,mem32
    subf32_mov32_load, // SUBF32 RaH,RbH,RcH || MOV32 RdH,mem32
    mpyf32_mov32_store, // MPYF32 RaH,RbH,RcH || MOV32 mem32,RdH
    addf32_mov32_store, // ADDF32 RaH,RbH,RcH || MOV32 mem32,RdH
    subf32_mov32_store, // SUBF32 RaH,RbH,RcH || MOV32 mem32,RdH
    // MACF32 R3H,R2H,RaH,RbH,RcH || MOV32 RdH,mem32: R3H += R2H, RaH = RbH * RcH.
    macf32_r3_mov32_load,
    // MACF32 R7H,R6H,RaH,RbH,RcH || MOV32 RdH,mem32: R7H += R6H, RaH = RbH * RcH.
    macf32_r7_mov32_load,
    // MACF32 RaH,RbH,mem32,*XAR7++ (documented as R7H,R3H): RbH += R(b-1)H,
    // R(b-1)H = [mem32] * Prog[*XAR7++]; repetitions alternate with RaH and R(a-1)H.
    macf32_mem32_xar7,

    // Parallel FPU pairs on registers only.
    // MPYF32 RaH,RbH,RcH || ADDF32 RdH,ReH,RfH (imm = ReH | RfH << 3); also
    // written MACF32 R3H/R7H,...
    mpyf32_addf32,
    mpyf32_subf32, // MPYF32 RaH,RbH,RcH || SUBF32 RdH,ReH,RfH (imm = ReH | RfH << 3)
    maxf32_mov32, // MAXF32 RaH,RbH || MOV32 RcH,RdH
    minf32_mov32, // MINF32 RaH,RbH || MOV32 RcH,RdH

    // TMU.
    divf32, // DIVF32 RaH,RbH,RcH
    sqrtf32, // SQRTF32 RaH,RbH
    sinpuf32, // SINPUF32 RaH,RbH
    cospuf32, // COSPUF32 RaH,RbH
    atanpuf32, // ATANPUF32 RaH,RbH
    quadf32, // QUADF32 RaH,RbH,RcH,RdH
    mpy2pif32, // MPY2PIF32 RaH,RbH
    div2pif32, // DIV2PIF32 RaH,RbH
    // TMU type 1.
    iexp2f32, // IEXP2F32 RaH,RbH: RaH = 2^-|RbH|
    log2f32, // LOG2F32 RaH,RbH: RaH = log2(|RbH|)

    // FPU64: low halves (RaL) and double-precision conversions.
    mov32_ral_mem32, // MOV32 RaL,mem32{,CNDF}
    mov32_mem32_ral, // MOV32 mem32,RaL
    mov32_ral_reg, // MOV32 RaL,ACC/XARn/XT/P
    mov32_reg_ral, // MOV32 ACC/XARn/XT/P,RaL
    f32tof64, // F32TOF64 Ra,RbH
    f64tof32, // F64TOF32 RaH,Rb
    f64toi64, // F64TOI64 Ra,Rb
    i64tof64, // I64TOF64 Ra,Rb

    // FPU32 forms beyond the compiler subset.
    movd32_rah_mem32, // MOVD32 RaH,mem32
    testtf, // TESTTF CNDF
    swapf, // SWAPF Ra,Rb{,CNDF}
    fracf32, // FRACF32 RaH,RbH
    einvf32, // EINVF32 RaH,RbH
    save, // SAVE FLAG,VALUE (imm as SETFLG)
    restore, // RESTORE
    zeroa, // ZEROA

    // FPU64.
    movdd32_rah_mem32, // MOVDD32 RaH,mem32
    movdd32_ral_mem32, // MOVDD32 RaL,mem32
    movix_ral, // MOVIX RaL,#16I
    movxi_ral, // MOVXI RaL,#16I
    mov32_rah_rbl, // MOV32 RaH,RbL
    mov32_ral_rbh, // MOV32 RaL,RbH
    mov64, // MOV64 Ra,Rb{,CNDF}
    f32tof64_mem32, // F32TOF64 Ra,mem32
    f32dtof64_mem32, // F32DTOF64 Ra,mem32
    i32tof64_mem32, // I32TOF64 Ra,mem32
    ui32tof64_mem32, // UI32TOF64 Ra,mem32
    i32tof64, // I32TOF64 Ra,RbH
    ui32tof64, // UI32TOF64 Ra,RbH
    ui64tof64, // UI64TOF64 Ra,Rb
    f64toi32, // F64TOI32 RaH,Rb
    f64toui32, // F64TOUI32 RaH,Rb
    f64toui64, // F64TOUI64 Ra,Rb
    fracf64, // FRACF64 Ra,Rb
    einvf64, // EINVF64 Ra,Rb
    eisqrtf64, // EISQRTF64 Ra,Rb
    absf64, // ABSF64 Ra,Rb
    negf64, // NEGF64 Ra,Rb{,CNDF}
    cmpf64, // CMPF64 Ra,Rb
    cmpf64_imm, // CMPF64 Ra,#16F
    cmpf64_zero, // CMPF64 Ra,#0.0
    maxf64, // MAXF64 Ra,Rb
    minf64, // MINF64 Ra,Rb
    maxf64_imm, // MAXF64 Ra,#16F
    minf64_imm, // MINF64 Ra,#16F
    maxf64_mov64, // MAXF64 Ra,Rb || MOV64 Rc,Rd
    minf64_mov64, // MINF64 Ra,Rb || MOV64 Rc,Rd
    mpyf64, // MPYF64 Ra,Rb,Rc
    addf64, // ADDF64 Ra,Rb,Rc
    subf64, // SUBF64 Ra,Rb,Rc
    mpyf64_imm, // MPYF64 Ra,#16F,Rb
    addf64_imm, // ADDF64 Ra,#16F,Rb
    subf64_imm, // SUBF64 Ra,#16F,Rb
    mpyf64_addf64, // MPYF64 Ra,Rb,Rc || ADDF64 Rd,Re,Rf (imm = Re | Rf << 3)
    mpyf64_subf64, // MPYF64 Ra,Rb,Rc || SUBF64 Rd,Re,Rf (imm = Re | Rf << 3)
    // Rd = Re op Rf || MOV32 RaH/RaL,mem32 (load) or mem32,RaH/RaL (store);
    // `imm` is a `ParallelMove64`.
    mpyf64_mov32_load,
    addf64_mov32_load,
    subf64_mov32_load,
    mpyf64_mov32_store,
    addf64_mov32_store,
    subf64_mov32_store,
    // MACF64 R3,R2,Rd,Re,Rf || MOV32 RaH/RaL,mem32: R3 += R2 (R7 += R6 with
    // `ParallelMove64.r7`), Rd = Re * Rf.
    macf64_mov32_load,
    // Division support: PREDIVF64 R0H,R2,R1,R3 sets up, each SUBC3F64 R2,R1,R3
    // computes 3 quotient bits, POSTDIVF64 R1,R0H rounds the quotient (fixed
    // registers).
    predivf64,
    subc3f64,
    postdivf64,

    // Fast integer division (IDIV), fixed registers. A division is ABSI* (absolute
    // values, signs in TF / NI, remainder cleared), SUBC4UI32 / SUBC2UI64 steps
    // (4 / 2 quotient bits each) and a sign fix-up: NEGI* (truncated), ENEGI*
    // (Euclidean) or MNEGI* (floored). Numerator then quotient in R1H (64-bit:
    // R1H:R0H), denominator in R3H (R3H:R5H), remainder in R2H (R2H:R4H), high
    // half first. The U forms take an unsigned denominator.
    absi32div32, // ABSI32DIV32 R2H,R1H,R3H
    absi32div32u, // ABSI32DIV32U R2H,R1H
    negi32div32, // NEGI32DIV32 R1H,R2H
    enegi32div32, // ENEGI32DIV32 R1H,R2H,R3H
    mnegi32div32, // MNEGI32DIV32 R1H,R2H,R3H
    absi64div32, // ABSI64DIV32 R2H,R1H:R0H,R3H
    absi64div32u, // ABSI64DIV32U R2H,R1H:R0H
    negi64div32, // NEGI64DIV32 R1H:R0H,R2H
    enegi64div32, // ENEGI64DIV32 R1H:R0H,R2H,R3H
    mnegi64div32, // MNEGI64DIV32 R1H:R0H,R2H,R3H
    absi64div64, // ABSI64DIV64 R2H:R4H,R1H:R0H,R3H:R5H
    absi64div64u, // ABSI64DIV64U R2H:R4H,R1H:R0H
    negi64div64, // NEGI64DIV64 R1H:R0H,R2H:R4H
    enegi64div64, // ENEGI64DIV64 R1H:R0H,R2H:R4H,R3H:R5H
    mnegi64div64, // MNEGI64DIV64 R1H:R0H,R2H:R4H,R3H:R5H
    subc4ui32, // SUBC4UI32 R2H,R1H,R3H
    subc2ui64, // SUBC2UI64 R2H:R4H,R1H:R0H,R3H:R5H

    // FPU status moves.
    mov32_mem32_stf, // MOV32 mem32,STF
    mov32_stf_mem32, // MOV32 STF,mem32

    // CRC unit (VCRC).
    vcrcclr, // VCRCCLR
    vcrc8l_1, // VCRC8L_1 mem16
    vcrc8h_1, // VCRC8H_1 mem16
    vcrc16p1l_1, // VCRC16P1L_1 mem16
    vcrc16p1h_1, // VCRC16P1H_1 mem16
    vcrc16p2l_1, // VCRC16P2L_1 mem16
    vcrc16p2h_1, // VCRC16P2H_1 mem16
    vcrc24l_1, // VCRC24L_1 mem16
    vcrc24h_1, // VCRC24H_1 mem16
    vcrc32l_1, // VCRC32L_1 mem16
    vcrc32h_1, // VCRC32H_1 mem16
    vcrc32p2l_1, // VCRC32P2L_1 mem16
    vcrc32p2h_1, // VCRC32P2H_1 mem16
    vcrcl, // VCRCL mem16 (polynomial VCRCPOLY)
    vcrch, // VCRCH mem16
    vmov32_vcrc_mem32, // VMOV32 VCRC,mem32
    vmov32_mem32_vcrc, // VMOV32 mem32,VCRC
    vmov32_vcrcpoly_mem32, // VMOV32 VCRCPOLY,mem32
    vmov32_mem32_vcrcpoly, // VMOV32 mem32,VCRCPOLY
    vmov32_vcrcsize_mem32, // VMOV32 VCRCSIZE,mem32
    vmov32_mem32_vcrcsize, // VMOV32 mem32,VCRCSIZE
    vmov32_vstatus_mem32, // VMOV32 VSTATUS,mem32
    vmov32_mem32_vstatus, // VMOV32 mem32,VSTATUS
    vmov16_vcrcdsize_mem16, // VMOV16 VCRCDSIZE,mem16
    vmov16_vcrcpsize_mem16, // VMOV16 VCRCPSIZE,mem16
    vmovzi_vcrcpoly, // VMOVZI VCRCPOLY,#16bit
    vmovix_vcrcpoly, // VMOVIX VCRCPOLY,#16bit
    vsetcrcsize, // VSETCRCSIZE #psize:#dsize (imm: dsize in bits 10:8, psize in bits 4:0)
    vsetcrcmsgflip, // VSETCRCMSGFLIP
    vclrcrcmsgflip, // VCLRCRCMSGFLIP
    vswapcrc, // VSWAPCRC

    /// TI mnemonic, as printed by `dis2000`.
    pub fn mnemonic(op: Op) []const u8 {
        return switch (op) {
            .hook => "HOOK",
            .native_call => "NATIVE",
            .breakpoint => "BREAKPOINT",
            .add_acc_imm16_shift, .add_ax_loc16, .add_loc16_imm16s, .add_loc16_ax => "ADD",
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
            .nasp => "NASP",
            .itrap0 => "ITRAP0",
            .itrap1 => "ITRAP1",
            .aborti => "ABORTI",
            .idle => "IDLE",
            .movw_dp_imm16 => "MOVW",
            .setc_mode, .setc_st1 => "SETC",
            .clrc_mode, .clrc_st1, .clrc_ovc => "CLRC",
            .spm => "SPM",
            .eallow => "EALLOW",
            .edis => "EDIS",
            .lb_imm22 => "LB",
            .lcr_imm22, .lcr_xarn => "LCR",
            .lretr => "LRETR",
            .push_rpc => "PUSH",
            .pop_rpc => "POP",
            .b_cond => "B",
            .bf_cond => "BF",
            .sb_cond => "SB",
            .banz => "BANZ",
            .rpt_imm8, .rpt_loc16 => "RPT",
            .nop => "NOP",
            .estop0 => "ESTOP0",
            .intr => "INTR",
            .trap => "TRAP",
            .iret => "IRET",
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
            .addcl_acc_loc32 => "ADDCL",
            .addl_loc32_acc => "ADDL",
            .subbl_acc_loc32 => "SUBBL",
            .subcul_acc_loc32 => "SUBCUL",
            .sub_acc_imm16_shift, .sub_loc16_ax => "SUB",
            .or_acc_loc16 => "OR",
            .xor_acc_loc16, .xor_loc16_ax => "XOR",
            .abs_acc => "ABS",
            .abstc_acc => "ABSTC",
            .negtc_acc => "NEGTC",
            .csb_acc => "CSB",
            .rol_acc => "ROL",
            .ror_acc => "ROR",
            .asrl_acc_t => "ASRL",
            .movl_loc32_acc_cond, .movl_xt_loc32, .movl_loc32_xt => "MOVL",
            .asr64_imm, .asr64_t => "ASR64",
            .lsl64_imm, .lsl64_t => "LSL64",
            .lsr64_imm, .lsr64_t => "LSR64",
            .neg64 => "NEG64",
            .sat64 => "SAT64",
            .mov_ovc_loc16 => "MOV",
            .movb_ax_lsb_loc16, .movb_ax_msb_loc16, .movb_loc16_ax_lsb => "MOVB",
            .zero_rah => "ZERO",
            .cmp64 => "CMP64",
            .zapa => "ZAPA",
            .neg_ax => "NEG",
            .xorb_ax_imm8 => "XORB",
            .mov_loc16_p, .mov_loc16_t => "MOV",
            .push_loc16, .push_p => "PUSH",
            .pop_loc16, .pop_p => "POP",
            .pread => "PREAD",
            .pwrite => "PWRITE",
            .movl_abs16_loc32, .movl_loc32_abs16 => "VMOV32",
            .movp_t_loc16 => "MOVP",
            .addul_p_loc32 => "ADDUL",
            .subul_p_loc32 => "SUBUL",
            .mpy_acc_t_loc16 => "MPY",
            .mpyb_p_t_imm8 => "MPYB",
            .impyl_acc_xt_loc32, .impyl_p_xt_loc32 => "IMPYL",
            .impyxul_p_xt_loc32 => "IMPYXUL",
            .qmpyul_p_xt_loc32 => "QMPYUL",
            .sbf_cond => "SBF",
            .rptb_loc16, .rptb_imm16 => "RPTB",
            .mov32_rah_rbh, .mov32_ral_mem32, .mov32_mem32_ral, .mov32_ral_reg, .mov32_reg_ral => "MOV32",
            .movxi => "MOVXI",
            .absf32 => "ABSF32",
            .negf32 => "NEGF32",
            .addf32, .addf32_mov32_load, .addf32_mov32_store => "ADDF32",
            .mpyf32_mov32_load, .mpyf32_mov32_store => "MPYF32",
            .subf32_mov32_load, .subf32_mov32_store, .subf32_imm => "SUBF32",
            .maxf32 => "MAXF32",
            .minf32 => "MINF32",
            .cmpf32_zero => "CMPF32",
            .f32toi16 => "F32TOI16",
            .f32toi32 => "F32TOI32",
            .i32tof32, .i32tof32_rah_mem32 => "I32TOF32",
            .ui32tof32 => "UI32TOF32",
            .eisqrtf32 => "EISQRTF32",
            .i16tof32, .i16tof32_rah_mem16 => "I16TOF32",
            .ui16tof32, .ui16tof32_rah_mem16 => "UI16TOF32",
            .f32toi16r => "F32TOI16R",
            .f32toui16 => "F32TOUI16",
            .f32toui16r => "F32TOUI16R",
            .mov16_mem16_rah => "MOV16",
            .maxf32_imm, .maxf32_mov32 => "MAXF32",
            .minf32_imm, .minf32_mov32 => "MINF32",
            .mpyf32_addf32, .mpyf32_subf32 => "MPYF32",
            .macf32_r3_mov32_load, .macf32_r7_mov32_load, .macf32_mem32_xar7 => "MACF32",
            .mpy2pif32 => "MPY2PIF32",
            .div2pif32 => "DIV2PIF32",
            .iexp2f32 => "IEXP2F32",
            .log2f32 => "LOG2F32",
            .divf32 => "DIVF32",
            .sqrtf32 => "SQRTF32",
            .sinpuf32 => "SINPUF32",
            .cospuf32 => "COSPUF32",
            .atanpuf32 => "ATANPUF32",
            .quadf32 => "QUADF32",
            .f32tof64 => "F32TOF64",
            .f64tof32 => "F64TOF32",
            .f64toi64 => "F64TOI64",
            .i64tof64 => "I64TOF64",
            .movd32_rah_mem32 => "MOVD32",
            .testtf => "TESTTF",
            .swapf => "SWAPF",
            .fracf32 => "FRACF32",
            .einvf32 => "EINVF32",
            .save => "SAVE",
            .restore => "RESTORE",
            .zeroa => "ZEROA",
            .movdd32_rah_mem32, .movdd32_ral_mem32 => "MOVDD32",
            .movix_ral => "MOVIX",
            .movxi_ral => "MOVXI",
            .mov32_rah_rbl, .mov32_ral_rbh => "MOV32",
            .mov64 => "MOV64",
            .f32tof64_mem32 => "F32TOF64",
            .f32dtof64_mem32 => "F32DTOF64",
            .i32tof64_mem32, .i32tof64 => "I32TOF64",
            .ui32tof64_mem32, .ui32tof64 => "UI32TOF64",
            .ui64tof64 => "UI64TOF64",
            .f64toi32 => "F64TOI32",
            .f64toui32 => "F64TOUI32",
            .f64toui64 => "F64TOUI64",
            .fracf64 => "FRACF64",
            .einvf64 => "EINVF64",
            .eisqrtf64 => "EISQRTF64",
            .absf64 => "ABSF64",
            .negf64 => "NEGF64",
            .cmpf64, .cmpf64_imm, .cmpf64_zero => "CMPF64",
            .maxf64, .maxf64_imm, .maxf64_mov64 => "MAXF64",
            .minf64, .minf64_imm, .minf64_mov64 => "MINF64",
            .mpyf64, .mpyf64_imm, .mpyf64_addf64, .mpyf64_subf64, .mpyf64_mov32_load, .mpyf64_mov32_store => "MPYF64",
            .addf64, .addf64_imm, .addf64_mov32_load, .addf64_mov32_store => "ADDF64",
            .subf64, .subf64_imm, .subf64_mov32_load, .subf64_mov32_store => "SUBF64",
            .macf64_mov32_load => "MACF64",
            .predivf64 => "PREDIVF64",
            .subc3f64 => "SUBC3F64",
            .postdivf64 => "POSTDIVF64",
            .absi32div32 => "ABSI32DIV32",
            .absi32div32u => "ABSI32DIV32U",
            .negi32div32 => "NEGI32DIV32",
            .enegi32div32 => "ENEGI32DIV32",
            .mnegi32div32 => "MNEGI32DIV32",
            .absi64div32 => "ABSI64DIV32",
            .absi64div32u => "ABSI64DIV32U",
            .negi64div32 => "NEGI64DIV32",
            .enegi64div32 => "ENEGI64DIV32",
            .mnegi64div32 => "MNEGI64DIV32",
            .absi64div64 => "ABSI64DIV64",
            .absi64div64u => "ABSI64DIV64U",
            .negi64div64 => "NEGI64DIV64",
            .enegi64div64 => "ENEGI64DIV64",
            .mnegi64div64 => "MNEGI64DIV64",
            .subc4ui32 => "SUBC4UI32",
            .subc2ui64 => "SUBC2UI64",
            .add_acc_loc16_shift => "ADD",
            .and_acc_loc16, .and_ier_imm16, .and_ifr_imm16 => "AND",
            .or_ier_imm16, .or_ifr_imm16 => "OR",
            .asr_ax_imm, .asr_ax_t => "ASR",
            .lsl_ax_t => "LSL",
            .lsr_ax_t => "LSR",
            .not_ax => "NOT",
            .min_ax_loc16 => "MIN",
            .max_ax_loc16 => "MAX",
            .dec_loc16 => "DEC",
            .cmp_loc16_imm16s => "CMP",
            .mpyu_p_t_loc16 => "MPYU",
            .sub_acc_loc16_shift => "SUB",
            .or_acc_imm16_shift => "OR",
            .mov_loc16_ax_cond, .mov_arn_loc16 => "MOV",
            .subr_loc16_ax => "SUBR",
            .mpy_p_t_loc16 => "MPY",
            .mpya_p_t_loc16 => "MPYA",
            .mpyb_acc_t_imm8 => "MPYB",
            .mpyxu_acc_t_loc16, .mpyxu_p_t_loc16 => "MPYXU",
            .push_st0, .push_st1, .push_ar1h_ar0h, .push_t_st0, .push_dp_st1, .push_arn_arm, .push_rb, .push_dp, .push_ifr, .push_dbgier => "PUSH",
            .pop_st0, .pop_st1, .pop_ar1h_ar0h, .pop_t_st0, .pop_dp_st1, .pop_arn_arm, .pop_rb, .pop_dp, .pop_ifr, .pop_dbgier => "POP",
            .mov_loc16_ier, .mov_ier_loc16 => "MOV",
            .ffc_imm22 => "FFC",
            .lb_xar7 => "LB",
            .mov32_mem32_stf, .mov32_stf_mem32 => "MOV32",
            .vcrcclr => "VCRCCLR",
            .vcrc8l_1 => "VCRC8L_1",
            .vcrc8h_1 => "VCRC8H_1",
            .vcrc16p1l_1 => "VCRC16P1L_1",
            .vcrc16p1h_1 => "VCRC16P1H_1",
            .vcrc16p2l_1 => "VCRC16P2L_1",
            .vcrc16p2h_1 => "VCRC16P2H_1",
            .vcrc24l_1 => "VCRC24L_1",
            .vcrc24h_1 => "VCRC24H_1",
            .vcrc32l_1 => "VCRC32L_1",
            .vcrc32h_1 => "VCRC32H_1",
            .vcrc32p2l_1 => "VCRC32P2L_1",
            .vcrc32p2h_1 => "VCRC32P2H_1",
            .vcrcl => "VCRCL",
            .vcrch => "VCRCH",
            .vmov32_vcrc_mem32,
            .vmov32_mem32_vcrc,
            .vmov32_vcrcpoly_mem32,
            .vmov32_mem32_vcrcpoly,
            .vmov32_vcrcsize_mem32,
            .vmov32_mem32_vcrcsize,
            .vmov32_vstatus_mem32,
            .vmov32_mem32_vstatus,
            => "VMOV32",
            .vmov16_vcrcdsize_mem16, .vmov16_vcrcpsize_mem16 => "VMOV16",
            .vmovzi_vcrcpoly => "VMOVZI",
            .vmovix_vcrcpoly => "VMOVIX",
            .vsetcrcsize => "VSETCRCSIZE",
            .vsetcrcmsgflip => "VSETCRCMSGFLIP",
            .vclrcrcmsgflip => "VCLRCRCMSGFLIP",
            .vswapcrc => "VSWAPCRC",
            .and_acc_imm16_shift => "AND",
            .xor_acc_imm16_shift => "XOR",
            .add_acc_loc16_t => "ADD",
            .sub_acc_loc16_t => "SUB",
            .mov_acc_loc16_t, .mov_loc16_ovc, .mov_tl_zero, .mov_pm_ax, .mov_dp_imm10, .mov_xarn_pc => "MOV",
            .addl_acc_p_pm => "ADDL",
            .subl_acc_p_pm => "SUBL",
            .movl_acc_p_pm => "MOVL",
            .cmpl_acc_p_pm => "CMPL",
            .addul_acc_loc32 => "ADDUL",
            .subul_acc_loc32 => "SUBUL",
            .subrl_loc32_acc => "SUBRL",
            .maxl_acc_loc32 => "MAXL",
            .minl_acc_loc32 => "MINL",
            .maxcul_p_loc32 => "MAXCUL",
            .mincul_p_loc32 => "MINCUL",
            .lsl_acc_t => "LSL",
            .sfr_acc_t => "SFR",
            .norm_acc_arp => "NORM",
            .sxtb_ax => "SXTB",
            .flip_ax => "FLIP",
            .cmpr => "CMPR",
            .tbit_loc16_t => "TBIT",
            .tset_loc16_bit => "TSET",
            .tclr_loc16_bit => "TCLR",
            .movb_loc16_ax_msb => "MOVB",
            .movh_loc16_acc_shift => "MOVH",
            .movu_loc16_ovc, .movu_ovc_loc16 => "MOVU",
            .movx_tl_loc16 => "MOVX",
            .qmpyl_p_xt_loc32, .qmpyl_acc_xt_loc32 => "QMPYL",
            .qmpyal_p_xt_loc32 => "QMPYAL",
            .qmpysl_p_xt_loc32 => "QMPYSL",
            .qmpyxul_p_xt_loc32 => "QMPYXUL",
            .impyal_p_xt_loc32 => "IMPYAL",
            .impysl_p_xt_loc32 => "IMPYSL",
            .mpy_acc_loc16_imm16, .mpy_p_loc16_imm16 => "MPY",
            .mpya_p_loc16_imm16 => "MPYA",
            .sqra_loc16 => "SQRA",
            .sqrs_loc16 => "SQRS",
            .iack_imm16 => "IACK",
            .reset => "RESET",
            .estop1 => "ESTOP1",
            .lc_imm22, .lc_xar7 => "LC",
            .lret => "LRET",
            .lrete => "LRETE",
            .bar => "BAR",
            .mac_p_loc16_pma, .mac_p_loc16_xar7 => "MAC",
            .dmac_loc32_xar7 => "DMAC",
            .qmacl_loc32_xar7 => "QMACL",
            .imacl_loc32_xar7 => "IMACL",
            .xmac_loc16_pma => "XMAC",
            .xmacd_loc16_pma => "XMACD",
            .mova_t_loc16 => "MOVA",
            .movs_t_loc16 => "MOVS",
            .movad_t_loc16 => "MOVAD",
            .movdl_xt_loc32 => "MOVDL",
            .mpys_p_t_loc16 => "MPYS",
            .dmov_loc16 => "DMOV",
            .zalr_acc_loc16 => "ZALR",
            .sbbu_acc_loc16 => "SBBU",
            .adrk_imm8 => "ADRK",
            .sbrk_imm8 => "SBRK",
            .xpread_loc16_pma, .xpread_loc16_al => "XPREAD",
            .xpwrite_al_loc16 => "XPWRITE",
            .in_loc16_pa => "IN",
            .out_pa_loc16 => "OUT",
            .uout_pa_loc16 => "UOUT",
            .loopz_loc16_imm16 => "LOOPZ",
            .loopnz_loc16_imm16 => "LOOPNZ",
            .xb_al, .xb_pma_arpn, .xb_pma_cond => "XB",
            .xcall_al, .xcall_pma_arpn, .xcall_pma_cond => "XCALL",
            .xretc_cond => "XRETC",
            .xbanz, .xbanz_arpn => "XBANZ",
        };
    }

    /// Instruction set extension the operation belongs to, null for those every
    /// supported device has. Devices list the optional extensions they have.
    pub fn extension(op: Op) ?Extension {
        return switch (op) {
            .iexp2f32, .log2f32 => .tmu1,
            .absi32div32, .absi32div32u, .negi32div32, .enegi32div32, .mnegi32div32, .absi64div32, .absi64div32u,
            .negi64div32, .enegi64div32, .mnegi64div32, .absi64div64, .absi64div64u, .negi64div64, .enegi64div64,
            .mnegi64div64, .subc4ui32, .subc2ui64,
            => .idiv,
            else => null,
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
            .subcul_acc_loc32,
            .or_acc_loc16,
            .xor_acc_loc16,
            .add_acc_loc16_shift,
            .sub_acc_loc16_shift,
            .mpya_p_t_loc16,
            .rol_acc,
            .ror_acc,
            .mov_loc16_p,
            .pread,
            .pwrite,
            .sub_acc_loc16_t,
            .addl_acc_p_pm,
            .subl_acc_p_pm,
            .addul_acc_loc32,
            .maxl_acc_loc32,
            .minl_acc_loc32,
            .norm_acc_arp,
            .movh_loc16_acc_shift,
            .sqra_loc16,
            .sqrs_loc16,
            .mac_p_loc16_pma,
            .mac_p_loc16_xar7,
            .dmac_loc32_xar7,
            .qmacl_loc32_xar7,
            .imacl_loc32_xar7,
            .xmac_loc16_pma,
            .xmacd_loc16_pma,
            .mova_t_loc16,
            .movs_t_loc16,
            .movdl_xt_loc32,
            .mpys_p_t_loc16,
            .dmov_loc16,
            .xpread_loc16_pma,
            .xpread_loc16_al,
            .xpwrite_al_loc16,
            .in_loc16_pa,
            .out_pa_loc16,
            .uout_pa_loc16,
            .macf32_mem32_xar7,
            => true,
            else => false,
        };
    }
};

/// `imm` of the FPU64 arithmetic || MOV32 forms.
pub const ParallelMove64 = packed struct(u32) {
    /// The MOV32 moves RaL instead of RaH.
    low: bool,
    /// MACF64 accumulates R7 += R6 instead of R3 += R2.
    r7: bool = false,
    _reserved: u30 = 0,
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
    /// Fourth FPU register (RdH): QUADF32, MOV32 half of parallel instructions.
    reg4: u3 = 0,
    /// Immediate value, absolute address or raw branch offset, as encoded.
    imm: u32 = 0,
    shift: u5 = 0,
    cond: u4 = 0,
};

/// Decodes the instruction starting with word `w0`. `w1` is the following word,
/// only used by two-word instructions. Returns null for invalid encodings
/// (unassigned opcodes, reserved bits set) and for the VCU0 / VCU2
/// instructions; the CPU traps them as illegal instructions.
pub fn decode(w0: u16, w1: u16) ?Instruction {
    const hi: u8 = @truncate(w0 >> 8);
    const lo: u8 = @truncate(w0);
    const a: u3 = @truncate(hi & 1);
    const n: u3 = @truncate(hi);

    return switch (hi) {
        0x00 => switch (lo) {
            0x00 => .{ .op = .itrap0 },
            0x01 => .{ .op = .aborti },
            0x02 => .{ .op = .pop_ifr },
            0x03 => .{ .op = .pop_ar1h_ar0h },
            0x05 => .{ .op = .push_ar1h_ar0h },
            0x04 => .{ .op = .push_rpc },
            0x06 => .{ .op = .lretr },
            0x07 => .{ .op = .pop_rpc },
            0x08...0x0F => .{ .op = .banz, .size = 2, .reg = @truncate(lo), .imm = w1 },
            // INTR INT1..INT14, DLOGINT, RTOSINT: vectors 1 to 16.
            0x10...0x1F => .{ .op = .intr, .imm = @as(u32, lo & 0xF) + 1 },
            0x20...0x3F => .{ .op = .trap, .imm = lo & 0x1F },
            0x40...0x7F => .{ .op = .lb_imm22, .size = 2, .imm = imm22(lo, w1) },
            0x80...0xBF => .{ .op = .lc_imm22, .size = 2, .imm = imm22(lo, w1) },
            0xC0...0xFF => .{ .op = .ffc_imm22, .size = 2, .imm = imm22(lo, w1) },
        },
        0x01 => .{ .op = .subu_acc_loc16, .loc = lo },
        0x02 => .{ .op = .movb_acc_imm8, .imm = lo },
        0x03 => .{ .op = .subl_acc_loc32, .loc = lo },
        0x06 => .{ .op = .movl_acc_loc32, .loc = lo },
        0x07 => .{ .op = .addl_acc_loc32, .loc = lo },
        0x08 => .{ .op = .add_loc16_imm16s, .size = 2, .loc = lo, .imm = w1 },
        0x09 => .{ .op = .addb_acc_imm8, .imm = lo },
        0x04 => .{ .op = .sub_acc_loc16_shift, .loc = lo, .shift = 16 },
        0x05 => .{ .op = .add_acc_loc16_shift, .loc = lo, .shift = 16 },
        0x0A => .{ .op = .inc_loc16, .loc = lo },
        0x0B => .{ .op = .dec_loc16, .loc = lo },
        0x0C => .{ .op = .addcu_acc_loc16, .loc = lo },
        0x0D => .{ .op = .addu_acc_loc16, .loc = lo },
        0x0E => .{ .op = .movu_acc_loc16, .loc = lo },
        0x0F => .{ .op = .cmpl_acc_loc32, .loc = lo },
        // MOVA/MOVS/MOVP T,@T are aliases of ADDL/SUBL/MOVL ACC,P<<PM.
        0x10 => if (lo == 0xAC) .{ .op = .addl_acc_p_pm } else .{ .op = .mova_t_loc16, .loc = lo },
        0x11 => if (lo == 0xAC) .{ .op = .subl_acc_p_pm } else .{ .op = .movs_t_loc16, .loc = lo },
        0x13 => .{ .op = .mpys_p_t_loc16, .loc = lo },
        0x14 => .{ .op = .mac_p_loc16_pma, .size = 2, .loc = lo, .imm = w1 },
        0x1D => .{ .op = .sbbu_acc_loc16, .loc = lo },
        0x2C => .{ .op = .loopz_loc16_imm16, .size = 2, .loc = lo, .imm = w1 },
        0x2E => .{ .op = .loopnz_loc16_imm16, .size = 2, .loc = lo, .imm = w1 },
        0x84 => .{ .op = .xmac_loc16_pma, .size = 2, .loc = lo, .imm = w1 },
        0xA4 => .{ .op = .xmacd_loc16_pma, .size = 2, .loc = lo, .imm = w1 },
        0xA5 => .{ .op = .dmov_loc16, .loc = lo },
        0xA6 => .{ .op = .movdl_xt_loc32, .loc = lo },
        0xA7 => .{ .op = .movad_t_loc16, .loc = lo },
        0xAC => .{ .op = .xpread_loc16_pma, .size = 2, .loc = lo, .imm = w1 },
        0xB0 => .{ .op = .uout_pa_loc16, .size = 2, .loc = lo, .imm = w1 },
        0xB4 => .{ .op = .in_loc16_pa, .size = 2, .loc = lo, .imm = w1 },
        0xBC => .{ .op = .out_pa_loc16, .size = 2, .loc = lo, .imm = w1 },
        0xFC => .{ .op = .adrk_imm8, .imm = lo },
        0xFD => .{ .op = .sbrk_imm8, .imm = lo },
        0x15 => .{ .op = .mpya_p_loc16_imm16, .size = 2, .loc = lo, .imm = w1 },
        0x12 => .{ .op = .mpy_acc_t_loc16, .loc = lo },
        0x16 => if (lo == 0xAC) .{ .op = .movl_acc_p_pm } else .{ .op = .movp_t_loc16, .loc = lo },
        0x17 => .{ .op = .mpya_p_t_loc16, .loc = lo },
        0x18 => .{ .op = .and_loc16_imm16, .size = 2, .loc = lo, .imm = w1 },
        0x19 => .{ .op = .subb_acc_imm8, .imm = lo },
        0x1A => .{ .op = .or_loc16_imm16, .size = 2, .loc = lo, .imm = w1 },
        0x1B => .{ .op = .cmp_loc16_imm16s, .size = 2, .loc = lo, .imm = w1 },
        0x1C => .{ .op = .xor_loc16_imm16, .size = 2, .loc = lo, .imm = w1 },
        0x1E => .{ .op = .movl_loc32_acc, .loc = lo },
        0x1F => .{ .op = .subcu_acc_loc16, .loc = lo },
        0x20 => .{ .op = .mov_loc16_ier, .loc = lo },
        0x21 => .{ .op = .mov_loc16_t, .loc = lo },
        0x22 => .{ .op = .push_loc16, .loc = lo },
        0x23 => .{ .op = .mov_ier_loc16, .loc = lo },
        0x24 => .{ .op = .pread, .loc = lo },
        0x25 => .{ .op = .mov_acc_loc16_shift, .loc = lo, .shift = 16 },
        0x26 => .{ .op = .pwrite, .loc = lo },
        0x27 => .{ .op = .mov_pl_loc16, .loc = lo },
        0x28 => .{ .op = .mov_loc16_imm16, .size = 2, .loc = lo, .imm = w1 },
        0x29 => .{ .op = .clrc_mode, .imm = lo },
        0x2A => .{ .op = .pop_loc16, .loc = lo },
        0x2B => .{ .op = .mov_loc16_zero, .loc = lo },
        0x2D => .{ .op = .mov_t_loc16, .loc = lo },
        0x2F => .{ .op = .mov_ph_loc16, .loc = lo },
        0x30 => .{ .op = .mpyxu_acc_t_loc16, .loc = lo },
        0x31 => .{ .op = .mpyb_p_t_imm8, .imm = lo },
        0x32 => .{ .op = .mpyxu_p_t_loc16, .loc = lo },
        0x33 => .{ .op = .mpy_p_t_loc16, .loc = lo },
        0x34 => .{ .op = .mpy_acc_loc16_imm16, .size = 2, .loc = lo, .imm = w1 },
        0x35 => .{ .op = .mpyb_acc_t_imm8, .imm = lo },
        0x36 => .{ .op = .mpyu_acc_t_loc16, .loc = lo },
        0x37 => .{ .op = .mpyu_p_t_loc16, .loc = lo },
        0x38, 0x39 => .{ .op = .movb_ax_msb_loc16, .reg = a, .loc = lo },
        0x3B => .{ .op = .setc_mode, .imm = lo },
        0x3C, 0x3D => .{ .op = .movb_loc16_ax_lsb, .reg = a, .loc = lo },
        0x3F => .{ .op = .mov_loc16_p, .loc = lo },
        0x3E => switch (lo) {
            0x00...0x0F => .{ .op = .and_acc_imm16_shift, .size = 2, .shift = @truncate(lo & 0xF), .imm = w1 },
            0x20...0x2F => .{ .op = .xor_acc_imm16_shift, .size = 2, .shift = @truncate(lo & 0xF), .imm = w1 },
            0x58...0x5F => .{ .op = .mov_xarn_pc, .reg = @truncate(lo) },
            0x10...0x1F => .{ .op = .or_acc_imm16_shift, .size = 2, .shift = @truncate(lo & 0xF), .imm = w1 },
            0x60...0x67 => .{ .op = .lcr_xarn, .reg = @truncate(lo) },
            // XBANZ pma,*ind,ARPn: *, *++, *--, *0++, *0-- by groups of eight.
            0x30...0x57 => .{ .op = .xbanz_arpn, .size = 2, .reg = @truncate(lo), .imm = w1, .shift = switch ((lo - 0x30) >> 3) {
                0 => @backingInt(NormStep.none),
                1 => @backingInt(NormStep.inc),
                2 => @backingInt(NormStep.dec),
                3 => @backingInt(NormStep.inc_ar0),
                else => @backingInt(NormStep.dec_ar0),
            } },
            0x68...0x6F => .{ .op = .xcall_pma_arpn, .size = 2, .reg = @truncate(lo), .imm = w1 },
            0x70...0x77 => .{ .op = .xb_pma_arpn, .size = 2, .reg = @truncate(lo), .imm = w1 },
            else => null,
        },
        0x40...0x4F => .{ .op = .tbit_loc16_bit, .loc = lo, .imm = hi & 0xF },
        0x50, 0x51 => .{ .op = .orb_ax_imm8, .reg = a, .imm = lo },
        0x52, 0x53 => .{ .op = .cmpb_ax_imm8, .reg = a, .imm = lo },
        0x54, 0x55 => .{ .op = .cmp_ax_loc16, .reg = a, .loc = lo },
        0x56 => decode56(lo, w1),
        0x57 => .{ .op = .movh_loc16_p, .loc = lo },
        0x58...0x5D => .{ .op = .movz_arn_loc16, .reg = n, .loc = lo },
        0x5E, 0x5F => .{ .op = .mov_arn_loc16, .reg = if (hi == 0x5E) 6 else 7, .loc = lo },
        0x60...0x6F => .{ .op = .sb_cond, .cond = @truncate(hi), .imm = lo },
        0x70, 0x71 => .{ .op = .xor_ax_loc16, .reg = a, .loc = lo },
        0x72, 0x73 => .{ .op = .add_loc16_ax, .reg = a, .loc = lo },
        0x74, 0x75 => .{ .op = .sub_loc16_ax, .reg = a, .loc = lo },
        0x76 => switch (lo) {
            0x04 => .{ .op = .lc_xar7 },
            0x10 => .{ .op = .lrete },
            0x14 => .{ .op = .lret },
            0x1C => .{ .op = .intr, .imm = emuint_vector },
            0x1E => .{ .op = .reset },
            0x24 => .{ .op = .estop1 },
            0x3F => .{ .op = .iack_imm16, .size = 2, .imm = w1 },
            0x00 => .{ .op = .pop_st1 },
            0x01 => .{ .op = .pop_dp_st1 },
            0x02 => .{ .op = .iret },
            0x03 => .{ .op = .pop_dp },
            0x05 => .{ .op = .pop_arn_arm, .reg = 2 },
            0x06 => .{ .op = .pop_arn_arm, .reg = 4 },
            0x07 => .{ .op = .pop_arn_arm, .reg = 0 },
            0x08 => .{ .op = .push_st1 },
            0x09 => .{ .op = .push_dp_st1 },
            0x0A => .{ .op = .push_ifr },
            0x0B => .{ .op = .push_dp },
            0x0C => .{ .op = .push_arn_arm, .reg = 4 },
            0x0D => .{ .op = .push_arn_arm, .reg = 0 },
            0x0E => .{ .op = .push_dbgier },
            0x0F => .{ .op = .push_arn_arm, .reg = 2 },
            0x12 => .{ .op = .pop_dbgier },
            0x13 => .{ .op = .pop_st0 },
            0x15 => .{ .op = .pop_t_st0 },
            0x17 => .{ .op = .nasp },
            0x19 => .{ .op = .push_t_st0 },
            0x21 => .{ .op = .idle },
            // INTR NMI.
            0x16 => .{ .op = .intr, .imm = nmi_vector },
            0x18 => .{ .op = .push_st0 },
            0x20 => .{ .op = .lb_xar7 },
            0x23 => .{ .op = .or_ier_imm16, .size = 2, .imm = w1 },
            0x26 => .{ .op = .and_ier_imm16, .size = 2, .imm = w1 },
            0x27 => .{ .op = .or_ifr_imm16, .size = 2, .imm = w1 },
            0x2F => .{ .op = .and_ifr_imm16, .size = 2, .imm = w1 },
            0x11 => .{ .op = .pop_p },
            0x1A => .{ .op = .edis },
            0x1B => .{ .op = .asp },
            0x1D => .{ .op = .push_p },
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
        0x81 => .{ .op = .add_acc_loc16_shift, .loc = lo },
        0x85 => .{ .op = .mov_acc_loc16_shift, .loc = lo },
        0x87 => .{ .op = .movl_xt_loc32, .loc = lo },
        0x88 => .{ .op = .movz_arn_loc16, .reg = 6, .loc = lo },
        0x89 => .{ .op = .and_acc_loc16, .loc = lo },
        0x82, 0x83, 0x86, 0x8A, 0x8B, 0x8E, 0xC4, 0xC5 => .{ .op = .movl_xarn_loc32, .reg = movlLoadReg(hi), .loc = lo },
        0x3A, 0xA0, 0xA2, 0xA8, 0xAA, 0xB2, 0xC2, 0xC3 => .{ .op = .movl_loc32_xarn, .reg = movlStoreReg(hi), .loc = lo },
        0x8D => .{ .op = .movl_xarn_imm22, .size = 2, .reg = @truncate(lo >> 6), .imm = imm22(lo, w1) },
        0x8F => switch (lo >> 6) {
            0, 1 => .{ .op = .movl_xarn_imm22, .size = 2, .reg = @as(u3, 4) + @as(u3, @truncate(lo >> 6)), .imm = imm22(lo, w1) },
            // BAR: 10 for EQ, 11 for NEQ, then ARn and ARm.
            else => .{ .op = .bar, .size = 2, .reg = @truncate(lo >> 3), .reg2 = @truncate(lo), .cond = if (lo & 0x40 == 0) 0x1 else 0x0, .imm = w1 },
        },
        0x8C => .{ .op = .mpy_p_loc16_imm16, .size = 2, .loc = lo, .imm = w1 },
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
        0xAB => .{ .op = .movl_loc32_xt, .loc = lo },
        0xAE => .{ .op = .sub_acc_loc16_shift, .loc = lo },
        0xAF => .{ .op = .or_acc_loc16, .loc = lo },
        0xB1 => .{ .op = .mov_loc16_acc_shift, .loc = lo, .shift = 1 },
        0xB3 => .{ .op = .movh_loc16_acc_shift, .loc = lo, .shift = 1 },
        0xB5 => if (lo & 0x80 == 0)
            .{ .op = .rptb_loc16, .size = 2, .loc = @truncate(w1), .imm = lo }
        else
            .{ .op = .rptb_imm16, .size = 2, .imm = @as(u32, w1) << 8 | (lo & 0x7F) },
        0xB7 => .{ .op = .xor_acc_loc16, .loc = lo },
        0xAD => .{ .op = .movst0, .imm = lo },
        0xB6 => .{ .op = .movb_xarn_imm8, .reg = 7, .imm = lo },
        0xB8...0xBB => .{ .op = .movz_dp_imm10, .imm = w0 & 0x3FF },
        0xBD, 0xBF => blk: {
            // FPU register moves have a second word 0000 1111 00RR RRH0: RRRR = 4 + a
            // for Ra (4 to 11), H = 1 for RaH, 0 for RaL. Any other second word is an
            // absolute address: MOVL *(0:16bit),loc32 (0xBD) or MOVL loc32,*(0:16bit)
            // (0xBF).
            const r = (w1 >> 2) & 0xF;
            if (w1 & 0xFFC1 != 0x0F00 or r < 4 or r > 11) {
                const op: Op = if (hi == 0xBD) .movl_abs16_loc32 else .movl_loc32_abs16;
                break :blk .{ .op = op, .size = 2, .loc = lo, .imm = w1 };
            }
            const high = w1 & 2 != 0;
            const op: Op = if (hi == 0xBD)
                (if (high) .mov32_rah_reg else .mov32_ral_reg)
            else
                (if (high) .mov32_reg_rah else .mov32_reg_ral);
            break :blk .{ .op = op, .size = 2, .loc = lo, .reg = @intCast(r - 4) };
        },
        0xBE => .{ .op = .movb_xarn_imm8, .reg = 6, .imm = lo },
        0xC0, 0xC1 => .{ .op = .and_loc16_ax, .reg = a, .loc = lo },
        0xC6, 0xC7 => .{ .op = .movb_ax_lsb_loc16, .reg = a, .loc = lo },
        0xC8, 0xC9 => .{ .op = .movb_loc16_ax_msb, .reg = a, .loc = lo },
        0xCA, 0xCB => .{ .op = .or_ax_loc16, .reg = a, .loc = lo },
        0xCC, 0xCD => .{ .op = .and_ax_loc16_imm16, .size = 2, .reg = a, .loc = lo, .imm = w1 },
        0xCE, 0xCF => .{ .op = .and_ax_loc16, .reg = a, .loc = lo },
        0xD0...0xD5 => .{ .op = .movb_xarn_imm8, .reg = n, .imm = lo },
        0xD6, 0xD7 => .{ .op = .movb_arn_imm8, .reg = n, .imm = lo },
        0xD8...0xDF => .{ .op = if (lo & 0x80 == 0) .addb_xarn_imm7 else .subb_xarn_imm7, .reg = n, .imm = lo & 0x7F },
        0xEA, 0xEB => .{ .op = .subr_loc16_ax, .reg = a, .loc = lo },
        0xEC => .{ .op = .sbf_cond, .cond = 0x1, .imm = lo }, // EQ
        0xED => .{ .op = .sbf_cond, .cond = 0x0, .imm = lo }, // NEQ
        0xEE => .{ .op = .sbf_cond, .cond = 0xD, .imm = lo }, // TC
        0xEF => .{ .op = .sbf_cond, .cond = 0xC, .imm = lo }, // NTC
        0xF0, 0xF1 => .{ .op = .xorb_ax_imm8, .reg = a, .imm = lo },
        0xF2, 0xF3 => .{ .op = .xor_loc16_ax, .reg = a, .loc = lo },
        0xE0, 0xE3 => switch (lo) {
            0x00...0x3F, 0xC0...0xCF => parallelF32(hi, lo, w1),
            0x40...0xBF, 0xD0...0xEF => parallelF64(hi, lo, w1),
            // VCRC register selected by w1(15:8).
            0xF2 => if (hi == 0xE3) vcrcMove(.{ .vmov32_vcrc_mem32, .vmov32_vcrcpoly_mem32, .vmov32_vcrcsize_mem32 }, w1) else null,
            else => null,
        },
        0xE2 => switch (lo) {
            0x00 => .{ .op = .mov32_mem32_stf, .size = 2, .loc = @truncate(w1) },
            0x06 => vcrcMove(.{ .vmov32_mem32_vcrc, .vmov32_mem32_vcrcpoly, .vmov32_mem32_vcrcsize }, w1),
            0x0D => if (w1 >> 8 == 0) .{ .op = .vmov32_mem32_vstatus, .size = 2, .loc = @truncate(w1) } else null,
            0xB0 => if (w1 >> 8 == 0) .{ .op = .vmov32_vstatus_mem32, .size = 2, .loc = @truncate(w1) } else null,
            0x80 => locOnly(.mov32_stf_mem32, w1),
            0xC1 => locOnly(.vcrc32l_1, w1),
            0xC2 => locOnly(.vcrc32h_1, w1),
            // CRC operation selected by w1(15:8).
            0xCB => switch (w1 >> 8) {
                0x00 => .{ .op = .vcrc8l_1, .size = 2, .loc = @truncate(w1) },
                0x01 => .{ .op = .vcrc24l_1, .size = 2, .loc = @truncate(w1) },
                0x02 => .{ .op = .vcrc24h_1, .size = 2, .loc = @truncate(w1) },
                0x03 => .{ .op = .vcrc32p2l_1, .size = 2, .loc = @truncate(w1) },
                0x04 => .{ .op = .vcrc32p2h_1, .size = 2, .loc = @truncate(w1) },
                0x05 => .{ .op = .vmov16_vcrcdsize_mem16, .size = 2, .loc = @truncate(w1) },
                0x06 => .{ .op = .vcrcl, .size = 2, .loc = @truncate(w1) },
                0x07 => .{ .op = .vcrch, .size = 2, .loc = @truncate(w1) },
                0x08 => .{ .op = .vmov16_vcrcpsize_mem16, .size = 2, .loc = @truncate(w1) },
                else => null,
            },
            0xCC => if (w1 >> 8 == 0) .{ .op = .vcrc8h_1, .size = 2, .loc = @truncate(w1) } else null,
            0xCE, 0xCF => switch (w1 >> 8) {
                0x00 => .{ .op = if (lo == 0xCE) .vcrc16p1l_1 else .vcrc16p1h_1, .size = 2, .loc = @truncate(w1) },
                0x10 => .{ .op = if (lo == 0xCE) .vcrc16p2l_1 else .vcrc16p2h_1, .size = 2, .loc = @truncate(w1) },
                else => null,
            },
            0x02 => .{ .op = .mov32_mem32_ral, .size = 2, .reg = @truncate(w1 >> 8), .loc = @truncate(w1) },
            0x03 => .{ .op = .mov32_mem32_rah, .size = 2, .reg = @truncate(w1 >> 8), .loc = @truncate(w1) },
            0x13 => fpuMem(.mov16_mem16_rah, w1),
            0x21 => fpuMem(.f32dtof64_mem32, w1),
            0x23 => .{ .op = .movd32_rah_mem32, .size = 2, .reg = @truncate(w1 >> 8), .loc = @truncate(w1) },
            0x42 => .{ .op = .movdd32_ral_mem32, .size = 2, .reg = @truncate(w1 >> 8), .loc = @truncate(w1) },
            0x43 => .{ .op = .movdd32_rah_mem32, .size = 2, .reg = @truncate(w1 >> 8), .loc = @truncate(w1) },
            0x85 => fpuMem(.ui32tof64_mem32, w1),
            0x89 => fpuMem(.i32tof64_mem32, w1),
            0x8C => fpuMem(.f32tof64_mem32, w1),
            // Second word xxbb baaa LLLL LLLL.
            0x50 => .{ .op = .macf32_mem32_xar7, .size = 2, .reg = @truncate(w1 >> 8), .reg2 = @truncate(w1 >> 11), .loc = @truncate(w1) },
            0x70 => fpuRegsReserved(.mpy2pif32, w1, 0xFFC0),
            0x71 => fpuRegsReserved(.div2pif32, w1, 0xFFC0),
            0x72 => fpuRegsReserved(.log2f32, w1, 0xFFC0),
            0x73 => fpuRegsReserved(.iexp2f32, w1, 0xFFC0),
            0x74 => fpuRegsReserved(.divf32, w1, 0xFE00),
            0x77 => fpuRegsReserved(.sqrtf32, w1, 0xFFC0),
            0x78 => fpuRegsReserved(.sinpuf32, w1, 0xFFC0),
            0x79 => fpuRegsReserved(.cospuf32, w1, 0xFFC0),
            0x7A => fpuRegsReserved(.atanpuf32, w1, 0xFFC0),
            // RdH in w1(11:9).
            0x7C => blk: {
                if (w1 >> 12 != 0) break :blk null;
                var instr = fpuRegs(.quadf32, w1);
                instr.reg4 = @truncate(w1 >> 9);
                break :blk instr;
            },
            0x84 => fpuMem(.ui32tof32_rah_mem32, w1),
            0x88 => fpuMem(.i32tof32_rah_mem32, w1),
            0xC4 => fpuMem(.ui16tof32_rah_mem16, w1),
            0xC8 => fpuMem(.i16tof32_rah_mem16, w1),
            0x90...0x9F => .{ .op = .mov32_ral_mem32, .size = 2, .reg = @truncate(w1 >> 8), .loc = @truncate(w1), .cond = @truncate(lo) },
            0xA0...0xAF => .{ .op = .mov32_rah_mem32, .size = 2, .reg = @truncate(w1 >> 8), .loc = @truncate(w1), .cond = @truncate(lo) },
            else => null,
        },
        0xE5 => switch (lo) {
            0x24 => .{ .op = .vcrcclr },
            0x2C => .{ .op = .vsetcrcmsgflip },
            0x2D => .{ .op = .vclrcrcmsgflip },
            0x2E => .{ .op = .vswapcrc },
            0x62 => .{ .op = .restore },
            0x63 => .{ .op = .zeroa },
            0x64 => .{ .op = .subc4ui32 },
            0x65 => .{ .op = .subc2ui64 },
            0x66 => .{ .op = .subc3f64 },
            0x68 => .{ .op = .absi32div32 },
            0x69 => .{ .op = .absi32div32u },
            0x6A => .{ .op = .negi32div32 },
            0x6B => .{ .op = .enegi32div32 },
            0x6C => .{ .op = .mnegi32div32 },
            0xA8 => .{ .op = .absi64div32 },
            0xA9 => .{ .op = .absi64div32u },
            0xAA => .{ .op = .negi64div32 },
            0xAB => .{ .op = .enegi64div32 },
            0xAC => .{ .op = .mnegi64div32 },
            0xB8 => .{ .op = .absi64div64 },
            0xB9 => .{ .op = .absi64div64u },
            0xBA => .{ .op = .negi64div64 },
            0xBB => .{ .op = .enegi64div64 },
            0xBC => .{ .op = .mnegi64div64 },
            0x80...0x8F => .{ .op = .testtf, .cond = @truncate(lo) },
            // dis2000 reads bit 3 as don't care.
            0x90...0x9F => .{ .op = .zero_rah, .reg = @truncate(lo) },
            0xA0...0xA7 => .{ .op = .cmpf32_zero, .reg = @truncate(lo) },
            0xB0...0xB7 => .{ .op = .cmpf64_zero, .reg = @truncate(lo) },
            0xBE => .{ .op = .predivf64 },
            0xBF => .{ .op = .postdivf64 },
            else => null,
        },
        0xE6 => switch (lo) {
            // Mask bits 10:5 in w0, mask bits 4:0 in w1(15:11), values in w1(10:0).
            0x00...0x3F => .{ .op = .setflg, .size = 2, .imm = (@as(u32, lo) << 5 | w1 >> 11) << 16 | (w1 & 0x7FF) },
            0x40...0x7F => .{ .op = .save, .size = 2, .imm = (@as(u32, lo & 0x3F) << 5 | w1 >> 11) << 16 | (w1 & 0x7FF) },
            // Bit 15 of the second word selects the 64-bit variant.
            0x84 => fpuRegsReserved(if (w1 & 0x8000 != 0) .f64toi64 else .f64toi32, w1, 0x7FC0),
            0x85 => fpuRegsReserved(if (w1 & 0x8000 != 0) .i64tof64 else .i32tof64, w1, 0x7FC0),
            0x86 => fpuRegsReserved(if (w1 & 0x8000 != 0) .f64toui64 else .f64toui32, w1, 0x7FC0),
            0x87 => fpuRegsReserved(if (w1 & 0x8000 != 0) .ui64tof64 else .ui32tof64, w1, 0x7FC0),
            0x88 => fpuRegsReserved(.f32toi32, w1, 0xFFC0),
            0x89 => fpuRegsReserved(.i32tof32, w1, 0xFFC0),
            0x8A => fpuRegsReserved(.f32toui32, w1, 0xFFC0),
            0x8B => fpuRegsReserved(.ui32tof32, w1, 0xFFC0),
            // Bit 15 of the second word selects the rounding variant.
            0x8C => fpuRegsReserved(if (w1 & 0x8000 == 0) .f32toi16 else .f32toi16r, w1, 0x7FC0),
            0x8D => fpuRegsReserved(.i16tof32, w1, 0xFFC0),
            0x8E => fpuRegsReserved(if (w1 & 0x8000 == 0) .f32toui16 else .f32toui16r, w1, 0x7FC0),
            0x8F => fpuRegsReserved(.ui16tof32, w1, 0xFFC0),
            0x90 => fpuRegsReserved(.f64tof32, w1, 0xFFC0),
            0x91 => fpuRegsReserved(.f32tof64, w1, 0xFFC0),
            0x92 => fpuRegsReserved(if (w1 & 0x8000 != 0) .eisqrtf64 else .eisqrtf32, w1, 0x7FC0),
            0x93 => fpuRegsReserved(if (w1 & 0x8000 != 0) .einvf64 else .einvf32, w1, 0x7FC0),
            0x94 => fpuRegsReserved(.cmpf32, w1, 0xFFC0),
            0x95 => fpuRegsReserved(.absf32, w1, 0xFFC0),
            0x96 => fpuRegsReserved(.maxf32, w1, 0xFFC0),
            0x97 => fpuRegsReserved(.minf32, w1, 0xFFC0),
            0x98 => fpuRegsReserved(.cmpf64, w1, 0xFFC0),
            0x99 => fpuRegsReserved(.absf64, w1, 0xFFC0),
            0x9A => fpuRegsReserved(.maxf64, w1, 0xFFC0),
            0x9B => fpuRegsReserved(.minf64, w1, 0xFFC0),
            // RcH in w1(8:6), RdH in w1(11:9).
            0x9C, 0x9D, 0x9E, 0x9F => blk: {
                const op: Op = switch (lo) {
                    0x9C => .maxf32_mov32,
                    0x9D => .minf32_mov32,
                    0x9E => .maxf64_mov64,
                    else => .minf64_mov64,
                };
                var instr = fpuRegs(op, w1);
                instr.reg4 = @truncate(w1 >> 9);
                break :blk instr;
            },
            0xA0...0xAF => condFpuRegs(.negf32, lo, w1),
            0xB0...0xBF => condFpuRegs(.negf64, lo, w1),
            0xC0...0xCF => condFpuRegs(.mov32_rah_rbh, lo, w1),
            0xD0...0xDF => condFpuRegs(.mov64, lo, w1),
            0xE0...0xEF => condFpuRegs(.swapf, lo, w1),
            0xF1 => fpuRegsReserved(if (w1 & 0x8000 != 0) .fracf64 else .fracf32, w1, 0x7FC0),
            0xF4 => fpuRegsReserved(.mov32_rah_rbl, w1, 0xFFC0),
            0xF5 => fpuRegsReserved(.mov32_ral_rbh, w1, 0xFFC0),
            else => null,
        },
        0xE7 => switch (lo) {
            0x00 => fpuRegs(.mpyf32, w1),
            0x10 => fpuRegs(.addf32, w1),
            0x20 => fpuRegs(.subf32, w1),
            0x40...0x43 => parallelMpyF32(.mpyf32_addf32, lo, w1),
            0x50...0x53 => parallelMpyF32(.mpyf32_subf32, lo, w1),
            0x80 => fpuRegs(.mpyf64, w1),
            0x90 => fpuRegs(.addf64, w1),
            0xA0 => fpuRegs(.subf64, w1),
            // dis2000 reads w0(3:2) as don't care.
            0xC0...0xCF => parallelMpyF32(.mpyf64_addf64, lo, w1),
            0xD0...0xDF => parallelMpyF32(.mpyf64_subf64, lo, w1),
            0x54 => .{ .op = .vmovzi_vcrcpoly, .size = 2, .imm = w1 },
            0x55 => .{ .op = .vmovix_vcrcpoly, .size = 2, .imm = w1 },
            0x56 => .{ .op = .vsetcrcsize, .size = 2, .imm = w1 & 0x071F },
            else => null,
        },
        0xE9 => switch (lo) {
            // 16-bit immediate split as w0(2:0):w1(15:3), register in w1(2:0).
            0x00...0x07 => .{ .op = .movix_ral, .size = 2, .reg = @truncate(w1), .imm = (@as(u32, lo & 7) << 13) | (w1 >> 3) },
            0x08...0x0F => .{ .op = .movxi_ral, .size = 2, .reg = @truncate(w1), .imm = (@as(u32, lo & 7) << 13) | (w1 >> 3) },
            0x10...0x17 => .{ .op = .cmpf64_imm, .size = 2, .reg = @truncate(w1), .imm = (@as(u32, lo & 7) << 13) | (w1 >> 3) },
            0x20...0x27 => .{ .op = .maxf64_imm, .size = 2, .reg = @truncate(w1), .imm = (@as(u32, lo & 7) << 13) | (w1 >> 3) },
            0x30...0x37 => .{ .op = .minf64_imm, .size = 2, .reg = @truncate(w1), .imm = (@as(u32, lo & 7) << 13) | (w1 >> 3) },
            // 16-bit float immediate split as w0(5:0):w1(15:6), Rb in w1(5:3), Ra in w1(2:0).
            0x40...0x7F => .{ .op = .mpyf64_imm, .size = 2, .reg = @truncate(w1), .reg2 = @truncate(w1 >> 3), .imm = (@as(u32, lo & 0x3F) << 10) | (w1 >> 6) },
            0x80...0xBF => .{ .op = .addf64_imm, .size = 2, .reg = @truncate(w1), .reg2 = @truncate(w1 >> 3), .imm = (@as(u32, lo & 0x3F) << 10) | (w1 >> 6) },
            0xC0...0xFF => .{ .op = .subf64_imm, .size = 2, .reg = @truncate(w1), .reg2 = @truncate(w1 >> 3), .imm = (@as(u32, lo & 0x3F) << 10) | (w1 >> 6) },
            else => null,
        },
        0xE8 => switch (lo) {
            // 16-bit float immediate split as w0(2:0):w1(15:3), register in w1(2:0).
            0x00...0x07 => .{ .op = .moviz, .size = 2, .reg = @truncate(w1), .imm = (@as(u32, lo & 7) << 13) | (w1 >> 3) },
            0x08...0x0F => .{ .op = .movxi, .size = 2, .reg = @truncate(w1), .imm = (@as(u32, lo & 7) << 13) | (w1 >> 3) },
            0x10...0x17 => .{ .op = .cmpf32_imm, .size = 2, .reg = @truncate(w1), .imm = (@as(u32, lo & 7) << 13) | (w1 >> 3) },
            0x20...0x27 => .{ .op = .maxf32_imm, .size = 2, .reg = @truncate(w1), .imm = (@as(u32, lo & 7) << 13) | (w1 >> 3) },
            0x30...0x37 => .{ .op = .minf32_imm, .size = 2, .reg = @truncate(w1), .imm = (@as(u32, lo & 7) << 13) | (w1 >> 3) },
            // 16-bit float immediate split as w0(5:0):w1(15:6), RbH in w1(5:3), RaH in w1(2:0).
            0x40...0x7F => .{ .op = .mpyf32_imm, .size = 2, .reg = @truncate(w1), .reg2 = @truncate(w1 >> 3), .imm = (@as(u32, lo & 0x3F) << 10) | (w1 >> 6) },
            0x80...0xBF => .{ .op = .addf32_imm, .size = 2, .reg = @truncate(w1), .reg2 = @truncate(w1 >> 3), .imm = (@as(u32, lo & 0x3F) << 10) | (w1 >> 6) },
            0xC0...0xFF => .{ .op = .subf32_imm, .size = 2, .reg = @truncate(w1), .reg2 = @truncate(w1 >> 3), .imm = (@as(u32, lo & 0x3F) << 10) | (w1 >> 6) },
            else => null,
        },
        0xF4 => .{ .op = .mov_abs16_loc16, .size = 2, .loc = lo, .imm = w1 },
        0xF5 => .{ .op = .mov_loc16_abs16, .size = 2, .loc = lo, .imm = w1 },
        0xF6 => .{ .op = .rpt_imm8, .imm = lo },
        0xF8...0xFB => .{ .op = .mov_dp_imm10, .imm = w0 & 0x3FF },
        0xF7 => .{ .op = .rpt_loc16, .loc = lo },
        0xFE => .{ .op = if (lo & 0x80 == 0) .addb_sp_imm7 else .subb_sp_imm7, .imm = lo & 0x7F },
        0xFF => decodeFF(lo, w1),
        else => null,
    };
}

fn decode56(lo: u8, w1: u16) ?Instruction {
    const loc: u8 = @truncate(w1);
    return switch (lo) {
        // Second word 0000 SHFT LLLL LLLL.
        0x00 => if (w1 >> 12 == 0) .{ .op = .sub_acc_loc16_shift, .size = 2, .loc = loc, .shift = @truncate(w1 >> 8) } else null,
        0x01 => locOnly(.addl_loc32_acc, w1),
        0x02 => if (w1 >> 8 == 0) .{ .op = .mov_ovc_loc16, .size = 2, .loc = loc } else null,
        0x03 => if (w1 >> 12 == 0) .{ .op = .mov_acc_loc16_shift, .size = 2, .loc = loc, .shift = @truncate(w1 >> 8) } else null,
        0x04 => if (w1 >> 12 == 0) .{ .op = .add_acc_loc16_shift, .size = 2, .loc = loc, .shift = @truncate(w1 >> 8) } else null,
        0x05 => locOnly(.impyl_p_xt_loc32, w1),
        0x06 => locOnly(.mov_acc_loc16_t, w1),
        0x08 => .{ .op = .and_acc_imm16_shift, .size = 2, .shift = 16, .imm = w1 },
        // Second word 1x00 0111 LLLL LLLL: *XAR7 (x = 1) or *XAR7++ (x = 0).
        0x07 => xar7Prog(.mac_p_loc16_xar7, w1),
        0x4B => xar7Prog(.dmac_loc32_xar7, w1),
        0x4D => xar7Prog(.imacl_loc32_xar7, w1),
        0x4F => xar7Prog(.qmacl_loc32_xar7, w1),
        0x0A => .{ .op = .xbanz, .size = 2, .imm = w1, .shift = @backingInt(NormStep.inc) },
        0x0B => .{ .op = .xbanz, .size = 2, .imm = w1, .shift = @backingInt(NormStep.dec) },
        0x0C => .{ .op = .xbanz, .size = 2, .imm = w1, .shift = @backingInt(NormStep.none) },
        0x0E => .{ .op = .xbanz, .size = 2, .imm = w1, .shift = @backingInt(NormStep.inc_ar0) },
        0x0F => .{ .op = .xbanz, .size = 2, .imm = w1, .shift = @backingInt(NormStep.dec_ar0) },
        0x13 => locOnly(.zalr_acc_loc16, w1),
        0x14 => .{ .op = .xb_al },
        0x34 => .{ .op = .xcall_al },
        0x3C => locOnly(.xpread_loc16_al, w1),
        0x3D => locOnly(.xpwrite_al_loc16, w1),
        0xD0...0xDF => .{ .op = .xb_pma_cond, .size = 2, .cond = @truncate(lo), .imm = w1 },
        0xE0...0xEF => .{ .op = .xcall_pma_cond, .size = 2, .cond = @truncate(lo), .imm = w1 },
        0xF0...0xFF => .{ .op = .xretc_cond, .cond = @truncate(lo) },
        // Second word 0000 BBBB LLLL LLLL.
        0x09 => if (w1 >> 12 == 0) .{ .op = .tclr_loc16_bit, .size = 2, .loc = loc, .imm = (w1 >> 8) & 0xF } else null,
        0x0D => if (w1 >> 12 == 0) .{ .op = .tset_loc16_bit, .size = 2, .loc = loc, .imm = (w1 >> 8) & 0xF } else null,
        0x10 => .{ .op = .asrl_acc_t },
        0x11 => locOnly(.sqrs_loc16, w1),
        0x12 => .{ .op = .setc_st1, .imm = st1_cnf },
        0x15 => locOnly(.sqra_loc16, w1),
        0x16 => .{ .op = .clrc_st1, .imm = st1_amode },
        0x17 => locOnly(.subcul_acc_loc32, w1),
        // CMPR 0/1/2/3, numbered by comparison.
        0x18 => .{ .op = .cmpr, .imm = 2 },
        0x19 => .{ .op = .cmpr, .imm = 1 },
        0x1C => .{ .op = .cmpr, .imm = 3 },
        0x1D => .{ .op = .cmpr, .imm = 0 },
        0x1A => .{ .op = .setc_st1, .imm = st1_m0m1map },
        0x1B => .{ .op = .clrc_st1, .imm = st1_xf },
        0x1E => .{ .op = .setc_st1, .imm = st1_amode },
        0x1F => .{ .op = .setc_st1, .imm = st1_objmode },
        0x20 => .{ .op = .norm_acc_arp, .imm = @backingInt(NormStep.dec) },
        0x21 => locOnly(.movx_tl_loc16, w1),
        0x22 => .{ .op = .lsrl_acc_t },
        0x23 => locOnly(.add_acc_loc16_t, w1),
        0x24 => .{ .op = .norm_acc_arp, .imm = @backingInt(NormStep.none) },
        0x25 => locOnly(.tbit_loc16_t, w1),
        0x26 => .{ .op = .setc_st1, .imm = st1_xf },
        0x27 => locOnly(.sub_acc_loc16_t, w1),
        0x28 => locOnly(.movu_loc16_ovc, w1),
        0x29 => locOnly(.mov_loc16_ovc, w1),
        0x2C => .{ .op = .asr64_t },
        // Second word xxxx COND LLLL LLLL.
        0x2A, 0x2B => .{ .op = .mov_loc16_ax_cond, .size = 2, .reg = @truncate(lo & 1), .loc = loc, .cond = @truncate(w1 >> 8) },
        // Second word 0000 0SHF LLLL LLLL, SHF = shift - 1.
        0x2D => if (w1 >> 11 == 0) .{ .op = .mov_loc16_acc_shift, .size = 2, .loc = loc, .shift = @as(u5, @truncate((w1 >> 8) & 7)) + 1 } else null,
        0x2F => if (w1 >> 11 == 0) .{ .op = .movh_loc16_acc_shift, .size = 2, .loc = loc, .shift = @as(u5, @truncate((w1 >> 8) & 7)) + 1 } else null,
        0x30 => .{ .op = .norm_acc_arp, .imm = @backingInt(NormStep.dec_ar0) },
        0x36 => .{ .op = .clrc_st1, .imm = st1_objmode },
        0x37 => .{ .op = .clrc_st1, .imm = st1_cnf },
        0x38, 0x39 => .{ .op = .mov_pm_ax, .reg = @truncate(lo & 1) },
        0x3F => .{ .op = .clrc_st1, .imm = st1_m0m1map },
        0x42 => locOnly(.qmpyxul_p_xt_loc32, w1),
        0x43 => locOnly(.impysl_p_xt_loc32, w1),
        0x45 => locOnly(.qmpysl_p_xt_loc32, w1),
        0x46 => locOnly(.qmpyal_p_xt_loc32, w1),
        0x49 => locOnly(.subrl_loc32_acc, w1),
        0x4C => locOnly(.impyal_p_xt_loc32, w1),
        0x4E => .{ .op = .xor_acc_imm16_shift, .size = 2, .shift = 16, .imm = w1 },
        0x50 => locOnly(.minl_acc_loc32, w1),
        0x51 => locOnly(.maxcul_p_loc32, w1),
        0x53 => locOnly(.addul_acc_loc32, w1),
        0x55 => locOnly(.subul_acc_loc32, w1),
        0x56 => .{ .op = .mov_tl_zero },
        0x59 => locOnly(.mincul_p_loc32, w1),
        0x5A => .{ .op = .norm_acc_arp, .imm = @backingInt(NormStep.inc) },
        0x5C => .{ .op = .clrc_ovc },
        0x61 => locOnly(.maxl_acc_loc32, w1),
        0x62 => locOnly(.movu_ovc_loc16, w1),
        0x63 => locOnly(.qmpyl_acc_xt_loc32, w1),
        0x67 => locOnly(.qmpyl_p_xt_loc32, w1),
        0x70, 0x71 => .{ .op = .flip_ax, .reg = @truncate(lo & 1) },
        0x77 => .{ .op = .norm_acc_arp, .imm = @backingInt(NormStep.inc_ar0) },
        0x32 => .{ .op = .negtc_acc },
        0x33 => .{ .op = .zapa },
        0x35 => .{ .op = .csb_acc },
        0x3E => .{ .op = .sat64 },
        0x3B => .{ .op = .lsll_acc_t },
        0x40 => locOnly(.addcl_acc_loc32, w1),
        0x41 => locOnly(.subl_loc32_acc, w1),
        0x44 => locOnly(.impyl_acc_xt_loc32, w1),
        0x47 => locOnly(.qmpyul_p_xt_loc32, w1),
        0x4A => .{ .op = .or_acc_imm16_shift, .size = 2, .shift = 16, .imm = w1 },
        0x48 => if (w1 >> 12 == 0) .{ .op = .movl_loc32_acc_cond, .size = 2, .loc = loc, .cond = @truncate(w1 >> 8) } else null,
        0x52 => .{ .op = .lsl64_t },
        0x54 => locOnly(.subbl_acc_loc32, w1),
        0x57 => locOnly(.addul_p_loc32, w1),
        0x58 => .{ .op = .neg64 },
        0x5B => .{ .op = .lsr64_t },
        0x5D => locOnly(.subul_p_loc32, w1),
        0x5E => .{ .op = .cmp64 },
        0x5F => .{ .op = .abstc_acc },
        0x65 => locOnly(.impyxul_p_xt_loc32, w1),
        0x72, 0x73 => .{ .op = .max_ax_loc16, .size = 2, .reg = @truncate(lo & 1), .loc = loc },
        0x74, 0x75 => .{ .op = .min_ax_loc16, .size = 2, .reg = @truncate(lo & 1), .loc = loc },
        0x80...0x8F => .{ .op = .asr64_imm, .shift = @as(u5, @truncate(lo & 0xF)) + 1 },
        0x90...0x9F => .{ .op = .lsr64_imm, .shift = @as(u5, @truncate(lo & 0xF)) + 1 },
        0xA0...0xAF => .{ .op = .lsl64_imm, .shift = @as(u5, @truncate(lo & 0xF)) + 1 },
        0xB0...0xBF => .{ .op = .movb_loc16_imm8_cond, .size = 2, .loc = loc, .imm = w1 >> 8, .cond = @truncate(lo) },
        0xC0...0xCF => .{ .op = .bf_cond, .size = 2, .cond = @truncate(lo), .imm = w1 },
        else => null,
    };
}

/// MAC family with a `*XAR7` / `*XAR7++` program-memory operand: second word
/// 1100 0111 LLLL LLLL (`*XAR7`) or 1000 0111 LLLL LLLL (`*XAR7++`, reg = 1).
fn xar7Prog(op: Op, w1: u16) ?Instruction {
    return switch (w1 >> 8) {
        0xC7 => .{ .op = op, .size = 2, .loc = @truncate(w1) },
        0x87 => .{ .op = op, .size = 2, .loc = @truncate(w1), .reg = 1 },
        else => null,
    };
}

/// Two-word form whose second word is 0000 0000 LLLL LLLL (`dis2000` rejects
/// any other high byte).
fn locOnly(op: Op, w1: u16) ?Instruction {
    return if (w1 >> 8 == 0) .{ .op = op, .size = 2, .loc = @truncate(w1) } else null;
}

fn decodeFF(lo: u8, w1: u16) ?Instruction {
    const low4: u5 = @truncate(lo & 0xF);
    const a: u3 = @truncate((lo >> 4) & 1);
    return switch (lo) {
        0x00...0x0F => .{ .op = .sub_acc_imm16_shift, .size = 2, .shift = low4, .imm = w1 },
        0x10...0x1F => .{ .op = .add_acc_imm16_shift, .size = 2, .shift = low4, .imm = w1 },
        0x20...0x2F => .{ .op = .mov_acc_imm16_shift, .size = 2, .shift = low4, .imm = w1 },
        0x30...0x3F => .{ .op = .lsl_acc_imm, .shift = low4 + 1 },
        0x40...0x4F => .{ .op = .sfr_acc_imm, .shift = low4 + 1 },
        0x52 => .{ .op = .ror_acc },
        0x53 => .{ .op = .rol_acc },
        0x54 => .{ .op = .neg_acc },
        0x55 => .{ .op = .not_acc },
        0x56 => .{ .op = .abs_acc },
        0x57 => .{ .op = .sat_acc },
        0x58 => .{ .op = .test_acc },
        0x50 => .{ .op = .lsl_acc_t },
        0x51 => .{ .op = .sfr_acc_t },
        0x59 => .{ .op = .cmpl_acc_p_pm },
        0x5A => .{ .op = .movl_p_acc },
        0x5C, 0x5D => .{ .op = .neg_ax, .reg = @truncate(lo & 1) },
        0x60, 0x61 => .{ .op = .sxtb_ax, .reg = @truncate(lo & 1) },
        0x5E, 0x5F => .{ .op = .not_ax, .reg = @truncate(lo & 1) },
        0x62, 0x63 => .{ .op = .lsr_ax_t, .reg = @truncate(lo & 1) },
        0x64, 0x65 => .{ .op = .asr_ax_t, .reg = @truncate(lo & 1) },
        0x66, 0x67 => .{ .op = .lsl_ax_t, .reg = @truncate(lo & 1) },
        0x68...0x6F => .{ .op = .spm, .imm = lo & 7 },
        0x70...0x7F => .{ .op = .norm_acc_xarn, .reg = @truncate(lo), .imm = (lo >> 3) & 1 },
        0x80...0x9F => .{ .op = .lsl_ax_imm, .reg = a, .shift = low4 + 1 },
        0xA0...0xBF => .{ .op = .asr_ax_imm, .reg = a, .shift = low4 + 1 },
        0xC0...0xDF => .{ .op = .lsr_ax_imm, .reg = a, .shift = low4 + 1 },
        0xE0...0xEF => .{ .op = .b_cond, .size = 2, .cond = @truncate(lo), .imm = w1 },
        0xF0 => .{ .op = .push_rb },
        0xF1 => .{ .op = .pop_rb },
        0xFF => .{ .op = .itrap1 },
        else => null,
    };
}

fn imm22(lo: u8, w1: u16) u32 {
    return @as(u32, lo & 0x3F) << 16 | w1;
}

/// Three-register FPU operations: RcH in w1(8:6), RbH in w1(5:3), RaH in w1(2:0).
/// `VMOV32` between memory and the VCRC register `w1(15:8)` selects (0: VCRC,
/// 1: VCRCPOLY, 2: VCRCSIZE).
fn vcrcMove(ops: [3]Op, w1: u16) ?Instruction {
    const sel = w1 >> 8;
    if (sel >= ops.len) return null;
    return .{ .op = ops[sel], .size = 2, .loc = @truncate(w1) };
}

fn fpuRegs(op: Op, w1: u16) Instruction {
    return .{ .op = op, .size = 2, .reg = @truncate(w1), .reg2 = @truncate(w1 >> 3), .reg3 = @truncate(w1 >> 6) };
}

/// `fpuRegs` for the operations leaving second-word bits unused: any of the
/// `reserved` bits set is an invalid encoding (null).
fn fpuRegsReserved(op: Op, w1: u16, reserved: u16) ?Instruction {
    return if (w1 & reserved == 0) fpuRegs(op, w1) else null;
}

/// FPU register and memory operand, second word 0000 0aaa LLLL LLLL: RaH in
/// w1(10:8), w1(15:11) reserved.
fn fpuMem(op: Op, w1: u16) ?Instruction {
    if (w1 >> 11 != 0) return null;
    return .{ .op = op, .size = 2, .reg = @truncate(w1 >> 8), .loc = @truncate(w1) };
}

/// Conditional two-register FPU operations: condition in w0(3:0), RbH in
/// w1(5:3), RaH in w1(2:0).
fn condFpuRegs(op: Op, lo: u8, w1: u16) Instruction {
    var instr = fpuRegs(op, w1);
    instr.cond = @truncate(lo);
    return instr;
}

/// MPYF32 RaH,RbH,RcH || ADDF32/SUBF32 RdH,ReH,RfH: RfH in w0(1:0):w1(15),
/// ReH in w1(14:12), RdH in w1(11:9), RcH in w1(8:6), RbH in w1(5:3), RaH in
/// w1(2:0).
fn parallelMpyF32(op: Op, lo: u8, w1: u16) Instruction {
    var instr = fpuRegs(op, w1);
    instr.reg4 = @truncate(w1 >> 9);
    instr.imm = (w1 >> 12) & 7 | (@as(u32, lo & 3) << 1 | w1 >> 15) << 3;
    return instr;
}

/// MPYF32/ADDF32/SUBF32/MACF32 RaH,RbH,RcH || MOV32 (load for 0xE3, store for
/// 0xE0). Operation in w0(7:4), RcH in w0(3:1), RbH in w0(0):w1(15:14), RaH in
/// w1(13:11), RdH in w1(10:8), mem32 addressing mode in w1(7:0).
fn parallelF32(hi: u8, lo: u8, w1: u16) ?Instruction {
    const load = hi == 0xE3;
    const op: Op = switch (lo >> 4) {
        0 => if (load) .mpyf32_mov32_load else .mpyf32_mov32_store,
        1 => if (load) .addf32_mov32_load else .addf32_mov32_store,
        2 => if (load) .subf32_mov32_load else .subf32_mov32_store,
        3 => if (load) .macf32_r3_mov32_load else return null,
        0xC => if (load) .macf32_r7_mov32_load else return null,
        else => return null,
    };
    return .{
        .op = op,
        .size = 2,
        .loc = @truncate(w1),
        .reg = @truncate(w1 >> 11),
        .reg2 = @truncate(@as(u16, lo & 1) << 2 | w1 >> 14),
        .reg3 = @truncate(lo >> 1),
        .reg4 = @truncate(w1 >> 8),
    };
}

/// MPYF64/ADDF64/SUBF64/MACF64 Rd,Re,Rf || MOV32 (load for 0xE3, store for
/// 0xE0), operand fields as `parallelF32`: operation and moved half in
/// w0(7:4), Rf in w0(3:1), Re in w0(0):w1(15:14), Rd in w1(13:11), Ra in
/// w1(10:8), mem32 addressing mode in w1(7:0).
fn parallelF64(hi: u8, lo: u8, w1: u16) ?Instruction {
    const load = hi == 0xE3;
    const Kind = enum { mpy, add, sub, mac };
    const kind: Kind, const move: ParallelMove64 = switch (lo >> 4) {
        0x4 => .{ .mpy, .{ .low = false } },
        0x5 => .{ .add, .{ .low = false } },
        0x6 => .{ .sub, .{ .low = false } },
        0x7 => .{ .mac, .{ .low = false } },
        0x8 => .{ .mpy, .{ .low = true } },
        0x9 => .{ .add, .{ .low = true } },
        0xA => .{ .sub, .{ .low = true } },
        0xB => .{ .mac, .{ .low = true } },
        0xD => .{ .mac, .{ .low = false, .r7 = true } },
        0xE => .{ .mac, .{ .low = true, .r7 = true } },
        else => return null,
    };
    const op: Op = switch (kind) {
        .mpy => if (load) .mpyf64_mov32_load else .mpyf64_mov32_store,
        .add => if (load) .addf64_mov32_load else .addf64_mov32_store,
        .sub => if (load) .subf64_mov32_load else .subf64_mov32_store,
        .mac => if (load) .macf64_mov32_load else return null,
    };
    var instr = parallelF32(0xE3, lo & 0x0F, w1).?;
    instr.op = op;
    instr.imm = @bitCast(move);
    return instr;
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
    try t.expectEqual(Op.itrap0, decode(0x0000, 0).?.op);
    try t.expectEqual(Op.itrap1, decode(0xFFFF, 0).?.op);
    // MPYF32 R5H,R0H,R4H || MOV32 R3H,*+XAR4[4]
    const par = decode(0xE308, 0x2BE4).?;
    try t.expectEqual(Op.mpyf32_mov32_load, par.op);
    try t.expectEqual(.{ 5, 0, 4, 3 }, .{ par.reg, par.reg2, par.reg3, par.reg4 });
    try t.expectEqual(0xE4, par.loc);
    // ADDF32 R6H,R5H,R3H || MOV32 R2H,*+XAR4[6]
    const par_add = decode(0xE317, 0x72F4).?;
    try t.expectEqual(.{ 6, 5, 3, 2 }, .{ par_add.reg, par_add.reg2, par_add.reg3, par_add.reg4 });
    // MPYF32 R1H,R2H,R3H || ADDF32 R4H,R5H,R6H ; MPYF32 R7H,R6H,R5H || SUBF32 R0H,R1H,R2H
    const mac = decode(0xE743, 0x58D1).?;
    try t.expectEqual(Op.mpyf32_addf32, mac.op);
    try t.expectEqual(.{ 1, 2, 3, 4, 5 | 6 << 3 }, .{ mac.reg, mac.reg2, mac.reg3, mac.reg4, mac.imm });
    const msub = decode(0xE751, 0x1177).?;
    try t.expectEqual(Op.mpyf32_subf32, msub.op);
    try t.expectEqual(.{ 7, 6, 5, 0, 1 | 2 << 3 }, .{ msub.reg, msub.reg2, msub.reg3, msub.reg4, msub.imm });
    // MAXF32 R1H,R2H || MOV32 R3H,R4H
    const max_mov = decode(0xE69C, 0x08D1).?;
    try t.expectEqual(Op.maxf32_mov32, max_mov.op);
    try t.expectEqual(.{ 1, 2, 3, 4 }, .{ max_mov.reg, max_mov.reg2, max_mov.reg3, max_mov.reg4 });
    // MACF32 R7H,R6H,R4H,R5H,R1H || MOV32 R0H,*XAR4++
    const mac_mov = decode(0xE3C3, 0x6084).?;
    try t.expectEqual(Op.macf32_r7_mov32_load, mac_mov.op);
    try t.expectEqual(.{ 4, 5, 1, 0 }, .{ mac_mov.reg, mac_mov.reg2, mac_mov.reg3, mac_mov.reg4 });
    // MAXF32 R2H,#1.5 ; MINF32 R2H,#-2.0
    try t.expectEqual(Instruction{ .op = .maxf32_imm, .size = 2, .reg = 2, .imm = 0x3FC0 }, decode(0xE821, 0xFE02).?);
    try t.expectEqual(Instruction{ .op = .minf32_imm, .size = 2, .reg = 2, .imm = 0xC000 }, decode(0xE836, 0x0002).?);
    // F32TOUI16 / F32TOUI16R / F32TOI16R R1H,R2H
    try t.expectEqual(Op.f32toui16, decode(0xE68E, 0x0011).?.op);
    try t.expectEqual(Op.f32toui16r, decode(0xE68E, 0x8011).?.op);
    try t.expectEqual(Op.f32toi16r, decode(0xE68C, 0x8011).?.op);
    // I16TOF32 R3H,*+XAR4[2] ; MOV16 *+XAR4[1],R3H
    try t.expectEqual(Instruction{ .op = .i16tof32_rah_mem16, .size = 2, .reg = 3, .loc = 0xD4 }, decode(0xE2C8, 0x03D4).?);
    try t.expectEqual(Instruction{ .op = .mov16_mem16_rah, .size = 2, .reg = 3, .loc = 0xCC }, decode(0xE213, 0x03CC).?);
    // QUADF32 R1H,R6H,R5H,R4H
    const quad = decode(0xE27C, 0x0971).?;
    try t.expectEqual(.{ 1, 6, 5, 4 }, .{ quad.reg, quad.reg2, quad.reg3, quad.reg4 });
    // RPTB label,#5 with a 10-word block
    try t.expectEqual(0x05_0A, decode(0xB58A, 0x0005).?.imm);
    // 0xBD/0xBF: FPU register move or absolute 32-bit move, by second word.
    try t.expectEqual(Op.mov32_ral_reg, decode(0xBDA9, 0x0F10).?.op);
    try t.expectEqual(Op.mov32_rah_reg, decode(0xBDA9, 0x0F12).?.op);
    try t.expectEqual(Op.movl_abs16_loc32, decode(0xBDA9, 0x0F30).?.op);
    try t.expectEqual(Op.movl_abs16_loc32, decode(0xBDA4, 0x7F02).?.op);
    // SBF 3,NEQ
    try t.expectEqual(0x0, decode(0xED03, 0).?.cond);
    // FPU64: ADDF64 R2,R2,R0 || MOV32 R2H,@0x34; MACF64 R7,R6,R0,R1,R5 || MOV32 R4L,@0x0
    try t.expectEqual(
        Instruction{ .op = .addf64_mov32_load, .size = 2, .loc = 0x34, .reg = 2, .reg2 = 2, .reg3 = 0, .reg4 = 2, .imm = @bitCast(ParallelMove64{ .low = false }) },
        decode(0xE350, 0x9234).?,
    );
    try t.expectEqual(
        Instruction{ .op = .macf64_mov32_load, .size = 2, .loc = 0, .reg = 0, .reg2 = 1, .reg3 = 5, .reg4 = 4, .imm = @bitCast(ParallelMove64{ .low = true, .r7 = true }) },
        decode(0xE3EA, 0x4400).?,
    );
    try t.expectEqual(null, decode(0xE0EA, 0x4400));
    // MPYF64 R1,#0x3FE0,R2; MOVXI R1L,#0x9ABC; SAVE RNDF32=1
    try t.expectEqual(Instruction{ .op = .mpyf64_imm, .size = 2, .reg = 1, .reg2 = 2, .imm = 0x3FE0 }, decode(0xE94F, 0xF811).?);
    try t.expectEqual(Instruction{ .op = .movxi_ral, .size = 2, .reg = 1, .imm = 0x9ABC }, decode(0xE90C, 0xD5E1).?);
    try t.expectEqual(Instruction{ .op = .save, .size = 2, .imm = 0x0200_0200 }, decode(0xE650, 0x0200).?);
    // Bit 15 of the second word selects the FPU64 variant.
    try t.expectEqual(Op.einvf32, decode(0xE693, 0x0011).?.op);
    try t.expectEqual(Op.einvf64, decode(0xE693, 0x8011).?.op);
    try t.expectEqual(Op.f64toui32, decode(0xE686, 0x0011).?.op);
    try t.expectEqual(Op.f64toui64, decode(0xE686, 0x8011).?.op);
    try t.expectEqual(Instruction{ .op = .swapf, .size = 2, .reg = 1, .reg2 = 2, .cond = 2 }, decode(0xE6E2, 0x0011).?);
    // INTR INT1, INTR RTOSINT, INTR NMI, TRAP #31, IRET
    try t.expectEqual(Instruction{ .op = .intr, .imm = 1 }, decode(0x0010, 0).?);
    try t.expectEqual(Instruction{ .op = .intr, .imm = 16 }, decode(0x001F, 0).?);
    try t.expectEqual(Instruction{ .op = .intr, .imm = nmi_vector }, decode(0x7616, 0).?);
    try t.expectEqual(Instruction{ .op = .trap, .imm = 31 }, decode(0x003F, 0).?);
    try t.expectEqual(Op.iret, decode(0x7602, 0).?.op);
    // PUSH AR3:AR2, POP AR5:AR4, PUSH RB, POP RB, IDLE (encodings from cl2000).
    try t.expectEqual(Instruction{ .op = .push_arn_arm, .reg = 2 }, decode(0x760F, 0).?);
    try t.expectEqual(Instruction{ .op = .pop_arn_arm, .reg = 4 }, decode(0x7606, 0).?);
    try t.expectEqual(Op.push_rb, decode(0xFFF0, 0).?.op);
    try t.expectEqual(Op.pop_rb, decode(0xFFF1, 0).?.op);
    try t.expectEqual(Op.idle, decode(0x7621, 0).?.op);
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
