---

kanban-plugin: board

---

## Backlog

- [ ] Console follow-ups of [[M16.7 Debugger panels]]: target text output needs an SCI peripheral model (none exists; the console shows DAP `output` events only), emulator stdout/stderr of a UI-started run is discarded #M16
- [ ] Plot panel follow-ups of [[M16.4 Plot panel]]: frame time measured with synthetic data only (a live 16-trace run at full speed is not), most of the frame is rlImGui submitting triangles one vertex call at a time (a buffer-based backend would cut it), view rule text form and per-source decode override in [[M16.5 Watch panel and view rules]], variable watch mode choice in a dialog (today `expression@symbol`), plots and traces not kept across runs or sessions ([[M16.8 Layout persistence and commands]]), no UI test drives drag and drop or the cursor #M16
- [ ] UI shell follow-ups of [[M16.3 UI skeleton]]: reset (the DAP adapter has no `restart`; today stop and open again), recent files and run configurations kept across sessions (in-memory only; with the layout in [[M16.8 Layout persistence and commands]]), a UI-started emulator is not killed when the UI is killed (only on a normal close), zgui `textWrapped`, `labelText`, `textDisabled`, tree nodes and tooltips do not build with Zig 0.17 (`std.fmt.bufPrintZ` in zgui's `formatZ`: patch zgui or wrap them before using these in panels), high-DPI scaling of fonts #M16
- [ ] Watch panel follow-ups of [[M16.5 Watch panel and view rules]]: no UI test clicks, edits or drags (checked by screenshots of the startup state only), watches and rules are not saved with the layout ([[M16.8 Layout persistence and commands]]), no "Add to watch" on plot trace chips, arrays show their first 64 elements only #M16
- [ ] Live variable sampling follow-ups of [[M16.2 Live variable sampling]]: cost of a `trigger` hit (about 5.9 k host cycles: block exit, one slow-path instruction, re-entry; a hit inline in the decoded block would make 50 kHz ISRs nearly free), VCD export writes late plugin events at the last timestamp (the stream sorts them), `buck_plant.c` publishes no signals, trigger samples are not taken while single-stepping through the address, write-watch streaming stays in the UI backlog #M16
- [ ] Watch stream follow-ups of [[M16.1 Watch protocol]]: attach in FMU runs (`src/fmu` has no DAP path), value of a signal at subscription time mid-run (last value per signal on the bus) #M16
- [ ] UI follow-ups of [[M16 Debugger and co-simulation UI]]: write-watch streaming of firmware variables (watched page on the slow memory path, one stream record per write, no halt), XY plots, bus decode lanes (I2C, SPI, CAN), DBC decoding in the CAN log, per-line hit counts / cycle heat map in the source view, web build (zgui needs the emsdk sysroot headers, emulator link over WebSocket), time cursor driving reverse execution once it exists (not for FMU runs) #M16 #later
- [ ] F28004x: older drivers read the ADC offset trims at 0x70594 on every part, outside the 0x400-word OTP of F280041 (unmapped read); check on hardware what the one-bank parts return there and model it #later
- [ ] control_loop: the current loop (kp 0.02 / A, ki 0.0005 / A per period, tuned for 1.2 ohm and 470 uF) oscillates and trips the overcurrent comparator when the synchronous stage reverses with a small inductance or capacitor (22 to 47 uH at 1 to 3 ohm, 100 uF at 10 ohm; `docs/how-to/synchronous-plant.md`); check whether the sampling at the counter zero or the gains cause it #M11
- [ ] [[M15.3 Application start state]]: out of scope for now (user responsibility), demo implementation on branch `feat/start-state` #M15
- [ ] CAN on the emulated time base, follow-ups of [[M14.7 Scripted CAN traffic]]: FD data bit rate (`data_bit_rate`) in `[[can]]`, `fault` for CAN participants (`Bus.Fault`: absent, no_ack, tx_error), host bridge (`--can`) following the board bit rate, an example firmware reacting to the mode and setpoint frames visibly (a pin or the PWM, instead of the `dcan_echo` echo), an example CAN node plugin in Zig and C (only unit tests so far), run `examples/lockstep/master.py` against the version 2 protocol (updated, not run) #M14
- [ ] control_loop: when the duty crosses 1/3 the falling compare match of ePWM3 coincides with the sync pulse from ePWM1 and is skipped (one 46.6 us pulse at 24.19 ms with `board_plant.toml`, phase currents unbalanced afterwards); check on hardware or against the TRM that a sync reload skips a match at the same instant, and whether the firmware phase setup should avoid it #M11
- [ ] Observability for the visualization pass: trace signals for ADC SOC / end of conversion and results, trip zone flags and digital compare events (`epwmN.TZ`, DCAEVT), CMPSS DAC values, CAN frames on the bus, ISR cycle count (only `cpu.int_depth` gives the ISR duration now) #later
- [ ] GPIO input follow-ups: XINT and input X-BAR sources fed by pin edges (neither is modelled yet), input qualification (`GPxQSELn`, `GPxCTRL`) if a firmware needs it, contention between an external level and a driven pin (pad level on hardware) #later
- [ ] Output taps: delivery lag (taps get their edges when the run loop flushes after a slice, up to 1,000,000 cycles; only analog input plugins force a flush), a GPIO input driven from tap edges (closed loop through a pin) sees the lag; bound the slice or flush at the next tapped edge for such boards; one instance with several roles (a participant listing roles) instead of state shared through the plugin's globals #later
- [ ] Buffered DAC follow-ups: output reaching the ADC channel on its pin (DACOUTA/ADCINA0), gain mode with the internal ADC reference (`ANAREFxSEL`, `ANAREFx2P5`, `DACCTL.MODE`), VDAC followed while the output holds (sampled at each recompute now), level-triggered load when TBCTR and TBPRD are 0, one-cycle latency of the immediate load, offset trim (`DACTRIM`), power-up and settling time, check against the LaunchPad; analog output tap on the CMPSS DAC (internal, no pin) if a use shows up #later
- [ ] FSI and SPI follow-ups: PIE interrupts (SPI `SPIINT`, FIFO levels; FSI TX/RX INT1/INT2), board-file wiring of SPI peers and FSI nodes (`Spi.peer`, `Tx.sink`, `Rx.receive` have no board-side user yet), F28P65x build of `fsi_spi_loopback`, SPI peripheral mode, FSI CRC/ping watchdog/external trigger/TDM, check on hardware the FSI TX buffer pointer after a frame (modelled: advances by the frame length), core reset values and TXCLK frame durations #later
- [ ] [[M11.5.3 ePWM remaining features]] #M11 #later

- [ ] CMPSS and X-BAR on the F28P65x (12 CMPSS, its own X-BAR layout and input mux table); Output X-BAR and CTRIPOUT sinks, input X-BAR, EPWMBLANK, PWMSYNCSELX sources, COMPLOCK, PGA as comparator input, DAC reference VDAC, hysteresis check against the LaunchPad, comparator response time (21-60 ns) #later
- [ ] ADC: burst mode, repeaters, post-processing blocks (PPB results, limits, event interrupts ADCEVT), GPIO trigger (ADCEXTSOC), differential and 16-bit signalling, timing check against the LaunchPad (trigger latency, result delay) #later
- [ ] [[M13.5 COFF debug information]] #M13 #later
- [ ] Host CAN frames received while the debugger holds the CPU stopped: kernel timestamps map before the resume point, so they are delivered at once and reported late; decide drop vs deliver-without-lag #M13
- [ ] Step with interrupts masked (debugger option, as CCS "step over interrupts") #M13 #later
- [ ] DAP: `disconnect` with `terminateDebuggee: false` after `attach` (detach and let the run go on); every disconnect ends the run for now #M13 #later
- [ ] DAP: `continued` event when the run resumes without a client request (none exists yet) #M13 #later
- [ ] DAP: conditions and hit counts on data breakpoints (ignored), registers of outer stack frames (only the innermost frame has scopes) #M13 #later
- [ ] DAP expressions: assignment operators in the debug console (`x = 3`), `setExpression`, `sizeof`, decay of multi-dimensional arrays (only `a[i][j]` works) #M13 #later
- [ ] DAP: DWARF register numbers of the TI compiler beyond ACC (0), SP (20) and RPC (26): variables held in other registers are unreadable in conditions and log points (and in [[M13.10 DAP variables and expressions]]) #M13
- [ ] CLI: the real-time report (drift, real-time load) is printed in `fast` mode too, without `--can` #later
- [ ] Tooling cleanup: decide whether `tools/isa_audit.zig` still adds value next to `tools/isa_sweep.zig` (both check the decoder against `dis2000`), and whether `tools/ring_bench.zig` folds into `tools/bench.zig` now that the ring buffer is no longer tuned #later
- [ ] Test rig follow-up: tests with their own setup structs (`flash_api.zig`, `flash_api_f021.zig`, `flash_fsm.zig`, `hooks.zig`) and those loading through `loader.Image` (`flash_image.zig`, DAP server) could build on `src/test_rig.zig` #later

- [ ] Flash wait states, prefetch and cache timing #later
- [ ] Throughput follow-ups of [[M7.8 Production application throughput]]: `Cpu` holds the decode cache, block table and block pool inline (~4.3 MB on the main thread stack: any growth overflows the 8 MB stack with a bare SIGSEGV); move them to the heap and enlarge the block table (89 % of block builds are conflicts on the production application, ~3 % host time); native EABI variants (`__c28xabi_cmpull`, `__c28xabi_modull`, `__c28xabi_divull`) for EABI firmware; `MAINDIV` (64-bit divisor) natively #M7
- [ ] CLI: no option can be added to `src/main.zig`: zig_easy_cli's `emitHelp` loops options x fields at compile time and exceeds the 1000 backward-branch quota with one more option (no `@setEvalBranchQuota` there); fix upstream or group options #later
- [ ] Throughput: production bootloader firmware at ~38 MIPS (0.30x real time) bridged to SocketCAN; host tools see a 3x slower device #later
- [ ] Production bootloader acceptance run: flash an application over CAN and check it persists (`--flash_image`) and is started on the next run #M6
- [ ] Protected memory regions (EALLOW, DCSM) with TI behavior on illegal access #later
- [ ] Boot ROM emulation + other boot modes #later
- [ ] CPU2 + IPC #later
- [ ] CLA #later
- [ ] Rest of the C28x / FPU64 / TMU / VCRC instruction set (beyond the `led_blink` subset), in [[M11.4 Full ISA sweep]] #M11
- [ ] C2xLP addressing (AMODE = 1, PAGE0 = 1) and C27x object mode (OBJMODE = 0): rejected, in [[M11.4.4 Addressing modes and compatibility modes]] #M11
- [ ] VCD string vars for enum signals (`cpu.stop_reason` as text, Surfer/GTKWave support to check) #later
- [ ] GPIO: pull-ups, open-drain, input qualification, GPxLOCK, core select (CPU2 pins) #later
- [ ] Simulation CAN backend for GPIO pin events #later
- [ ] PLL lock time, XTAL power-up (X1CNT), DCC live counter registers #later
- [ ] Flash ECC (single-bit correction, uncorrectable error → NMI) #later
- [ ] EEPROM plugin: check write-protect behavior (WP pin, factory area) and ack-poll timing against a real 24AA256UID #later
- [ ] I2C bus reset event for taps: a device reset mid-transaction leaves `i2c.<bus>_busy` set and the logged transaction pending until the next stop #later
- [ ] I2C target mode, SPI/SCI controllers and off-chip models #later
- [ ] I2C: 10-bit addressing, bit counts other than 8, arbitration loss, loopback (DLB) #later
- [ ] I2C: check NACK handling against the LaunchPad (stop generated by STP after NACK, ARDY cleared on the next start, ack-poll count vs the 10-20 measured) #later
- [ ] Example exercising `.switch` jump tables (`rts_math`'s dense switch is not compiled to one at -O4) #later
- [ ] Boot ROM reset handling: POR/XRSn moved from RESC to the boot ROM status word (0x0002), read by `SysCtl_getResetCause` #later
- [ ] NMI sources: clock fail detection, RAM parity / ECC errors, PIE vector fetch error (NMI module in [[M10.9 NMI]]) #later
- [ ] Watchdog: 512 OSCCLK reset pulse, check WDCHK/WDENINT semantics on the LaunchPad #later
- [ ] EALLOW protection of the PIE vector table and other protected interrupt registers (with the EALLOW / DCSM item) #later
- [ ] CPU timers: Timer2 AUXPLLCLK source (needs an AUXPLL model), PCLKCR0 clock gating, FREE/SOFT emulation modes once a debugger halt exists #later
- [ ] CLI: repeatable options in zig_easy_cli, replace the raw argv scan for `--export` / `--vcd` / `--load` #later
- [ ] Program images: TI-TXT / Motorola S-record / hex2000 boot table formats, `--flash_image` region check when the memory map changes (other devices) #later
- [ ] Board presets as `--board <preset name>` without a file #later
- [ ] CAN bus: error-passive transmitter timing (suspend transmission), identical-identifier collisions, FD dynamic stuff bits #later
- [ ] MCAN: CAN FD operation (data phase bit timing, TDC, FD frames received with FDOE = 0 as format errors), test and loopback modes, external timestamp counter (TSCC.TSS = 2), message RAM watchdog, ECC aggregator #later
- [ ] MCAN: check on the LaunchPad the C28x mapping of 16-bit accesses to MCAN registers / message RAM (modelled as byte addresses, half at +2) and the CREL value #later
- [ ] Plugins: CAN node / CAN tap roles in the plugin ABI (reserved descriptor fields) once the CAN bus exists #M5
- [ ] Throughput: `mcan_echo` at ~40 MIPS (0.26x real time) vs 71 MIPS for `led_blink`: MCAN register polling, falls behind real time when bridged to a host interface #later
- [ ] CAN bridge: canzig `pcan` backend (PEAK adapters, Windows) behind `HostBridge`; bit rate option for `--can` buses #later
- [ ] canzig: switch the `../canzig` path dependency to a pinned URL + hash #M5
- [ ] Hooks: CLI access (hook a symbol to a built-in stub, e.g. return a constant) and plugin ABI role for hook handlers #later
- [ ] Hooks: functions called with `LC`/`FFC` (return through `LRET`/XAR7), `double` arguments in R0..R3 under FPU64 #later
- [ ] Flash API: check on the LaunchPad the FSM status (STATCMD) for a protected-sector erase/program (modelled 0x11 = CMDDONE | FAILWEPROT) and commands issued without the flash semaphore (modelled: ignored) #later
- [ ] Flash API: bank erase (`Fapi_issueBankEraseCommand`), OTP programming, `Fapi_issueProgrammingCommand` / `DataOnly512` / `EccOnly64`, FSM suspend, `Fapi_doVerifyBy16bits`, FSM state reset on device reset, CPU time of blank check / verify #later
- [ ] Throughput: CLI run loop ~10% slower than `zig build bench` (call-site codegen), pre-resolved operands in the decode cache #later
- [ ] Production bootloader: `boxupdater flash` over vcan0 fails with `flash_error` on the first segment (0x00086000), check flash API / flash programming path #later
- [ ] Real time: emulation thread preempted on its pinned core sends frames late (32 / 12052 of the production bootloader's frames in 60 s, up to 1.5 ms): SCHED_FIFO when permitted (CAP_SYS_NICE / RLIMIT_RTPRIO), `/dev/cpu_dma_latency`, isolated core; test on a host with privileges #M8
- [ ] Bench: MIPS move by up to 6 % with the placement of code the bench never runs (`mcan_echo` after the trace ring rewrite); `Cpu.run` aligned to 64 bytes, `mcan_echo` still −3 % vs the M8 baseline. Look at hot loop alignment inside `Cpu.run` #later
- [ ] CLI: debug builds panic at start when the run is not paced (`Spool.init` with an empty ring buffer, `ring.zig` asserts `len >= 2`); release builds unaffected #later
- [ ] F021 Flash API (F28004x): FMSTAT error bits (INVDAT when programming a 1 over a 0, CSTAT/PGV/EV), behaviour of commands issued while the FSM is busy (modelled: ignored), `Fapi_issueProgrammingCommandForEccAddresses`, `Fapi_doVerifyBy16bits`, `Fapi_calculateEcc`, OTP programming #later
- [ ] DCAN: loopback / external loopback / silent+loopback test modes, direct message RAM access (TEST.RDA), DMA requests, debug suspend (INITDBG) #later
- [ ] DCAN: check on hardware the byte-peripheral mapping of 16-bit / byte accesses (word address = byte address), BUSY duration, ES read-clear (LEC = 7), IF3 update side effects on NEWDAT / INTPND, acceptance with UMASK = 1 and MDIR = 0 (modelled: data frames to receive objects, remote frames to transmit objects only) #later
- [ ] PIE: check on hardware the vector fetched when the requesting flag or enable was cleared before the fetch (modelled: channel 1 of the group) #later
- [ ] Interrupts: check on hardware the entry latency when the interrupt is taken during a multi-cycle instruction (modelled: 14 cycles charged at the instruction boundary), the DBGSTAT word saved by the context save (modelled: 0), `INTR INTx` / `TRAP #1-12` with the PIE enabled (modelled: PIE acknowledge of the group); `INTR EMUINT` not decoded #later
- [ ] FPU: check on hardware the modelled special cases: invalid operations (inf - inf, 0 * inf: +inf), sign of underflowed results (+0), integer-to-float conversions following RNDF32, MAXF32/MINF32 result sanitised (NaN to inf, denormal to +0) when RaH is kept; dump `float_math` on both LaunchPads #later
- [ ] FPU64: check on hardware the modelled cases: `ZERO` / `ZEROA` / `SWAPF` acting on the whole Ra (RaH and RaL), `SAVE` / `RESTORE` shadowing RaH only, `MOV32 RaH,RbL` / `RaL,RbH` without flags, `EINVF64` / `EISQRTF64` / `EINVF32` seeds (8 mantissa bits), `FRACF32` / `FRACF64` of integral values (+0), double division boundary cases (as `DIVF32`) and the register contents between `PREDIVF64` and `POSTDIVF64`, `I64TOF64` / `UI64TOF64` following RNDF64, RNDF64 = 0 results between the largest double and 2^1024 (modelled: infinity); dump `float_math` on the F28P65x LaunchPad #later
- [ ] Illegal-instruction trap for the other hardware cases (invalid addressing modes, 32-bit `@SP` operand, AMODE = 1 with PAGE0 = 1); invalid encodings trap since [[M11.4.8 Decoder strictness and ISA statement]] #later
- [ ] Low-power modes: STANDBY and HALT (LPMCR), wakeup by watchdog / GPIO (WAKEINT) #later
- [ ] Interrupts: check on hardware the RB fields pushed by `PUSH RB` (RE taken as the low 7 bits of the address after the block) and the return address saved by ITRAP (modelled: the word after the illegal opcode) #later
- [ ] Interrupts: check on hardware the modelled peripheral interrupt behaviours: MCANSS_EOI codes (1 = INT0, 2 = INT1), I2C ISRC re-interrupt while a lower-priority source is pending, one CPU timer interrupt per period with TIF left set, DCAN GLB_INT_FLG re-set after GLB_INT_CLR #later
- [ ] MCAN: external timestamp counter and its interrupt (MCANSS IE / IRS, PIE channel 9.12 / 11.12) #later
- [ ] C2xLP flow: check on hardware `XB pma,COND` not taken (SPRU430: PC(21:16) forced to 0x3F, modelled: falls through) and `MACF32 RaH,RbH,mem32,*XAR7++` with registers other than R7H,R3H (modelled: RbH/R(b-1)H then RaH/R(a-1)H) #later
- [ ] TMU1 / IDIV: check on hardware the modelled cases: `IEXP2F32` = 2^-|x| and `LOG2F32` = log2(|x|) (from TI's `math.h` and DCL usage), flags (log2(0): -inf with LVF, `IEXP2F32` underflow: +0 with LUF), STF flags left by the `ABSI*` forms (ZI untouched), division by zero; dump `int_math` on the F28P65x LaunchPad #later
- [ ] Device extensions: FPU64 (and VCU / VCRC) instructions still execute on F28004x; gate them through the device descriptor's `cpu_extensions` as TMU1 / IDIV are #later
- [ ] ISA reference check of modelled cases the semantic table leaves out: `ABORTI` and DBGM, PM shift on `IMPYL P,XT,loc` / `IMPYXUL P,XT,loc`, V of `MAX` / `MIN AX,loc`, RE field of RB after `RPTB`, in [[M11.4.8 Decoder strictness and ISA statement]] #M11
- [ ] VCRC: check on hardware the bit order of the configurable instructions (`VCRCL` / `VCRCH`): modelled after C2000Ware's VCRC library and example (CRCMSGFLIP = 0: least significant bit first), the reverse of SPRUHS1's CRCMSGFLIP description; `VSWAPCRC`, VCRCSIZE reserved bits #later
## Todo

- [ ] [[M16 Debugger and co-simulation UI]] #M16
- [ ] [[M16.6 Source view]] #M16
- [ ] Source view follow-ups of [[M16.6 Source view]]: no click-driven test (checked by screenshots; gutter path exercised through `--break`), DWARF overlay limited to go-to-definition of functions (`c2k/locate`; no colouring of globals/locals/enums, no go-to for variables), disassembly coloured by the assembly lexer instead of decoder operands, no FreeType rasterizer, run to cursor and frame selection not exercised by hand, find highlights only the current match #M16
- [ ] [[M16.7 Debugger panels]] #M16
- [ ] [[M16.8 Layout persistence and commands]] #M16
- [ ] [[M16.10 Peripheral register bitfields]] #M16
- [ ] [[M16.11 CAN log and command panel]] #M16
- [ ] [[M15 Firmware bring-up robustness]] #M15
- [ ] FMI FMU: check the control_loop buck plant FMU against the M14.5 plugin plant (same parameters as `examples/control_loop/plant/BuckPlant.mo`: `r_mohm = 1000`, `dcr_mohm = 10` for the plugin, regulated output within the step latency; R = 1 ohm puts the steady duty at 1/3, where the ePWM3 pulse of the Backlog item shows) #M14
- [ ] FMI FMU: Windows and macOS (start the emulator without POSIX calls, multi-platform archive from one build) and input clocks for inputs that must act at an exact time #M14
- [ ] [[M14 Co-simulation]] #M14
- [ ] Pacing wake-up jitter: waits of `accurate` pacing end up to ~1.3 ms late at any load (0.3 % load image too), so paced `control_loop` sends 1-7 of 497 CAN frames late by up to 1.7 ms over 5 s; look at timer slack, a busy-wait tail before the deadline, scheduling class #M8
- [ ] DAP scripted-client tests: `reuse_address` listen fails under wine (AFD ioctl unsupported, `error.Unexpected`); run on native Windows, skip by `builtin.os.tag` only if it fails there too #M12
- [ ] [[M13.11 Neovim integration and docs]] #M13
- [ ] [[M13.1 DWARF sections and line table]] #M13
- [ ] [[M13 Debugger]] #M13
- [x] [[M12.7 Windows docs and release]] #M12
- [ ] [[M12 Windows support]] #M12
- [ ] [[M11.4.4 Addressing modes and compatibility modes]] #M11
- [ ] F28004x: check against the TRM the reset values modelled without a reference (XTALCR, FBPRDY, FBAC, FRD_INTF_CTRL) #M9
- [ ] [[M9.8 Production bootloader on F28004x]] #M9
- [ ] [[M1.6 Hardware validation]] #M1
- [ ] [[M6.4 Scenario runner]] #M6
- [ ] [[M7.5 Block-threaded interpreter]] #M7
- [ ] [[M7.7 JIT x86-64]] #M7

## In progress

- [ ] [[M16.9 Co-simulation panels]] #M16
- [ ] [[M15.17 Example plant initial state]] #M15
- [ ] [[M14.6 Co-simulation tutorial]] #M14
- [ ] [[M14.5 Plant plugin example and tutorial]] #M14
- [ ] [[M14.4 FMI co-simulation adapter]] #M14
- [ ] [[M11.13 Selective device sync]] #M11
- [ ] [[M12.3 Pacing, clocks and affinity on Windows]] #M12
- [ ] [[M12.2 Platform wake-up layer]] #M12
- [ ] [[M11.4 Full ISA sweep]] #M11
- [x] [[M11.4.1 ISA sweep tool]] #M11
- [ ] [[M8.4 Real-time timing validation]] #M8
- [ ] [[M7.6 Peripheral polling cost]] #M7
- [ ] [[M3.1 ISA coverage audit]] #M3
- [ ] [[M3.2 ISA extension]] #M3
- [ ] [[M7.2 Hot path inlining]] #M7
- [ ] [[M7.3 RPT kernels]] #M7
- [ ] [[M7.4 Step and memory restructure]] #M7

## Done

- [x] [[M7.8 Production application throughput]] #M7
- [x] [[M16.5 Watch panel and view rules]] #M16
- [x] [[M16.4 Plot panel]] #M16
- [x] [[M16.3 UI skeleton]] #M16
- [x] [[M16.2 Live variable sampling]] #M16
- [x] [[M16.1 Watch protocol]] #M16
- [x] [[M15.16 Board-defined analog input scaling]] #M15
- [x] [[M15.15 Driver read of unmapped OTP on one-bank parts]] #M15
- [x] [[M15.14 Plant solver at high Vin over L]] #M15
- [x] [[M15.13 Example plant solver robustness]] #M15
- [x] [[M15.12 F28004x one-bank OTP mapping]] #M15
- [x] [[M15.11 Synchronous bridge plant example]] #M15
- [x] [[M15.10 Reference limit and ramp conformance]] #M15
- [x] [[M15.9 Lockstep analog sampling instants]] #M15
- [x] [[M15.8 I2C read NACK timing]] #M15
- [x] [[M15.7 FMU packing options]] #M15
- [x] [[M15.6 ePWM sync slave event trigger]] #M15
- [x] [[M15.5 TI OTP and factory trims]] #M15
- [x] [[M15.4 Fault post-mortem]] #M15
- [x] [[M15.1 I2C repeat mode conformance]] #M15
- [x] [[M14.7 Scripted CAN traffic]] #M14
- [x] [[M14.3 Lockstep run mode]] #M14
- [x] [[M14.2 Output tap roles]] #M14
- [x] [[M14.1 Analog input plugin role]] #M14
- [x] [[M11.17 Observable-only device events]] #M11

- [x] [[M11.16 Control loop at real time]] #M11
- [x] [[M11.14 ePWM event scheduling cost]] #M11
- [x] [[M11.15 CMPSS and X-BAR idle cost]] #M11
- [x] [[M11.12 Throughput guard and device-heavy bench]] #M11
- [x] [[M11.11 Device identification registers]] #M11
- [x] [[M11.10 Control loop example]] #M11
- [x] [[M11.9 GPIO inputs]] #M11
- [x] [[M11.8 FSI and SPI controller stubs]] #M11
- [x] [[M11.7 CMPSS and XBAR trips]] #M11
- [x] [[M11.6 ADC model]] #M11
- [x] [[M11.5 ePWM model]] #M11
- [x] [[M11.5.2 ePWM dead band and GPIO routing]] #M11
- [x] [[M11.5.1 ePWM trip zone and digital compare]] #M11
- [x] [[M12.6 Windows test and CI]] #M12
- [x] [[M12.5 CLI, files and tooling portability]] #M12
- [x] [[M12.4 CAN host backend on Windows]] #M12
- [x] [[M12.1 Windows cross-compile baseline]] #M12
- [x] [[M13.10 DAP variables and expressions]] #M13
**Complete**

- [x] [[M13.9 DAP source-level debugging]] #M13
- [x] [[M13.8 DAP instruction-level debugging]] #M13
- [x] [[M13.7 DAP transport and session]] #M13
- [x] [[M13.6 Debug run control]] #M13
- [x] [[M13.2 Symbols and function lookup]] #M13
- [x] [[M13.3 Call frame information and unwinder]] #M13
- [x] [[M13.4 Types, variables and locations]] #M13
- [x] [[M11.4.8 Decoder strictness and ISA statement]] #M11
- [x] [[M11.4.7 VCRC]] #M11
- [x] [[M11.4.6 IDIV and TMU1]] #M11
- [x] [[M11.4.5 FPU32 rest and FPU64]] #M11
- [x] [[M11.4.3 C2xLP-era instructions and MAC kernels]] #M11
- [x] RPT kernels: RPT block `MOV` fill/copy forms (native kernels), MAC family (`MAC`, `DMAC`, `QMACL`, `IMACL`) repeated per step; `RPT || VCRC32L/H` is not valid code (cl2000: unrepeatable, C2000Ware uses `RPTB`), in [[M11.4.3 C2xLP-era instructions and MAC kernels]] #M7
- [x] [[M11.4.2 C28x core forms]] #M11
- [x] [[M11.3 FPU32 and TMU gaps]] #M11
- [x] [[M11.2 Integer ISA gaps]] #M11
- [x] [[M11.1 COFF loader and start address]] #M11
- [x] [[M10.9 NMI]] #M10
- [x] [[M10.8 DCAN interrupts]] #M10
- [x] [[M10.7 I2C interrupts]] #M10
- [x] [[M10.6 MCAN interrupts]] #M10
- [x] [[M10.5 Watchdog interrupt]] #M10
- [x] [[M10.4 CPU timer interrupts]] #M10
- [x] [[M10.3 ISR and fault ISA]] #M10
- [x] [[M10.2 Interrupt entry and IRET]] #M10
- [x] [[M10.1 PIE register model]] #M10
- [x] [[M9.7 DCAN controller]] #M9
- [x] [[M9.6 F021 Flash API model]] #M9
- [x] [[M9.5 F28004x device]] #M9
- [x] [[M9.4 Examples per device]] #M9
- [x] [[M9.3 Model variants]] #M9
- [x] [[M9.2 Device peripheral set]] #M9
- [x] [[M9.1 Device descriptor]] #M9
- [x] [[M8.5 Host IO thread]] #M8
- [x] [[M8.1 Wall clock map and pacing]] #M8
- [x] Real time: no blocking output on the emulation thread in paced runs: run text output, pin / bus logs and exports through spools written by a background thread #M8
- [x] Real time: emulation thread pinned to one CPU in paced runs (`--real_time_cpu`), host I/O thread on the other cores #M8
- [x] [[M8.3 Lag reporting]] #M8
- [x] [[M8.2 Timed host CAN traffic]] #M8
- [x] [[M7.1 Throughput baseline and profiling]] #M7
- [x] I2C: repeat-mode transmitter sends the data already in DXR/FIFO before a requested stop, and stops at once when stalled for data (EEPROM page writes lost their last byte) #M4
- [x] I2C: STT set during a transfer is a pending repeated start (EEPROM drivers writing the word address in repeat mode, then switching to read); production bootloader reads its hardware info records from the `eeprom_24xx` plugin #M4
- [x] Production dual-bank bootloader (sealed hex) runs primary loader -> slot A -> live on vcan0: X1CNT counter, VCU CRC-32 subset, production ISA forms (`PUSH/POP ST0/ST1`, IER/IFR masks and moves, `DEC`, `NOT AX`, `ASR AX`, shifts by T, `CMP loc16,#imm`, `MIN/MAX`, `FFC`, `LB *XAR7`, `MOV32 STF`, `PUSH/POP AR1H:AR0H`), erased flash/OTP at start, DCAN init stub, fault exit prints PC and opcode words #M3

- [x] [[M1.1 ELF loader and memory map]] #M1
- [x] [[M1.2 C28x core subset]] #M1
- [x] [[M1.3a Peripheral register model]] #M1
- [x] [[M1.3 Clock and watchdog stubs]] #M1
- [x] [[M1.4 GPIO output]] #M1
- [x] [[M1.5 Cycle-accurate SysCtl_delay]] #M1
- [x] [[M2.1 Trace event bus]] #M2
- [x] [[M2.2 Emulated time base]] #M2
- [x] [[M2.3 VCD writer]] #M2
- [x] [[M2.4 Internal signals in VCD]] #M2
- [x] [[M2.5 Live VCD streaming]] #M2
- [x] [[M3.3 Flash boot]] #M3
- [x] [[M3.4 Device reset]] #M3
- [x] [[M3.5 Watchdog reset]] #M3
- [x] [[M3.6 CPU timers]] #M3
- [x] [[M3.7 Throughput and long runs]] #M3
- [x] [[M4.1 Virtual bus framework]] #M4
- [x] [[M4.2 Board file]] #M4
- [x] [[M4.5 Plugins]] #M4
- [x] [[M4.3 Virtual I2C bus]] #M4
- [x] [[M4.4 I2C EEPROM model]] #M4
- [x] [[M4.6 Bus observation]] #M4
- [x] [[M5.1 CAN bus model]] #M5
- [x] [[M5.2 MCAN controller]] #M5
- [x] [[M5.3 SocketCAN bridge and pacing]] #M5
- [x] [[M6.1 Function call interception]] #M6
- [x] [[M6.2 Flash API model]] #M6
- [x] [[M6.3 Persistent flash and multi-image loading]] #M6

%% kanban:settings

```
{"kanban-plugin":"board","list-collapse":[false,false,false,false]}
```

%%
