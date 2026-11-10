# Device support

Emulated device: **TMS320F28P650DK**, CPU1.

## CPU

| | Status |
|---|---|
| C28x instruction set | instructions emitted by the compiler for the examples and for production bootloader firmware; `zig build isa-audit` reports missing ones |
| FPU32, FPU64, TMU, VCRC | subset, same criterion |
| Cycle counts | per instruction, as documented by TI |
| Interrupts (PIE, `IER`/`IFR` dispatch) | not emulated |
| Pipeline effects, flash wait states | not modelled |
| CPU2, CLA | not emulated |

## Memory

| | Status |
|---|---|
| F28P65x CPU1 memory map (RAM, flash banks, OTP, ROM, peripheral frames) | region addresses and sizes |
| Flash, OTP, ROM | read-only for the CPU; flash programmed through the Flash API model |
| Access protection (EALLOW, DCSM) | not modelled |
| Boot ROM | not emulated: execution starts at 0x80000 or at the ELF entry point |

## Peripherals

| Peripheral | Status |
|---|---|
| Clocks: oscillators, PLL, SYSCLK dividers, DCC | modelled; emulated time follows SYSCLK |
| Watchdog | counter, prescalers, window, resets |
| Reset causes (`RESC`), `SIMRESET` | modelled |
| GPIO | output levels |
| CPU timers 0/1/2 | modelled, polled (no interrupt) |
| I2C A/B | controller mode, 7-bit addressing, polled |
| MCAN A/B | classic CAN, filters, RX FIFOs, TX FIFO/buffers, polled |
| DCAN (CANA) | initialization only |
| Flash wrapper | registers; programming through TI's Flash API functions |
| Others (ePWM, ADC, SCI, SPI, eCAP, eQEP, CLB, DMA, ...) | plain memory: registers read back what was written |

## Resets

| Source | Effect |
|---|---|
| Watchdog expiry, service outside the window, wrong `WDCHK` key | warm reset |
| `SIMRESET` write | warm reset |
| Board file `[[reset]]`, `xrs` | warm reset |
| Board file `[[reset]]`, `por` | power-on reset, RAM cleared |

A reset restarts execution from the start address without ending the run:
peripherals and CPU registers return to their reset state, RAM is kept across
warm resets, and `RESC` holds the causes.

## Host

| | Status |
|---|---|
| Linux x86-64 | supported |
| Host CAN | SocketCAN |
| Windows, macOS | not supported natively |
