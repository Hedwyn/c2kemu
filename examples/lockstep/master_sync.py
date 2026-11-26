#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-3.0-only
"""Lockstep master for `control_loop` on a synchronous stage (`sync_plant.py`).

Same protocol and loop as `master.py`, with the board file
`examples/control_loop/board_fmu_sync.toml`: the six gates after the dead band
reach the plant at their exact time, the device returns before each conversion
of the sense (`sample_stops`), and the report adds what a diode-only stage
cannot show: the current of each phase, the lowest current (negative when a
phase pushes charge back to the input) and the dead-time conduction.

    python3 examples/lockstep/master_sync.py /tmp/c2k.sock --stop-ms 60 --l-uh 22 --r-mohm 1000

@date: 26.11.2026
@author: Baptiste Pestourie
"""
import argparse
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import master  # noqa: E402
from master import BINDINGS, BYE, HELLO, PS, Link  # noqa: E402
from sync_plant import SyncBuck  # noqa: E402


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("socket", help="Unix socket of the emulator (--lockstep unix:<path>)")
    parser.add_argument("--stop-ms", type=float, default=60.0, help="emulated time to run")
    parser.add_argument("--step-us", type=float, default=2.0, help="grant length")
    parser.add_argument("--substep-ns", type=float, default=100.0, help="integration step of the plant")
    parser.add_argument("--vin", type=float, default=24.0)
    parser.add_argument("--l-uh", type=float, default=220.0)
    parser.add_argument("--c-uf", type=float, default=470.0)
    parser.add_argument("--ron-mohm", type=float, default=5.0, help="on resistance of each switch")
    parser.add_argument("--dcr-mohm", type=float, default=100.0, help="series resistance of each inductor")
    parser.add_argument("--vf-mv", type=float, default=750.0, help="forward drop of the body diodes")
    parser.add_argument("--r-mohm", type=float, default=1000.0, help="load")
    parser.add_argument("--sense-offset", type=float, default=1.70, help="sense volts at zero current")
    parser.add_argument("--sense-gain", type=float, default=0.1, help="sense volts per amp")
    parser.add_argument("--window-ms", type=float, default=5.0, help="length of a line of the report")
    parser.add_argument("--connect-wait", type=float, default=30.0, help="seconds to wait for the socket")
    args = parser.parse_args()

    link = Link(master.connect(args.socket, args.connect_wait))
    link.send(HELLO, struct.pack("<H", 2))
    frame_type, payload = link.receive()
    if frame_type != BINDINGS:
        sys.exit(f"expected the bindings, got frame {frame_type}")
    inputs, outputs = master.read_bindings(payload)
    sense = inputs.index("analog.A2")
    high = {outputs.index(f"gpio.GPIO{pin}"): phase for phase, pin in enumerate((0, 2, 4))}
    low = {outputs.index(f"gpio.GPIO{pin}"): phase for phase, pin in enumerate((1, 3, 5))}
    plant = SyncBuck(vin=args.vin, inductance=args.l_uh * 1e-6, capacitance=args.c_uf * 1e-6,
                     load=args.r_mohm * 1e-3, ron=args.ron_mohm * 1e-3, dcr=args.dcr_mohm * 1e-3, forward_drop=args.vf_mv * 1e-3,
                     substep=args.substep_ns * 1e-9)
    # Both gates of a phase are low until the device drives them: the dead time.
    step_ps = round(args.step_us * 1e6)
    stop_ps = round(args.stop_ms * 1e9)
    window_ps = round(args.window_ms * 1e9)
    reached_ps = 0
    sums = [0.0] * 5  # vout, three phase currents, samples
    window_start = {"dead": [0.0] * 3, "energy": [0.0] * 3, "time": 0.0}
    print("   t_ms  vout_V     i1_A     i2_A     i3_A   lowest_A  dead_%   dead_mW")

    while reached_ps < stop_ps:
        volts = args.sense_offset + args.sense_gain * plant.total()
        slope = args.sense_gain * plant.slope_a_per_s() * 1e6
        change = (sense, reached_ps, round(volts * 1e6), round(slope))
        new_reached, events, end_reason, _frames = master.advance(link, reached_ps + step_ps, [change])
        for output, ps, value in sorted(events, key=lambda event: event[1]):
            if output in high or output in low:
                plant.run_to(ps / PS)
                if output in high:
                    plant.high[high[output]] = bool(value)
                else:
                    plant.low[low[output]] = bool(value)
        plant.run_to(new_reached / PS)
        previous, reached_ps = reached_ps, new_reached
        sums[0] += plant.vout
        for phase in range(3):
            sums[1 + phase] += plant.current[phase]
        sums[4] += 1
        if reached_ps // window_ps != previous // window_ps or end_reason is not None:
            span = plant.time - window_start["time"]
            dead = sum(plant.dead_time[p] - window_start["dead"][p] for p in range(3)) / (3 * span)
            power = sum(plant.dead_energy[p] - window_start["energy"][p] for p in range(3)) / span
            print(f"{reached_ps / 1e9:7.2f} {sums[0] / sums[4]:7.3f} {sums[1] / sums[4]:8.3f} "
                  f"{sums[2] / sums[4]:8.3f} {sums[3] / sums[4]:8.3f} {plant.lowest_current:9.3f} "
                  f"{dead * 100:7.2f} {power * 1e3:9.1f}")
            sums = [0.0] * 5
            plant.lowest_current = 0.0
            window_start = {"dead": list(plant.dead_time),
                            "energy": list(plant.dead_energy), "time": plant.time}
        if end_reason is not None:
            print(f"the emulator ended the run, stop reason {end_reason}")
            break
    link.send(BYE)


if __name__ == "__main__":
    main()
