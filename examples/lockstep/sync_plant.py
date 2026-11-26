# SPDX-License-Identifier: LGPL-3.0-only
"""Three-phase synchronous buck written for the lockstep masters, no emulator code.

Each phase is a half bridge: a high-side and a low-side switch, each with a body
diode, driving an inductor into a shared capacitor and resistive load. With both
gates low (the dead time) the current flows through a diode: the low one when it
is positive (node at -Vf), the high one when it is negative (node at Vin + Vf),
and the phase is open at zero current. This is `examples/control_loop/plant/BuckPlantSync.mo`
in explicit Euler form (with a series resistance on each inductor, which damps the
differences between the phase currents: nothing else shares the current); the diode-only stage of `master.py` has no low-side switch,
so its current cannot reverse.

Also here: `dead_band`, the gate edges of a complementary pair, to drive the plant
without a device (tests, open-loop checks).

@date: 26.11.2026
@author: Baptiste Pestourie
"""


class SyncBuck:
    """State: phase currents (A, negative flows back to the input), output voltage."""

    def __init__(self, vin=24.0, inductance=220e-6, capacitance=470e-6, load=1.0,
                 ron=5e-3, dcr=100e-3, forward_drop=0.75, substep=100e-9):
        self.vin = vin
        self.inductance = inductance
        self.capacitance = capacitance
        self.load = load
        self.ron = ron
        self.dcr = dcr
        self.forward_drop = forward_drop
        self.substep = substep
        self.current = [0.0, 0.0, 0.0]
        self.vout = 0.0
        self.high = [False, False, False]
        self.low = [False, False, False]
        self.time = 0.0
        self.lowest_current = 0.0  # most negative phase current reached
        # Dead-time conduction, per phase: seconds with a diode conducting, and the
        # energy lost in it (joules).
        self.dead_time = [0.0, 0.0, 0.0]
        self.dead_energy = [0.0, 0.0, 0.0]

    def total(self):
        return sum(self.current)

    def _node(self, phase):
        """Switching node voltage seen by the inductor, or None for an open phase."""
        current = self.current[phase]
        if self.high[phase]:
            return self.vin - self.ron * current
        if self.low[phase]:
            return -self.ron * current
        if current > 0.0:
            return -self.forward_drop
        if current < 0.0:
            return self.vin + self.forward_drop
        return None

    def run_to(self, target):
        while self.time < target:
            dt = min(self.substep, target - self.time)
            for phase in range(3):
                node = self._node(phase)
                if node is None:
                    continue
                new = self.current[phase] + (node - self.dcr * self.current[phase] - self.vout) / self.inductance * dt
                diode = not self.high[phase] and not self.low[phase]
                if diode:
                    if new * self.current[phase] <= 0.0:
                        # The diode turns off at the zero crossing: only the part before it conducts.
                        dt_on = dt * abs(self.current[phase]) / max(abs(new - self.current[phase]), 1e-30)
                        self.dead_time[phase] += dt_on
                        self.dead_energy[phase] += self.forward_drop * abs(self.current[phase]) * dt_on / 2
                        new = 0.0
                    else:
                        self.dead_time[phase] += dt
                        self.dead_energy[phase] += self.forward_drop * abs(self.current[phase]) * dt
                self.current[phase] = new
                self.lowest_current = min(self.lowest_current, new)
            self.vout += (self.total() - self.vout / self.load) / self.capacitance * dt
            self.time += dt

    def slope_a_per_s(self):
        """Rate of the total current at this instant."""
        rate = 0.0
        for phase in range(3):
            node = self._node(phase)
            if node is not None:
                rate += (node - self.dcr * self.current[phase] - self.vout) / self.inductance
        return rate


def dead_band(duty, period, offset, dead, cycles):
    """Gate edges of one phase: (time, high_level, low_level), in time order.

    The pair is complementary with `dead` seconds with both low: the demanded
    high pulse is [offset, offset + duty * period) of each period; the high gate
    rises `dead` late, the low gate falls with the pulse and rises `dead` after
    the high gate fell, as a dead band of the ePWM module does."""
    edges = []
    for cycle in range(cycles):
        start = cycle * period + offset
        end = start + duty * period
        edges.append((start, False, False))            # low gate falls with the demand
        edges.append((start + dead, True, False))      # high gate rises after the dead time
        edges.append((end, False, False))              # high gate falls with the demand
        edges.append((end + dead, False, True))        # low gate rises after the dead time
    return edges


def run_open_loop(plant, duty, period=20e-6, dead=100e-9, cycles=250):
    """Drives the three phases with a fixed duty, 120 degrees apart, from the low
    gates closed. Calls `plant.run_to` at each edge; returns the plant."""
    plant.low = [True, True, True]
    timeline = []
    for phase in range(3):
        for at, high, low in dead_band(duty, period, phase * period / 3, dead, cycles):
            timeline.append((at, phase, high, low))
    for at, phase, high, low in sorted(timeline):
        plant.run_to(at)
        plant.high[phase] = high
        plant.low[phase] = low
    plant.run_to(cycles * period)
    return plant
