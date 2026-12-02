# Architecture

The emulator reproduces a device as firmware sees it: memory at the right
addresses, a CPU executing the same instructions in the same number of
cycles, and peripherals answering register accesses as the silicon does.
Everything outside the chip is either modelled (virtual buses and their
participants) or bridged to the host.

```mermaid
flowchart LR
    IMG["images<br/>(.out, .hex)"] --> LD[loader]
    FI[(flash image file)] <--> MEM
    LD --> MEM[memory map]
    subgraph device[Emulated device]
        CPU[C28x core] <--> MEM
        MEM <--> PER["peripherals<br/>clocks, watchdog, GPIO,<br/>timers, I2C, MCAN, DCAN, flash"]
        CPU -.-> HK["hooks<br/>(Flash API model)"]
    end
    subgraph board[Board]
        PER <--> I2C[virtual I2C buses]
        PER <--> CAN[virtual CAN bus]
        I2C <--> PL["plugins<br/>(targets, taps)"]
    end
    CAN <--> BR[host bridge] <--> SK[SocketCAN]
    PER --> TB[trace bus]
    CPU --> TB
    TB --> LOG[text log]
    TB --> VCD[VCD export]
```

## Loading

The loader copies each section of an image to its load address, flash
included, as a debug probe or a flash programmer would. Executables come in
both TI formats (ELF from EABI builds, COFF from legacy COFF ABI builds) and are
read into the same view of sections and symbols. No boot ROM runs: execution
starts at the flash entry (0x80000) or at the image's entry point.

## CPU and time

The core executes instructions and adds their cycle count to a single cycle
counter. That counter is the only source of time inside the device:
peripherals compute their state from it (a timer value, the watchdog counter,
the end of a flash erase), and the clock model converts it to emulated time
according to the SYSCLK frequency that firmware configured. See
[Timing model](timing.md).

## Peripherals

A peripheral is a model behind a range of register addresses. Register
accesses from the CPU are routed to it; addresses without model behave as
plain memory, which is enough for firmware that only configures a peripheral
it does not depend on.

Some of TI's libraries drive undocumented hardware, the Flash API being the
main one. Their functions are not executed: a *hook* on the function's symbol
runs a model in its place and returns to the caller, with the arguments and
return value of the C28x calling convention.

Compiler run-time support routines (64-bit integer compare and modulo, float
division) are frequent in firmware that keeps 64-bit timestamps, as is the
math library's float logarithm in some control loops. They are
recognised by hashes of their code (the emulator holds none of TI's code), so
hex images without symbols benefit too, and routines compiled differently by
another compiler version are simply interpreted. Recognised routines run
natively: same results, registers, flags, stack words and cycle count as the
interpreted routine. A call runs natively only when no device change can fall
within it, so interrupts are taken at the same cycles either way. They are
interpreted while the control-flow history is recorded, or when a debugger
breakpoint lies inside them; a single step at an entry point runs the whole
routine.

## Board and buses

Peripherals with an external interface are connected to virtual buses. A bus
works at transaction level (I2C: start, bytes, stop) or frame level (CAN:
arbitration, frame duration from the bit rate, acknowledge), stamped in
emulated time. The board file places participants on the buses; their models
are plugins, compiled in and called synchronously from the emulation.

The CAN bus can also hold a bridge to a host interface. It is the one place
where emulated time meets the wall clock, which is the subject of the
real-time profiles.

## Observation

Peripherals and the CPU publish value changes of named signals on the trace
bus. Consumers subscribe with a signal filter: the text log (`--log_pins`),
the VCD export. Output is written by a background thread, so that a slow
terminal or viewer does not hold the emulation back.

## Threads

| Thread | Role |
|---|---|
| emulation | CPU, peripherals, buses, plugins |
| output | text output and exports |
| host I/O (with `--can`) | reads and writes host CAN sockets at their due time |
