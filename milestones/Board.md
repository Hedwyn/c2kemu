---

kanban-plugin: board

---

## Backlog

- [ ] Flash wait states, prefetch and cache timing #later
- [ ] PIE + interrupt entry/IRET (interrupt-driven blink, timer/MCAN/I2C interrupts) #later
- [ ] Protected memory regions (EALLOW, DCSM) with TI behavior on illegal access #later
- [ ] Boot ROM emulation + other boot modes #later
- [ ] CPU2 + IPC #later
- [ ] CLA #later
- [ ] Rest of the C28x / FPU64 / TMU / VCRC instruction set (beyond the `led_blink` subset) #later
- [ ] C2xLP addressing (AMODE = 1, PAGE0 = 1) and C27x object mode (OBJMODE = 0) #later
- [ ] VCD string vars for enum signals (`cpu.stop_reason` as text, Surfer/GTKWave support to check) #later
- [ ] GPIO: pull-ups, open-drain, input qualification, GPxLOCK, core select (CPU2 pins) #later
- [ ] Simulation CAN backend for GPIO pin events #later
- [ ] PLL lock time, XTAL power-up (X1CNT), DCC live counter registers #later
- [ ] Flash ECC (single-bit correction, uncorrectable error → NMI) #later
- [ ] I2C target mode, SPI/SCI controllers and off-chip models #later
- [ ] Example exercising `.switch` jump tables (`rts_math`'s dense switch is not compiled to one at -O4) #later
- [ ] Boot ROM reset handling: POR/XRSn moved from RESC to the boot ROM status word (0x0002), read by `SysCtl_getResetCause` #later
- [ ] NMI watchdog (NMIWD counter, NMIWDRS reset) #later
- [ ] Watchdog: WDINT to the PIE, 512 OSCCLK reset/interrupt pulse, check WDCHK/WDENINT semantics on the LaunchPad #later
- [ ] CPU timers: Timer2 AUXPLLCLK source (needs an AUXPLL model), PCLKCR0 clock gating, FREE/SOFT emulation modes once a debugger halt exists #later
- [ ] CLI: repeatable options in zig_easy_cli, replace the raw argv scan for `--export` / `--vcd` #later
- [ ] Board: off-chip parts reset on power-on resets (board `por` stimulus → `Bus.reset(.power_on)`), routed through the I2C adapter #M4
- [ ] Board presets as `--board <preset name>` without a file #later
- [ ] Plugins: CAN node / CAN tap roles in the plugin ABI (reserved descriptor fields) once the CAN bus exists #M5
- [ ] Throughput: CLI run loop ~10% slower than `zig build bench` (call-site codegen), `readNeedsSync` for DCC/watchdog status polling, pre-resolved operands in the decode cache #later

## Todo

- [ ] [[M1.6 Hardware validation]] #M1
- [ ] [[M4.3 Virtual I2C bus]] #M4
- [ ] [[M4.4 I2C EEPROM model]] #M4
- [ ] [[M4.6 Bus observation]] #M4
- [ ] [[M5.1 CAN bus model]] #M5
- [ ] [[M5.2 MCAN controller]] #M5
- [ ] [[M5.3 SocketCAN bridge and pacing]] #M5
- [ ] [[M6.1 Function call interception]] #M6
- [ ] [[M6.2 Flash API model]] #M6
- [ ] [[M6.3 Persistent flash and multi-image loading]] #M6
- [ ] [[M6.4 Scenario runner]] #M6

## In progress

- [ ] [[M3.1 ISA coverage audit]] #M3
- [ ] [[M3.2 ISA extension]] #M3

## Done

**Complete**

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

%% kanban:settings

```
{"kanban-plugin":"board","list-collapse":[false,false,false,false]}
```

%%
