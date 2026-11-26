#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-3.0-only
"""Writes an EEPROM image holding the settings of `control_loop`, for the
`file` parameter of the `eeprom_24xx` participant (a 24LC256: 32 KiB).

    python3 examples/control_loop/settings_image.py settings.bin --setpoint 1.0

The layout is that of `Settings` in main.c: magic, kp (1e-4 duty per A), ki (1e-4
duty per A and period), setpoint (0.1 A), boot count and the sum of these words,
two bytes each, little endian. The firmware writes the settings back at every
boot, so the file changes with each run.

@date: 26.11.2026
@author: Baptiste Pestourie
"""
import argparse
import struct

MAGIC = 0xC0DE
PART_BYTES = 32768


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("output")
    parser.add_argument("--setpoint", type=float, default=8.0, help="current setpoint in A")
    parser.add_argument("--kp-e4", type=int, default=200)
    parser.add_argument("--ki-e4", type=int, default=5)
    args = parser.parse_args()
    words = [MAGIC, args.kp_e4, args.ki_e4, round(args.setpoint * 10), 0]
    words.append(sum(words) & 0xFFFF)
    image = struct.pack("<6H", *words).ljust(PART_BYTES, b"\xff")
    with open(args.output, "wb") as out:
        out.write(image)


if __name__ == "__main__":
    main()
