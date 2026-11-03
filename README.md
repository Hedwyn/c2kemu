# c2000-emulator

Emulator for Texas Instruments C2000 (C28x) devices. It takes executables built
for a C2000 target (`.out` ELF files from the TI linker) and runs them with
cycle-accurate timing, virtual peripherals and debugger features.

First target: F28P650DK, CPU1 only (no CLA)

## Status

The emulator loads an executable into the emulated F28P65x CPU1 memory map the
way a debugger would (sections copied to their load addresses, execution
starting at the ELF entry point) and executes it on a C28x core model with
per-instruction cycle counts. The core covers the instructions used by
`examples/led_blink` (C28x and single-precision FPU). The peripherals it uses
(watchdog, clock tree and PLL, DCC, GPIO) are modelled, so `led_blink` runs its
main loop and its LED pin changes are reported with cycle count and emulated time. Other
peripherals are plain memory.

## Requirements

* Zig 0.17.0

## Build and test

```
zig build          # produces zig-out/bin/c2000_emulator
zig build test
```

## Run the example

`examples/led_blink` is a minimal LED blink firmware for the LaunchPad. Its
`led_blink.out` must exist: see `examples/led_blink/README.md` to build it with
the TI tools.

```
zig build run -- examples/led_blink/led_blink.out --log_pins
# or, after `zig build`:
zig-out/bin/c2000_emulator examples/led_blink/led_blink.out --log_pins
```

The run stops after a cycle budget (`--max_cycles`, default 400,000,000, 2 s
at 200 MHz) or on an `ESTOP0`. `--stop_at <symbol>` stops it when execution
reaches that symbol instead, e.g. `--stop_at main`. `--log_pins` prints GPIO
pin changes as they happen, with the cycle count and the emulated time. Time
follows SYSCLK as firmware reconfigures it (2.5 MHz out of reset, 200 MHz for
`led_blink` once the PLL is set up), in picoseconds.

The output lists the entry point, each loaded section with its word address,
size in words and the memory region it lands in, the global symbols, then each
GPIO pin change during the run (with `--log_pins`) and where the run stopped:

```
entry point: 0x000000

sections (words):
  codestart        0x000000 0x000002  RAMM0
  .cinit           0x0001b6 0x000010  RAMM0
  .stack           0x000400 0x0003f8  RAMM1
  ...

global symbols:
  0x00c3f9 main
  ...

run:
cycle         4398 0.000630230002 s: GPIO12 = 1
cycle    100004444 0.500630460002 s: GPIO12 = 0
cycle    200004490 1.000630690002 s: GPIO12 = 1
cycle    300004536 1.500630920002 s: GPIO12 = 0
stopped at 0x0001b1 after 400000003 cycles, 2.000608255002 s (none)
```

Sections and symbols match the linker map, `examples/led_blink/led_blink.map`.

## Waveform export

Traced signals (GPIO pin levels) can be exported as a VCD file, for waveform
viewers such as GTKWave or Surfer:

```
zig-out/bin/c2000_emulator examples/led_blink/led_blink.out --vcd blink.vcd
gtkwave blink.vcd
```

`--export <kind>:<target>` selects an export backend and its destination, a file
path or `-` for stdout (the emulator's own text output then goes to stderr). It can
be repeated; `--vcd <file>` is short for `--export vcd:<file>`. Only `vcd` exists
for now. Times are in picoseconds, one VCD module per signal scope:

| Signal | |
|---|---|
| `gpio.GPIO0` .. `gpio.GPIO255` | pin levels |
| `marker.<symbol>` | pulse while executing the first instruction of each `--vcd_mark` symbol |
| `clocks.sysclk_hz` | SYSCLK frequency (real) |
| `watchdog.WDCNTR` | watchdog counter (8 bits) |
| `cpu.halted`, `cpu.stop_reason` | end of run; reason 1 = ESTOP0, 2 = cycle budget, 3 = `--stop_at`, 4 = emulation error |

Pins and markers are exported by default. `--vcd_signals` selects signals by
comma-separated globs instead (`*` and `?`, matched against the name, or against
scope and name when the pattern has a dot), e.g.:

```
zig-out/bin/c2000_emulator examples/led_blink/led_blink.out --vcd blink.vcd \
    --vcd_mark GPIO_togglePin --vcd_signals 'GPIO12,marker.*,clocks.*,cpu.*'
```

`--vcd_mark` takes comma-separated symbols. Each marker costs a PC compare per
instruction, for the whole run.

The tests also use `examples/led_blink/led_blink.dis`, the `dis2000` listing
produced by the example's Makefile, to cross-check the instruction decoder.
