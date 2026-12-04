# SPDX-License-Identifier: MIT
#
# Top-level shortcuts, one set per tutorial. Each tutorial needs its own plugin
# set compiled into c2kemu: building one replaces the c2kemu of another.
#
#   make led-blink               docs/tutorials/led-blink.md: emulator + firmware
#   make can-echo                docs/tutorials/can-echo.md: emulator + firmware
#   make co-simulation           docs/tutorials/co-simulation.md: emulator + firmware
#   make control-loop            docs/tutorials/control-loop.md: emulator + firmware
#   make closed-loop-plant       docs/tutorials/closed-loop-plant.md: emulator + firmware
#   make closed-loop-plant-ui    same, then opens the live UI on the plant board
#   make closed-loop-can-ui      same, on the board with the CAN panel (ui_can/)
#   make control-loop-ui         firmware + emulator, then the live UI with Inputs and Board panels (docs/how-to/ui.md)

ZIG      ?= zig
OPTIMIZE ?= ReleaseFast
DEVICE   ?= f28004x

CONTROL_DIR      := examples/control_loop
CONTROL_FIRMWARE := $(CONTROL_DIR)/$(DEVICE)/control_loop.out

CONTROL_LOOP_PLUGINS := plugins/eeprom_24xx/eeprom_24xx.zig \
                        plugins/test/button.c
CLOSED_LOOP_PLUGINS  := plugins/eeprom_24xx/eeprom_24xx.zig \
                        plugins/examples/buck_plant.zig \
                        plugins/examples/buck_plant.c

CONTROL_UI_PLUGINS   := plugins/eeprom_24xx/eeprom_24xx.zig

PLANT_BOARD ?= $(CONTROL_DIR)/board_plant.toml

.PHONY: led-blink can-echo co-simulation control-loop closed-loop-plant closed-loop-plant-ui closed-loop-can-ui control-loop-ui control-loop-firmware

led-blink:
	$(MAKE) -C examples/led_blink
	$(ZIG) build -Doptimize=$(OPTIMIZE)

can-echo:
	$(MAKE) -C examples/mcan_echo
	$(ZIG) build -Doptimize=$(OPTIMIZE)

# Same emulator as closed-loop-plant: EEPROM and buck_plant.
co-simulation: closed-loop-plant

control-loop-firmware:
	$(MAKE) -C $(CONTROL_DIR) DEVICE=$(DEVICE)

control-loop: control-loop-firmware
	$(ZIG) build -Doptimize=$(OPTIMIZE) $(addprefix -Dplugin=,$(CONTROL_LOOP_PLUGINS))

closed-loop-plant: control-loop-firmware
	$(ZIG) build -Doptimize=$(OPTIMIZE) $(addprefix -Dplugin=,$(CLOSED_LOOP_PLUGINS))

# Emulator, firmware and UI, then the live UI on the plant board.
closed-loop-plant-ui: control-loop-firmware
	$(ZIG) build -Doptimize=$(OPTIMIZE) $(addprefix -Dplugin=,$(CLOSED_LOOP_PLUGINS)) install ui
	zig-out/bin/c2kemu-ui $(CONTROL_FIRMWARE) --board $(PLANT_BOARD)

# Same, on the board with the CAN panel: telemetry decoded, setpoint sent from the UI.
closed-loop-can-ui: PLANT_BOARD := $(CONTROL_DIR)/ui_can/board.toml
closed-loop-can-ui: closed-loop-plant-ui

# No plant: the UI drives the current sense with a slider (Inputs panel) and draws an LED and a button (Board panel).
control-loop-ui: control-loop-firmware
	$(ZIG) build -Doptimize=$(OPTIMIZE) $(addprefix -Dplugin=,$(CONTROL_UI_PLUGINS)) install ui
	zig-out/bin/c2kemu-ui $(CONTROL_FIRMWARE) --board $(CONTROL_DIR)/ui_inputs/board.toml
