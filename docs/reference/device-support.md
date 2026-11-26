# Device support

Emulated devices, CPU1 only, selected by the board file (`device` key, or the
device of its `preset`; default F28P65x):

| Device | Parts | Flash | Default board preset |
|---|---|---|---|
| `F28P65x` | TMS320F28P650DK | 5 banks × 128 sectors of 1 KW (0x80000-0x11FFFF) | `LAUNCHXL-F28P65X` |
| `F280049` | TMS320F280049 | 2 banks × 16 sectors of 4 KW (0x80000-0x9FFFF) | `LAUNCHXL-F280049C` |
| `F280041` | TMS320F280041 | 1 bank × 16 sectors of 4 KW (0x80000-0x8FFFF) | `LAUNCHXL-F280049C` |

## CPU

Instruction set: every instruction form of the C28x CPU and of the extensions of each device (F28P65x: FPU32,
FPU64, TMU type 0 and 1, IDIV, VCRC; F28004x: FPU32, TMU type 0, VCRC), checked against TI's disassembler over
the whole encoding space (`zig build isa-sweep`); the debugger's disassembly matches its text on every swept encoding
(`zig build disasm-check`). Invalid encodings (unassigned opcodes, reserved bits set) trap as
illegal instructions, as on the device. Not supported:

* VCU0 / VCU2 instructions: on none of the supported devices, they trap as illegal instructions.
* C2xLP addressing (`AMODE` = 1): instructions with a memory operand stop the run (unsupported addressing mode).
  The `*`, `*++`, `*0++`, `*,ARPn`, bit-reversed (`*BR0++`) and circular (`*AR6%++`) indirect modes stop the run
  the same way.
* C27x object mode (`OBJMODE` = 0): ignored, instructions always execute as in C28x object mode.

| | Status |
|---|---|
| C28x instruction set | complete, C2xLP-compatible instructions included (`MAC`/`DMAC`/`QMACL`/`IMACL`/`XMAC` family, `XPREAD`/`XPWRITE`, `LOOPZ`/`LOOPNZ`, `XB`/`XCALL`/`XRETC`/`XBANZ`); `zig build isa-audit` reports the instructions of a firmware the emulator does not support. `IN`/`OUT`/`UOUT` stop the run: the I/O space only exists with an external memory interface (XINTF), absent from the supported devices. `ESTOP1` stops the run as `ESTOP0`; `RESET` (undocumented) resets the CPU registers and restarts from the entry point, devices untouched |
| FPU32, FPU64 (F28P65x) | complete, `SAVE` / `RESTORE` shadow registers and the double division instructions of the run-time library (`PREDIVF64` / `SUBC3F64` / `POSTDIVF64`) included. FPU64 instructions also execute on FPU32 devices |
| TMU (type 0; type 1 on F28P65x), fast integer division (IDIV, F28P65x) | complete. TMU type 1 and IDIV instructions trap as illegal instructions on devices without them (F28004x: TMU type 0, no IDIV) |
| VCRC (CRC unit) | complete: fixed polynomials (CRC-8, CRC-16 0x8005 / 0x1021, CRC-24, CRC-32 0x04C11DB7 / 0x1EDC6F41), configurable polynomial and data size (`VCRCL` / `VCRCH`), message bit order (`VSETCRCMSGFLIP`). The configurable instructions follow the bit order of TI's VCRC library and examples (C2000Ware), the reverse of the reference manual's description: least significant bit first when CRCMSGFLIP is clear. Pipeline delay slots not modelled (results available to the next instruction). VCU0 / VCU2 (Viterbi, complex math, FFT) not emulated: on none of the supported devices |
| Floating-point values | as TI documents the FPU: denormal operands read as 0, NaN as infinity; overflow gives infinity (LVF), underflow +0 (LUF); RNDF32 / RNDF64 select rounding to nearest or toward zero for single / double precision, TMU results always rounded to nearest. TMU transcendental functions computed in double precision, may differ from the device in the last bit; `IEXP2F32` computes 2^-\|x\| and `LOG2F32` log2(\|x\|) (as TI's compiler and control libraries use them), log2(0) gives -infinity and sets LVF. The `EINVF32` / `EISQRTF32` / `EINVF64` / `EISQRTF64` seeds are the exact value truncated to 8 mantissa bits (hardware table not documented): results after Newton-Raphson refinement may differ from the device in the last bits |
| Cycle counts | per instruction, as documented by TI |
| Interrupts | PIE registers and vector table; maskable interrupts taken between instructions (`IFR` & `IER`, `INTM`; priority, nesting, not inside `RPT`), 14-cycle entry latency, `IRET`, `INTR`, `TRAP`. Vectors fetched through the PIE (`VMAP` = 1, `ENPIE` = 1) or from address 0 (`VMAP` = 0); a boot ROM vector (PIE disabled) or a null / non-executable vector stops the run. Repeat blocks (`RPTB`) interruptible, saved by `PUSH RB` / `POP RB`. Illegal-instruction trap (`ITRAP0` / `ITRAP1`, opcodes 0x0000 and 0xFFFF, instructions of extensions the device lacks) through vector 19, stops the run when that vector is not set up. Peripheral sources: CPU timers, watchdog, MCAN, I2C, DCAN. NMI (vector 18) from the NMI module, taken whatever `INTM` |
| Low-power modes | `IDLE` (LPMCR IDLE mode): waits for an interrupt enabled in `IER` or an NMI, emulated time jumping to the next device state change. STANDBY and HALT stop the run |
| Pipeline effects, flash wait states | not modelled |
| CPU2 (F28P65x), CLA | not emulated |

## Memory

| | Status |
|---|---|
| Memory map (RAM, flash banks, OTP, ROM, peripheral frames) | region addresses and sizes, per device |
| Flash, OTP, ROM | read-only for the CPU; flash programmed through the Flash API model (F28P65x v3, F28004x F021) |
| Access protection (EALLOW, DCSM) | not modelled |
| Boot ROM | not emulated: execution starts at 0x80000, at the image's entry point or at a given address |
| TI OTP contents | F28004x: factory-like words (not those of a given silicon) at the addresses TI's driver reads: trimmed-device key (0x70280), ADC offset trims (0x70194, and 0x70594 as read by older driver releases), ADC INL trims (0x701BF); overridable with the board file [`[otp]`](board-file.md#otp). F28P65x: erased |
| `Device_cal` (analog trims, TI OTP or boot ROM) | hooked entry (0x70282 on F28004x): loads the ADC offset trims (internal 3.3 V reference) and INL trims into the `OFFTRIM`, `INLTRIM2`, `INLTRIM3` registers of ADCA-C, as the routine does; the other trims it sets (oscillators, ...) are not modelled. F28P65x (boot ROM): returns at once |
| Other TI OTP / boot ROM routines | not emulated: execution reaching an unhooked address of the TI OTP stops with "TI-OTP routine not modelled at <address>" |

## Peripherals

| Peripheral | F28P65x | F280049 / F280041 |
|---|---|---|
| Clocks: oscillators, PLL, SYSCLK dividers, DCC | modelled; emulated time follows SYSCLK | same |
| Watchdog | counter, prescalers, window, resets; interrupt mode (WDINT through PIE 1.8) | same |
| NMI module | `NMICFG`, flags (clear, force, shadow), NMI watchdog (`NMIWDRS` reset); only the software force sets flags (no clock fail / memory error sources) | same |
| Reset causes (`RESC`) | modelled, `SIMRESET` included | modelled (no `SIMRESET` on the device) |
| GPIO | output levels (latch, or the ePWM output of a pin muxed to it), ports A-H | same, ports A, B, H |
| CPU timers 0/1/2 | modelled; interrupts TINT0 (PIE 1.7), TINT1 (INT13), TINT2 (INT14) | same |
| I2C | A/B: controller mode, 7-bit addressing, FIFOs; basic (`ISRC`) and FIFO interrupts | A: same |
| MCAN | A/B: classic CAN, filters, RX FIFOs, TX FIFO/buffers; interrupt lines 0/1 (MCANSS end of interrupt) | none on the device |
| DCAN | CANA: classic CAN, 32 message objects, acceptance masks, FIFOs, remote frames; interrupt lines 0/1 through `GLB_INT_EN` / `GLB_INT_FLG` | CANA/CANB: same |
| Flash wrapper | registers; programming through TI's Flash API functions | registers; programming through TI's F021 Flash API functions |
| ePWM | modules 1-18: time base (up, down, up-down, shadow loads, prescalers, `TBCLKSYNC`), phase synchronisation, counter compare A-D, action qualifier with software forcing, event trigger (interrupt, SOCA/SOCB), trip zone and digital compare events, dead band; outputs routed to the pins muxed to them; no chopper, high resolution or global load; X-BAR trips only from the CMPSS (F28004x); trip zone interrupt (PIE group 2) not wired | modules 1-8: same, with the F28004x sync chain and the trip zone interrupt |
| ADC | A/B/C, 12-bit and 16-bit (`ADCCTL2.RESOLUTION`, F28P65x): SOC0-15 with triggers (software, ePWM SOCA/SOCB, CPU timers, ADCINT), priority and round-robin arbitration, S+H and conversion timing at ADCCLK, results, ADCINT1-4 (early/late pulse, continuous mode, overflow) to the PIE; trim and post-processing registers are plain storage; analog inputs from the board file `[analog]` section | A/B/C: 12-bit, same; ADCINT1 on PIE 1.1-1.3, ADCINT2-4 in group 10. No burst mode, repeaters, GPIO trigger, post-processing blocks or event interrupts |
| CMPSS and ePWM X-BAR | none (plain memory) | CMPSS1-7: high/low comparators on the pin chosen by `CMPxHPMXSEL`/`CMPxLPMXSEL` (or the DAC), 12-bit DAC with shadow load or ramp generator (restarted by the ePWM period or zero pulse), hysteresis, synchroniser, digital filter, latches (software and EPWMSYNCPER clear), `COMPSTS`, CTRIPH/CTRIPL; ePWM X-BAR TRIP4/5/7-12 from the CMPSS outputs to the ePWM digital compare inputs (TRIPIN4-12). Inputs from the board file `[analog]` section. No Output X-BAR, EPWMBLANK, PGA input, `COMPLOCK`; other X-BAR sources read 0 |
| Buffered DAC | DACA, DACC: shadow and active value (immediate load, or on the period event of the ePWM module chosen by `SYNCSEL`), `DACOUTEN`, `DACLOCK`; output voltage from `DACREFSEL` (ADC reference or the VDAC pin). No gain mode, offset trim, settling time; the output does not reach the ADC | DACA, DACB: same |
| SPI | SPIA-SPID: controller mode, character shifting at the SPICLK rate (`BRR`, `LOSPCP`), `BUFFULL` / `INT_FLAG` / `OVERRUN` flags, 16-word FIFOs with level flags and `TXDLY`, loopback (`SPILBK`), optional host peer exchanging characters (no peer: zeros are received). No peripheral mode, interrupts to the PIE, clock polarity or phase | SPIA/SPIB: same |
| FSI | FSITXA/B, FSIRXA-D: transmitter frame timing (approximate, from `PRESCALE_VAL` and the data lanes), `FRAME_DONE` flags, `EVT_CLR` / `EVT_FRC`, keyed `MAIN_CTRL`, data buffers, tag and user data; receiver n in internal loopback with transmitter n, or fed by a host node (`Rx.receive`, `Tx.sink`). No CRC, ECC, ping and frame watchdogs, external triggers, TDM, interrupts to the PIE | FSITXA / FSIRXA: same |
| Others (SCI, eCAP, eQEP, CLB, DMA, ...) | plain memory: registers read back what was written | same |

## Resets

| Source | Effect |
|---|---|
| Watchdog expiry, service outside the window, wrong `WDCHK` key | warm reset |
| `SIMRESET` write (F28P65x) | warm reset |
| Board file `[[reset]]`, `xrs` | warm reset |
| Board file `[[reset]]`, `por` | power-on reset, RAM cleared |

A reset restarts execution from the start address without ending the run:
peripherals and CPU registers return to their reset state, RAM is kept across
warm resets, and `RESC` holds the causes.

## Host

| | Status |
|---|---|
| Linux x86-64 | supported |
| Windows x86-64 | supported, see [known limits](../how-to/real-time.md#known-limits-on-windows) |
| Host CAN | SocketCAN (Linux), PEAK PCAN-Basic (Windows) |
| macOS | not supported |
