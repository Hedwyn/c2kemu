# flash_program

Programs the on-chip flash from the application with the C2000Ware flash API,
as a firmware updater or a parameter store would. Built for the F28P65x
(`FAPI_F28P65x_EABI_v3.00.02.lib`) by default; the F28004x build is
described [below](#f28004x-build).

On the F28P65x:

1. Claims the flash pump semaphore and allocates bank 2 to CPU1.
2. `Fapi_initializeAPI`, `Fapi_setActiveFlashBank(Fapi_FlashBank0)`.
3. Erases sector 0 of bank 2 (0xC0000-0xC03FF) and blank checks it.
4. Programs one 512-bit block (32 words at 0xC0000, `0xA500 | index`) with
   auto-generated ECC.
5. Verifies the block with `Fapi_doVerify`, then by reading it back.

Before each erase/program command only the target sector is unprotected
(`Fapi_setupBankSectorEnable`). Bank 2 holds no code or data of the image
(see `examples/common/f28p65x/flash_lnk.cmd`). The flash API library and
all application code run from RAM.

Result: LED4 (GPIO12, active low) on steady = pass, blinking at 5 Hz = fail.
Each return code and FSM status is stored in the global `flash_result`.

## Prerequisites

Same as [`led_blink`](../led_blink/README.md#prerequisites). The flash API
library and headers come from C2000Ware
(`libraries/flash_api/f28p65x/`).

## Build

```
make
# or, with non-default locations:
make C2000WARE=/path/to/C2000Ware CGT=/path/to/ti-cgt-c2000
```

Produces `flash_program.out`, `flash_program.map` and the `dis2000` listing
`flash_program.dis`. `make clean` removes build outputs.

## Run on the LaunchPad

1. Connect the XDS110 and create a CCXML target configuration as for
   [`led_blink`](../led_blink/README.md#run-on-the-launchpad).
2. Program the image and run it:

   ```
   .venv/bin/c2000db repl --ccxml <path/to/target.ccxml>
   dbg> flash examples/flash_program/flash_program.out
   dbg> run
   ```

   LED4 turns on after a few tens of milliseconds (sector erase time).
3. Halt and check the results:

   ```
   dbg> halt
   dbg> print flash_result.step
   dbg> print flash_result.failed
   dbg> mem 0xC0000 32
   ```

   Pass: `step` = 7 (`STEP_DONE`), `failed` = 0, and the 32 words at 0xC0000
   read `0xA500` to `0xA51F`. On failure, `step` names the
   failing operation (1 init, 2 erase, 3 blank check, 4 program, 5 verify,
   6 read back) and the matching `flash_result` field holds the Fapi status
   (`Fapi_Status_Success` = 0) or FSM status (3 = done).

Running the program again (`restart`, `run`) erases and reprograms the same
sector. Loading another image with `flash` leaves bank 2 untouched unless that
image uses it.

## Run in the emulator

```
zig-out/bin/c2kemu examples/flash_program/flash_program.out --max_time 100ms --log_pins
```

The `Fapi_*` functions run as the emulator's Flash API model. GPIO12 goes low
(LED on) at 19.7 ms, after the 15 ms sector erase; `flash_result.step` reads 7.

With `--flash_image <file>`, the programmed sector is saved at the end of the
run and found again by the next run using the same file.

## F28004x build

```
make DEVICE=f28004x
```

Builds `f28004x/flash_program.out` with the F021 flash API
(`F021_API_F28004x_FPU32_EABI.lib`). Same sequence, with these differences:

* no flash pump semaphore nor bank allocation (single-core device);
* target: sector 0 of bank 1 (0x90000-0x90FFF, 8 KB), so the two-bank
  F280049 only; the image uses bank 0 only;
* `Fapi_setActiveFlashBank(Fapi_FlashBank1)`; the library enables every
  sector before each command (no `Fapi_setupBankSectorEnable` call);
* the block is programmed with four `Fapi_issueProgrammingCommand` calls of
  one 128-bit row each (`Fapi_AutoEccGeneration`);
* a successful command leaves the FSM status (FMSTAT) at 0;
* LED: GPIO23 (`DEVICE_GPIO_PIN_LED1` on the LAUNCHXL-F280049C).

In the emulator, with the LaunchPad preset (a board file holding
`preset = "LAUNCHXL-F280049C"`):

```
zig-out/bin/c2kemu examples/flash_program/f28004x/flash_program.out \
    --board f280049.toml --max_time 100ms --log_pins
```

GPIO23 goes low (LED on) at 26.7 ms, after the 15 ms sector erase and four
150 µs row programs at 100 MHz. Not run on F28004x hardware.
