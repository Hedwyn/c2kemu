# SPDX-License-Identifier: MIT
NAME := flash_program
SRCS := main.c
DEVICES := f28p65x f28004x

# Flash API library, run from RAM (see common/<device>/flash_lnk.cmd).
# EXTRA_CFLAGS and LIBS are recursive: $(FAPI) and $(FAPI_LIB) are defined in
# device.mk.
# The F28004x links the F021 Flash API (FLASH_API_F021 in main.c).
EXTRA_CFLAGS = -I$(FAPI)/include/FlashAPI $(if $(filter f28004x,$(DEVICE)),--define=FLASH_API_F021)
EXTRA_LFLAGS := --define=FLASH_API
LIBS = -l$(FAPI_LIB)

include ../common.mk
