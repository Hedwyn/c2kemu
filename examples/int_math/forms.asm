; SPDX-License-Identifier: MIT
;
; Integer instruction forms that cl2000 emits in optimised code but rarely for
; a short C function: 16-bit moves and arithmetic on AR6/AR7, PL, PH, T,
; conditional AX stores, SUB ACC,loc16 shift forms, OR ACC,#imm<<shift, and
; the 16x16 multiplies MPY P / MPYB ACC / MPYXU. Each result, and some status
; flags, are written to the output block, checked word for word against the
; host computation in the emulator tests.
;
; void forms_run(const int16_t *in, uint16_t *out);
;   in:  8 inputs (see `forms_in` in main.c), XAR4.
;   out: FORMS_WORDS words, zeroed by the caller, XAR5.
;
; @date: 12.11.2026
; @author: Baptiste Pestourie

        .if __TI_EABI__
        .asg    forms_run, _forms_run
        .endif

        .global _forms_run
        .text

; V, N, Z, C and OVC of ST0 to *XAR5++, zero-extended to 32 bits so that
; XAR5 stays even for the 32-bit stores (clobbers XAR0 and the flags).
SNAP    .macro
        PUSH    ST0
        POP     @AR0
        MOVZ    AR0, @AR0
        AND     @AR0, #0xFC78
        MOVL    *XAR5++, XAR0
        .endm

_forms_run:
        PUSH    XAR1                    ; 32-bit first: SP is even on entry
        PUSH    ST0
        SETC    SXM
        CLRC    OVM
        ZAPA                            ; ACC = P = 0, OVC = 0
        MOVB    @AR0, #0, OV            ; testing V clears it

; MOV AR6/7,loc16: upper halves kept.                       out[0..3]
        MOVL    XAR6, #0x2A0000
        MOV     AR6, *+XAR4[0]
        MOVL    *XAR5++, XAR6
        MOVL    XAR7, #0x150000
        MOV     AR7, *+XAR4[1]
        MOVL    *XAR5++, XAR7

; SUB ACC,loc16 << 0 / 3 / 16.                               out[4..9]
        MOV     ACC, #0x10 << 15
        SUB     ACC, *+XAR4[0]
        SUB     ACC, *+XAR4[1] << 3
        MOVL    *XAR5++, ACC
        SUB     ACC, *+XAR4[3] << 16    ; borrow: C cleared
        MOVL    *XAR5++, ACC
        SNAP
; No borrow with << 16: C left clear.                        out[10..13]
        MOV     ACC, #0x7000 << 15
        SUB     ACC, *+XAR4[1] << 16
        MOVL    *XAR5++, ACC
        SNAP
; Signed overflow: V set, OVC decremented, then saturated.   out[14..19]
        MOV     @AH, #0x8000
        MOV     @AL, #0
        SUB     ACC, *+XAR4[1]
        MOVL    *XAR5++, ACC
        SNAP
        SETC    OVM
        MOV     @AH, #0x8000
        MOV     @AL, #0
        SUB     ACC, *+XAR4[1]
        MOVL    *XAR5++, ACC
        CLRC    OVM
; RPT || SUB ACC,loc16: ACC = -(in[0] + .. + in[3]).        out[20..21]
        MOVL    XAR6, XAR4
        MOVB    ACC, #0
        RPT     #3
     || SUB     ACC, *XAR6++
        MOVL    *XAR5++, ACC

; OR ACC,#16bit << 0..16.                                    out[22..25]
        MOVB    ACC, #1
        OR      ACC, #0xd << 15
        OR      ACC, #0x1234
        MOVL    *XAR5++, ACC
        OR      ACC, #0x8000 << 16
        MOVL    *XAR5++, ACC

; MPY P,T,loc16 / MPYB ACC,T,#8bit / MPYXU.                 out[26..33]
        MOV     T, *+XAR4[0]
        MOVZ    AR1, *+XAR4[5]
        MPY     P, T, *+XAR4[AR1]
        MOVL    *XAR5++, P
        MPYB    ACC, T, #200
        MOVL    *XAR5++, ACC
        MOV     PL, *+XAR4[2]
        MPYXU   ACC, T, @PL
        MOVL    *XAR5++, ACC
        MPYXU   P, T, *+XAR4[2]
        MOVL    *XAR5++, P

; MOV loc16,AX,COND after CMP (7 vs 1234: LO, not HI).      out[34..37]
        MOV     AL, *+XAR4[1]
        CMP     AL, *+XAR4[3]
        MOV     *+XAR5[0], AL, LO
        MOV     *+XAR5[1], AL, HI
        MOV     @PH, AL, LO
        MOV     @PL, AL, HI
        MOVL    *+XAR5[2], P
        ADDB    XAR5, #4

; SUBR loc16,AX; MOV loc16,AX,OV tests and clears V.         out[38..41]
        MOV     AH, *+XAR4[3]
        MOVZ    AR6, *+XAR4[1]
        SUBR    @AR6, AH
        MOV     *XAR5++, AR6
        MOV     AL, *+XAR4[2]
        MOV     @T, #2
        SUBR    @T, AL                  ; 0x8001 - 2: overflow
        MOV     *XAR5++, T
        MOV     *XAR5++, AL, OV
        MOV     *XAR5++, AL, OV

; ADD loc16,AX into PL, ARn, T.                              out[42..46]
        MOV     PH, *+XAR4[3]
        MOV     PL, *+XAR4[4]
        MOV     AL, *+XAR4[1]
        MOV     AH, *+XAR4[6]
        ADD     @PL, AL
        ADD     @PL, AH
        MOVL    *XAR5++, P
        MOVZ    AR1, *+XAR4[3]
        ADD     @AR1, AL
        MOV     *XAR5++, AR1
        MOV     @T, #0xFFFF
        ADD     @T, AL                  ; carry out
        MOV     *XAR5++, T
        MOV     *XAR5++, AL, HIS

        POP     ST0
        POP     XAR1
        LRETR
