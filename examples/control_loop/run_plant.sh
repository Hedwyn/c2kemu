#!/bin/sh
# SPDX-License-Identifier: LGPL-3.0-only
#
# Runs control_loop against the buck plant plugin and leaves two waveform
# files in the working directory: control_loop.vcd (the device) and
# buck_plant.vcd (the plant, named by the `trace` parameter of the board file).
#
# Usage, from the repository root:
#   examples/control_loop/run_plant.sh [BOARD [MAX_TIME]]
#
# The emulator must be built with the EEPROM and the plant:
#   zig build -Doptimize=ReleaseFast -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig \
#       -Dplugin=plugins/examples/buck_plant.zig
#
# @date: 23.11.2026
# @author: Baptiste Pestourie
set -eu

board="${1:-examples/control_loop/board_plant.toml}"
max_time="${2:-60ms}"

exec zig-out/bin/c2kemu examples/control_loop/f28004x/control_loop.out \
    --board "$board" --max_time "$max_time" \
    --vcd control_loop.vcd --vcd_mark controlIsr \
    --vcd_signals 'gpio.GPIO0,gpio.GPIO2,gpio.GPIO4,cmpss1.CTRIPH,marker.controlIsr'
