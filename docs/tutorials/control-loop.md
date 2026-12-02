# Run a converter control loop

This tutorial runs `control_loop`, a current control loop for a three-phase
interleaved converter, on the emulated LAUNCHXL-F280049C. The firmware uses
most of what the emulator models: three synchronised ePWMs with dead band, an
ADC-triggered interrupt running a float control law, a comparator tripping
the PWM in hardware, an I2C EEPROM, a CAN telemetry frame and an active-low
interlock. You script the analog inputs and the interlock from a board file,
then check the result in waveforms and on the CAN bus.

Before starting:

* [the emulator is built](../getting-started/install.md) and
  [the TI toolchain is installed](../getting-started/toolchain.md);
* GTKWave is installed, as in the [LED blink tutorial](led-blink.md);
* for the CAN part, `can-utils` and a `vcan0` interface, as in
  [Talk to emulated firmware over CAN](can-echo.md) (Linux; on Windows use
  a PEAK adapter as described there).

All commands run from the repository root.

## 1. The firmware

`examples/control_loop/main.c` does the following, in order:

| Step | What | Emulator feature exercised |
|---|---|---|
| Settings | reads kp, ki, setpoint and a boot counter from an EEPROM, writes them back | I2C, EEPROM plugin, persistent file |
| ADC calibration | averages 32 forced conversions of the current sense, with the PWM stopped, into the zero-current level | ADC, `[analog]` inputs |
| Comparator self-test | sweeps the CMPSS1 DAC until it trips and compares that code with the ADC reading | CMPSS |
| PWM | three ePWMs at 50 kHz, 120 degrees apart, complementary outputs with dead band | ePWM, synchronisation chain, pin routing |
| Control ISR | every 20 us: 8-tap average, PI controller, sine-modulated reference, new duty | ADC trigger and interrupt, FPU32, TMU, `RPTB` |
| Overcurrent | CMPSS1 trips the three ePWMs through the X-BAR and digital compare, without software | X-BAR, trip zone |
| Interlock | GPIO8 (active low) forces the duty to 0 while asserted | GPIO inputs, plugins |
| Telemetry | main loop sends CAN frame 0x200 every 10 ms | DCAN, host CAN bridge |

The control law is the part to read first:

```c
static __interrupt void controlIsr(void)
{
    /* ... */
    reference = ((float)settings.setpoint_dA * 0.1f) *
                (1.0f + MODULATION_DEPTH * __sinpuf32(modulation_phase));
    /* ... */
    error = reference - filtered;
    integrator += ki * error;
    /* clamp the integrator and the output, then: */
    output = kp * error + integrator;
    /* ... */
    for(i = 0U; i < PWM_MODULES; i++)
    {
        EPWM_setCounterCompareValue(pwm_base[i], EPWM_COUNTER_COMPARE_A, compare);
    }
}
```

Nothing in it is specific to the emulator. One limit comes from the setup:
the plant is not modelled. The current sense is a scripted voltage, so it does
not react to the duty the ISR computes, and the PI controller runs with an
error it cannot reduce. The firmware does not care, and the timing and
protection paths are exercised all the same.
[Close the loop with a plant model](closed-loop-plant.md) replaces the script
with a model of the power stage.

## 2. Build it

```
make control-loop
```

This builds the firmware, `examples/control_loop/f28004x/control_loop.out`, and
the emulator with the two plugins the firmware needs: the EEPROM, and a button
for the interlock.

??? note "What the recipe runs"

    ```
    make -C examples/control_loop DEVICE=f28004x
    zig build -Doptimize=ReleaseFast -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig \
        -Dplugin=plugins/test/button.c
    ```

## 3. Describe the board

`examples/control_loop/board.toml` is the whole test bench:

```toml
preset = "LAUNCHXL-F280049C"

[analog]
A2 = { table = [["0s", 1700], ["30ms", 1700], ["40ms", 2500], ["90ms", 2500], ["91ms", 3300]] }

[gpio]
GPIO8 = 1

[[participant]]
bus = "i2c.I2CA"
address = 0x50
model = "eeprom_24xx"
params = { part = "24LC256", file = "eeprom.bin" }
```

* `A2` is the current sense, 0.1 V/A around a zero level of 1.65 V. It sits at
  1.70 V for the first 30 ms (50 mV of sensor offset, which the calibration
  measures), moves to 2.5 V (8 A), then climbs past the trip level, 3.1 V
  (14 A), at 90.75 ms. The table is linear between points.
  The comparator reads the same pin: `CMPSS1` takes `A2` through the input mux the
  firmware selects.
* `GPIO8` is the interlock, pulled up: 1 means released.
* The EEPROM keeps its content in `eeprom.bin`, in the working directory.

See [Describe your board](../how-to/board-file.md) for the other options.

## 4. Run the start-up

Start from a blank EEPROM and log the I2C bus and the pins:

```
rm -f eeprom.bin
zig-out/bin/c2kemu examples/control_loop/f28004x/control_loop.out \
    --board examples/control_loop/board.toml --max_time 25ms \
    --log_bus 'i2c.*' --log_pins
```

The bus log shows the settings handled first (the polling of the write cycle
is left out here):

```
cycle        35338 0.008824410000 s: i2c.I2CA: S 0x50 W A 0x00 A 0x00 A Sr 0x50 R A 0xff A 0xff A ... N P
cycle       182709 0.010298120000 s: i2c.I2CA: S 0x50 W A 0x00 A 0x00 A 0xde A 0xc0 A 0xc8 A 0x00 A 0x05 A 0x00 A 0x50 A 0x00 A 0x01 A 0x00 A 0xfc A 0xc1 A P
```

The first read returns `0xff` bytes: the part is blank, so the firmware keeps
its defaults and writes them. The magic `0xC0DE`, kp `0x00C8` (200), ki `5`,
setpoint `0x0050` (8.0 A), boot count `1` and a checksum follow. After the
write cycle, the pins show the PWM starting at about 20.5 ms, once the
calibration and the self-test have passed.

Run the same command again, without the `rm`: the read now returns the
settings, boot count `1`, and the write stores `2`. The device state outlives
the run through `eeprom.bin`.

## 5. Record the waveforms

Run for 120 ms and keep the signals that matter:

```
zig-out/bin/c2kemu examples/control_loop/f28004x/control_loop.out \
    --board examples/control_loop/board.toml --max_time 120ms \
    --vcd control_loop.vcd --vcd_mark controlIsr \
    --vcd_signals 'gpio.GPIO0,gpio.GPIO1,gpio.GPIO2,gpio.GPIO4,epwm1.SOCA,cmpss1.CTRIPH,cpu.int_depth,marker.controlIsr'
gtkwave control_loop.vcd examples/control_loop/startup.gtkw
```

`startup.gtkw` is a GTKWave save file that lists the signals and zooms on the
first periods after the PWM starts, at about 20.5 ms:

![GTKWave showing the ISR marker, SOCA and the PWM outputs of the three phases](../images/control-loop-startup.png)

* `marker.controlIsr` pulses once per period, every 20 us. The ISR period is
  the PWM period: it is the ADC conversion, triggered by `epwm1.SOCA`, that
  starts it.
* `cpu.int_depth` is 1 while the ISR runs: it lasts 2.1 to 2.6 us, about 12 %
  of the period. This is the CPU budget of the control law, at 100 MHz, with
  the FPU, the TMU and the repeat block loops.
* The rising edges of `GPIO4`, `GPIO2` and `GPIO0` follow each other 6.67 us
  apart: a third of the 20 us period, which is what the synchronisation chain
  and the phase shifts are for. `GPIO1` is the complement of `GPIO0`: the gap
  between the fall of one and the rise of the other is the 100 ns dead band.

Then open `examples/control_loop/trip.gtkw`, which shows 90.75 ms:

![GTKWave showing CTRIPH rising and the PWM outputs falling](../images/control-loop-trip.png)

`cmpss1.CTRIPH` rises, and every PWM output falls within
a few cycles of it. The trip does not depend on the ISR: the comparator, the
X-BAR and the ePWM digital compare act alone, and the outputs stay low.
`--log_pins` prints the same moment, as the last line before the end of the
run:

```
cycle      8224798 0.090749430000 s: GPIO5 = 0
```

## 6. Open the interlock

A plugin can drive the interlock from a script instead of a constant. Copy
the board file and replace the `[gpio]` table with a button that opens at
60 ms:

```toml
[[participant]]
bus = "gpio.GPIO8"
model = "test_button_c"
params = { press_us = 60000 }
```

Run the waveform command again with `gpio.GPIO8` added to the signals. The
PWM outputs of the three phases stop one or two periods after GPIO8 falls: the ISR
samples the pin, forces the duty to 0 and clears the integrator. The
overcurrent trip at 90.75 ms still fires afterwards, as the comparator has no
dependency on the state of the ISR. Releasing the interlock would resume the loop.

## 7. Read the telemetry

Run it on the virtual CAN bus, with the host side watching:

```
candump vcan0
```

```
zig-out/bin/c2kemu examples/control_loop/f28004x/control_loop.out \
    --board examples/control_loop/board.toml --can CANA:vcan0 --max_time 120ms
```

One frame 0x200 arrives every 10 ms of emulated time:

```
vcan0  200   [8]  1F 03 B5 01 01 01 04 00
vcan0  200   [8]  3F 06 00 00 03 01 07 00
```

Byte 0-1 is the filtered current in 0.01 A (`0x031F` is 7.99 A), bytes 2-3 the
duty in 1/1000 (`0x01B5` is 43.7 %), byte 4 the state (1 running, 2 interlock, 3
tripped, 4 fault), byte 5 the boot count and bytes 6-7 a frame counter. The
second line is after the trip: 15.99 A, duty 0, state 3.

!!! note "Real time"

    Three PWM channels at 50 kHz with an ISR per period keep the emulator busy:
    this firmware needs a host core at about 2.5 GHz to keep up with real
    time (1.7x real time at 4.3 GHz). On a slower host, frames sent with
    `--can` reach the host late and the end-of-run report lists them with the
    largest lag. The emulated time stays right: the timing in the waveforms is
    unaffected. See [Choose a real-time profile](../how-to/real-time.md).

## What next

* Debug the ISR, set a breakpoint on `controlIsr` and look at `duty` and
  `current_a`: [Debug firmware](../how-to/debug.md).
* Run the same firmware against a model of the power stage, with a load step
  and a short circuit: [Close the loop with a plant model](closed-loop-plant.md).
* Write your own interlock or sensor model:
  [Model a peripheral with a plugin](../how-to/plugins.md).
* The other parts used here have their own small examples: `epwm_soc`,
  `adc_isr`, `cmpss_trip`, `gpio_switch`, `i2c_eeprom`, `dcan_echo`; see
  [Examples](../getting-started/examples.md).
