; SPDX-License-Identifier: MIT
;
; FPU32 / FPU64 / TMU instruction forms that cl2000 emits in optimised code but
; rarely for a short C function, the forms it never emits, and the special cases
; of the FPU number handling: 16-bit conversions on registers, MOV16, the
; MAXF32 / MINF32 forms on NaN, -0 and denormals, the register-only parallel
; pairs, MACF32 || MOV32, overflow / underflow flags, RNDF32 = 0 truncation, the
; TMU boundary cases, EINVF32, FRACF32, SWAPF, TESTTF, MOVD32, ZEROA, SAVE /
; RESTORE, MOV32 to and from P; on FPU64 devices, RNDF64 = 0 truncation, double
; overflow / underflow, the FPU64 parallel forms, conditional moves, 64-bit
; integer conversions, EINVF64, FRACF64 and the delay-line moves (the FPU64 slots
; stay 0 on FPU32 devices). Each result, and STF after the flag-sensitive steps,
; is written to the output block, checked word for word against the host
; computation in the emulator tests.
;
; void forms_run(uint32_t *out);
;   out: FORMS_WORDS 32-bit words, zeroed by the caller, XAR4.
;
; @date: 12.11.2026
; @author: Baptiste Pestourie

        .if __TI_EABI__
        .asg    forms_run, _forms_run
        .endif

        .global _forms_run
        .text

; Delay slots of 2p and TMU instructions, and C28x to FPU register moves.
WAIT    .macro
        NOP
        NOP
        NOP
        NOP
        NOP
        .endm

; RaH to *XAR4++.
PUT     .macro  reg
        WAIT
        MOV32   *XAR4++, reg
        .endm

; STF to *XAR4++, then LVF and LUF cleared.
SNAPF   .macro
        WAIT
        MOV32   *XAR4++, STF
        SETFLG  LVF=0, LUF=0
        .endm

; RaH = 32-bit constant.
LDF     .macro  reg, hi, lo
        MOVIZ   reg, #hi
        MOVXI   reg, #lo
        .endm

        .if .TMS320C2800_FPU64
; Ra = 64-bit constant w3:w2:w1:w0.
LDD     .macro  regh, regl, w3, w2, w1, w0
        MOVIZ   regh, #w3
        MOVXI   regh, #w2
        MOVIX   regl, #w1
        MOVXI   regl, #w0
        .endm

; Ra to *XAR4++, low word first.
PUTD    .macro  regl, regh
        WAIT
        MOV32   *XAR4++, regl
        MOV32   *XAR4++, regh
        .endm
        .endif

_forms_run:
        ADDB    SP, #4
        MOV     *-SP[4], #0
        MOV     *-SP[3], #0
        SETFLG  RNDF32=1, TF=0, ZI=0, NI=0, ZF=0, NF=0, LUF=0, LVF=0
        WAIT

; I16TOF32 / UI16TOF32 RaH,RbH: low 16 bits only.             out[0..1]
        LDF     R1H, 0x1234, 0xFFFC
        I16TOF32  R0H, R1H
        PUT     R0H                     ; -4.0
        UI16TOF32 R0H, R1H
        PUT     R0H                     ; 65532.0

; I16TOF32 / UI16TOF32 RaH,mem16.                              out[2..3]
        MOV     *-SP[1], #0x8000
        I16TOF32  R0H, *-SP[1]
        PUT     R0H                     ; -32768.0
        UI16TOF32 R0H, *-SP[1]
        PUT     R0H                     ; 32768.0

; F32TOUI16: truncation, 0 below, 65535 above, RaH(31:16) = 0. out[4..7]
        LDF     R2H, 0xFFFF, 0xFFFF
        LDF     R1H, 0x4118, 0x0000     ; 9.5
        F32TOUI16 R2H, R1H
        PUT     R2H                     ; 9
        LDF     R1H, 0xC110, 0x0000     ; -9.0
        F32TOUI16 R2H, R1H
        PUT     R2H                     ; 0
        LDF     R1H, 0x4892, 0x7C00     ; 300000.0
        F32TOUI16 R2H, R1H
        PUT     R2H                     ; 65535
        LDF     R1H, 0x7FC0, 0x0000     ; NaN, read as +inf
        F32TOUI16 R2H, R1H
        PUT     R2H                     ; 65535

; F32TOUI16R / F32TOI16R: ties to even, sign extension.       out[8..11]
        LDF     R1H, 0x4020, 0x0000     ; 2.5
        F32TOUI16R R2H, R1H
        PUT     R2H                     ; 2
        LDF     R1H, 0x4060, 0x0000     ; 3.5
        F32TOUI16R R2H, R1H
        PUT     R2H                     ; 4
        LDF     R1H, 0xC020, 0x0000     ; -2.5
        F32TOI16R R2H, R1H
        PUT     R2H                     ; -2
        LDF     R1H, 0xC7FF, 0x0000     ; -130560.0
        F32TOI16R R2H, R1H
        PUT     R2H                     ; -32768

; MOV16 mem16,RaH: low 16 bits, upper word of the slot left 0. out[12]
        LDF     R3H, 0x1234, 0xFFFC
        WAIT
        MOV16   *+XAR4[0], R3H
        ADDB    XAR4, #2

; MAXF32 / MINF32 RaH,#16FHi: flags of RaH vs the immediate.  out[13..16]
        LDF     R0H, 0x40A0, 0x0000     ; 5.0
        WAIT
        MAXF32  R0H, #5.5
        MOV32   *XAR4++, R0H            ; 5.5
        SNAPF                           ; NF
        LDF     R1H, 0xBFC0, 0x0000     ; -1.5
        WAIT
        MINF32  R1H, #-1.5
        MOV32   *XAR4++, R1H            ; -1.5
        SNAPF                           ; ZF

; NaN as infinity, denormal and -0 as zero.                   out[17..21]
        LDF     R2H, 0x7FC0, 0x0001     ; NaN
        WAIT
        MAXF32  R2H, #1.0
        MOV32   *XAR4++, R2H            ; +inf
        SNAPF                           ; neither
        LDF     R3H, 0x0000, 0x0001     ; denormal
        WAIT
        MINF32  R3H, #0.0
        MOV32   *XAR4++, R3H            ; +0
        SNAPF                           ; ZF
        LDF     R3H, 0x8000, 0x0000     ; -0
        WAIT
        CMPF32  R3H, #0.0
        SNAPF                           ; ZF

; MAXF32 / MINF32 RaH,RbH || MOV32 RcH,RdH.                    out[22..25]
        LDF     R0H, 0x3F80, 0x0000     ; 1.0
        LDF     R1H, 0x4000, 0x0000     ; 2.0
        LDF     R2H, 0x1111, 0x1111
        LDF     R3H, 0x2222, 0x2222
        WAIT
        MAXF32  R0H, R1H                ; taken: R2H = R3H
||      MOV32   R2H, R3H
        MOV32   *XAR4++, R0H            ; 2.0
        MOV32   *XAR4++, R2H            ; 0x22222222
        LDF     R2H, 0x3333, 0x3333
        WAIT
        MINF32  R1H, R0H                ; equal: not taken
||      MOV32   R2H, R3H
        MOV32   *XAR4++, R2H            ; 0x33333333
        SNAPF                           ; ZF

; MPYF32 || ADDF32 / SUBF32: sources read before writes.        out[26..29]
        LDF     R4H, 0x4040, 0x0000     ; 3.0
        LDF     R5H, 0x3F00, 0x0000     ; 0.5
        LDF     R6H, 0x4100, 0x0000     ; 8.0
        WAIT
        MPYF32  R4H, R5H, R6H           ; R4H = 4.0
||      ADDF32  R5H, R4H, R6H           ; R5H = 11.0
        PUT     R4H
        PUT     R5H
        MPYF32  R6H, R4H, R5H           ; R6H = 44.0
||      SUBF32  R4H, R6H, R5H           ; R4H = -3.0
        PUT     R6H
        PUT     R4H

; Overflow and underflow in a parallel pair.                    out[30..34]
        LDF     R4H, 0x7F00, 0x0000     ; 1.7e38
        LDF     R5H, 0x0D00, 0x0000     ; 3.9e-31
        WAIT
        MPYF32  R6H, R4H, R4H           ; +inf, LVF
||      SUBF32  R7H, R5H, R5H           ; exact 0: no LUF
        PUT     R6H
        PUT     R7H
        SNAPF                           ; LVF
        MPYF32  R6H, R5H, R5H           ; +0, LUF
||      ADDF32  R7H, R4H, R4H           ; +inf, LVF
        WAIT
        MOV32   *XAR4++, R6H
        SNAPF                           ; LVF, LUF

; MACF32 || MOV32: R3H += R2H, RdH = ReH * RfH, MOV32 flags.    out[35..42]
        MOVL    XAR5, XAR4
        LDF     R2H, 0x4000, 0x0000     ; 2.0
        LDF     R3H, 0x3F80, 0x0000     ; 1.0
        LDF     R4H, 0x4040, 0x0000     ; 3.0
        LDF     R5H, 0xC0A0, 0x0000     ; -5.0
        WAIT
        MOV32   *XAR5++, R5H            ; out[35] = -5.0, MOV32 source below
        MACF32  R3H, R2H, R6H, R4H, R5H ; R3H = 3.0, R6H = -15.0
||      MOV32   R1H, *--XAR5            ; R1H = -5.0: NF, NI
        WAIT
        MOVL    XAR4, XAR5
        ADDB    XAR4, #2
        MOV32   *XAR4++, R3H
        MOV32   *XAR4++, R6H
        MOV32   *XAR4++, R1H
        SNAPF                           ; NF, NI
        LDF     R6H, 0x3F00, 0x0000     ; 0.5
        LDF     R7H, 0x4000, 0x0000     ; 2.0
        WAIT
        MACF32  R7H, R6H, R2H, R7H, R6H ; R7H = 2.5, R2H = 1.0
||      MOV32   R1H, *-SP[4]            ; 0 (ADDB SP above): ZF, ZI
        WAIT
        MOV32   *XAR4++, R7H
        MOV32   *XAR4++, R2H
        SNAPF                           ; ZF, ZI

; RNDF32 = 0: toward zero; overflow is still infinity.          out[43..45]
        SETFLG  RNDF32=0
        LDF     R0H, 0x33C0, 0x0000     ; 0.75 ulp of 1.0
        WAIT
        ADDF32  R1H, #1.0, R0H
        PUT     R1H                     ; 1.0
        LDF     R0H, 0x7F7F, 0xFFFF     ; max float
        WAIT
        ADDF32  R1H, R0H, R0H
        PUT     R1H                     ; +inf
        SNAPF                           ; LVF
        SETFLG  RNDF32=1

; TMU: MPY2PIF32 / DIV2PIF32 overflow and underflow.            out[46..49]
        LDF     R0H, 0x7F00, 0x0000     ; 1.7e38
        WAIT
        MPY2PIF32 R1H, R0H
        PUT     R1H                     ; +inf
        SNAPF                           ; LVF
        LDF     R0H, 0x00A0, 0x0000     ; 1.5e-38
        WAIT
        DIV2PIF32 R1H, R0H
        PUT     R1H                     ; +0
        SNAPF                           ; LUF

; DIVF32 boundary cases.                                       out[50..54]
        ZERO    R0H
        LDF     R1H, 0xBF80, 0x0000     ; -1.0
        LDF     R2H, 0x7F80, 0x0000     ; +inf
        WAIT
        DIVF32  R3H, R0H, R0H           ; 0/0: 0, LVF
        PUT     R3H
        SNAPF
        DIVF32  R3H, R1H, R0H           ; -1/0: -inf, LVF
        PUT     R3H
        DIVF32  R3H, R1H, R2H           ; -1/inf: 0, LUF
        PUT     R3H
        SNAPF

; SQRTF32 of a negative value: 0, LVF.                          out[55..56]
        SQRTF32 R3H, R1H
        PUT     R3H
        SNAPF

; EINVF32 seed, then two Newton-Raphson steps: 1/3.             out[57..58]
        LDF     R1H, 0x4040, 0x0000     ; 3.0
        WAIT
        EINVF32 R2H, R1H
        PUT     R2H                     ; seed, 8 mantissa bits
        MPYF32  R3H, R2H, R1H
        NOP
        SUBF32  R3H, #2.0, R3H
        NOP
        MPYF32  R2H, R2H, R3H
        NOP
        MPYF32  R3H, R2H, R1H
        NOP
        SUBF32  R3H, #2.0, R3H
        NOP
        MPYF32  R2H, R2H, R3H
        PUT     R2H

; FRACF32.                                                       out[59]
        LDF     R1H, 0xC19D, 0x0000     ; -19.625
        WAIT
        FRACF32 R2H, R1H
        PUT     R2H                     ; -0.625

; SWAPF on a condition, TESTTF.                                  out[60..62]
        LDF     R1H, 0x3F80, 0x0000     ; 1.0
        LDF     R2H, 0x4000, 0x0000     ; 2.0
        WAIT
        CMPF32  R2H, R1H                ; GT
        SWAPF   R1H, R2H, GT
        TESTTF  GT                      ; TF = 1
        MOV32   *XAR4++, R1H            ; 2.0
        MOV32   *XAR4++, R2H            ; 1.0
        SNAPF                           ; TF, ZI

; MOVD32 delay-line copy, ZEROA, MOV32 RaH,P / P,RaH.             out[63..67]
        LDF     R0H, 0x3FC0, 0x0000     ; 1.5
        MOVL    XAR5, XAR4
        WAIT
        MOV32   *XAR4++, R0H            ; out[63] = 1.5
        MOVD32  R3H, *XAR5              ; out[64] = [out[63]]
        ADDB    XAR4, #2
        ZEROA
        MOV     PH, #0x1234
        MOV     PL, #0x5678
        MOV32   R5H, @P
        WAIT
        MOV32   *XAR4++, R5H            ; 0x12345678
        MOV32   *XAR4++, R3H            ; 0 (ZEROA)
        LDF     R6H, 0xCAFE, 0xBABE
        WAIT
        MOV32   @P, R6H
        MOVL    *XAR4++, P              ; 0xCAFEBABE

; SAVE / RESTORE: STF saved before SAVE changes it.              out[68..70]
        LDF     R1H, 0x4110, 0x0000     ; 9.0
        WAIT
        SAVE    RNDF32=0, TF=1
        LDF     R1H, 0x4120, 0x0000     ; 10.0
        WAIT
        MOV32   *XAR4++, STF            ; SHDWS, TF
        RESTORE
        WAIT
        MOV32   *XAR4++, R1H            ; 9.0
        SNAPF                           ; RNDF32, TF

        .if .TMS320C2800_FPU64
        SETFLG  TF=0, ZI=0, NI=0, ZF=0, NF=0

; RNDF64 = 0: 0.1 + 0.2 toward zero.                             out[71..74]
        LDD     R0H, R0L, 0x3FB9, 0x9999, 0x9999, 0x999A
        LDD     R1H, R1L, 0x3FC9, 0x9999, 0x9999, 0x999A
        WAIT
        ADDF64  R2, R0, R1
        PUTD    R2L, R2H                ; to nearest
        SETFLG  RNDF64=0
        WAIT
        ADDF64  R2, R0, R1
        PUTD    R2L, R2H                ; toward zero
        SETFLG  RNDF64=1

; Overflow and underflow.                                        out[75..80]
        LDD     R0H, R0L, 0x7E70, 0x0000, 0x0000, 0x0000 ; 2^1000
        LDD     R1H, R1L, 0x0170, 0x0000, 0x0000, 0x0000 ; 2^-1000
        WAIT
        MPYF64  R2, R0, R0
        PUTD    R2L, R2H                ; +inf
        SNAPF                           ; LVF
        MPYF64  R2, R1, R1
        PUTD    R2L, R2H                ; +0
        SNAPF                           ; LUF

; MPYF64 || MOV32 RaL: flags from the double Ra.                 out[81..85]
        LDD     R4H, R4L, 0x4008, 0x0000, 0x0000, 0x0000 ; 3.0
        LDD     R5H, R5L, 0x3FE0, 0x0000, 0x0000, 0x0000 ; 0.5
        LDD     R6H, R6L, 0xC000, 0x0000, 0x1111, 0x1111
        WAIT
        MPYF64  R7, R4, R5              ; 1.5
||      MOV32   R6L, *-SP[4]            ; 0: NF from R6H
        PUTD    R7L, R7H
        PUTD    R6L, R6H
        SNAPF                           ; NF

; MACF64 || MOV32 RaH: R3 += R2, R0 = R4 * R5.                    out[86..90]
        LDD     R3H, R3L, 0x3FF0, 0x0000, 0x0000, 0x0000 ; 1.0
        LDD     R2H, R2L, 0x3FE0, 0x0000, 0x0000, 0x0000 ; 0.5
        WAIT
        MACF64  R3, R2, R0, R4, R5
||      MOV32   R1H, *-SP[4]            ; 0: ZF, ZI
        PUTD    R3L, R3H                ; 1.5
        PUTD    R0L, R0H                ; 1.5
        SNAPF                           ; ZF, ZI

; MAXF64 || MOV64, SWAPF, TESTTF, NEGF64 / MOV64 conditions.      out[91..97]
        LDD     R0H, R0L, 0x3FF0, 0x0000, 0x0000, 0x0000 ; 1.0
        LDD     R1H, R1L, 0x4000, 0x0000, 0x0000, 0x0001 ; 2.0 + 1 ulp
        LDD     R2H, R2L, 0x1111, 0x2222, 0x3333, 0x4444
        ZERO    R3
        WAIT
        MAXF64  R0, R1                  ; taken (NF): R3 = R2
||      MOV64   R3, R2
        WAIT
        SWAPF   R0, R3, LT
        TESTTF  LT                      ; TF = 1
        WAIT
        NEGF64  R4, R0, GEQ             ; false: R4 = R0
        MOV64   R5, R1, UNCF            ; NF, ZF, NI, ZI from R1
        PUTD    R0L, R0H                ; 0x11112222_33334444
        PUTD    R3L, R3H                ; 2.0 + 1 ulp
        PUTD    R4L, R4H                ; 0x11112222_33334444
        SNAPF                           ; TF

; FRACF64, F64TOUI64, I64TOF64 toward zero, UI64TOF64.          out[98..105]
        LDD     R0H, R0L, 0xC033, 0xA000, 0x0000, 0x0000 ; -19.625
        WAIT
        FRACF64 R1, R0
        PUTD    R1L, R1H                ; -0.625
        LDD     R0H, R0L, 0x43E8, 0x0000, 0x0000, 0x0000 ; 2^63 + 2^62
        WAIT
        F64TOUI64 R1, R0
        PUTD    R1L, R1H                ; 0xC0000000_00000000
        LDD     R2H, R2L, 0x7FFF, 0xFFFF, 0xFFFF, 0xFFFF
        SETFLG  RNDF64=0
        WAIT
        I64TOF64 R3, R2
        PUTD    R3L, R3H                ; below 2^63
        SETFLG  RNDF64=1
        LDD     R2H, R2L, 0xFFFF, 0xFFFF, 0xFFFF, 0xFFFF
        WAIT
        UI64TOF64 R3, R2
        PUTD    R3L, R3H                ; 2^64

; EINVF64 seed, then two Newton-Raphson steps: 1/3.             out[106..109]
        LDD     R1H, R1L, 0x4008, 0x0000, 0x0000, 0x0000 ; 3.0
        WAIT
        EINVF64 R2, R1
        PUTD    R2L, R2H                ; seed, 8 mantissa bits
        MPYF64  R3, R2, R1
        WAIT
        SUBF64  R3, #2.0, R3
        WAIT
        MPYF64  R2, R2, R3
        WAIT
        MPYF64  R3, R2, R1
        WAIT
        SUBF64  R3, #2.0, R3
        WAIT
        MPYF64  R2, R2, R3
        PUTD    R2L, R2H

; F32DTOF64 / MOVDD32 delay lines, CMPF64 / MINF64 #16F.          out[110..120]
        LDF     R0H, 0x3FC0, 0x0000     ; 1.5
        MOVL    XAR5, XAR4
        WAIT
        MOV32   *XAR4++, R0H            ; out[110] = 1.5f
        F32DTOF64 R1, *XAR5             ; out[111] = [out[110]]
        ADDB    XAR4, #2
        PUTD    R1L, R1H                ; 1.5
        MOVL    XAR5, XAR4
        MOV32   *XAR4++, R1H            ; out[114] = R1H
        MOVDD32 R6H, *XAR5              ; out[116] = [out[114]]
        ADDB    XAR4, #4
        CMPF64  R1, #1.5
        SNAPF                           ; ZF, TF
        MINF64  R1, #1.0
        PUTD    R1L, R1H                ; 1.0
        SNAPF                           ; TF
        .endif

        SUBB    SP, #4
        LRETR
