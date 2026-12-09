# c2kemu

Emulator for Texas Instruments C2000 (C28x) microcontrollers: it runs firmware built for
a C2000 device on a PC, with cycle counts, virtual peripherals and debugger support.

## The C2000 family

C2000 is Texas Instruments' family of real-time microcontrollers, built around
the C28x CPU: a 32-bit core addressing memory in 16-bit words, with
floating-point (FPU), trigonometric (TMU) and CRC (VCRC) extensions. The
devices target power electronics and motor control: inverters, chargers,
drives. Firmware is built with TI's own compiler (`cl2000`) and usually
developed on a LaunchPad or on the product hardware, through a JTAG probe.

## What this project is

c2kemu runs C2000 firmware on a PC. It takes the executable produced
by the TI linker (`.out`), or an Intel hex image, loads it into an emulated
device and executes it instruction by instruction, with the cycle counts of
the real CPU.

TI's ecosystem has no equivalent: Code Composer Studio debugs firmware on a
physical device, and no instruction-set simulator is provided for current
C28x devices. Without hardware on the desk, firmware cannot run. This project
fills that gap:

* **Run firmware without a board.** `led_blink.out` runs as it is, and the
  emulator reports each LED pin change with its cycle count and emulated time.
* **Test against the outside world.** The emulated CAN controller can be
  bridged to a Linux CAN interface, so that `cansend`, `candump` or a
  production flashing tool talk to the firmware as to a real ECU.
* **Stand in for the parts around the chip.** A board file places an I2C
  EEPROM on the emulated bus; firmware reads and writes it as on the real
  board, and its content is kept in a file between runs.
* **Look inside.** Pin levels, the watchdog counter, clock frequency, bus
  activity and function entries are exported as waveforms and viewed in
  GTKWave, live or after the run.
* **Automate.** A run is one command with a time budget: it fits in a test
  script or a CI job.

Supported devices: **F28P650DK** (LAUNCHXL-F28P65X) and **F28004x** (F280049,
F280041; LAUNCHXL-F280049C board preset), CPU1.

## Features

* C28x core with FPU, TMU and VCRC instructions, per-instruction cycle counts
* Loads ELF and COFF executables and Intel hex images; several images per run
  (e.g. bootloader and application)
* Boot from flash or from RAM, device resets (watchdog, reset pin, power
  cycle) with RAM kept across warm resets
* Interrupts (PIE), with nesting and `IDLE` wake-up
* On-chip peripherals: clocks and PLL, watchdog, GPIO, CPU timers, I2C, MCAN
  and DCAN (classic CAN), SPI, FSI, ePWM, ADC, CMPSS, DAC, flash
* Flash programming through TI's Flash API, flash content kept across runs
* Board file (TOML): crystal, external resets, parts on the I2C buses
* Plugins in Zig, C or C++ to model off-chip parts; a 24xx EEPROM is included
* Bridge to host CAN interfaces (SocketCAN), with three real-time profiles
* Waveform export (VCD), live view in GTKWave
* Faster than real time on a desktop PC for a device clocked at 200 MHz

!!! warning "Current limits"

    CPU2 and the CLA are not emulated, and peripherals without a model (SCI,
    eCAP, eQEP, DMA, ...) are plain memory. [Device support](reference/device-support.md)
    lists what is modelled.

## Where to start

1. [Install the emulator](getting-started/install.md).
2. [Set up the TI toolchain](getting-started/toolchain.md) to build firmware.
3. Follow the [LED blink tutorial](tutorials/led-blink.md): build an example,
   run it, watch the LED toggle in GTKWave.

The how-to guides then cover one topic each (board file, plugins, CAN,
real-time profiles, debugging), and the reference lists every option.
