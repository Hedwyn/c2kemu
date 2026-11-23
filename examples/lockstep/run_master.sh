#!/bin/sh
# SPDX-License-Identifier: LGPL-3.0-only
#
# Runs control_loop against the Python master, which models the buck stage:
# starts the emulator on a Unix socket, then the master, which prints the mean
# current and the output voltage per window.
#
# Usage, from the repository root:
#   examples/lockstep/run_master.sh [MASTER_OPTIONS...]
#   examples/lockstep/run_master.sh --stop-ms 60 --load-change 40:600
#
# The emulator must be built with the EEPROM:
#   zig build -Doptimize=ReleaseFast -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig
#
# @date: 23.11.2026
# @author: Baptiste Pestourie
set -eu

socket="${TMPDIR:-/tmp}/c2k_lockstep_$$.sock"
trap 'kill "$emulator" 2>/dev/null || true; rm -f "$socket"' EXIT

zig-out/bin/c2kemu examples/control_loop/f28004x/control_loop.out \
    --board examples/control_loop/board_fmu.toml --lockstep "unix:$socket" \
    --max_time 1s --vcd control_loop.vcd --vcd_mark controlIsr \
    --vcd_signals 'gpio.GPIO0,gpio.GPIO2,gpio.GPIO4,cmpss1.CTRIPH,marker.controlIsr' &
emulator=$!

python3 examples/lockstep/master.py "$socket" "$@"
wait "$emulator" || true
