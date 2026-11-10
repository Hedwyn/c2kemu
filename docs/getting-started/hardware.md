# Compare with real hardware

!!! note "Optional"

    No hardware is needed to use the emulator. This page is for those who own
    a LAUNCHXL-F28P65X and want to check the emulator against the device:
    same image, same pin timing, same results in memory.

## Additional requirements

* LAUNCHXL-F28P65X and a USB-C cable (the XDS110 debug probe is on the board)
* [Code Composer Studio](https://www.ti.com/tool/CCSTUDIO) (tested: 20.5.0),
  which provides the XDS110 drivers and the debug server

=== "Linux"

    Run the CCS installer (`.run`), then install the udev rules it ships
    (`71-ti-permissions.rules`) so that the probe is usable without root. The
    probe enumerates as USB device `0451:bef3`.

=== "Windows"

    Run the CCS installer; the XDS110 drivers are installed with it.

=== "macOS"

    Open the CCS disk image and run the installer.

## Load an example

Each example's README has a *Run on the LaunchPad* section with the wiring
(when any), the commands and the expected result. Two ways to load the image:

* **Code Composer Studio**: create a target configuration for the XDS110 and
  `TMS320F28P650DK9`, start a debug session, *Load Program* with the example's
  `.out`, then *Resume*.
* **Command line**: the example READMEs use
  [`c2000db`](https://github.com/Hedwyn/c2000db), a debugger command line on
  top of the CCS debug server:

    ```
    c2000db repl --ccxml <path/to/target.ccxml>
    dbg> flash examples/led_blink/led_blink.out
    dbg> run
    ```

Flash-linked examples running without the debugger need the boot mode
switches on *boot to flash* (see the LaunchPad user's guide).

## What to compare

| On the device | In the emulator |
|---|---|
| LED4 blink period | `--log_pins`: time between `GPIO12` changes |
| Time between two stops at a breakpoint | cycle count between two `--vcd_mark` pulses |
| Global variables read with the debugger (`rts_results`, `flash_result`, `eeprom_status`) | same image run up to the same point with `--stop_at <symbol>` |
| CAN frames seen by `candump can0` | `candump vcan0` with [`--can MCANA:vcan0`](../how-to/host-can.md) |

For `led_blink`, the device spends about 500 ms between two calls of
`GPIO_togglePin`; the emulator reports 100,000,046 cycles, 500.00023 ms at
200 MHz.
