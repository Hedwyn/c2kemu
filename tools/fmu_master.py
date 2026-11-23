# SPDX-License-Identifier: LGPL-3.0-only
"""FMI 3 master for the emulator FMU, on FMPy's low-level API.

Closes the loop of `control_loop` with a first-order stand-in for the current
sense (the three PWM outputs averaged, low-passed), and logs the edges the
output clocks report. Shows the event mode, the output clocks and the early
return of the FMU.

    python tools/fmu_master.py zig-out/fmu/c2k_fmu.fmu [--step 10e-6] [--stop 2e-3]

@date: 23.11.2026
@author: Baptiste Pestourie
"""
import argparse
import tempfile

from fmpy import extract, read_model_description
from fmpy.fmi3 import FMU3Slave


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("fmu")
    parser.add_argument("--step", type=float, default=10e-6)
    parser.add_argument("--stop", type=float, default=2e-3)
    parser.add_argument("--no-event-mode", action="store_true")
    parser.add_argument("--no-early-return", action="store_true")
    args = parser.parse_args()

    description = read_model_description(args.fmu)
    refs = {v.name: v.valueReference for v in description.modelVariables}
    clocks = {v.name: v.valueReference for v in description.modelVariables if v.type == "Clock"}
    pwm = [n for n in refs if n.startswith("gpio.") and not n.endswith(".edge")]
    sense = refs["analog.A2"]
    event_mode = not args.no_event_mode
    early = event_mode and not args.no_early_return

    unzipped = extract(args.fmu, tempfile.mkdtemp())
    fmu = FMU3Slave(
        guid=description.instantiationToken,
        unzipDirectory=unzipped,
        modelIdentifier=description.coSimulation.modelIdentifier,
        instanceName="c2k",
    )
    fmu.instantiate(eventModeUsed=event_mode, earlyReturnAllowed=early)
    fmu.enterInitializationMode(startTime=0.0)
    fmu.setFloat64([sense], [1.7])
    fmu.exitInitializationMode()
    if event_mode:
        fmu.updateDiscreteStates()
        fmu.enterStepMode()

    time, edges, steps, voltage = 0.0, [], 0, 1.7
    while time < args.stop:
        h = min(args.step, args.stop - time)
        event, terminate, early_return, last = fmu.doStep(time, h)
        steps += 1
        time = last if early_return else time + h
        if event:
            fmu.enterEventMode()
            fmu.updateDiscreteStates()
            ticks = fmu.getClock(list(clocks.values()))
            for name, ticked in zip(clocks, ticks):
                if ticked:
                    edges.append((time, name[: -len(".edge")]))
            fmu.enterStepMode()
        levels = fmu.getBoolean([refs[n] for n in pwm])
        duty = sum(levels) / len(levels)
        voltage += (1.7 + 0.8 * duty - voltage) * 0.1
        fmu.setFloat64([sense], [voltage])
        if terminate:
            break
    fmu.terminate()
    fmu.freeInstance()
    print(f"{steps} steps, {len(edges)} clock ticks")
    for stamp, name in edges[:12]:
        print(f"  {stamp * 1e6:12.4f} us  {name}")


if __name__ == "__main__":
    main()
