#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-3.0-only
"""Summarises the device waveforms of a run: first PWM edge, duty of phase 1 per
window, comparator trip. Run it on the VCD of two runs (lockstep master and
plant plugin) to compare them.

    python3 examples/lockstep/compare_vcd.py control_loop.vcd [--window-ms 5]

@date: 23.11.2026
@author: Baptiste Pestourie
"""
import argparse


def read_edges(path):
    """Returns {signal name: [(ps, level), ...]} of a 1-bit VCD."""
    names, edges, now = {}, {}, 0
    with open(path) as vcd:
        for line in vcd:
            line = line.strip()
            if line.startswith("$var"):
                fields = line.split()
                names[fields[3]] = fields[4]
                edges[fields[4]] = []
            elif line.startswith("#"):
                now = int(line[1:])
            elif line and line[0] in "01" and line[1:] in names:
                edges[names[line[1:]]].append((now, int(line[0])))
    return edges


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("vcd")
    parser.add_argument("--window-ms", type=float, default=5.0)
    args = parser.parse_args()
    edges = read_edges(args.vcd)
    gate = edges["GPIO0"]
    end_ps = max(ps for signal in edges.values() for ps, _ in signal)
    window_ps = round(args.window_ms * 1e9)

    rising = [ps for ps, level in gate if level]
    print(f"first rising edge of GPIO0: {rising[0] / 1e9:.5f} ms" if rising else "GPIO0 never rises")
    trips = [ps for ps, level in edges.get("CTRIPH", []) if level and ps > 25e9]
    print(f"comparator trip after 25 ms: {trips[0] / 1e9:.4f} ms" if trips else "no comparator trip after 25 ms")

    print("   t_ms   duty1")
    for window_end in range(window_ps, end_ps + window_ps, window_ps):
        high_ps = 0
        window_start = window_end - window_ps
        level, last = 0, window_start
        for ps, value in gate:
            if ps <= window_start:
                level = value
        for ps, value in gate:
            if window_start < ps <= window_end:
                if level:
                    high_ps += ps - last
                level, last = value, ps
        if level:
            high_ps += window_end - last
        print(f"{window_end / 1e9:7.2f} {high_ps / window_ps:7.3f}")


if __name__ == "__main__":
    main()
