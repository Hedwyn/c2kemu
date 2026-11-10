# SPDX-License-Identifier: MIT
# Shared build settings for the flash-linked examples.
#
# Flags are those of production firmware: EABI, -O4, FPU64 + TMU0, flash-linked
# image booting from 0x80000, RAM functions copied by the RTS boot through the
# BINIT table, LZSS-compressed init tables, prebuilt C2000Ware libraries.
# FPU64 rather than FPU32: C2000Ware ships driverlib.lib built for FPU64 only,
# and the FPU32 RTS does not link against it (doubles passed differently).
#
# A per-example Makefile sets NAME, SRCS and optionally CMD (linker command
# file), LIBS, EXTRA_CFLAGS and EXTRA_LFLAGS, then includes this file.
# Outputs: $(NAME).out, .map, the dis2000 listing $(NAME).dis, read by the
# ISA coverage audit (tools/isa_audit.zig), and the hex2000 Intel hex image
# $(NAME).hex (16-bit word addresses), as flash programmers take it.
#
# @date: 04.11.2026
# @author: Baptiste Pestourie

COMMON_MK := $(lastword $(MAKEFILE_LIST))

C2000WARE ?= $(HOME)/ti/C2000Ware_5_05_00_00
CGT       ?= $(HOME)/ti/ti-cgt-c2000_22.6.1.LTS
CL        := $(CGT)/bin/cl2000
DIS       := $(CGT)/bin/dis2000
HEX       := $(CGT)/bin/hex2000

COMMON := $(dir $(COMMON_MK))common
DEV    := $(C2000WARE)/device_support/f28p65x/common
DRV    := $(C2000WARE)/driverlib/f28p65x/driverlib
FAPI   := $(C2000WARE)/libraries/flash_api/f28p65x

CMD ?= $(COMMON)/28p65x_flash_lnk_cpu1.cmd

CFLAGS := --abi=eabi -v28 -ml -mt --float_support=fpu64 --tmu_support=tmu0 \
          --opt_level=4 --ramfunc=on \
          --define=CPU1 --define=_FLASH --define=_LAUNCHXL_F28P65X \
          --diag_warning=225 --diag_suppress=10063 \
          -I$(CGT)/include -I$(C2000WARE) -I$(DEV)/include -I$(DRV) -I$(COMMON) \
          $(EXTRA_CFLAGS)

LFLAGS := --entry_point=code_start --stack_size=0x3F8 --heap_size=0x200 \
          --cinit_compression=lzss --rom_model \
          -i$(CGT)/lib -i$(FAPI)/lib $(EXTRA_LFLAGS) $(CMD) \
          $(LIBS) $(DRV)/ccs/Release/driverlib.lib -lrts2800_fpu64_eabi.lib

ALL_SRCS := $(SRCS) $(COMMON)/board.c $(DEV)/source/f28p65x_codestartbranch.asm

all: $(NAME).out $(NAME).dis $(NAME).hex

$(NAME).out: $(ALL_SRCS) $(CMD) $(COMMON)/board.h $(COMMON_MK) Makefile
	$(CL) $(CFLAGS) $(ALL_SRCS) -z -m $(NAME).map -o $@ $(LFLAGS)

$(NAME).dis: $(NAME).out
	$(DIS) $< > $@

$(NAME).hex: $(NAME).out
	$(HEX) --romwidth=16 --memwidth=16 -i -o $@ $<

clean:
	rm -f *.obj *.out *.map *.dis *.hex

.PHONY: all clean
