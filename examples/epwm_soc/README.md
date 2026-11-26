epwm_soc

Three ePWM modules, synchronised, counting up-down with TBPRD = 1000.

| Module | Phase (TBPHS) | Outputs | Notes |
|---|---|---|---|
| ePWM1 | 0 | EPWM1A / EPWM1B on GPIO0 / GPIO1 | master: SYNCOUT at counter zero; A high above CMPA (500); B is A inverted, dead band of 10 TBCLK on both edges |
| ePWM2 | 100 | EPWM2A on GPIO2 | loads its phase on the ePWM1 pulse |
| ePWM3 | 200 | EPWM3A on GPIO4 | same |

Each module raises its ADC start-of-conversion A pulse (SOCA) when the counter
reaches the period, prescaled by 2: every second period. ADCA converts on the SOCA of ePWM2 and ADCB on the one of ePWM3;
each end of conversion interrupts, and the ISRs count them in `adca_count` and
`adcb_count`. The main loop waits in `IDLE`.

Built for the F28P65x (default) and the F28004x (`make DEVICE=f28004x`). The
synchronisation setup differs: SYNCOUT selection and SYNCIN source on the
F28P65x, the module chain on the F28004x.

## Build

```
make                    # F28P65x: epwm_soc.out
make DEVICE=f28004x     # F28004x: f28004x/epwm_soc.out
```

## Run in the emulator

```
zig-out/bin/c2kemu examples/epwm_soc/epwm_soc.out --max_time 3ms \
    --vcd epwm_soc.vcd --vcd_signals 'gpio.GPIO0,gpio.GPIO1,gpio.GPIO2,gpio.GPIO4,epwm*.SOCA'
```

With SYSCLK = TBCLK = 200 MHz, a period is 2000 cycles (10 us) and `epwmN.SOCA`
toggles every 4000 cycles. ePWM2 and ePWM3 lead ePWM1 by 100 and 200 cycles
(from the second period: the first one runs before the first
synchronisation pulse). GPIO0 rises 10 cycles after the raw A level, the
rising edge delay; GPIO1 falls at the raw A rise and rises 10 cycles after the raw A fall.
`epwmN.A` and `epwmN.B` give the module outputs before the pin mux.

For the F28004x build, with a board file holding `preset = "LAUNCHXL-F280049C"`
(SYSCLK 100 MHz, periods of 2000 cycles = 20 us):

```
zig-out/bin/c2kemu examples/epwm_soc/f28004x/epwm_soc.out --board f28004x.toml \
    --max_time 20ms --vcd epwm_soc.vcd \
    --vcd_signals 'gpio.GPIO0,gpio.GPIO1,gpio.GPIO2,gpio.GPIO4,epwm*.SOCA'
```
