# nmi_watchdog

Non-maskable interrupt and NMI watchdog, exercised with the clock fail NMI
flag forced by software (`SysCtl_forceNMIFlags`):

1. First boot (power-on): NMI enabled (`SysCtl_enableNMIGlobalInterrupt`, done
   by the boot ROM on hardware), NMI watchdog period 20,000 SYSCLK cycles.
   - *Handled*: a forced flag enters the NMI handler (vector 18,
     `Interrupt_register(INT_NMI, ...)`), which clears the flags: nothing else
     happens.
   - *Unhandled*: a second forced flag enters the handler, which leaves it
     set. The NMI watchdog counts while it is set and resets the device
     (NMIWDRS) 20,000 cycles later.
2. Second boot (NMI watchdog reset): records the reset cause and the NMI
   shadow flags (`NMISHDFLG`, kept across the reset), turns the board LED on
   and stops.

The boot record (`boot_record`, in `.TI.noinit`) survives the warm reset:
`boot_count`, `nmi_count` (2 after the reset), `nmiwd_reset_count` (1),
`resc` (RESC with `NMIWDRSN` set), `shadow_flags` (clock fail flag).

Built for the F28P65x (default) and the F28004x (`make DEVICE=f28004x`), with
the flash-linked settings shared by the examples.

## Build

```
make                    # F28P65x: nmi_watchdog.out
make DEVICE=f28004x     # F28004x: f28004x/nmi_watchdog.out
```

## Run in the emulator

```
zig-out/bin/c2kemu examples/nmi_watchdog/nmi_watchdog.out --max_time 10ms --log_pins \
    --vcd nmi.vcd --vcd_signals 'gpio.*,cpu.*'
```

The VCD shows `cpu.int_vector` = 18 at both NMIs, then `cpu.reset` = 4 (NMI
watchdog) 100 µs (20,000 cycles at 200 MHz) after the second one; the run
summary reports one device reset. The LED is on after the second boot.
