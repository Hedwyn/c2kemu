#!/bin/sh
# SPDX-License-Identifier: LGPL-3.0-only
# @date: 23.11.2026
# @author: Baptiste Pestourie
# Builds the control_loop FMU: zig-out/fmu/c2k_fmu.fmu. Run from the repository root.
exec zig build fmu -Doptimize=ReleaseFast \
    -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig \
    -Dfmu_firmware=examples/control_loop/f28004x/control_loop.out \
    -Dfmu_board=examples/control_loop/board_fmu.toml
