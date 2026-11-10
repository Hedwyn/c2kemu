# SPDX-License-Identifier: MIT
NAME := flash_program
SRCS := main.c

# Flash API library, run from RAM (see common/28p65x_flash_lnk_cpu1.cmd).
# EXTRA_CFLAGS is recursive: $(FAPI) is defined in common.mk.
EXTRA_CFLAGS = -I$(FAPI)/include/FlashAPI
EXTRA_LFLAGS := --define=FLASH_API
LIBS := -lFAPI_F28P65x_EABI_v3.00.02.lib

include ../common.mk
