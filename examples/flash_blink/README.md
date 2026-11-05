# flash_blink

`led_blink` built as production firmware: linked to flash, boots from
0x80000 and survives a power cycle. LED4 (GPIO12, active low) toggles every
500 ms, i.e. a 1 s blink period.

Boot sequence exercised:

1. `code_start` (0x80000) disables the watchdog and branches to the RTS
   `_c_int00`.
2. `_c_int00` copies `.TI.ramfunc` from flash to RAMD0 (0xC000) through the
   `BINIT` table, then unpacks the LZSS-compressed `.cinit` records.
3. `main` sets the flash wait states (`Flash_initModule`, from RAM), raises
   SYSCLK to 200 MHz and busy-waits with `SysCtl_delay` (also from RAM).

Build flags and the linker command file are shared by all flash-linked
examples: see `examples/common.mk` and `examples/common/`.

## Prerequisites

Same as [`led_blink`](../led_blink/README.md#prerequisites). The prebuilt
`driverlib.lib` is taken from `driverlib/f28p65x/driverlib/ccs/Release/`.

## Build

```
make
# or, with non-default locations:
make C2000WARE=/path/to/C2000Ware CGT=/path/to/ti-cgt-c2000
```

Produces `flash_blink.out`, `flash_blink.map`, the `dis2000` listing
`flash_blink.dis` and the Intel hex image `flash_blink.hex` (`hex2000`, used
by the emulator tests). `make clean` removes build outputs. `make -C examples`
from the repository root builds every example.

## Run on the LaunchPad

For the standalone boot (step 3), the boot mode switches must select *boot
to flash* (see the LAUNCHXL-F28P65X user's guide). Loading through the
debugger works in any boot mode.

1. Connect the XDS110 and create a CCXML target configuration as for
   [`led_blink`](../led_blink/README.md#run-on-the-launchpad).
2. Program the flash and run:

   ```
   .venv/bin/c2000db repl --ccxml <path/to/target.ccxml>
   dbg> flash examples/flash_blink/flash_blink.out
   dbg> run
   ```

   `flash` erases and programs the flash sectors used by the image. LED4
   blinks at 1 Hz.
3. Standalone boot: power-cycle the board (or `quit`, then
   `DSS_CCXML=<path/to/target.ccxml> .venv/bin/c2000db reset`). LED4 blinks
   without the debugger.

### Checking the RAM function copy on the LaunchPad

```
dbg> break main
dbg> restart
dbg> run
dbg> mem 0xC000 8 prog
```

The words at 0xC000 match the first words of `.TI.ramfunc` at its load
address (see `flash_blink.map`).

## Run in the emulator

```
zig-out/bin/c2000_emulator examples/flash_blink/flash_blink.out --log_pins
```

The emulator starts at 0x80000 (`--boot auto` picks it since the image
programs flash) and GPIO12 toggles every 100,000,022 cycles, 500 ms at
200 MHz.
