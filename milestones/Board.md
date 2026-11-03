---

kanban-plugin: board

---

## Backlog

- [ ] Flash boot (flash controller wait states) #later
- [ ] CPU Timers + PIE (interrupt-driven blink) #later
- [ ] Protected memory regions (EALLOW, DCSM) with TI behavior on illegal access #later
- [ ] Boot ROM emulation + other boot modes #later
- [ ] CPU2 + IPC #later
- [ ] CLA #later
- [ ] Rest of the C28x / FPU64 / TMU / VCRC instruction set (beyond the `led_blink` subset) #later
- [ ] C2xLP addressing (AMODE = 1, PAGE0 = 1) and C27x object mode (OBJMODE = 0) #later
- [ ] Watchdog counter: expiry and bad WDCHK writes reset the device #later
- [ ] VCD string vars for enum signals (`cpu.stop_reason` as text, Surfer/GTKWave support to check) #later
- [ ] GPIO: pull-ups, open-drain, input qualification, GPxLOCK, core select (CPU2 pins) #later
- [ ] Simulation CAN backend for GPIO pin events #later
- [ ] PLL lock time, XTAL power-up (X1CNT), DCC live counter registers #later
- [ ] CLI: repeatable options in zig_easy_cli, replace the raw argv scan for `--export` / `--vcd` #later

## Todo

- [ ] [[M1.6 Hardware validation]] #M1
- [ ] [[M2.5 Live VCD streaming]] #M2

## In progress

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

%% kanban:settings

```
{"kanban-plugin":"board","list-collapse":[false,false,false,false]}
```

%%
