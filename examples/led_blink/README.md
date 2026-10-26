# led_blink

Minimal firmware for the TI LAUNCHXL-F28P65X: toggles LED4 (GPIO12, active low)
every 500 ms, i.e. a 1 s blink period. Meant as the simplest possible
reference program to run on real hardware and, later, in the emulator.

The program runs from RAM (loaded through the debug probe) and does not
survive a power cycle. It configures SYSCLK to 200 MHz from the internal
oscillator and busy-waits with `SysCtl_delay`; no interrupts, no timers.

## Prerequisites

| Tool | Version tested | Where to get it |
|------|----------------|-----------------|
| TI C2000 code generation tools (`cl2000`) | 22.6.1.LTS | <https://www.ti.com/tool/C2000-CGT> |
| C2000Ware (headers, driverlib) | 5.05.00.00 | <https://www.ti.com/tool/C2000WARE> |
| Code Composer Studio (provides the XDS110 debug server used for loading) | 20.5.0 | <https://www.ti.com/tool/CCSTUDIO> |
| `c2000db` (Python package, ships with this project's venv) | n/a | `.venv/bin/c2000db` |
| GNU make | any | system package manager |

Default install locations assumed by the Makefile (override on the command
line if different):

- `C2000WARE=~/ti/C2000Ware_5_05_00_00`
- `CGT=~/ti/ti-cgt-c2000_22.6.1.LTS`

C2000Ware ships a prebuilt `driverlib.lib` under
`driverlib/f28p65x/driverlib/ccs/Debug/`; it is linked as is.

On Linux, install the TI udev rules (`71-ti-permissions.rules`, installed with
CCS) so the XDS110 probe is accessible without root.

## Build

```
make
# or, with non-default locations:
make C2000WARE=/path/to/C2000Ware CGT=/path/to/ti-cgt-c2000
```

Produces `led_blink.out` (ELF/COFF with symbols), `led_blink.map` and the
`dis2000` listing `led_blink.dis` (used by the emulator tests).
`make clean` removes build outputs.

## Run on the LaunchPad

1. Connect the board's XDS110 USB-C port to the host. The probe should
   enumerate as `0451:bef3`.
2. Create a CCXML target configuration for the XDS110 + `TMS320F28P650DK9`
   (CCS: *New Target Configuration*, or `c2000db interactive-ccxml-config`).
3. From the repository root:

   ```
   .venv/bin/c2000db repl --ccxml <path/to/target.ccxml>
   dbg> flash examples/led_blink/led_blink.out
   dbg> run
   ```

   `flash` loads the image into RAM and sets the entry point. `run` blocks
   while the target runs; LED4 then blinks at 1 Hz.

### Checking the blink without looking at the LED

```
dbg> break GPIO_togglePin
dbg> run
dbg> mem 0x7F80 1
```

Repeat `run` / `mem`: bit 12 (`0x1000`) of the GPIO A data register
alternates, and `run` reports about 500 ms between stops.

## Notes

- `Device_init()` from C2000Ware is intentionally not used: it selects the
  external 25 MHz crystal as PLL source, which hangs on this board.
- Pin and clock choices are specific to the LaunchPad (`_LAUNCHXL_F28P65X`).
