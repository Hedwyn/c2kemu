# int_math

Runs 16/32/64-bit integer computations through the instruction forms the
compiler emits in optimised code, and stores every result in the `int_results`
block.
The emulator tests compare the block word for word with the same computations
done on the host.

Two parts:

| Part | Content |
|---|---|
| `main.c` (C, `-O4`) | 32-bit minus 16-bit array element, 16-bit multiplies by a byte constant and by an unsigned value, conditional store, multiply-accumulate loop, OR with a shifted constant, half-word merge, reverse subtraction, absolute difference, saturating add; divisions: C `/` and `%` on 16/32/64-bit signed and unsigned values, Euclidean and floored divisions, signed by unsigned divisions (`stdlib.h` fast integer division intrinsics on F28P65x, the same in C elsewhere) |
| `forms.asm` | forms a short C function does not reliably produce: `MOV AR6/7,loc16`, `SUB ACC,loc16 << 0/1..15/16` (C, V, OVC, OVM saturation, `RPT`), `OR ACC,#16bit << 0..16`, `MPY P,T,loc16`, `MPYB ACC,T,#8bit`, `MPYXU`, `MOV loc16,AX,COND` (including PH/PL destinations and the V test), `SUBR loc16,AX`, `ADD loc16,AX` into PL, ARn and T; FIR kernels with the C2xLP-era multiply-accumulate instructions: `RPT` \|\| `MAC`/`DMAC`/`QMACL`/`IMACL`, `MOVP`/`MPYS`/`MOVAD`/`DMOV` on a delay line |

`forms.asm` also stores snapshots of ST0 (V, N, Z, C and OVC only) after the
flag-sensitive steps. The emulator tests also check the cycle count of the
`RPT || MAC` kernel against SPRU430.

Inputs are `volatile` globals, so nothing is folded at `-O4`.

`int_results` layout (16-bit words):

- words 0-125: `value[0 .. R_COUNT-1]`, 32-bit, in the order of the enum at
  the top of `main.c` (64-bit results in two slots, low half first).
- words 126-189: `forms[]`, written by `forms_run` (offsets in the comments of
  `forms.asm`).
- `checksum` (32-bit): rotate-left-5/xor over all values and form words.
- `done` (32-bit): `0xFFFFFFFF` while computing, `1` once the block is complete.

When `done` is set, LED4 (GPIO12) blinks at 0.5 Hz.

## Build

```
make                  # LAUNCHXL-F28P65X
make DEVICE=f28004x   # LAUNCHXL-F280049C
```

The F28P65x build adds `--idiv_support=idiv0`: divisions compile to the fast
integer division instructions (`ABSI32DIV32`, `SUBC4UI32`, `NEGI32DIV32`...)
instead of run-time library calls.

Produces `int_math.out`, `int_math.map`, `int_math.hex` and the `dis2000`
listing `int_math.dis`, read by `zig build isa-audit`.

## Run on the LaunchPad

As for [`rts_math`](../rts_math/README.md#run-on-the-launchpad): break on
`GPIO_togglePin`, check `int_results.done` reads 1 and dump the 194 words at
`int_results`.
