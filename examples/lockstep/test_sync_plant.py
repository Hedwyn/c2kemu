# SPDX-License-Identifier: LGPL-3.0-only
"""Open-loop checks of the synchronous buck plant, no emulator involved.

At light load (the phase current ripple larger than twice the mean current) the
synchronous stage conducts negatively and its output is `Vin * D` within the
dead-time loss; the diode-only stage of `master.py` goes discontinuous and
delivers far more. The same open-loop drive is applied to `BuckPlantSync.fmu`
when FMPy and the FMU (build/BuckPlantSync.fmu, see docs/how-to/synchronous-plant.md)
are available.

    python3 -m unittest examples/lockstep/test_sync_plant.py

@date: 26.11.2026
@author: Baptiste Pestourie
"""
import argparse
import os
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import master  # noqa: E402
import sync_plant  # noqa: E402

VIN, DUTY, PERIOD, DEAD = 24.0, 0.2, 20e-6, 100e-9
LIGHT = dict(load=10.0, inductance=22e-6)  # 0.48 A in 3 phases, 3.5 A of ripple in each
CYCLES = 1500                               # 30 ms, six time constants of the load
FORWARD_DROP = 0.75
# Two dead times per period, each at most Vin + Vf for 100 ns, plus the drops of Ron.
LOSS_BOUND = 2 * DEAD / PERIOD * (VIN + FORWARD_DROP) + 0.05


def open_loop_diode_plant():
    """The diode-only stage of master.py driven by the high gate of the same pairs."""
    args = argparse.Namespace(vin=VIN, l_uh=22.0, c_uf=470.0, dcr_mohm=10.0, r_mohm=10000.0,
                              substep_ns=100.0, load_change=[])
    plant = master.Buck(args)
    timeline = []
    for phase in range(3):
        for at, high, _ in sync_plant.dead_band(DUTY, PERIOD, phase * PERIOD / 3, DEAD, CYCLES):
            timeline.append((at, phase, high))
    for at, phase, high in sorted(timeline):
        plant.run_to(at)
        plant.gate[phase] = high
    plant.run_to(CYCLES * PERIOD)
    return plant


class SyncPlant(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.plant = sync_plant.run_open_loop(
            sync_plant.SyncBuck(vin=VIN, forward_drop=FORWARD_DROP, **LIGHT), DUTY, PERIOD, DEAD, CYCLES)

    def test_output_is_duty_times_input(self):
        self.assertLess(abs(self.plant.vout - VIN * DUTY), LOSS_BOUND)

    def test_current_reverses(self):
        self.assertLess(self.plant.lowest_current, -0.5)

    def test_dead_time_conduction(self):
        for seconds in self.plant.dead_time:
            fraction = seconds / self.plant.time
            self.assertAlmostEqual(fraction, 2 * DEAD / PERIOD, delta=0.2 * 2 * DEAD / PERIOD)

    def test_diode_stage_does_not_reproduce_it(self):
        self.assertGreater(open_loop_diode_plant().vout - VIN * DUTY, 10 * LOSS_BOUND)


try:
    from fmpy import extract, read_model_description
    from fmpy.fmi2 import FMU2Slave
except ImportError:
    FMU2Slave = None
FMU = os.path.join(HERE, "..", "..", "build", "BuckPlantSync.fmu")


@unittest.skipUnless(FMU2Slave and os.path.exists(FMU), "FMPy or build/BuckPlantSync.fmu missing")
class SyncFmu(unittest.TestCase):
    def test_matches_python_plant(self):
        description = read_model_description(FMU)
        refs = {v.name: v.valueReference for v in description.modelVariables}
        fmu = FMU2Slave(guid=description.guid, unzipDirectory=extract(FMU, tempfile.mkdtemp()),
                        modelIdentifier=description.coSimulation.modelIdentifier, instanceName="plant")
        fmu.instantiate()
        fmu.setupExperiment(startTime=0.0)
        fmu.setReal([refs["L"], refs["R"]], [LIGHT["inductance"], LIGHT["load"]])
        fmu.enterInitializationMode()
        fmu.exitInitializationMode()
        gates = {("high", p): refs[f"gate{p + 1}"] for p in range(3)}
        gates.update({("low", p): refs[f"gateLow{p + 1}"] for p in range(3)})
        timeline = []
        for phase in range(3):
            for at, high, low in sync_plant.dead_band(DUTY, PERIOD, phase * PERIOD / 3, DEAD, CYCLES):
                timeline.append((at, phase, high, low))
        for phase in range(3):
            fmu.setBoolean([gates["low", phase]], [True])
        now, lowest = 0.0, 0.0
        for at, phase, high, low in sorted(timeline):
            if at > now:
                fmu.doStep(now, at - now)
                now = at
            fmu.setBoolean([gates["high", phase], gates["low", phase]], [high, low])
            lowest = min(lowest, *fmu.getReal([refs["il1"], refs["il2"], refs["il3"]]))
        fmu.doStep(now, CYCLES * PERIOD - now)
        vout = fmu.getReal([refs["vout"]])[0]
        fmu.terminate()
        fmu.freeInstance()
        self.assertLess(abs(vout - VIN * DUTY), LOSS_BOUND)
        self.assertLess(lowest, -0.5)


if __name__ == "__main__":
    unittest.main()
