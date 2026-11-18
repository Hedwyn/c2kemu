# adc_isr

ADC offset calibration with forced conversions, then an ePWM-triggered
conversion handled in an interrupt. The main loop waits in `IDLE`.

1. The converter is configured (`ADC_setVREF` loads the trims from TI OTP) and
   powered up. 32 conversions of ADCIN1 are forced in software (SOC1), each
   waited for through the ADCINT2 flag; their average is left in
   `calibration_offset` (`calibration_status` is 0 once they all completed).
2. ePWM1 counts up with a period of 2000 TBCLK and raises SOCA at every period.
   ADCA SOC0 converts ADCIN0 on it, and ADCINT1 at the end of the conversion
   interrupts through PIE channel 1.1.
3. The ISR (`adc_count`, `adc_result`) toggles the board LED and acknowledges
   the interrupt.

Built for the F28P65x (default) and the F28004x (`make DEVICE=f28004x`).

## Build

```
make                    # F28P65x: adc_isr.out
make DEVICE=f28004x     # F28004x: f28004x/adc_isr.out
```

## Run in the emulator

Inputs come from the board file: ADCIN0 as a ramp, ADCIN1 at 0.825 V.

```toml
preset = "LAUNCHXL-F28P65X"

[analog]
A0 = { from_mv = 0, to_mv = 3300, period = "100us" }
A1 = 825
```

```
zig-out/bin/c2kemu examples/adc_isr/adc_isr.out --board adc.toml --max_time 3ms \
    --vcd adc_isr.vcd --vcd_signals 'gpio.GPIO12,epwm1.SOCA,adca.INT1,cpu.int_vector'
```

With SYSCLK = TBCLK = 200 MHz, the period is 2000 cycles (10 us). `adca.INT1`
rises about 60 cycles after each `epwm1.SOCA` edge (trigger, 15 cycle sampling
window, 42 cycle conversion at ADCCLK = SYSCLK / 4), and the LED toggles at the
same cadence. `calibration_offset` is 1024 (825 mV of 3.3 V, 12 bits).
