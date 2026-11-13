# float_math

Runs single- and double-precision computations through the FPU32, FPU64 and TMU
instruction forms the compiler emits in optimised code, the forms it never
emits, plus the special cases of the FPU number handling, and stores every result in the `float_results` block. The emulator
tests compare the block word for word with the same computations done on the
host.

Two parts:

| Part | Content |
|---|---|
| `main.c` (C, `-O4`) | `int16_t` / `uint16_t` samples to float (`I16TOF32` / `UI16TOF32` from memory), float to `uint16_t` / `int16_t`, dot product (`MPYF32 \|\| ADDF32`), multiply / subtract loop, clamps against constants (`MINF32` / `MAXF32 #16FHi`), per-unit / radian conversions (`MPY2PIF32`, `DIV2PIF32`), index of the maximum; doubles: arithmetic, division (`PREDIVF64` / `SUBC3F64` / `POSTDIVF64` on FPU64, run-time library calls on FPU32 devices), dot product, polynomial, maximum, absolute value, negation, conversions from and to 32- / 64-bit integers and float |
| `forms.asm` | forms a short C function does not reliably produce: `I16TOF32` / `UI16TOF32 RaH,RbH`, `F32TOUI16` saturation, `F32TOUI16R` / `F32TOI16R` (ties to even), `MOV16`, `MAXF32` / `MINF32` on NaN, -0 and denormals, `MAXF32` / `MINF32 \|\| MOV32`, `MPYF32 \|\| ADDF32` / `SUBF32` with shared registers, `MACF32 \|\| MOV32` (both accumulator pairs), overflow and underflow flags, `RNDF32` = 0 truncation, TMU overflow / underflow and the `DIVF32` / `SQRTF32` boundary cases, `EINVF32` with Newton-Raphson steps, `FRACF32`, `SWAPF`, `TESTTF`, `MOVD32`, `ZEROA`, `SAVE` / `RESTORE`, `MOV32` to and from P; FPU64 builds only (slots left 0 otherwise): `RNDF64` = 0 truncation, double overflow / underflow, `MPYF64` / `MACF64 \|\| MOV32`, `MAXF64 \|\| MOV64`, conditional `SWAPF` / `NEGF64` / `MOV64`, `FRACF64`, 64-bit integer conversions, `EINVF64`, `F32DTOF64` / `MOVDD32` delay-line copies, `CMPF64` / `MINF64 #16F` |

`forms.asm` also stores STF after the flag-sensitive steps.

Inputs are `volatile` globals, so nothing is folded at `-O4`.

`float_results` layout (32-bit words):

- words 0-13: `value[0 .. R_COUNT-1]`, in the order of the enum at the top of
  `main.c`; floats as IEEE-754 bit patterns.
- words 14-134: `forms[]`, written by `forms_run` (offsets in the comments of
  `forms.asm`).
- words 135-168: `dvalue[]`, doubles of the `D_*` enum, low word first.
  On FPU32 builds doubles go through the run-time library, whose division
  (`FD$$DIV`) truncates when the dividend mantissa is below the divisor's:
  `D_DIV2` (1.5 / 0.1) is the double below 15.0 there.
- words 169-172: `dword[]`, 32-bit results of the `DW_*` enum.
- `checksum`: rotate-left-5/xor over all the words above.
- `done`: `0xFFFFFFFF` while computing, `1` once the block is complete.

When `done` is set, LED4 (GPIO12) blinks at 0.5 Hz.

## Build

```
make                  # LAUNCHXL-F28P65X
make DEVICE=f28004x   # LAUNCHXL-F280049C
```

Produces `float_math.out`, `float_math.map`, `float_math.hex` and the
`dis2000` listing `float_math.dis`, read by `zig build isa-audit`.

## Run on the LaunchPad

As for [`rts_math`](../rts_math/README.md#run-on-the-launchpad): break on
`GPIO_togglePin`, check `float_results.done` reads 1 and dump the 175 words at
`float_results`. The expected values follow TI's documentation of the FPU and
TMU; the special-value cases (NaN, invalid operations, TMU boundary cases) are
the ones to compare first.
