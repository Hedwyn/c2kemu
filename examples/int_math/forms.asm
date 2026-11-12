; SPDX-License-Identifier: MIT
;
; Integer instruction forms that cl2000 emits in optimised code but rarely for
; a short C function: 16-bit moves and arithmetic on AR6/AR7, PL, PH, T,
; conditional AX stores, SUB ACC,loc16 shift forms, OR ACC,#imm<<shift, the
; 16x16 multiplies MPY P / MPYB ACC / MPYXU, and FIR kernels written with the
; C2xLP-era multiply-accumulate instructions (RPT || MAC/DMAC/QMACL/IMACL,
; MOVP/MPYS/MOVAD with a delay line). Each result, and some status flags, are
; written to the output block, checked word for word against the host
; computation in the emulator tests. The emulator tests also check the cycle
; count of the RPT || MAC kernel, between `forms_fir_start` and
; `forms_fir_end`.
;
; void forms_run(const int16_t *in, uint16_t *out);
;   in:  8 inputs (see `forms_in` in main.c), XAR4, 32-bit aligned.
;   out: FORMS_WORDS words, zeroed by the caller, XAR5.
;
; @date: 12.11.2026
; @author: Baptiste Pestourie

        .if __TI_EABI__
        .asg    forms_run, _forms_run
        .asg    forms_fir_start, _forms_fir_start
        .asg    forms_fir_end, _forms_fir_end
        .endif

        .global _forms_run, _forms_fir_start, _forms_fir_end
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
        ADDB    XAR5, #1                ; out[48]: even for the 32-bit stores

; FIR kernels on x = in[0..3] and c = in[4..7].
; RPT || MAC P,*XAR6++,*XAR7++: sum of x[i] * c[i] >> 1.    out[48..49]
        MOVL    XAR6, XAR4
        MOVL    XAR7, XAR4
        ADDB    XAR7, #4
_forms_fir_start:
        SPM     -1
        ZAPA
        RPT     #3
     || MAC     P, *XAR6++, *XAR7++
        ADDL    ACC, P << PM
_forms_fir_end:
        MOVL    *XAR5++, ACC
; RPT || DMAC: 32-bit words as two taps, high halves      out[50..53]
; into ACC, low halves into P.
        MOVL    XAR6, XAR4
        MOVL    XAR7, XAR4
        ADDB    XAR7, #4
        SPM     0
        ZAPA
        RPT     #1
     || DMAC    ACC:P, *XAR6++, *XAR7++
        MOVL    *XAR5++, ACC
        MOVL    *XAR5++, P
; RPT || QMACL: 32x32 products, high halves summed.         out[54..55]
        MOVL    XAR6, XAR4
        MOVL    XAR7, XAR4
        ADDB    XAR7, #4
        ZAPA
        RPT     #1
     || QMACL   P, *XAR6++, *XAR7++
        ADDL    ACC, P << PM
        MOVL    *XAR5++, ACC
; RPT || IMACL: 32x32 products, low halves summed.          out[56..57]
        MOVL    XAR6, XAR4
        MOVL    XAR7, XAR4
        ADDB    XAR7, #4
        ZAPA
        RPT     #1
     || IMACL   P, *XAR6++, *XAR7++
        ADDUL   ACC, @P
        MOVL    *XAR5++, ACC
; 3-tap FIR on a delay line d = out[60..62] = x[0..2],       out[58..63]
; products >> 2: MOVP/MPYS start with ACC = 0, MOVAD shifts the
; delay line while accumulating, DMOV copies d[2] to out[63].
        MOV     AL, *+XAR4[0]
        MOV     *+XAR5[2], AL
        MOV     AL, *+XAR4[1]
        MOV     *+XAR5[3], AL
        MOV     AL, *+XAR4[2]
        MOV     *+XAR5[4], AL
        SPM     -2
        MOVP    T, *+XAR5[4]            ; T = d[2], ACC = P >> 2
        MPYS    P, T, *+XAR4[6]         ; ACC = 0, P = d[2] * c[2]
        MOVAD   T, *+XAR5[3]            ; T = d[1], d[2] = d[1]
        MPY     P, T, *+XAR4[5]
        MOVAD   T, *+XAR5[2]            ; T = d[0], d[1] = d[0]
        MPY     P, T, *+XAR4[4]
        ADDL    ACC, P << PM
        DMOV    *+XAR5[4]               ; out[63] = d[2]
        MOVL    *XAR5++, ACC

        POP     ST0
        POP     XAR1
        LRETR
