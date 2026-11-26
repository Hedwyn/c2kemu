# SPDX-License-Identifier: LGPL-3.0-only
"""Closes the loop of `control_loop` between the emulator FMU (FMI 3) and a
buck plant FMU (FMI 2 or 3, exported from examples/control_loop/plant/BuckPlant.mo),
on FMPy's low-level API.

Per communication step the device runs first; when it returned early at a PWM
edge the plant runs up to that edge only, so the plant sees every edge at its
exact time. Then the gate levels and the plant's current sense are exchanged.

    python tools/fmu_closed_loop.py zig-out/fmu/c2k_fmu.fmu BuckPlant.fmu \
        [--step 10e-6] [--stop 40e-3] [--csv out.csv]

With `--sync` the plant is BuckPlantSync.fmu (high and low gates, per-phase currents) and
the device FMU is built with examples/control_loop/board_fmu_sync.toml; `--param NAME=VALUE`
sets a plant parameter (`L`, `R`, `C`, `Vin`, `Rdcr`...) before it starts.

@date: 23.11.2026
@author: Baptiste Pestourie
"""
import argparse
import tempfile

from fmpy import extract, read_model_description
from fmpy.fmi2 import FMU2Slave
from fmpy.fmi3 import FMU3Slave

GATES = {"gpio.GPIO0": "gate1", "gpio.GPIO2": "gate2", "gpio.GPIO4": "gate3"}
LOW_GATES = {"gpio.GPIO1": "gateLow1", "gpio.GPIO3": "gateLow2", "gpio.GPIO5": "gateLow3"}
CURRENTS = ("il1", "il2", "il3")


def load(path, name):
    description = read_model_description(path)
    unzipped = extract(path, tempfile.mkdtemp())
    refs = {v.name: v.valueReference for v in description.modelVariables}
    if description.fmiVersion.startswith("3"):
        fmu = FMU3Slave(guid=description.instantiationToken, unzipDirectory=unzipped,
                        modelIdentifier=description.coSimulation.modelIdentifier, instanceName=name)
    else:
        fmu = FMU2Slave(guid=description.guid, unzipDirectory=unzipped,
                        modelIdentifier=description.coSimulation.modelIdentifier, instanceName=name)
    return description, fmu, refs


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("device")
    parser.add_argument("plant")
    parser.add_argument("--step", type=float, default=10e-6)
    parser.add_argument("--stop", type=float, default=40e-3)
    parser.add_argument("--no-early-return", action="store_true")
    parser.add_argument("--csv")
    parser.add_argument("--sync", action="store_true", help="synchronous plant: drive the low gates too")
    parser.add_argument("--param", action="append", default=[], metavar="NAME=VALUE",
                        help="plant parameter, before it starts (repeatable)")
    parser.add_argument("--window", type=float, default=20e-3, help="averaging window at the end of the run")
    args = parser.parse_args()

    _, device, dref = load(args.device, "device")
    plant_description, plant, pref = load(args.plant, "plant")
    plant_is_fmi3 = plant_description.fmiVersion.startswith("3")

    device.instantiate(eventModeUsed=True, earlyReturnAllowed=not args.no_early_return)
    device.enterInitializationMode(startTime=0.0)
    device.setFloat64([dref["analog.A2"]], [1.70])
    device.exitInitializationMode()
    device.updateDiscreteStates()
    device.enterStepMode()
    if plant_is_fmi3:
        plant.instantiate()
        plant.enterInitializationMode(startTime=0.0)
        plant.exitInitializationMode()
    else:
        plant.instantiate()
        plant.setupExperiment(startTime=0.0)
        for assignment in args.param:
            name, _, value = assignment.partition("=")
            plant.setReal([pref[name]], [float(value)])
        plant.enterInitializationMode()
        plant.exitInitializationMode()

    gates = {**GATES, **LOW_GATES} if args.sync else GATES
    gate_in = [pref[g] for g in gates.values()]
    gate_out = [dref[g] for g in gates]
    current_refs = [pref[name] for name in CURRENTS] if args.sync else []
    sense = pref["sense"]
    set_bool = plant.setBoolean
    rows, steps, time, edges = [], 0, 0.0, 0
    while time < args.stop:
        h = min(args.step, args.stop - time)
        event, terminate, early, last = device.doStep(time, h)
        end = last if early else time + h
        if end > time:
            plant.doStep(time, end - time)
        edges += bool(event)
        if event:
            device.enterEventMode()
            device.updateDiscreteStates()
            device.enterStepMode()
        set_bool(gate_in, [bool(b) for b in device.getBoolean(gate_out)])
        volts = plant.getFloat64([sense])[0] if plant_is_fmi3 else plant.getReal([sense])[0]
        device.setFloat64([dref["analog.A2"]], [volts])
        time = end
        steps += 1
        if steps % 20 == 0:
            vout = pref["vout"]
            rows.append((time, volts, (plant.getFloat64([vout]) if plant_is_fmi3 else plant.getReal([vout]))[0],
                         *(plant.getReal(current_refs) if current_refs else ())))
        if terminate:
            break
    device.terminate()
    device.freeInstance()
    plant.terminate()
    plant.freeInstance()

    tail = [r for r in rows if r[0] > args.stop - args.window]
    mean_sense = sum(r[1] for r in tail) / len(tail)
    mean_vout = sum(r[2] for r in tail) / len(tail)
    print(f"{steps} steps, {edges} event steps; last {args.window * 1e3:g} ms: sense {mean_sense:.4f} V "
          f"({(mean_sense - 1.70) / 0.1:.2f} A), vout {mean_vout:.3f} V")
    if args.sync:
        means = [sum(r[3 + k] for r in tail) / len(tail) for k in range(3)]
        print("phase currents (mean of the samples): " + ", ".join(f"{m:.3f} A" for m in means))
    if args.csv:
        with open(args.csv, "w") as out:
            out.write("time,sense,vout" + (",il1,il2,il3" if args.sync else "") + "\n")
            for r in rows:
                out.write(",".join("%.9g" % x for x in r) + "\n")


if __name__ == "__main__":
    main()
