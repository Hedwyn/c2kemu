# SPDX-License-Identifier: MIT
NAME := iq_math
SRCS := main.c
DEVICES := f28004x
# Prebuilt IQmath library (hardware FPU32 build).
IQMATH = $(C2000WARE)/libraries/math/IQmath/c28
EXTRA_CFLAGS = -I$(IQMATH)/include
LIBS = $(IQMATH)/lib/IQmath_fpu32_eabi.lib

include ../common.mk
