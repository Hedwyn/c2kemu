# Boot from flash and program it

Production firmware is linked to flash, boots from it after a reset, and
often reprograms part of it (bootloader, parameter storage). This page covers
the three cases.

## Run a flash-linked image

`examples/flash_blink` is `led_blink` linked to flash:

```
make -C examples/flash_blink
zig-out/bin/c2kemu examples/flash_blink/flash_blink.out --log_pins --max_time 2s
```

The image programs address 0x80000, so execution starts there, as after a
device reset with the boot pins on *boot to flash*. The C runtime then copies
RAM functions and initialized data out of flash before `main`, as on the
device. `--boot flash|app` forces the start address when needed.

The Intel hex image works the same way:

```
zig-out/bin/c2kemu examples/flash_blink/flash_blink.hex --log_pins --max_time 2s
```

Hex images must be produced with 16-bit words:
`hex2000 --romwidth=16 --memwidth=16 -i`.

!!! note

    CPU writes to flash, OTP and ROM are ignored, as on the device. Their
    count is printed after the run when not zero.

## Program flash from firmware

Firmware linking TI's Flash API library (`Fapi_*`) erases and programs flash
in the emulator. Nothing has to be configured: the library functions are
detected by their symbols and replaced by a model of the flash state machine.
The device picks the library modelled: `FAPI_F28P65x_EABI_v3` on the F28P65x,
the F021 library (`F021_API_F28004x_FPU32[_EABI]`) on the F28004x.

```
make -C examples/flash_program
zig-out/bin/c2kemu examples/flash_program/flash_program.out \
    --max_time 100ms --log_pins
```

```
run:
flash API model: 11 functions hooked (hook.*)
cycle        13065 0.004403080002 s: GPIO12 = 1
cycle      3064156 0.019658535002 s: GPIO12 = 0
stopped at 0x00c551 after 19132450 cycles, 0.100000005002 s (time_limit)
```

The LED turns on once the sector is erased, programmed and verified. What the
model reproduces:

* erase sets a sector to 0xFFFF; programming can only clear bits;
* F28P65x: sectors are protected until enabled with
  `Fapi_setupBankSectorEnable`; F28004x: the library enables every sector
  before each command;
* operations take the datasheet's typical time (15 ms per sector erase on
  both devices; 62.5 µs per 128 bits programmed on the F28P65x, 150 µs on the
  F28004x);
* F28P65x: commands are ignored while CPU1 does not hold the flash pump
  semaphore;
* F28004x: a command issued while the state machine is busy is ignored (the
  library does not check); their count is printed after the run.

The F28004x build of the example (`make -C examples/flash_program
DEVICE=f28004x`) programs sector 0 of bank 1 and needs the two-bank F280049.

ECC is not modelled. The symbols must be present: the first executable (ELF or
COFF) of the run provides them.

## Keep flash content between runs

By default, flash starts erased at each run, as on a fresh device.
`--flash_image <file>` makes it persistent: the file is restored before the
images are loaded, and saved at the end of the run. It is created when
missing.

```
zig-out/bin/c2kemu examples/flash_program/flash_program.out \
    --max_time 30ms --flash_image flash.bin
zig-out/bin/c2kemu examples/flash_blink/flash_blink.out \
    --flash_image flash.bin --max_time 2s
```

The sector programmed by the first run is still there in the second. Images
loaded in a run are written to the file too; RAM is not kept.

## Bootloader and application

Combine the above to emulate a device across updates:

```
# First run: device programmed with the bootloader only.
zig-out/bin/c2kemu bootloader.hex --flash_image device.bin --can MCANA:vcan0

# Later runs: boot whatever the flash holds.
zig-out/bin/c2kemu bootloader.hex --flash_image device.bin --can MCANA:vcan0
```

An application flashed over CAN during one run is found by the bootloader on
the next. To start from a device already holding both, load them together:

```
zig-out/bin/c2kemu bootloader.hex --load application.hex --max_time 2s
```
