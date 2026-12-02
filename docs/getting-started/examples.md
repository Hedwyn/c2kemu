# Examples

`examples/` holds small firmware projects for the LAUNCHXL-F28P65X. Each one
exercises one part of the emulator, builds with a single `make`, and runs
unchanged on the LaunchPad. They are the quickest way to try the emulator and
a starting point for your own firmware.

| Example | What it does | Emulator features shown |
|---|---|---|
| [`led_blink`](https://github.com/Hedwyn/c2kemu/tree/master/examples/led_blink) | Toggles LED4 (GPIO12) every 500 ms, from RAM | basic run, pin log, waveforms |
| [`flash_blink`](https://github.com/Hedwyn/c2kemu/tree/master/examples/flash_blink) | Same, linked to flash as production firmware | boot from flash, RAM functions |
| [`timer_poll`](https://github.com/Hedwyn/c2kemu/tree/master/examples/timer_poll) | Blink timed by CPU Timer2 | CPU timers |
| [`timer_isr`](https://github.com/Hedwyn/c2kemu/tree/master/examples/timer_isr) | Blink from a CPU Timer0 ISR, main loop in `IDLE` (F28P65x, F28004x) | interrupts, PIE, `IDLE` |
| [`adc_isr`](https://github.com/Hedwyn/c2kemu/tree/master/examples/adc_isr) | ADC offset calibration with forced SOCs, then an ePWM-triggered conversion handled in an ADCINT1 ISR (F28P65x, F28004x) | ADC, ePWM triggers, board `[analog]` |
| [`cmpss_trip`](https://github.com/Hedwyn/c2kemu/tree/master/examples/cmpss_trip) | Comparator self-test sweeping the DAC of CMPSS1-3, then an analog ramp tripping ePWM1 through the X-BAR and digital compare (F28004x only) | CMPSS, ePWM X-BAR, board `[analog]` |
| [`fsi_spi_loopback`](https://github.com/Hedwyn/c2kemu/tree/master/examples/fsi_spi_loopback) | SPIA words through TXBUF/RXBUF and the FIFOs in loopback, then a 4-word FSI frame from FSITXA to FSIRXA in internal loopback (F28004x only) | SPI, FSI, polling drivers |
| [`epwm_soc`](https://github.com/Hedwyn/c2kemu/tree/master/examples/epwm_soc) | Three synchronised, phase-shifted up-down ePWMs with dead band on one, SOCA every second period, triggering ADCA (ePWM2) and ADCB (ePWM3) interrupts (F28P65x, F28004x) | ePWM, ADC trigger, pin routing, waveforms |
| [`watchdog_reset`](https://github.com/Hedwyn/c2kemu/tree/master/examples/watchdog_reset) | Lets the watchdog reset the device, counts boots in RAM | device resets, RAM kept across them |
| [`watchdog_isr`](https://github.com/Hedwyn/c2kemu/tree/master/examples/watchdog_isr) | Watchdog in interrupt mode, serviced from its ISR (F28P65x, F28004x) | watchdog interrupt |
| [`nmi_watchdog`](https://github.com/Hedwyn/c2kemu/tree/master/examples/nmi_watchdog) | Forced NMI handled, then left set until the NMI watchdog resets the device (F28P65x, F28004x) | NMI, NMI watchdog reset |
| [`rts_math`](https://github.com/Hedwyn/c2kemu/tree/master/examples/rts_math) | Floating-point, TMU, 64-bit integer and memory routines | instruction coverage |
| [`int_math`](https://github.com/Hedwyn/c2kemu/tree/master/examples/int_math) | 16/32-bit integer arithmetic, multiplies, conditional moves, 16/32/64-bit divisions (fast integer division instructions on F28P65x; C at -O4 plus an assembly kernel) | instruction coverage, flags |
| [`float_math`](https://github.com/Hedwyn/c2kemu/tree/master/examples/float_math) | 16-bit float conversions, multiply-accumulate, clamps, TMU per-unit conversions, double-precision arithmetic and conversions, FPU32 / FPU64 special values (C at -O4 plus an assembly kernel) | instruction coverage, FPU flags |
| [`i2c_eeprom`](https://github.com/Hedwyn/c2kemu/tree/master/examples/i2c_eeprom) | Writes and reads back a page of an I2C EEPROM | board file, plugins |
| [`i2c_eeprom_isr`](https://github.com/Hedwyn/c2kemu/tree/master/examples/i2c_eeprom_isr) | Same test, data moved by I2C FIFO interrupts (F28P65x, F28004x) | I2C interrupts |
| [`i2c_repeat`](https://github.com/Hedwyn/c2kemu/tree/master/examples/i2c_repeat) | Polled I2C driver in repeat mode (address-then-data write, restart read, ACK polling) at 100 and 400 kHz | board file, plugins |
| [`mcan_echo`](https://github.com/Hedwyn/c2kemu/tree/master/examples/mcan_echo) | Echoes CAN frames with ID + 1 | host CAN bridge, real-time profiles |
| [`mcan_echo_isr`](https://github.com/Hedwyn/c2kemu/tree/master/examples/mcan_echo_isr) | Same echo from the MCAN RX FIFO interrupt, main loop in `IDLE` | MCAN interrupts |
| [`dcan_echo`](https://github.com/Hedwyn/c2kemu/tree/master/examples/dcan_echo) | Echoes CAN frames with ID + 1 through DCAN message objects (F28P65x, F28004x) | DCAN controller, host CAN bridge |
| [`dcan_echo_isr`](https://github.com/Hedwyn/c2kemu/tree/master/examples/dcan_echo_isr) | Same echo from the DCAN receive object interrupts, main loop in `IDLE` (F28P65x, F28004x) | DCAN interrupts |
| [`can_script`](https://github.com/Hedwyn/c2kemu/tree/master/examples/can_script) | Board file only: scripted mode and setpoint frames and a repeating keep-alive on CANA, answered by `dcan_echo` | board `[[can]]`, `--log_bus 'can.*'`, lockstep |
| [`flash_program`](https://github.com/Hedwyn/c2kemu/tree/master/examples/flash_program) | Erases and programs a flash sector with TI's Flash API | Flash API model, persistent flash |
| [`gpio_switch`](https://github.com/Hedwyn/c2kemu/tree/master/examples/gpio_switch) | Mirrors a switch and an active-low interlock on the LED (F28P65x, F28004x) | board file `[gpio]` inputs |
| [`control_loop`](https://github.com/Hedwyn/c2kemu/tree/master/examples/control_loop) | Current control loop of a three-phase interleaved converter: ADC-triggered float control ISR, three synchronised ePWMs, CMPSS overcurrent trip, I2C EEPROM settings, interlock, CAN telemetry and setpoint command (F28004x only) | everything above together, [tutorial](../tutorials/control-loop.md), [closed loop with a plant plugin](../tutorials/closed-loop-plant.md), [against a model in another program](../tutorials/co-simulation.md) |
| [`tick_poll`](https://github.com/Hedwyn/c2kemu/tree/master/examples/tick_poll) | Main loop of a polled CAN gateway | throughput benchmark |

Each directory has a README with the details of the firmware and the expected
result.

## Build

With the [TI toolchain](toolchain.md) installed:

```
make -C examples              # all examples
make -C examples/mcan_echo    # one example
```

Each example produces `<name>.out` (the executable), `<name>.map` and a
disassembly listing `<name>.dis`. Flash-linked examples also produce
`<name>.hex`.

`make DEVICE=f28004x` builds the examples ported to the F28004x
(LAUNCHXL-F280049C clock and pins) into `examples/<name>/f28004x/`; see
[Compile flags](../how-to/compile-flags.md#target-device). Run them with a board
file selecting the device, e.g. `preset = "LAUNCHXL-F280049C"`.

Two build variants exercise other image layouts:

* `make DEVICE=f28004x ABI=coffabi` builds with the legacy COFF ABI into
  `examples/<name>/f28004x/coff/` (F28004x only: C2000Ware has no COFF
  driverlib for the F28P65x).
* `make APP_ORIGIN=0x088000` (flash-linked F28P65x examples) links the image
  for an application slot at that flash address, as behind a bootloader, into
  `examples/<name>/slot/`. Run it with `--boot app`, see
  [Control a run](../how-to/run-control.md#choose-where-execution-starts).

## Run

```
zig-out/bin/c2kemu examples/led_blink/led_blink.out --log_pins --max_time 2s
```

The [LED blink tutorial](../tutorials/led-blink.md) walks through this run
and its output.

!!! info "Have a LaunchPad?"

    Every example also runs on a LAUNCHXL-F28P65X, to compare the emulator
    with the device side by side. This is optional:
    see [Compare with real hardware](hardware.md).
