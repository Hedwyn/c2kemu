# timer_isr

LED blink driven by CPU timer interrupts. The main loop does nothing but wait
in `IDLE`.

| Source | CPU interrupt | Period | ISR |
|---|---|---|---|
| CPU Timer 0 (`TINT0`) | INT1, PIE channel 1.7 | 100 ms | toggles the board LED (`DEVICE_GPIO_PIN_LED1`), acknowledges PIE group 1 |
| CPU Timer 1 (`TINT1`) | INT13, no PIE group | 1 ms | increments `millis` |

The LED blinks with a 200 ms period. Handlers are registered with driverlib
(`Interrupt_register`). Clearing the global `use_idle` (from the debugger)
turns the `IDLE` wait into a busy loop: pin timing stays the same, up to the
few cycles an interrupt waits for the current instruction to complete.

Built for the F28P65x (default) and the F28004x (`make DEVICE=f28004x`), with
the flash-linked settings shared by the examples (`examples/common.mk`,
`examples/common/`).

## Build

```
make                    # F28P65x: timer_isr.out
make DEVICE=f28004x     # F28004x: f28004x/timer_isr.out
```

## Run in the emulator

```
zig-out/bin/c2kemu examples/timer_isr/timer_isr.out --max_time 1s --log_pins \
    --vcd timer_isr.vcd --vcd_signals 'gpio.GPIO12,cpu.int_*,pie.INT1'
```

GPIO12 toggles every 20,000,000 cycles (100 ms at 200 MHz). In the VCD,
`cpu.int_vector` alternates between 13 (Timer 1, every millisecond) and 1
(Timer 0). With `--stats`, the instruction count stays small: emulated time
jumps from one timer interrupt to the next while the CPU is in `IDLE`.

For the F28004x build, with a board file holding
`preset = "LAUNCHXL-F280049C"`:

```
zig-out/bin/c2kemu examples/timer_isr/f28004x/timer_isr.out --board f28004x.toml \
    --max_time 1s --log_pins
```

The LED is GPIO23 there; SYSCLK is 100 MHz, so toggles are 10,000,000 cycles
apart.
