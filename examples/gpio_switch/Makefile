# SPDX-License-Identifier: MIT
NAME    := gpio_switch
DEVICES := f28p65x f28004x

include ../device.mk

CFLAGS := --abi=$(ABI) -v28 -ml -mt $(FLOAT_FLAGS) --opt_level=off \
          --define=CPU1 --define=RAM --define=$(BOARD_DEFINE) \
          --diag_warning=225 --diag_suppress=10063 \
          -I$(CGT)/include -I$(C2000WARE) -I$(DEV)/include -I$(DRV)

SRCS := main.c $(CODESTART)

LFLAGS := --entry_point=code_start --stack_size=0x3F8 --heap_size=0x200 \
          -i$(CGT)/lib --define=generic_ram_lnk \
          $(DEV)/cmd/$(RAM_CMD) \
          $(DRV)/ccs/Debug/$(DRIVERLIB) -l$(RTS_LIB)

TARGET := $(OUT)/$(NAME)

all: $(TARGET).out $(TARGET).dis

$(TARGET).out: $(SRCS) ../device.mk Makefile
	mkdir -p $(OUT)
	$(CL) $(CFLAGS) --obj_directory=$(OUT) $(SRCS) -z -m $(TARGET).map -o $@ $(LFLAGS)

# Disassembly listing, used by the emulator tests to cross-check the decoder.
$(TARGET).dis: $(TARGET).out
	$(DIS) $< > $@

clean:
	rm -f *.obj *.out *.map *.dis
	rm -rf $(filter-out $(DEFAULT_DEVICE),$(KNOWN_DEVICES))

.PHONY: all clean
