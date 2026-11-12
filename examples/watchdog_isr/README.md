# watchdog_isr

Watchdog in interrupt mode (`SysCtl_setWatchdogMode(SYSCTL_WD_MODE_INTERRUPT)`):
a timeout interrupts through the PIE (`INT_WAKE`, channel 1.8) instead of
resetting the device. The ISR services the watchdog, increments
`wd_interrupt_count`, toggles the board LED (`DEVICE_GPIO_PIN_LED1`) and
acknowledges PIE group 1. The main loop sleeps in `IDLE`.

WDCLK = INTOSC1 (10 MHz) / 4096 / 1 = 2441 Hz: the 8-bit counter overflows
every 256 counts, about 105 ms.

Built for the F28P65x (default) and the F28004x (`make DEVICE=f28004x`), with
the flash-linked settings shared by the examples (`examples/common.mk`,
`examples/common/`).

## Build

```
make                    # F28P65x: watchdog_isr.out
make DEVICE=f28004x     # F28004x: f28004x/watchdog_isr.out
```

## Run in the emulator

```
zig-out/bin/c2kemu examples/watchdog_isr/watchdog_isr.out --max_time 1s --log_pins
```

GPIO12 toggles every 20,971,520 cycles (256 watchdog counts of 4096 INTOSC1
cycles, at 200 MHz), and the device never resets. For the F28004x build, run
with a board file holding `preset = "LAUNCHXL-F280049C"` (`--board`): the LED
is GPIO23 and toggles every 10,485,760 cycles (100 MHz).
