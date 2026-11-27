# Run a synchronous bridge plant

`control_loop` drives each phase with a complementary pair: the high gate on
`GPIO0`, `GPIO2`, `GPIO4` and the low gate on `GPIO1`, `GPIO3`, `GPIO5`, with a
dead band of 100 ns. A plant with a diode as low-side device (the stage of
`master.py` and `BuckPlant.mo`) cannot reverse the current of a phase and loses
no dead-time drop in forced conduction. The synchronous plant does both, so that
light-load behaviour can be studied: current reversal, dead-time conduction, the
output voltage `Vin * D` of a stage that stays in continuous conduction.

| File | Content |
|---|---|
| `examples/lockstep/sync_plant.py` | the stage in Python: switches with `Ron`, body diodes, inductor resistance |
| `examples/lockstep/master_sync.py` | lockstep master using it; prints the output voltage, the phase currents, the lowest current and the dead-time conduction |
| `examples/control_loop/plant/BuckPlantSync.mo` | the same stage for OpenModelica: inputs `gate1..3` (high), `gateLow1..3`, outputs `sense`, `vout`, `il1..3` |
| `examples/control_loop/board_fmu_sync.toml` | board file binding the six gates, `epwm1.SOCA`, and `sample_stops = ["analog.A2"]` |
| `examples/control_loop/settings_image.py` | EEPROM image with another current setpoint |
| `examples/lockstep/test_sync_plant.py` | open-loop checks of both plants |
| `examples/lockstep/test_plant_sweep.py` | open-loop sweep of the input voltage and inductance of both FMUs |

## Light load

The current of a phase reverses when its ripple, `Vo (1 - D) T / L`, exceeds
twice its mean. With the regulated total current `I` shared by three phases into
a load `R`, that is `L < 1.5 R (1 - D) T` whatever `I`: the load must be light
(a large `R`), not the current small. The example uses 10 Ω, 100 µH and a
setpoint of 0.5 A, which gives about 5 V (duty 0.2) and 0.8 A of ripple in each phase, against a mean of 0.17 A.

The setpoint is a setting kept in the EEPROM. Write an image holding 0.5 A and
give it to the EEPROM participant (a copy of `board_fmu_sync.toml` with `file`
in its `params`; the firmware writes the settings back at each boot, so the
file changes):

```
python3 examples/control_loop/settings_image.py settings.bin --setpoint 0.5
sed 's#params = { part = "24LC256" }#params = { part = "24LC256", file = "settings.bin" }#' \
    examples/control_loop/board_fmu_sync.toml > board_light.toml
BOARD=board_light.toml MASTER=master_sync.py examples/lockstep/run_master.sh \
    --stop-ms 150 --l-uh 100 --r-mohm 10000 --window-ms 10
```

The emulator is built as for the other lockstep examples (with the EEPROM
plugin). Over the last windows:

```
   t_ms  vout_V     i1_A     i2_A     i3_A   lowest_A  dead_%   dead_mW
 140.00   5.264    0.176    0.177    0.174   -0.254     1.00       9.3
 150.00   5.277    0.177    0.177    0.174   -0.253     1.00       9.3
```

The loop regulates the setpoint (0.5 A modulated by 10 % at 100 Hz) at the
mean: 0.53 A into 10 Ω. Each phase carries 0.18 A with a ripple that takes it
down to -0.25 A (`lowest_A`), and a diode conducts for 1 % of the period, both
dead times (2 x 100 ns out of 20 µs): 9 mW lost in the three phases. The output
settles in about 100 ms: the 10 Ω load and 470 µF are a 4.7 ms time constant,
slowed by the integral gain of the firmware.

Two limits of this firmware show in the plant, not in the emulator. The
current of the three phases is shared by nothing but their resistance (100 mΩ
here): a duty that differs by one count between phases gives amperes of
difference at low resistance, hence the value. And the loop, tuned for a
1.2 Ω load, is unstable when the stage reverses with a lighter inductance or a
smaller capacitor (for instance 22 to 47 µH at 1 to 3 Ω, or 100 µF at 10 Ω): the output
oscillates at the resonance of the stage and the overcurrent comparator trips.
Use the example values, or tune the gains with `settings_image.py --kp-e4 --ki-e4`.

## Check the output at light load

```
python3 -m unittest examples/lockstep/test_sync_plant.py
```

drives the three phases open loop with 20 % duty and the 100 ns dead band, at
light load (10 Ω, 22 µH): the output voltage of the synchronous stage is 4.8 V,
`Vin * D`, within the dead-time loss (`2 * td / T * (Vin + Vf)`, 0.25 V at most);
the diode stage of `master.py`, driven by the same high gates, goes
discontinuous and gives 12 V. The phase currents reverse and the dead-time
conduction is 1 % of the period in each phase. When FMPy is installed and
`build/BuckPlantSync.fmu` exists, the same drive is applied to the Modelica model
and must give the same output.

## With an FMU

OpenModelica exports both plants with the command of the
[co-simulation tutorial](../tutorials/co-simulation.md#4-as-an-fmu)
(`build.mos` builds `BuckPlant.fmu` and `BuckPlantSync.fmu`). The device FMU is
built with the synchronous board, then both are run by `tools/fmu_closed_loop.py`:

```
tools/fmu_build_control_loop.sh board_light.toml
python tools/fmu_closed_loop.py zig-out/fmu/c2k_fmu.fmu build/BuckPlantSync.fmu --sync \
    --param L=100e-6 --param R=10 --step 10e-6 --stop 150e-3
```

With the settings of the example it prints a mean current of 0.51 A and 5.05 V
over the last 20 ms, against 0.53 A and 5.3 V from the Python master: the
output is still settling and the FMU run exchanges the sense at the ends of
10 µs steps, without `sample_stops`.

## Parameters

`BuckPlantSync.mo`: `Vin`, `L`, `C`, `R` (load), `Ron` (each switch), `Rdcr`
(each inductor), `senseOffset`, `senseGain`, `Vout0` (initial output voltage,
0 by default), `Vbat` and `Rbat` (a source behind a series resistance on the
output, for a battery or bus; the default `Rbat` of 1e9 Ω is an open circuit,
use a small positive value such as 1e-3 Ω for a stiff source; `BuckPlant.mo` has
the same three); the diodes are fixed (saturation
current 1e-8 A, `Vt` 0.04 V, 0.76 V at 1 A). `master_sync.py` has the matching
options (`--vin --l-uh --c-uf --r-mohm --ron-mohm --dcr-mohm --vf-mv`).

## Start-up inrush

The output capacitor starts at `Vout0`, 0 V by default. A stage that regulates
an output held by other equipment must start from that voltage (`--param
Vout0=...`, or `Vbat` and `Rbat` for a source that keeps holding it): the first
pulses into an empty 470 µF output from 800 V rise 20 A in 7 µs and reach 80 A
per phase, and the outcome of the following seconds depends on rounding-level
differences between runs. A precharge applied by the master does not hold, since
the load discharges the capacitor before the firmware starts.

## Supported range

Both Modelica plants (`BuckPlant.mo`, `BuckPlantSync.mo`) run an open-loop PWM
without solver failure for an input voltage from 12 to 800 V and an inductance
from 22 to 600 µH, at any load tried (up to 10 A in each phase). The solver of the
FMU scales its absolute tolerance by the `nominal` attribute of the states: the
models set 10 A for the inductor currents and `Vin` for the output capacitor.
Without it a phase that starts at zero current makes `fmi2DoStep` fail (status
fatal) at the first gate edges of a stage above a few tens of volts.

```
python3 -m unittest examples/lockstep/test_plant_sweep.py
```

sweeps this range with FMPy and `build/BuckPlant.fmu`, `build/BuckPlantSync.fmu`
(about 20 s), preceded by a few 40 ns pulses like the pin muxing of a device
starting. The output is `Vin * D` within the losses of the stage: the dead-time
drop and the resistive drops for the synchronous plant, the late high gate (the
duty is shorter by the dead time) and the diode drop for the diode plant. The
diode plant goes discontinuous when the ripple exceeds twice the phase current
(`Vin / L` above 4 A/µs at 10 A) and gives more than `Vin * D`: only the absence
of failure is checked there.
