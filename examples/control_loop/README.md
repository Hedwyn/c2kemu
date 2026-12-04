# control_loop

Current control loop of a three-phase interleaved converter, with the
protections and housekeeping around it. F28004x only.

* **Settings**: kp, ki, current setpoint and a boot counter, kept in an I2C
  EEPROM (0x50, I2CA). Invalid content (blank part) is replaced by defaults,
  and the settings are written back at every boot.
* **Start-up checks**, with the PWM stopped: the ADC offset calibration
  (average of 32 forced conversions of ADCINA2, the current sense, at zero
  current: `zero_level`), then a CMPSS1 self-test, sweeping its DAC down until
  the comparator trips and comparing that code with `zero_level`
  (`selftest_code`, `selftest_status` is 0 when they agree). A failed check
  leaves the converter off (`state` = `STATE_FAULT`).
* **Power stage**: ePWM1 to ePWM3, 50 kHz up-down counting (TBPRD 1000 at
  100 MHz), 120 degrees apart through the synchronisation chain, outputs
  complementary with a dead band of 10 TBCLK on GPIO0 to GPIO5.
* **Control ISR**: ePWM1 starts an ADC conversion of the current sense at each
  counter zero, ADCINT1 interrupts every 20 us. The ISR averages the last 8
  samples (RPTB loop), runs a PI controller in float on a reference modulated
  by a 100 Hz sine (TMU) and loads the same duty in the three modules.
* **Overcurrent**: the CMPSS1 DAC is set 14 A above the zero level; CTRIPH goes
  through the ePWM X-BAR (TRIP7) to the digital compare of the three ePWMs,
  which trip one-shot and force all outputs low, with no software involved
  (`state` becomes `STATE_TRIPPED`; only a reset releases it).
* **Interlock**: GPIO8, active low, sampled by the ISR. Asserted, the duty is
  forced to 0 and the integrator cleared; the loop resumes when it is
  released (`STATE_INTERLOCK`).
* **Telemetry**: the main loop sends CANA frame 0x200 every 10 ms (8 bytes:
  filtered current in 0.01 A, signed, little endian; duty in 1/1000, little
  endian; `state`; boot count; frame counter, little endian). The LED toggles
  with each frame.

## Build

```
make DEVICE=f28004x     # f28004x/control_loop.out
```

## Run in the emulator

The emulator is built with the EEPROM and the button plugins:

```
zig build -Doptimize=ReleaseFast -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig \
    -Dplugin=plugins/test/button.c
```

`board.toml` scripts the plant, which is not modelled: the current sense (A2,
0.1 V/A around a 1.70 V zero level, declared in `[analog_scale]`) reads 0 A
during start-up, 8 A (2.5 V) from 40 ms and rises past the 14 A (3.1 V) trip
level at 90.75 ms. The
interlock is released and the EEPROM is backed by `eeprom.bin` in the working
directory (delete it to start from a blank part).

```
zig-out/bin/c2kemu examples/control_loop/f28004x/control_loop.out \
    --board examples/control_loop/board.toml --max_time 120ms \
    --vcd control_loop.vcd --vcd_mark controlIsr \
    --vcd_signals 'gpio.GPIO0,gpio.GPIO1,gpio.GPIO2,gpio.GPIO4,epwm1.SOCA,cmpss1.CTRIPH,cpu.int_depth,marker.controlIsr'
```

Expected:

* the PWM starts at about 20.7 ms, after the EEPROM write cycle and the
  self-test;
* `marker.controlIsr` pulses every 20 us (19.97 to 20.03 us: the interrupt
  latency varies with the instruction under way); `cpu.int_depth` shows the ISR
  lasting 2.1 to 2.6 us (212 to 257 cycles, 11 to 13 % of the period);
* the rising edges of GPIO0, GPIO2 and GPIO4 are 6.67 us apart (GPIO4 first);
* `cmpss1.CTRIPH` rises at 90.749 ms and all six outputs are low within a few
  cycles; they stay low.

`board_plant.toml` replaces the scripted sense with a model of the power stage
(`plugins/examples/buck_plant.zig`), so that the current is regulated for real;
`run_plant.sh` runs it and `plant.gtkw` shows the plant waveforms
(see the closed-loop tutorial, `docs/tutorials/closed-loop-plant.md`).
`examples/lockstep/` runs the same loop against a plant in a Python master
over a socket (`docs/tutorials/co-simulation.md`). `board_fmu_sync.toml` and
`plant/BuckPlantSync.mo` give the same loop a synchronous half bridge (low gates,
current reversal, dead-time conduction; `docs/how-to/synchronous-plant.md`).

`ui_inputs/` is a LaunchPad driven from the UI (`c2kemu-ui ... --board
examples/control_loop/ui_inputs/board.toml --run`): `ui.toml` makes the current
sense a slider and draws LED1 and a button.

`ui_can/` closes the loop on the plant and opens CANA in the UI CAN panel
(`c2kemu-ui ... --board examples/control_loop/ui_can/board.toml --run`): the telemetry
frame (0x200) is decoded with `control_loop.kcd`, a script sends a 5 A setpoint
command (0x110, 0.1 A, 16 bits little endian) at 30 ms, and the panel sends others
that the regulated current follows.

A button on GPIO8 replaces the constant interlock level (see the tutorial for
the board file): the outputs of the three phases stop within two periods of
the press.

## Throughput

The run is not real time: the emulator executes it at about 0.4x (25 MIPS),
compared with 70 MIPS for a polling loop. With `--can` the run is paced and the
report lists the late frames.
