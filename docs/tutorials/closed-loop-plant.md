# Close the loop with a plant model

The [converter control loop tutorial](control-loop.md) runs `control_loop`
against a scripted current sense: whatever the firmware does to the PWM, the
analog input follows its table. This tutorial replaces the table with a model
of the power stage, written as a plugin. The firmware then regulates a real
current: you see it settle, react to a load step and trip on a short, from
the waveforms of the emulated run.

Before starting, the setup of the previous tutorial: the
[emulator is built](../getting-started/install.md), the
[TI toolchain is installed](../getting-started/toolchain.md) and GTKWave is
available. All commands run from the repository root.

## 1. What a scripted input cannot do

A `[analog]` table, ramp or constant is open loop: the voltage is a function of
time only. In `control_loop` the PI controller computes a duty from an error it
cannot reduce, so the integrator winds up against its limit. The scripted run
exercises the timing and the protections, and says nothing about the control
law: whether the current settles, how it reacts when the load changes, how fast
the overcurrent trip catches a fault the loop itself makes worse.

For that, the analog input has to depend on what the device did. A plugin can
do it, in-process, with two roles:

* a **pin tap** sees the pins the device drives: each edge of a PWM output
  reaches the plugin with its exact time;
* an **analog input** drives a pin the device reads: the plugin answers with
  the voltage at the time the ADC or the comparator asks.

## 2. How a plugin sees the device and drives it

The model in `plugins/examples/buck_plant.zig` (a C version, `buck_plant.c`,
follows the same steps) takes the three high-side gate signals of the
converter, `GPIO0`, `GPIO2` and `GPIO4`, and gives three voltages back: the
current sense (the sum of the phase currents, 0.1 V/A around 1.70 V, as in
`control_loop`), the output voltage and the current of phase 1.

```zig
fn onEdge(_: *anyopaque, now: c2k.Time, pin: [*:0]const u8, level: bool) callconv(.c) void {
    plant.onEdge(now.ps, std.mem.span(pin), level) catch {};
}

fn microvolts(instance: *anyopaque, now_ps: u64, _: [*:0]const u8) callconv(.c) i64 {
    const self: *Instance = @ptrCast(@alignCast(instance));
    return plant.microvolts(now_ps, self.quantity);
}
```

Three points decide how the model must be written.

**Time.** `now.ps` of an edge is the instant it happened, in emulated
picoseconds, the same as the time stamp of a `--vcd` export of the run. The
emulator runs the CPU in slices and hands the edges over after the slice, but
always before it asks an analog input for a voltage: when `microvolts` is called
for time `t`, the model has seen every edge before `t`. The ADC asks for the
voltage at the end of the sample window of the SOC, not at the trigger, and the
queries do not come in increasing order of time. The model therefore keeps the
history of its inputs (here the state at each edge) and computes its answer for
the time it is asked, never "now".

**The model.** Each phase is an inductor fed from the input voltage by its
switch, or from ground through the freewheel diode while the switch is open,
into a capacitor and a load shared by the three phases. Between two edges the
switching state does not change, so the stage is linear and the state at the
next instant is a matrix exponential of the state now: the result is exact, up
to rounding, for any distance between the two times, and does not depend on a
step size. The
diode that runs out of current is the only event inside a segment: the plugin
finds its instant to the picosecond by bisection and continues in discontinuous
conduction. The exponential uses additions and multiplications only, so that the
C and Zig versions give the same bits.

**Slope.** The overcurrent comparator does not poll its input every cycle: it
computes when the input can reach the threshold from the slope the plugin
announces, and checks again then. `slope` returns the derivative of the
voltage at `now_ps` and the time up to which it holds. The model cannot know
when the next edge changes the slope, so it announces a short horizon, 1 us by
default (`slope_ns`): the comparator looks at the true voltage at least every
microsecond. The trip is detected within 1 us of the crossing, with a current
overshoot of at most 0.33 A at the fastest slope of the stage. `slope_ns = 0`
announces nothing, the comparator then checks at every cycle: cycle-exact, and
several times slower in this run, as the model is queried up to 100 times as often.

## 3. Build and describe the board

```
make closed-loop-plant
zig-out/bin/c2kemu --list_plugins
```

??? note "What the recipe runs"

    ```
    make -C examples/control_loop DEVICE=f28004x
    zig build -Doptimize=ReleaseFast -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig \
        -Dplugin=plugins/examples/buck_plant.zig -Dplugin=plugins/examples/buck_plant.c
    ```


`--list_plugins` shows `buck_plant` with the roles `analog input` and `pin tap`.
`examples/control_loop/board_plant.toml` puts it on the board:

```toml
preset = "LAUNCHXL-F280049C"

[analog]
A2 = { source = "plugin", model = "buck_plant", params = { quantity = "sense", r_mohm = 1200, trace = "buck_plant.vcd" } }
A3 = { source = "plugin", model = "buck_plant", params = { quantity = "vout" } }
A4 = { source = "plugin", model = "buck_plant", params = { quantity = "il1" } }

[gpio]
GPIO8 = 1

[[participant]]
bus = "gpio"
role = "tap"
pins = ["GPIO0", "GPIO2", "GPIO4"]
model = "buck_plant"

[[participant]]
bus = "i2c.I2CA"
address = 0x50
model = "eeprom_24xx"
params = { part = "24LC256" }
```

* The three `[analog]` entries and the tap are four instances of the same
  plugin, which share one model (one plant per process, in a variable of the
  source file). The parameters can sit on any entry: here the load and the trace
  file are on the first one. `A2` is the pin the firmware converts and feeds
  CMPSS1, `A3` carries the output voltage divided by 10 and `A4` the current of
  phase 1, on the scale of the sense; the firmware does not read them, they are
  there for the waveforms.
* The tap lists the three gate pins as the board sees them, after the pin mux
  and the dead band.
* The input voltage (24 V), the inductance (220 uH) and the capacitance
  (470 uF) are those of `examples/control_loop/plant/BuckPlant.mo`; the load is
  1.2 ohm here, and each phase has 20 mOhm of series resistance (about 10 mOhm
  in the Modelica model). The parameters are listed in the header of
  `buck_plant.zig`.
* `trace` makes the plugin write its own waveform file, `buck_plant.vcd`, at the
  end of the run: the gates, the phase currents, the output voltage and the duty
  of phase 1, at each edge.
* The Zig plugin also puts the phase currents and the output voltage on the
  emulator's trace bus as `buck_plant.il1_mA`, `il2_mA`, `il3_mA` and
  `vout_mV`: a debugger front end plots them live with the PWM edges (see the
  [watch protocol](../reference/watch.md#plugin-signals)).

## 4. Run

```
examples/control_loop/run_plant.sh
```

The script runs 60 ms and leaves `control_loop.vcd` (the device: GPIO, the
comparator output and the ISR marker) and `buck_plant.vcd` (the plant). It
takes a board file and a duration as optional arguments. The run takes about a
quarter of a second.

```
gtkwave buck_plant.vcd examples/control_loop/plant.gtkw
```

`plant.gtkw` lists the signals. The currents and voltage are real-valued: select
them and use **Data Format > Analog > Interpolated** to see curves; the values
are in mA and mV.

* The PWM starts at 20.52 ms. The output voltage rises with the duty, and the
  total current `il_total_mA` reaches the setpoint, 8 A, within 5 ms or so. Over
  a 10 ms window it varies between 7.4 and 8.4 A: the reference is modulated by
  10 % at 100 Hz, and the loop follows it.
* The output voltage is the current times the load, 9.6 V at 8 A, and the duty
  of phase 1 (`duty1_permille`) is 0.40, which is 9.6 V over 24 V.
* Zoom on 33 ms: each phase current has a ripple of about 0.5 A at 50 kHz, the
  three are 6.67 us apart, and the ripple of their sum is 0.2 A, smaller than
  any of them: this is what interleaving is for.

The phase currents are not equal. At 24.19 ms the duty crosses one third, and
`gate3` stays high for 46.6 us instead of 6 us. The falling compare match of
ePWM3 falls at the instant of the synchronisation pulse of ePWM1, and the
emulator, which models a phase load as replacing the counter without events at
that instant, skips it. Whether the hardware does the same is not checked.
The current of phase 3 rises, the others fall, and the series resistance evens
them out over the following 30 ms (time constant L/R of 11 ms). The firmware
does not balance the phases.

### Watch it live in the UI

The [native UI](../how-to/ui.md) plots the same run while it goes on, with no
waveform file. One recipe builds the firmware, the emulator with the plugins of
this tutorial and the UI next to it, then starts the UI on the board file:

```
make closed-loop-plant-ui
```

??? note "What the recipe runs"

    ```
    make -C examples/control_loop DEVICE=f28004x
    zig build -Doptimize=ReleaseFast -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig \
        -Dplugin=plugins/examples/buck_plant.zig -Dplugin=plugins/examples/buck_plant.c \
        install ui
    zig-out/bin/c2kemu-ui examples/control_loop/f28004x/control_loop.out \
        --board examples/control_loop/board_plant.toml
    ```

    The emulator the UI starts is the `c2kemu` installed beside it, so it must
    be built with the plugins of the board file.

Run it, then in the Signals panel double-click `gpio.GPIO0`, `gpio.GPIO2` and
`gpio.GPIO4` (the three gates, on a digital plot), then `buck_plant.il1_mA`,
`il2_mA`, `il3_mA` and `vout_mV` (an analog plot). Type `current_a` in the
variable field to add the firmware's own filtered current measurement; it is
in amperes, so right-click its name and set the scale to 1000 to put it on the
milliampere axis of the plant. To start from the first gate edge, add the
signals while the run is held at its entry point, before pressing Run.

The plots follow the newest 10 ms. Pause to stop the run and inspect it: pan
and zoom with the mouse, or press *Fit* to see everything held. A middle click
places the time cursor, which reads each trace at that instant, with the time
of its nearest edge to the picosecond: put it on a gate edge to see the plant
current change slope at the same time. With the `board_step.toml` of the next
section, the load step shows as soon as the run passes 40 ms.

## 5. A load step

Add a load step at 40 ms, from 1.2 to 0.6 ohm, to a copy of the board file, and
run again:

```
sed 's/trace = "buck_plant.vcd"/trace = "buck_plant.vcd", load_step_at_us = 40000, load_step_mohm = 600/' \
    examples/control_loop/board_plant.toml > board_step.toml
examples/control_loop/run_plant.sh board_step.toml 60ms
gtkwave buck_plant.vcd examples/control_loop/plant.gtkw
```

The loop regulates the current, not the voltage: at 40 ms the output voltage
falls from 9.6 V towards 4.8 V (`vout_mV`), the capacitor discharges into the
lower resistance, and the total current rises to 12 A before the controller
brings it back. The duty goes from 0.40 to 0.20. From 50 ms the mean current
over a whole period of the modulation is 8.0 A again at 4.8 V.

## 6. A short circuit

A second change of the load, `overload_at_us` and `overload_mohm`, is meant
for a fault. Put a 10 mOhm load at 60 ms and run 70 ms:

```
sed 's/trace = "buck_plant.vcd"/trace = "buck_plant.vcd", overload_at_us = 60000, overload_mohm = 10/' \
    examples/control_loop/board_plant.toml > board_short.toml
examples/control_loop/run_plant.sh board_short.toml 70ms
gtkwave buck_plant.vcd examples/control_loop/plant.gtkw
```

With the output voltage collapsing, nothing opposes the rise of the inductor
currents but the controller, which runs once per 20 us: the total current
climbs from 8 A to 14 A in 56 us. In `control_loop.vcd`, `cmpss1.CTRIPH`
rises at 60.0558 ms, and the three gates fall at that instant, with no software
involved: the sense in `buck_plant.vcd` stops at 14.0 A on the last edge, and
there are no edges afterwards. The step of section 5 does not trip (12 A at
most), a drop to 300 mOhm does, later (60.18 ms). The loop holds 8 A on any
load it can follow; the comparator catches the transients it cannot.

Change `overload_mohm` and `slope_ns` to see the trip time and the overshoot
move: the comparator sees the voltage every `slope_ns` at most.

## 7. The same model in C

`plugins/examples/buck_plant.c` is the same model written against
`c2k_plugin.h`, under the name `buck_plant_c`. Build both and compare the
traces of the same run:

```
zig build -Doptimize=ReleaseFast -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig \
    -Dplugin=plugins/examples/buck_plant.zig -Dplugin=plugins/examples/buck_plant.c
examples/control_loop/run_plant.sh board_step.toml 60ms
mv buck_plant.vcd buck_plant_zig.vcd
sed 's/model = "buck_plant"/model = "buck_plant_c"/' board_step.toml > board_c.toml
examples/control_loop/run_plant.sh board_c.toml 60ms
cmp buck_plant_zig.vcd buck_plant.vcd && echo identical
```

The two files are identical: same operations in the same order, and the build
turns off floating-point contraction for plugins (a fused multiply-add would
change the last bit, and with it, through the ADC, the duty and the edges).

The test of `zig build test-buck` runs these three scenarios (regulation with a
load step, Zig against C, short circuit) on the emulator executable, so that
the example stays checked.

## What next

* Write your own model: [Model a peripheral with a plugin](../how-to/plugins.md)
  has the two roles used here, and the
  [plugin API reference](../reference/plugin-api.md) their contract.
* The same loop against a model that lives in another program:
  [Run the device against a model in another program](co-simulation.md).
