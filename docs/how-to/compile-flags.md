# Compile flags

Two builds are involved: the emulator (Zig) and the firmware (TI compiler).

## Emulator build options

```
zig build [options]
```

| Option | Effect |
|---|---|
| `-Doptimize=ReleaseFast` | optimized build, to run firmware. Required for real-time runs and live views |
| `-Doptimize=Debug` (default) | debug build with safety checks, about four times slower |
| `-Dplugin=<file>` | compiles a [plugin](plugins.md) in (`.zig`, `.c`, `.cpp`); repeatable |

Build steps:

| Step | Purpose |
|---|---|
| `zig build` | builds `zig-out/bin/c2kemu` |
| `zig build run -- <args>` | builds and runs |
| `zig build test` | unit tests |
| `zig build bench` | emulation speed on the example images |
| `zig build isa-audit -- <file.dis>...` | lists instructions of a firmware listing that the emulator does not support |

## Firmware build flags

The emulator runs images as the TI linker produces them; no flag is specific
to it. The constraints come from what is emulated:

| Requirement | Flag |
|---|---|
| Executable format | `--abi=eabi` (ELF) or `--abi=coffabi` (COFF) |
| C28x object mode, large memory model | `-v28 -ml -mt` |
| Device: F28P65x CPU1, F28004x | linker command file and driverlib of the device (`f28p65x`, `f28004x`), `--define=CPU1` |

The examples use two flag sets, both usable as a template.

### Target device

`make DEVICE=<device>` selects the device the examples are built for
(`f28p65x` by default). `examples/device.mk` maps it to the C2000Ware paths,
CPU flags and libraries of that device; `examples/common/<device>/` holds the
board clock configuration and the flash linker command file. Each example
Makefile lists the devices it is ported to (`DEVICES`); building it for another
device stops with an error. F28P65x outputs are written next to the example
sources, other devices' into `examples/<example>/<device>/`.

| `DEVICE` | Float / TMU | Board | Ported examples |
|---|---|---|---|
| `f28p65x` | FPU64, TMU0 | LAUNCHXL-F28P65X, 200 MHz from INTOSC2 | all |
| `f28004x` | FPU32, TMU0 | LAUNCHXL-F280049C, 100 MHz from the 20 MHz crystal | `led_blink`, `timer_poll`, `timer_isr`, `epwm_soc`, `adc_isr`, `cmpss_trip`, `watchdog_reset`, `watchdog_isr`, `nmi_watchdog`, `tick_poll`, `rts_math`, `int_math`, `float_math`, `i2c_eeprom`, `i2c_eeprom_isr`, `flash_program` |

`int_math` adds `--idiv_support=idiv0` on F28P65x: C divisions and the
`stdlib.h` division intrinsics compile to the fast integer division
instructions.

F28004x images use flash bank 0 only, so they run on the F280049 and the
single-bank F280041 alike. `tick_poll` polls DCAN CANA on the F28004x, which
has no MCAN.

### Flash-linked (production)

`examples/common.mk`, shared by all examples except `led_blink` (F28P65x
values shown):

```make
CFLAGS := --abi=eabi -v28 -ml -mt --float_support=fpu64 --tmu_support=tmu0 \
          --opt_level=4 --ramfunc=on \
          --define=CPU1 --define=_FLASH --define=_LAUNCHXL_F28P65X

LFLAGS := --entry_point=code_start --stack_size=0x3F8 --heap_size=0x200 \
          --cinit_compression=lzss --rom_model
```

| Flag | Meaning |
|---|---|
| `--float_support=fpu64` | hardware floating point. C2000Ware's prebuilt driverlib is built for FPU64 |
| `--tmu_support=tmu0` | trigonometric and division instructions |
| `--opt_level=4` | full optimization, as production firmware |
| `--ramfunc=on`, `--define=_FLASH` | time-critical functions copied from flash to RAM at boot |
| `--entry_point=code_start` | entry at the start of flash (0x80000) |
| `--rom_model`, `--cinit_compression=lzss` | initialized data unpacked from flash by the C runtime at boot |

The Intel hex image is produced with:

```
hex2000 --romwidth=16 --memwidth=16 -i -o fw.hex fw.out
```

### RAM-linked (debugger load)

`examples/led_blink/Makefile`: `--opt_level=off`, `--define=RAM`, and the
C2000Ware RAM linker command file (`28p65x_generic_ram_lnk_cpu1.cmd`). The
image is loaded as a debug probe would and starts at its entry point.

## Check your firmware before running it

The emulator covers the instructions that the compiler emits for the
examples. For other firmware, check the image first:

```
dis2000 fw.out > fw.dis
zig build isa-audit -- fw.dis
```

The audit lists the instructions of the listing that are not implemented.
`make -C examples audit` runs it over all examples. An unsupported
instruction met during a run stops it, with the address and opcode.

Also check [Device support](../reference/device-support.md): peripherals
do not raise their interrupts yet: firmware waiting for peripheral interrupts
stalls.
