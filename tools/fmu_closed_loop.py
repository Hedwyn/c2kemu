# SPDX-License-Identifier: LGPL-3.0-only
"""Closes the loop of `control_loop` between the emulator FMU (FMI 3) and a
buck plant FMU (FMI 2 or 3, exported from examples/control_loop/plant/BuckPlant.mo),
on FMPy's low-level API.

Per communication step the device runs first; when it returned early at a PWM
edge the plant runs up to that edge only, so the plant sees every edge at its
exact time. Then the gate levels and the plant's current sense are exchanged.

    python tools/fmu_closed_loop.py zig-out/fmu/c2k_fmu.fmu BuckPlant.fmu \
        [--step 10e-6] [--stop 40e-3] [--csv out.csv]

@date: 23.11.2026
@author: Baptiste Pestourie
"""
import argparse
import tempfile

from fmpy import extract, read_model_description
from fmpy.fmi2 import FMU2Slave
from fmpy.fmi3 import FMU3Slave

GATES = {"gpio.GPIO0": "gate1", "gpio.GPIO2": "gate2", "gpio.GPIO4": "gate3"}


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
        plant.enterInitializationMode()
        plant.exitInitializationMode()

    gate_in = [pref[g] for g in GATES.values()]
    gate_out = [dref[g] for g in GATES]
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
            rows.append((time, volts, (plant.getFloat64([vout]) if plant_is_fmi3 else plant.getReal([vout]))[0]))
        if terminate:
            break
    device.terminate()
    device.freeInstance()
    plant.terminate()
    plant.freeInstance()

    tail = [r for r in rows if r[0] > args.stop - 20e-3]
    mean_sense = sum(r[1] for r in tail) / len(tail)
    mean_vout = sum(r[2] for r in tail) / len(tail)
    print(f"{steps} steps, {edges} event steps; last 20 ms: sense {mean_sense:.4f} V "
          f"({(mean_sense - 1.70) / 0.1:.2f} A), vout {mean_vout:.3f} V")
    if args.csv:
        with open(args.csv, "w") as out:
            out.write("time,sense,vout\n")
            for r in rows:
                out.write("%.9f,%.6f,%.6f\n" % r)


if __name__ == "__main__":
    main()
