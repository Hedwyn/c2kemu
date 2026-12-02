# Run the device against a model in another program

The [previous tutorial](closed-loop-plant.md) closes the loop around
`control_loop` with a plant written as a plugin, inside the emulator. This one
runs the same converter model in another program, which owns emulated time and
steps the device: first a short Python master over a socket, then an FMI
co-simulation with FMPy and a plant exported from OpenModelica.

Before starting, [the TI toolchain is installed](../getting-started/toolchain.md).
The recipe below builds `control_loop`
(`examples/control_loop/f28004x/control_loop.out`) and the emulator with the
EEPROM and plant plugins. All commands run from the repository root.

```
make co-simulation
```

??? note "What the recipe runs"

    ```
    make -C examples/control_loop DEVICE=f28004x
    zig build -Doptimize=ReleaseFast -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig \
        -Dplugin=plugins/examples/buck_plant.zig -Dplugin=plugins/examples/buck_plant.c
    ```

## 1. Lockstep

In the lockstep run mode the emulator has no wall clock. A **master** grants it
time: "run until `t`". The device runs to the first SYSCLK cycle at or after
`t`, and the master gets back everything the device drove meanwhile, each pin
change with its exact time. Between two grants the master sets the inputs the
device sees (here the current sense). The same grants and inputs give the same
run, whatever the load of the host.

The loop has **one step of latency**: the device reacts to the inputs given with
grant *k* during step *k*, and the master only learns of its reaction at the end
of that step. A PWM edge reaches the plant when the step ends (the master can
still apply it at its exact time, the edge carries it), and the current sense
the plant computes at the end of a step is what the ADC sees during the next.

The **step** is the modelling error of the co-simulation, and has two bounds:

* the ADC samples the voltage the master set, so a step that is long against
  the current ripple makes the sampled current a staircase (`sample_stops` in
  the board file removes this error, see the
  [lockstep reference](../reference/lockstep.md#analog-input-latency));
* a device reacting once per control period cannot be driven with a step longer
  than that period.

`control_loop` runs its control interrupt every 20 µs at 50 kHz PWM; steps of
1 to 10 µs track the in-process plant (section 5). The cost goes the other way:
each grant is a round trip, see the [lockstep reference](../reference/lockstep.md#cost-per-grant).

## 2. Start a run

The board file lists what the master drives and receives
(`examples/control_loop/board_fmu.toml`):

```toml
[lockstep]
inputs = ["analog.A2"]
outputs = ["gpio.GPIO0", "gpio.GPIO2", "gpio.GPIO4"]
```

The master supplies the current sense on A2 and receives the three high-side
gates. Names are those of the [traced signals](../reference/signals.md); a name
that is not a signal of the device stops the run at startup. Every output is an
event the CPU stops for, so list the ones the model needs.

`--lockstep` selects the mode (it implies `--real_time_mode lockstep`) and the
transport: a TCP port on `127.0.0.1` (`0` picks a free one), or `unix:<path>`.
The emulator loads the program, then waits for the master:

```
zig-out/bin/c2kemu examples/control_loop/f28004x/control_loop.out \
    --board examples/control_loop/board_fmu.toml --lockstep unix:/tmp/c2k.sock \
    --vcd control_loop.vcd --vcd_mark controlIsr \
    --vcd_signals 'gpio.GPIO0,gpio.GPIO2,gpio.GPIO4,cmpss1.CTRIPH,marker.controlIsr'
```

Options that depend on the wall clock (`--can`, the pacing options) are
refused: they would make runs differ. CAN traffic that does not need the host
runs on the emulated time base and is allowed: the board file `[[can]]` entries
replay a script (commands, keep-alive frames) on a CAN bus, identically in a
plain run and a lockstep run. A master that models the other nodes of the network
binds the bus (`can = ["MCANA"]` in `[lockstep]`): it sends frames from time
stamps and receives the frames that end on the bus
([CAN buses](../reference/lockstep.md#can-buses)). The run ends when the master says `bye` or
disconnects, after `--lockstep_timeout` (10 s default) without a grant, or for
any usual reason (`--max_time`, a breakpoint, a fault). Under `--dap`, a halt
freezes the session and the timeout is off.

## 3. A socket master

`examples/lockstep/master.py` is a complete master in about 200 lines of
standard Python, and the reference client of the frames described in the
[lockstep reference](../reference/lockstep.md#transport). It contains its own
three-phase buck model, written without reference to the plugin: 24 V input, 220
µH per phase with 20 mΩ of series resistance, 470 µF, a 1.2 Ω load, explicit
Euler at 100 ns. Run it with the emulator in a second terminal, or both with
one script:

```
examples/lockstep/run_master.sh --stop-ms 60
```

The script starts the emulator on a temporary socket, then the master. The
master main loop is:

```python
while reached_ps < stop_ps:
    change = (sense, reached_ps, microvolts, slope)       # sense of the plant now
    new_reached, events, end = advance(link, reached_ps + step_ps, [change])
    for output, ps, value in sorted(events, key=lambda e: e[1]):
        plant.run_to(ps / PS)                             # plant up to the edge
        plant.gate[...] = bool(value)                     # edge at its exact time
    plant.run_to(new_reached / PS)
    reached_ps = new_reached                              # never the requested time
```

Three details of the contract appear in these lines:

* the new time is the one the emulator **reports**: the device finishes the
  instruction in progress, so it may be a few cycles beyond the grant;
* an input change is stamped with the time reached, never earlier (an earlier
  stamp is an error);
* the sense carries a **slope**, the rate of the current at the stamp, held to
  the end of the grant: an ADC sample or a comparator check inside the step sees
  the trend instead of a held value.

With `sample_stops = ["analog.A2"]` in the board file the device returns before
each conversion and the grant may end early; the loop above handles it as it
is, and the sense stamped at the time reached is the value of the sampling
instant. `--samples` prints the difference between what the device sampled and
the plant (the board file must also bind `epwm1.SOCA` as an output);
`--no-slope` sends the sense as a plain value.

Output of the run (a line per 5 ms: mean total current, mean output voltage):

```
   t_ms   mean_A   vout_V
  ...
  25.00     5.18     5.28
  30.00     7.20     8.58
  35.00     8.12     9.62
  40.00     7.81     9.46
  ...
  60.00     7.84     9.50
```

The PWM starts at 20.5 ms, the current settles on the 8 A setpoint (modulated by
10 % at 100 Hz) at 9.6 V: the same numbers as in the plugin tutorial. The run
takes about a second.

A load step and a short circuit are options of the master (`--load-change
MS:MOHM`, repeatable); `--step-us` sets the grant length:

```
examples/lockstep/run_master.sh --stop-ms 60 --load-change 40:600   # 4.8 V from 50 ms
examples/lockstep/run_master.sh --stop-ms 70 --load-change 60:10    # trip at 60.055 ms
```

The last line of the report is the time of the last gate edge: after the short
circuit it stays at the trip, since the comparator pulls the three gates low
with no software involved.

## 4. As an FMU

An FMI master runs the device as a co-simulation slave. The emulator is packaged
as an FMI 3 FMU whose variables come from the same `[lockstep]` section: the
current sense is a `Float64` input, each gate a `Boolean` output with an output
clock that ticks at each edge, at its exact time. [FMI co-simulation](../reference/fmi.md)
has the full mapping and what each master configuration gets.

Build the FMU and check it (FMPy: `pip install fmpy`):

```
tools/fmu_build_control_loop.sh                  # zig-out/fmu/c2k_fmu.fmu
fmpy validate zig-out/fmu/c2k_fmu.fmu
python tools/fmu_master.py zig-out/fmu/c2k_fmu.fmu --stop 21e-3
```

`fmpy validate` reports no problem. `fmu_master.py` prints the clock ticks of
the PWM edges (the PWM starts at 20.5 ms, hence the stop time): the first edges
are `gpio.GPIO4` at 20523.79 µs, `gpio.GPIO2` at 20530.47 µs and `gpio.GPIO0`
at 20537.13 µs, the last one the same instant as in the VCD of section 5.

The plant is `examples/control_loop/plant/BuckPlant.mo`, the same stage built
from Modelica Standard Library components (gate inputs, `sense` and `vout`
outputs). It is exported by OpenModelica, here with the container of the
project, to keep the tutorial free of commercial tools:

```
docker run --rm -v "$PWD":/repo:ro -v "$PWD/build:/work" -v c2k-omlib:/root/.openmodelica \
    -w /work openmodelica/openmodelica:v1.26.0-minimal \
    omc /repo/examples/control_loop/plant/build.mos        # build/BuckPlant.fmu
```

OpenModelica 1.26 exports FMI 2, with the CVODE solver (`build.mos` sets it).
FMPy drives both versions in one script, `tools/fmu_closed_loop.py`: per step the
device runs first; when it returns early at a PWM edge the plant runs to that
edge only, so it sees each edge at its exact time.

```
python tools/fmu_closed_loop.py zig-out/fmu/c2k_fmu.fmu build/BuckPlant.fmu \
    --step 10e-6 --stop 60e-3 --csv out.csv
```

The run takes 2.5 s. The plant of `BuckPlant.mo` has a 1 Ω load, so the
reference current is regulated into 1 Ω rather than 1.2 Ω. Over the last 20 ms
the mean sense is 8.01 A and the output voltage 8.01 V with a 10 µs step: the
setpoint, as with the in-process plant (`r_mohm = 1000`, `dcr_mohm = 10`) and the
Python master. Driven open loop with the same gate edges (duty 0.33, 120
degrees apart), the plant gives 7.48 V: the ideal buck gives 8 V and the
freewheel diode takes 0.76 V for two thirds of the period.

The freewheel diode is the piecewise linear `IdealDiode` (0.65 V knee, 20 mΩ),
and the states carry `nominal` values (10 A, `Vin`): the exponential
`Semiconductors.Diode` and the default `nominal = 1` each make the solver of the
FMU fail at the first gate edges of a stage above a few tens of volts. The plant
runs open loop without solver failure for `Vin` from 12 to 800 V and `L` from
22 to 600 µH; `python3 -m unittest examples/lockstep/test_plant_sweep.py` checks
it (FMPy and the FMUs of `build.mos` required).

The script is the one to read to plug another FMI master: the sequence is
`doStep` of the device with early return allowed, handle the event (read the
clock and the gates), step the plant to the returned time, copy `gate1..3` to
the plant and `sense` to the device. A master that ignores clocks still works
with the gate levels at the step end, at the cost of the edge times.

## 5. Check against the in-process plant

The plugin of the previous tutorial and the master of section 3 model the same
stage, so the device waveforms should agree up to the step latency. Run both
with a short circuit at 60 ms and summarise each device VCD
(`compare_vcd.py` prints the first PWM edge, the comparator trip and the duty of
phase 1 per 5 ms window):

```
examples/lockstep/run_master.sh --stop-ms 70 --load-change 60:10
python3 examples/lockstep/compare_vcd.py control_loop.vcd > lockstep.txt

zig build -Doptimize=ReleaseFast -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig \
    -Dplugin=plugins/examples/buck_plant.zig
sed 's/trace = "buck_plant.vcd"/trace = "buck_plant.vcd", overload_at_us = 60000, overload_mohm = 10/' \
    examples/control_loop/board_plant.toml > board_short.toml
examples/control_loop/run_plant.sh board_short.toml 70ms
python3 examples/lockstep/compare_vcd.py control_loop.vcd > plugin.txt
paste lockstep.txt plugin.txt
```

With a 2 µs step:

| | master (2 µs) | plugin |
|---|---|---|
| first rising edge of GPIO0 | 20.53713 ms | 20.53713 ms |
| comparator trip | 60.0554 ms | 60.0558 ms |
| duty of phase 1, 30 ms to 60 ms | 0.36, 0.403, 0.396, 0.411, 0.398, 0.411, 0.398 | 0.359, 0.401, 0.394, 0.409, 0.395, 0.409, 0.395 |

The start-up and the trip agree to a fraction of a control period; the duty
differs by 0.002 to 0.003, the sense lagging one step behind. The master's plant
is also not the plugin's: the two integrate the same equations differently (Euler
at 100 ns against the exact solution between edges). A step of one SYSCLK cycle
(`--step-us 0.005`, with a plant that stamps ahead, as the lockstep tests do)
reproduces a plugin exactly; it is not needed to regulate.

## 6. Pitfalls

* **Step too large.** The duty of phase 1 at 50 ms, and the trip, against the step
  (short circuit run of section 5):

  | step | trip | duty at 50 ms |
  |---|---|---|
  | 0.5 µs | 60.0558 ms | 0.395 |
  | 2 µs | 60.0554 ms | 0.395 |
  | 10 µs | 60.0562 ms | 0.395 |
  | 40 µs | 60.0504 ms | 0.450 |
  | 100 µs | 31.3 ms (false trip) | 0 |

  At 40 µs the master changes the sense only every other control period and the
  loop regulates a lagging current. At 100 µs the comparator trips at
  start-up (31.3 ms) and the PWM stays off: the sense the device sees is too
  far from the real current. The slope of the sense hides part of this; it does
  not replace a short step.
* **Edges inside a step.** The plant must apply each edge at its own time (the
  events carry it), not at the end of the step: a PWM edge applied late changes
  the duty the plant sees by up to a step per edge.
* **Wall-clock peripherals.** `--can` and the pacing options are refused;
  scripted CAN traffic (`[[can]]` in the board file) and CAN plugins run on
  the emulated time base and are allowed.
* **Debugger halts.** Under `--dap`, a breakpoint freezes the session and the
  master waits: do not give the master a timeout of its own while debugging.
* **Rollback.** The device cannot be rewound: a master that rejects steps and
  retries them is not supported.

## What next

* To connect another simulator, see [Connect another simulator](../how-to/co-simulation.md).
* The frames and the contract: [Lockstep session](../reference/lockstep.md);
  the FMI mapping: [FMI co-simulation](../reference/fmi.md).
