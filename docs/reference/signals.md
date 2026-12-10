# Traced signals

Signals available to waveform exports (`--vcd`, `--export`), selected with
`--vcd_signals`. Names are `<scope>.<name>`; each scope is a VCD module.
Times are emulated time in picoseconds.

| Signal | Width | Description |
|---|---|---|
| `gpio.GPIO0` .. `gpio.GPIO255` | 1 | pin levels |
| `marker.<symbol>` | 1 | pulse while executing the first instruction of each `--vcd_mark` symbol |
| `clocks.sysclk_hz` | real | SYSCLK frequency |
| `watchdog.WDCNTR` | 8 | watchdog counter |
| `cpu.reset` | | pulse during the first instruction after a device reset, holding its cause |
| `cpu.halted` | 1 | end of run |
| `cpu.stop_reason` | | reason of the end of run |
| `cpu.int_vector` | 5 | CPU vector number of the last interrupt taken (`INTR`, `TRAP` included) |
| `cpu.int_depth` | 8 | nesting depth of interrupt service routines: +1 at each entry, -1 at each `IRET` |
| `pie.INT1` .. `pie.INT12` | 1 | PIE group interrupt request to the CPU, until its vector fetch |
| `epwm1.A`, `epwm1.B` .. `epwm3.*` | 1 | ePWM output levels, before the pin mux |
| `epwm1.INT`, `epwm1.SOCA`, `epwm1.SOCB` .. `epwm3.*` | 1 | ETFLG.INT interrupt request; start-of-conversion pulses (toggling at each pulse) |
| `adca.INT1` .. `adca.INT4`, `adcb.*`, `adcc.*` | 1 | ADCINTFLG bits of each ADC |
| `cmpss1.CTRIPH`, `cmpss1.CTRIPL` .. `cmpss7.*` | 1 | CTRIPH and CTRIPL of each comparator module (F28004x), as selected by `CTRIPHSEL`/`CTRIPLSEL` |
| `dac.DACA`, `dac.DACB` (`DACC` on the F28P65x) | real | voltage driven by each buffered DAC, in microvolts (0 while `DACOUTEN` is 0) |
| `mcana.INT0`, `mcana.INT1`, `mcanb.INT0`, `mcanb.INT1` | 1 | MCAN interrupt lines |
| `cana.INT0`, `cana.INT1`, `canb.INT0`, `canb.INT1` | 1 | DCAN interrupt lines |
| `watch.0` .. `watch.31` | 64 | firmware variables followed live, raw words (see [Watch protocol](watch.md#variable-watches)); not exported to VCD unless selected |
| `analog.<pin>` (`analog.A2`) | real, signed | analog inputs of the board (`[lockstep]` and `[inputs]` inputs, `[analog]` stimuli), in micro-units of the quantity of the pin: µV, or µA and so on with an [`[analog_scale]`](board-file.md#analog_scale). One change per new value, stamped with the time it applies from (the master's stamp); an unchanged value is not repeated. A stimulus that is a function of time (`[analog]` script, plugin) is reported at the conversions that sample it, noise excluded. The slope of a lockstep input is not sampled. Named as the board names the pin (`A2`, not `B6` of the pin group `A2/B6`). The sample stream gives the unit (`V`, `A`) and the scale (1e-6) in [`c2k/watch/sources`](watch.md) |
| `<plugin>.<name>` | real, signed | quantities published by plugins (see [Plugin API](plugin-api.md#signals)) |
| `i2c.<bus>_busy` | 1 | bus between a start and a stop (`I2CA`, `I2CB`; with a board file) |
| `can.<module>_busy` | 1 | a frame (or its error frame) on the wire of the CAN bus of a module (`MCANA`, `CANA`; buses in use only: a `[[can]]` entry, a CAN participant, `--can` or a bound [lockstep](lockstep.md#can-buses) bus) |
| `can.<module>_id` | 29 | identifier of the last frame that won arbitration |
| `i2c.<bus>_address` | 7 | address of the last start |
| `i2c.<bus>_byte` | 8 | last byte |
| `hook.<function>` | | calls of a modelled library function (Flash API) |

Default selection: `gpio.*,marker.*`.

## `cpu.reset` values

| Value | Cause |
|---|---|
| 1 | power-on reset |
| 2 | XRSn pin |
| 3 | watchdog |
| 4 | NMI watchdog |
| 5 | `SIMRESET` CPU1RSn |
| 6 | `SIMRESET` XRSn |

## `cpu.stop_reason` values

| Value | Reason |
|---|---|
| 1 | `ESTOP0` / `ESTOP1` |
| 2 | cycle budget |
| 3 | `--stop_at` |
| 4 | emulation error |
| 5 | `--max_time` |
| 6 | Ctrl-C |
| 7 | the lockstep master left (closed the connection or sent `bye`) |
| 8 | lockstep grant timeout (`--lockstep_timeout`) |
| 9 | `--stop_on_null_exec` |
| 10 | `--watch_write` |

## Selection patterns

Comma-separated globs with `*` and `?`. A pattern without dot is matched
against the signal name (`GPIO12`), a pattern with a dot against scope and
name (`watchdog.*`).
