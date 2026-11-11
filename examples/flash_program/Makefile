# SPDX-License-Identifier: MIT
NAME := flash_program
SRCS := main.c
DEVICES := f28p65x

# Flash API library, run from RAM (see common/<device>/flash_lnk.cmd).
# EXTRA_CFLAGS and LIBS are recursive: $(FAPI) and $(FAPI_LIB) are defined in
# device.mk.
EXTRA_CFLAGS = -I$(FAPI)/include/FlashAPI
EXTRA_LFLAGS := --define=FLASH_API
LIBS = -l$(FAPI_LIB)

include ../common.mk
