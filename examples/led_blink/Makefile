# SPDX-License-Identifier: MIT
C2000WARE ?= $(HOME)/ti/C2000Ware_5_05_00_00
CGT       ?= $(HOME)/ti/ti-cgt-c2000_22.6.1.LTS
CL        := $(CGT)/bin/cl2000
DIS       := $(CGT)/bin/dis2000

DEV := $(C2000WARE)/device_support/f28p65x/common
DRV := $(C2000WARE)/driverlib/f28p65x/driverlib

CFLAGS := --abi=eabi -v28 -ml -mt --float_support=fpu64 --opt_level=off \
          --define=CPU1 --define=RAM --define=_LAUNCHXL_F28P65X \
          --diag_warning=225 --diag_suppress=10063 \
          -I$(CGT)/include -I$(C2000WARE) -I$(DEV)/include -I$(DRV)

SRCS := main.c $(DEV)/source/f28p65x_codestartbranch.asm

LFLAGS := --entry_point=code_start --stack_size=0x3F8 --heap_size=0x200 \
          -i$(CGT)/lib --define=generic_ram_lnk \
          $(DEV)/cmd/28p65x_generic_ram_lnk_cpu1.cmd \
          $(DRV)/ccs/Debug/driverlib.lib -lrts2800_fpu64_eabi.lib

all: led_blink.out led_blink.dis

led_blink.out: $(SRCS)
	$(CL) $(CFLAGS) $(SRCS) -z -m led_blink.map -o $@ $(LFLAGS)

# Disassembly listing, used by the emulator tests to cross-check the decoder.
led_blink.dis: led_blink.out
	$(DIS) $< > $@

clean:
	rm -f *.obj *.out *.map *.dis
