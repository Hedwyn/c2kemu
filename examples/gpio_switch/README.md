# gpio_switch

Polls two input pins and mirrors them on the LED (GPIO12 on the
LAUNCHXL-F28P65X, GPIO23 on the LAUNCHXL-F280049C, active low):

* GPIO7, the switch;
* GPIO8, an active-low interlock: 1 means released.

The LED is lit when the switch is high and the interlock is released. Without
a board file both inputs read 0, so the interlock looks asserted and the LED
stays off.

`board.toml` describes the wiring (change its `preset` to `LAUNCHXL-F280049C` for that board): the switch is a 1 kHz square wave and the
interlock is pulled up.

```toml
[gpio]
GPIO7 = { freq_hz = 1000 }
GPIO8 = 1
```

## Build and run

```
make                  # make DEVICE=f28004x for the F280049C
c2kemu gpio_switch.out --board board.toml --log_pins --max_time 20ms
```

Expected: GPIO12 toggles together with GPIO7, with a delay of a few cycles
(`--log_pins`, or `--vcd` for a waveform). Setting `GPIO8 = 0` in the board
file keeps the LED off.
