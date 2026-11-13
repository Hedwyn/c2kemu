# SPDX-License-Identifier: MIT
NAME := int_math
SRCS := main.c forms.asm
DEVICES := f28p65x f28004x
# Fast integer division instructions on the devices that have them.
EXTRA_CFLAGS = $(if $(filter f28p65x,$(DEVICE)),--idiv_support=idiv0)

include ../common.mk
