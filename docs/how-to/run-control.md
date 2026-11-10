# Control a run

A run is configured entirely on the command line:

```
c2000_emulator <program> [options]
```

`<program>` is an ELF executable (`.out`) or an Intel hex image. This page
covers the options used in most runs; the
[command line reference](../reference/cli.md) lists all of them.

## Choose when the run stops

A run stops on the first of:

| Condition | Option |
|---|---|
| Cycle budget reached | `--max_cycles <n>` (`0`: no limit) |
| Emulated time reached | `--max_time <duration>`, e.g. `10s`, `250ms`, `50us` |
| Execution reaches a symbol | `--stop_at <symbol>`, e.g. `--stop_at main` |
| Firmware executes `ESTOP0` | always |
| Ctrl-C | always; exports are finalized (a second Ctrl-C kills the process) |

Without any option, the budget is 400,000,000 cycles: 2 s at 200 MHz. With
`--max_time`, there is no cycle budget unless one is given.

```
zig-out/bin/c2000_emulator fw.out --max_time 30s
zig-out/bin/c2000_emulator fw.out --stop_at main
zig-out/bin/c2000_emulator fw.out --max_cycles 0        # until ESTOP0 or Ctrl-C
```

The last line of the output gives the address, cycle count, emulated time and
reason:

```
stopped at 0x0001b1 after 400000003 cycles, 2.000608255002 s (cycle_budget)
```

## Choose where execution starts

`--boot` sets the start address:

| Value | Start address | Corresponds to |
|---|---|---|
| `flash` | 0x80000 | device reset with the boot pins on *boot to flash* |
| `elf` | ELF entry point | image loaded by a debugger |
| `auto` (default) | `flash` when the image programs 0x80000, `elf` otherwise | |

## See what the firmware does

| Option | Output |
|---|---|
| `--log_pins` | each GPIO pin change, with cycle count and emulated time |
| `--log_bus 'i2c.*'` | each transaction on the selected [board](board-file.md) buses |
| `--stats` | executed instructions and emulation speed at the end |
| `--vcd <file>` | waveform file, see [Export and view waveforms](waveforms.md) |

After the run, the emulator also reports what happened and is worth knowing:
number of device resets, ignored CPU writes to flash, real-time lag.

## Load several images

`--load <file>` loads another image after the program; it can be repeated.
Typical use: a bootloader with its application.

```
zig-out/bin/c2000_emulator bootloader.hex --load application.out
```

Ranges written by several images are reported; the last image loaded wins.
The program gives the start address, and symbols (`--stop_at`, `--vcd_mark`)
come from the first ELF image. An Intel hex program without start address
record must program 0x80000, or be run with `--boot flash`.

## Add the hardware around the chip

| Need | Option | Guide |
|---|---|---|
| Crystal, external resets, I2C parts | `--board <file>` | [Describe your board](board-file.md) |
| CAN traffic with the host | `--can MCANA:vcan0` | [Connect to a host CAN interface](host-can.md) |
| Flash content kept between runs | `--flash_image <file>` | [Boot from flash and program it](flash.md) |
