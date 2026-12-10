# FMI co-simulation

A [lockstep session](lockstep.md) packaged as an **FMI 3.0 co-simulation FMU**
lets any FMI master run the emulated device inside a larger simulation, next to
a plant model made in another tool. FMI 3 only: its clocks and event mode carry
the PWM edges at their exact time inside a communication step, which FMI 2
cannot.

## Building the FMU

`zig build fmu` builds the shared library of the target, the emulator, and
packs them with the firmware and the board file:

```
zig build fmu -Doptimize=ReleaseFast \
    -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig \
    -Dfmu_firmware=examples/control_loop/f28004x/control_loop.out \
    -Dfmu_board=examples/control_loop/board_fmu.toml
```

The archive is `zig-out/fmu/c2k_fmu.fmu` (`-Dfmu_name` changes the model
identifier and file name). The emulator inside the archive is the one of the
build: `-Dplugin` (the plugins a `[[participant]]` model of the board file
needs) and `-Doptimize` apply to it. `-Dfmu_emulator_args` adds emulator
arguments, one per occurrence, after the board file:

```
zig build fmu -Dfmu_firmware=app.out -Dfmu_board=board.toml \
    -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig \
    -Dfmu_emulator_args=--boot -Dfmu_emulator_args=app
```

The packer starts that emulator once to read the
[`[lockstep]`](board-file.md#lockstep) bindings, so the target must be the
machine building. The archive holds `binaries/<platform>/` with the library
and the `c2kemu` executable, `resources/` with the firmware, the board file and
`c2k_fmu.args`, the emulator command line (one argument per line,
`{resources}` stands for the resource directory; the packer's `--emulator-arg`
adds arguments, as `-Dfmu_emulator_args` does). When the emulator exits before it
listens (unknown participant model because its plugin is not in `-Dplugin`,
rejected option, board error), the packer prints its command line, exit status
and the last lines of its output, and fails.

Each instance starts its own emulator process, which listens on a Unix socket
in `/tmp`, so instances share nothing. The emulator is looked up next to the
library; `C2K_FMU_EMULATOR` overrides it. Linux only: the library starts the
emulator with POSIX calls.

## Variables

Variables come from the `[lockstep]` section, in the order of its lists:

| Binding | FMI variable | Notes |
|---|---|---|
| input `gpio.GPIO<n>` | `Boolean`, input | pin level, low at start |
| input `analog.<pin>` | `Float64`, input, volts at the pin; in the unit of the quantity (V or A) when the pin has an [`[analog_scale]`](board-file.md#analog_scale) | mid-scale (1.65 V at the pin) at start; held until the next change (no slope); traced as `analog.<pin>` ([Traced signals](signals.md)) |
| output, logic signal (`gpio.GPIO0`, `epwm1.A`) | `Boolean`, output | level at the end of the step |
| output, logic signal | `Clock`, output, `<name>.edge` | ticks at each edge |
| output, real signal (`dac.DACA`) | `Float64`, output, volts | last value of the step |

Only one-bit logic signals are supported as outputs. There are no input clocks:
an input set by the master takes effect at the first grant that runs the device.

## Time and clocks

`fmi3DoStep(t, h)` grants the device time up to `t + h`. FMI times are seconds
(`Float64`); the FMU converts them to picoseconds at one place, rounding to the
nearest picosecond, so the end of a step and the start of the next one are the
same instant. Clock intervals use the resolution of 10<sup>-12</sup> s declared
in the model description.

The device cannot be rewound, so a grant runs to the end of the step, or to
the instant the device asks for the master (a board with `sample_stops`, see
[Analog input latency](lockstep.md#analog-input-latency)); what the FMU hands
out of it depends on the master:

| Master | Result |
|---|---|
| event mode and early return allowed | `doStep` returns at the first edge (`lastSuccessfulTime` = its exact time, `eventHandlingNeeded`); the output clock ticks; the next step continues from the edge without running the device again until the grant is used up |
| event mode, no early return | edges of the step tick their clock at the step end, the time of an edge is lost |
| no event mode | no clocks; `Boolean` outputs hold the level at the step end |

With `sample_stops`, a master that allows early return gets `doStep` back at the
instant the conversion begins (`lastSuccessfulTime` = that instant, no event),
sets the input and steps on from there; one that does not allow it gets the rest
of the step run with the input held.

An input changed while the FMU hands out earlier edges reaches the device only
once it runs again, stamped no earlier than the time the device has reached. A
loop closed through the master therefore has the latency of one step (see
[Causality](lockstep.md#session-contract)). The device may also overshoot the
end of a step by the instruction in progress; the FMU reports `t + h` to the
master, never the overshoot.

Step size: it is the modelling error of the co-simulation. The CPU time is
mostly the socket round trip of each grant, so choose the largest step the
plant accuracy allows: for `control_loop` against a buck stage, steps from
0.5 µs to 40 µs give the same mean sense current over two periods of the
100 Hz reference within 1 % (7.97 A at 40 µs, 8.02 A at 0.5 µs), with ten times
fewer grants at 40 µs (the PWM edges end steps early anyway).

Not supported (answered with `fmi3Error`): model exchange, scheduled execution,
FMU state (`canGetAndSetFMUState = false`), step rejection, derivatives, reset.

## Checking the FMU

The Modelica Association FMU Checker (2.0.4) reads FMI 1.0 and 2.0 only and
rejects FMI 3 models. For FMI 3 the checks are:

```
fmpy validate zig-out/fmu/c2k_fmu.fmu     # model description schema and layout
python tools/fmu_master.py zig-out/fmu/c2k_fmu.fmu
```

`tools/fmu_master.py` runs the FMU on FMPy's FMI 3 API in the three master
configurations above and prints the clock ticks.

## Closing the loop with a plant FMU

`examples/control_loop/plant/BuckPlant.mo` is a three-phase interleaved buck
stage (Modelica Standard Library electrical components) with the three
high-side gates as inputs and the current sense as output. OpenModelica 1.26
exports FMI 1.0 and 2.0 only; the plant is built as an FMI 2 co-simulation FMU
with the CVODE solver (`build.mos` sets it; the default fixed-step Euler is
unstable on the switching circuit). The `c2k-omlib` volume keeps the downloaded
Modelica library between runs:

```
docker run --rm -v "$PWD":/repo:ro -v "$PWD/build:/work" -v c2k-omlib:/root/.openmodelica \
    -w /work openmodelica/openmodelica:v1.26.0-minimal \
    omc /repo/examples/control_loop/plant/build.mos        # build/BuckPlant.fmu
python tools/fmu_closed_loop.py zig-out/fmu/c2k_fmu.fmu build/BuckPlant.fmu --stop 60e-3
```

`tools/fmu_closed_loop.py` is a master for both FMUs (FMPy handles FMI 2 and 3
in one script): when the device returns early at a PWM edge, the plant runs up
to that edge only, so it sees every edge at its exact time.

## Master support

| Tool | Result |
|---|---|
| FMPy 0.3.32 | FMI 3 co-simulation with event mode and early return: yes. Clocks: its `simulate()` loop does not read or set them, only the API does (`getClock`, `getIntervalDecimal`); use a script like `tools/fmu_master.py`, or the `Boolean` levels at step ends |
| OpenModelica 1.26.0 export | FMI 1.0 and 2.0 only (`Unknown FMU version 3.0`); FMI 3 import not tried |
| Modelica Reference FMUs 0.0.42 | `Clocks.fmu` is scheduled execution only; no clock-producing co-simulation FMU to compare with |
| PLECS | not tried |
