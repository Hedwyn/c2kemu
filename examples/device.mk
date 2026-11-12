# SPDX-License-Identifier: MIT
# Target device selection for the example builds.
#
# `make DEVICE=<device>` picks the device the examples are built for
# (default f28p65x). This file maps it to the C2000Ware paths, CPU flags and
# libraries of that device; board support (clock configuration, linker command
# file) lives in common/<device>/.
#
# `make ABI=coffabi` builds with the legacy COFF ABI instead of EABI, as
# projects linking COFF-only vendor libraries do (F28004x only: C2000Ware ships
# no COFF driverlib for the F28P65x).
#
# Outputs of the default device stay next to the example sources, where the
# emulator tests and docs expect them; other devices build into
# <example>/<device>/, COFF builds into <example>/<device>/coff/, so all builds
# coexist.
#
# An example Makefile sets NAME and DEVICES (the devices it is ported to) before
# including this file; building it for another device fails with an error.
#
# @date: 11.11.2026
# @author: Baptiste Pestourie

DEFAULT_DEVICE := f28p65x
KNOWN_DEVICES  := f28p65x f28004x

DEVICE ?= $(DEFAULT_DEVICE)
ABI    ?= eabi

C2000WARE ?= $(HOME)/ti/C2000Ware_5_05_00_00
CGT       ?= $(HOME)/ti/ti-cgt-c2000_22.6.1.LTS
CL        := $(CGT)/bin/cl2000
DIS       := $(CGT)/bin/dis2000
HEX       := $(CGT)/bin/hex2000

ifeq ($(DEVICE),f28p65x)
# FPU64 rather than FPU32: C2000Ware ships driverlib.lib built for FPU64 only,
# and the FPU32 RTS does not link against it (doubles passed differently).
FLOAT_FLAGS  := --float_support=fpu64
TMU_FLAGS    := --tmu_support=tmu0
BOARD_DEFINE := _LAUNCHXL_F28P65X
DRIVERLIB    := driverlib.lib
RTS_LIB      := rts2800_fpu64_eabi.lib
FAPI_LIB     := FAPI_F28P65x_EABI_v3.00.02.lib
RAM_CMD      := 28p65x_generic_ram_lnk_cpu1.cmd
else ifeq ($(DEVICE),f28004x)
FLOAT_FLAGS  := --float_support=fpu32
TMU_FLAGS    := --tmu_support=tmu0
BOARD_DEFINE := _LAUNCHXL_F280049C
DRIVERLIB    := driverlib_eabi.lib
RTS_LIB      := rts2800_fpu32_eabi.lib
FAPI_LIB     := F021_API_F28004x_FPU32_EABI.lib
RAM_CMD      := 28004x_generic_ram_lnk.cmd
ifeq ($(ABI),coffabi)
DRIVERLIB    := driverlib_coff.lib
RTS_LIB      := rts2800_fpu32.lib
FAPI_LIB     := F021_API_F28004x_FPU32.lib
endif
else
$(error unknown DEVICE '$(DEVICE)' (known: $(KNOWN_DEVICES)))
endif

DEV       := $(C2000WARE)/device_support/$(DEVICE)/common
DRV       := $(C2000WARE)/driverlib/$(DEVICE)/driverlib
FAPI      := $(C2000WARE)/libraries/flash_api/$(DEVICE)
CODESTART := $(DEV)/source/$(DEVICE)_codestartbranch.asm

ifeq ($(ABI),coffabi)
ifneq ($(DEVICE),f28004x)
$(error ABI=coffabi is only supported on f28004x)
endif
else ifneq ($(ABI),eabi)
$(error unknown ABI '$(ABI)' (known: eabi coffabi))
endif

# Output directory: `.` for the default device, <device>/ otherwise, then
# coff/ below it for COFF builds.
OUT := $(if $(filter $(DEFAULT_DEVICE),$(DEVICE)),.,$(DEVICE))$(if $(filter coffabi,$(ABI)),/coff)

ifneq ($(NAME),)
ifeq ($(filter $(DEVICE),$(DEVICES)),)
ifneq ($(MAKECMDGOALS),clean)
$(error $(NAME) is not ported to $(DEVICE) (DEVICES: $(DEVICES)))
endif
endif
endif
