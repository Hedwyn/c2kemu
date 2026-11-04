# rts_math

Runs a fixed set of computations through the compiler and RTS code paths that
production firmware relies on, and stores every result in the `rts_results`
block. The block dumped from the LaunchPad is the reference the emulator
output is compared against, word for word.

Covered:

| Group | Content |
|---|---|
| FPU32 | add/sub/mul/div, comparisons, `fabsf`, `fminf`/`fmaxf` |
| RTS math | `sqrtf`, `sinf`, `cosf`, `atan2f`, `fmodf`, `floorf` |
| TMU0 | `__divf32`, `__sqrt`, `__sinpuf32`, `__cospuf32`, `__atan2puf32`, `__atanpuf32`, `__quadf32` |
| Conversions | float to/from `int16_t`, `int32_t`, `uint32_t`, `int64_t`, both signs |
| 32-bit integers | mul, signed/unsigned div and mod, arithmetic/logical shifts, 16-bit div/mod |
| 64-bit integers | mul, signed/unsigned div and mod, shifts, compares, add/sub (RTS `ll_*` helpers) |
| Memory | `memcpy`, `memset`, overlapping `memmove` both directions, struct assignment |
| Indirect flow | function-pointer table, dense `switch` (jump table) |
| Bit manipulation | bitwise CRC-32, popcount, bit reversal |

Inputs are `volatile` globals (`in_*`), so nothing is folded at `-O4`.

`rts_results` layout (32-bit words, little-endian word order as in memory):

- `value[0 .. R_COUNT-1]`: one slot per result, in the order of the enum at
  the top of `main.c`. Floats are stored as IEEE-754 bit patterns; 64-bit
  results take two slots (low word first).
- `checksum`: rotate-left-5/xor over all slots.
- `done`: `0xFFFFFFFF` while computing, `1` once the block is complete.

When `done` is set, LED4 (GPIO12) blinks at 0.5 Hz.

## Prerequisites

Same as [`led_blink`](../led_blink/README.md#prerequisites). Build flags and
the linker command file are shared by all flash-linked examples: see
`examples/common.mk` and `examples/common/`.

## Build

```
make
# or, with non-default locations:
make C2000WARE=/path/to/C2000Ware CGT=/path/to/ti-cgt-c2000
```

Produces `rts_math.out`, `rts_math.map` and the `dis2000` listing
`rts_math.dis`. `make clean` removes build outputs.

## Run on the LaunchPad

1. Connect the XDS110 and create a CCXML target configuration as for
   [`led_blink`](../led_blink/README.md#run-on-the-launchpad).
2. Program the flash, stop once the results are complete:

   ```
   .venv/bin/c2000db repl --ccxml <path/to/target.ccxml>
   dbg> flash examples/rts_math/rts_math.out
   dbg> break GPIO_togglePin
   dbg> run
   dbg> print rts_results.done
   dbg> print rts_results.checksum
   ```

   `done` reads 1. Individual slots can be checked with e.g.
   `print rts_results.value[3]`.

### Capturing the reference results

Look up the address of `rts_results` in `rts_math.map` (*GLOBAL SYMBOLS*), and
the block size: `2 * (R_COUNT + 2)` 16-bit words. Then:

```
dbg> mem <rts_results address> <size in words>
```

Save the dump. It is the expected output for the emulator: the same image run
in the emulator up to `GPIO_togglePin` must leave identical words at that
address. Any mismatch points at the slot (and so the instruction family) at
fault; a matching `checksum` with a mismatching slot means the dump was cut
short.
