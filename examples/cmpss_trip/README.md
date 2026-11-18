# cmpss_trip

Comparator subsystem (CMPSS) self-test, then an analog trip of an ePWM.
F28004x only.

1. The self-test of CMPSS1 to CMPSS3 takes the pin of each module (HP0: A2, A4,
   B2) as positive input. It sweeps the high DAC down from full scale until the
   high comparator trips, then the low DAC up from zero until the low comparator
   trips, polling `COMPSTS` through the digital filter. The DAC codes it stops
   at are in `high_trip_code[]` and `low_trip_code[]`; `selftest_status` is 0
   once every sweep terminated.
2. ePWM1A is a square wave (period 2000 TBCLK, set at zero, cleared at CMPA).
   CMPSS4 compares pin B4 with a DAC at mid-scale; its CTRIPH goes through the
   ePWM X-BAR (TRIP7) to the digital compare of ePWM1, whose DCAEVT1 forces
   output A low in a one-shot trip. `trip_seen` is set when the trip zone flag
   rises.

## Build

```
make DEVICE=f28004x     # f28004x/cmpss_trip.out
```

## Run in the emulator

The comparator inputs come from the board file: three constant pins for the
self-test, and a late ramp on B4 that crosses the DAC at 60.5 ms.

```toml
preset = "LAUNCHXL-F280049C"

[analog]
A2 = 1000
A4 = 1500
B2 = 2000
B4 = { table = [["0s", 0], ["60ms", 0], ["61ms", 3300]] }
```

```
zig-out/bin/c2kemu examples/cmpss_trip/f28004x/cmpss_trip.out --board cmpss.toml \
    --max_time 65ms --vcd cmpss_trip.vcd --vcd_signals 'epwm1.A,cmpss4.CTRIPH'
```

`high_trip_code` is 1241, 1861 and 2482 (the highest DAC code below each pin
voltage); `low_trip_code` is one code above. `epwm1.A` toggles until
`cmpss4.CTRIPH` rises, within a few cycles of 60.5 ms, and stays low.
