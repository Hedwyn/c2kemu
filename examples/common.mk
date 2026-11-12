# SPDX-License-Identifier: MIT
# Shared build settings for the flash-linked examples.
#
# Flags are those of production firmware: EABI, -O4, hardware FPU + TMU0,
# flash-linked image booting from 0x80000, RAM functions copied by the RTS boot
# through the BINIT table, LZSS-compressed init tables (EABI only: COFF builds,
# `ABI=coffabi`, keep plain tables), prebuilt C2000Ware libraries.
# Device-specific settings come from device.mk (`DEVICE=...`) and
# common/<device>/ (clock configuration, linker command file).
#
# A per-example Makefile sets NAME, SRCS, DEVICES (devices it is ported to) and
# optionally CMD (linker command file), LIBS, EXTRA_CFLAGS and EXTRA_LFLAGS,
# then includes this file.
#
# `APP_ORIGIN=<address>` links the image for an application slot at that flash
# address instead of 0x80000, as behind a bootloader (F28P65x; outputs in
# $(OUT)/slot/).
#
# Outputs, in $(OUT) (see device.mk): $(NAME).out, .map, the dis2000 listing
# $(NAME).dis, read by the ISA coverage audit (tools/isa_audit.zig), and the
# hex2000 Intel hex image $(NAME).hex (16-bit word addresses), as flash
# programmers take it.
#
# @date: 04.11.2026
# @author: Baptiste Pestourie

COMMON_MK := $(lastword $(MAKEFILE_LIST))
COMMON    := $(dir $(COMMON_MK))common

include $(dir $(COMMON_MK))device.mk

BOARD := $(COMMON)/$(DEVICE)
CMD ?= $(BOARD)/flash_lnk.cmd

CFLAGS := --abi=$(ABI) -v28 -ml -mt $(FLOAT_FLAGS) $(TMU_FLAGS) \
          --opt_level=4 --ramfunc=on \
          --define=CPU1 --define=_FLASH --define=$(BOARD_DEFINE) \
          --diag_warning=225 --diag_suppress=10063 \
          -I$(CGT)/include -I$(C2000WARE) -I$(DEV)/include -I$(DRV) -I$(COMMON) \
          -I$(BOARD) $(EXTRA_CFLAGS)

LFLAGS := --entry_point=code_start --stack_size=0x3F8 --heap_size=0x200 \
          $(if $(filter eabi,$(ABI)),--cinit_compression=lzss) --rom_model \
          -i$(CGT)/lib -i$(FAPI)/lib $(EXTRA_LFLAGS) $(CMD) \
          $(LIBS) $(DRV)/ccs/Release/$(DRIVERLIB) -l$(RTS_LIB)

ifneq ($(APP_ORIGIN),)
OUT    := $(OUT)/slot
# Before the linker command file, which reads it.
LFLAGS := --define=APP_ORIGIN=$(APP_ORIGIN) $(LFLAGS)
endif

ALL_SRCS := $(SRCS) $(COMMON)/board.c $(CODESTART)
TARGET   := $(OUT)/$(NAME)

all: $(TARGET).out $(TARGET).dis $(TARGET).hex

$(TARGET).out: $(ALL_SRCS) $(CMD) $(COMMON)/board.h $(BOARD)/board_config.h \
               $(COMMON_MK) $(dir $(COMMON_MK))device.mk Makefile
	mkdir -p $(OUT)
	$(CL) $(CFLAGS) --obj_directory=$(OUT) $(ALL_SRCS) -z -m $(TARGET).map -o $@ $(LFLAGS)

$(TARGET).dis: $(TARGET).out
	$(DIS) $< > $@

$(TARGET).hex: $(TARGET).out
	$(HEX) --romwidth=16 --memwidth=16 -i -o $@ $<

clean:
	rm -f *.obj *.out *.map *.dis *.hex
	rm -rf slot $(filter-out $(DEFAULT_DEVICE),$(KNOWN_DEVICES))

.PHONY: all clean
