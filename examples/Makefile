# SPDX-License-Identifier: MIT
# Builds every example (`make -C examples`), or runs the ISA coverage audit
# over their dis2000 listings (`make -C examples audit`).
# `DEVICE=<device>` selects the target device (see device.mk); examples not
# ported to it fail with an error.
#
# @date: 04.11.2026
# @author: Baptiste Pestourie

include device.mk

EXAMPLES := epwm_soc adc_isr led_blink flash_blink watchdog_reset watchdog_isr nmi_watchdog timer_poll timer_isr rts_math int_math float_math \
            i2c_eeprom i2c_eeprom_isr i2c_repeat mcan_echo mcan_echo_isr dcan_echo dcan_echo_isr flash_program tick_poll gpio_switch

all: $(EXAMPLES)

$(EXAMPLES):
	$(MAKE) -C $@

audit: $(EXAMPLES)
	cd .. && zig build isa-audit -- $(foreach e,$(EXAMPLES),examples/$(e)/$(OUT)/$(e).dis)

clean:
	$(foreach e,$(EXAMPLES),$(MAKE) -C $(e) clean;)

.PHONY: all audit clean $(EXAMPLES)
