# Board file

TOML file passed with `--board <file>`. Unknown keys, buses, models and model
parameters are rejected, with the line at fault.

```toml
device = "F28P65x"
preset = "LAUNCHXL-F28P65X"

[clock]
xtal_hz = 20_000_000

[[reset]]
at = "250ms"
source = "xrs"

[gpio]
GPIO7 = 1
GPIO12 = { freq_hz = 1000, duty_pct = 25 }

[[participant]]
bus = "i2c.I2CA"
role = "target"
address = 0x50
model = "eeprom_24xx"
fault = "none"
params = { part = "24AA256UID", file = "eeprom.bin" }
```

## Top level

| Key | Type | Default | Description |
|---|---|---|---|
| `device` | string | the preset's device, else `F28P65x` | emulated device (case-insensitive): `F28P65x`, `F280049`, `F280041` (see [Device support](device-support.md)) |
| `preset` | string | none | board defaults (crystal, device), overridden by the rest of the file |

Presets:

| Name | Device | Crystal |
|---|---|---|
| `LAUNCHXL-F28P65X` | `F28P65x` | 25 MHz |
| `LAUNCHXL-F280049C` | `F280049` | 20 MHz |

## `[analog]`

Voltages on the analog pins, in millivolts; the ADC full scale is 3.3 V. A pin
not listed sits at mid-scale (1650 mV). Keys are ADC channel names (`A0` to
`A15`, `B..`, `C..`, for the ADCs of the device); channels sharing a pin (F28004x
`A2`/`B6`, ...) take the stimulus given to any of them, which can be given once only.
On the F28004x the comparators (CMPSS) read the same pins, through the input mux the
firmware sets (`CMPxHPMXSEL`, ...): a stimulus on `A2` is what ADCA channel 2 converts
and what CMPSS1 compares when its mux selects HP0.

```toml
[analog]
seed = 1                                              # noise generator seed
A0 = 1650                                             # constant
A1 = { from_mv = 0, to_mv = 3300, period = "10ms" }   # repeating ramp
B3 = { table = [["0s", 0], ["1ms", 1000], ["2ms", 500]], noise_mv = 3 }
B4 = { source = "plugin", model = "thermistor", params = { beta = 3950 } }   # plugin
```

| Key | Type | Default | Description |
|---|---|---|---|
| `seed` | integer | `0` | seed of the noise; a run is repeatable for a given seed |
| `<pin>` | integer or inline table | | an integer is a constant, in mV. A table holds one of `mv` (constant), `from_mv` + `to_mv` + `period` (sawtooth, `period` a duration string), or `table` (list of `["time", mV]` pairs by increasing time, linear in between, first and last values held) |
| `noise_mv` | integer | `0` | in a table: peak of the uniform noise added to every sample, whatever the source |
| `source` | string | | in a table: `"plugin"` takes the voltage from a compiled-in [plugin](../how-to/plugins.md#drive-an-analog-pin) with the analog input role |
| `model` | string | required with `source` | plugin name |
| `params` | inline table | `{}` | parameters of the plugin, as for a [participant](#participant) |

## `[gpio]`

Levels applied to GPIO pins from outside the device. A pin the firmware
configures as an input reads that level in `GPxDAT` and `GPxDAT_R`. A pin not
listed reads 0. Keys are `GPIO<n>`, pins the device has; each pin takes one
source, from this table or from a [participant](#participant) on `gpio.GPIO<n>`.

```toml
[gpio]
GPIO7 = 1                                    # constant
GPIO12 = { freq_hz = 1000 }                  # square wave, 50 % duty
GPIO13 = { freq_hz = 50, duty_pct = 25 }
```

| Key | Type | Default | Description |
|---|---|---|---|
| `<pin>` | integer or inline table | | `0` or `1` is a constant for the whole run. A table is a square wave: each period starts high for `duty_pct` percent, then goes low |
| `freq_hz` | integer | required | in a table: frequency in Hz, above 0 |
| `duty_pct` | integer | `50` | in a table: high time in percent of the period, 1 to 99 |

A pin the firmware drives as an output shows its own output, and a pin muxed
to a peripheral output shows that output; the level applies again when the pin
is released.

## `[lockstep]`

What a [lockstep](lockstep.md) master drives and watches. Used with
`--lockstep` only; without it, the inputs sit at their idle level (a pin low,
an analog pin at mid-scale).

```toml
[lockstep]
inputs = ["analog.A2", "gpio.GPIO8"]
outputs = ["gpio.GPIO0", "epwm1.A", "dac.DACA"]
```

| Key | Type | Description |
|---|---|---|
| `inputs` | array of strings | pins the master stimulates: `analog.<pin>` (ADC channel name, as in `[analog]`) or `gpio.GPIO<n>`. A pin takes one source: it cannot also be in `[analog]` or `[gpio]`, nor a participant |
| `outputs` | array of strings | traced signals the master receives, named as in [Traced signals](signals.md) (`gpio.GPIO12`, `epwm1.A`, `dac.DACA`). A name that is not a signal of the device stops the run at startup |

The master addresses inputs and outputs by their index in these lists (the
`bindings` frame carries the names).

## `[identity]`

Device identification registers firmware reads (`SysCtl_getDeviceParametric()`,
device revision, unique ID). Defaults come from the device; every key is
optional.

| Key | Type | Default | Description |
|---|---|---|---|
| `package` | string | `LQFP100` (F28004x), `QFP176` (F28P65x) | package, sets `PARTIDL.PIN_COUNT`. F28004x: `VQFN56`, `LQFP64-Q100`, `LQFP64`, `LQFP100`. F28P65x: `QFP100`, `QFP176`, `BGA169`, `BGA256` |
| `qualification` | string | `TMS` | `TMX`, `TMP` or `TMS` (`PARTIDL.QUAL`) |
| `revision` | integer | `2` (F28004x, revision B), `0` (F28P65x) | `REVID` |
| `uid` | integer | derived from the part | unique ID: 32 bits at `UID_UNIQUE` on F28004x, 64 bits in the DCSM common frame on F28P65x |

The part number (`PARTIDH`) and flash size follow the device. `DC21` (CLB
presence, F28004x) reads 0; the F28P65x `MCUCNFx` registers are plain storage.

## `[clock]`

| Key | Type | Default | Description |
|---|---|---|---|
| `xtal_hz` | integer | the preset's | crystal frequency on X1/X2 in Hz; `0` for no crystal. Required without a preset |

## `[[reset]]`

External reset applied during the run. Repeatable.

| Key | Type | Default | Description |
|---|---|---|---|
| `at` | duration string | required | emulated time of the reset, e.g. `"10s"`, `"250ms"`, `"50us"` |
| `source` | string | `"xrs"` | `"xrs"`: XRSn pin, RAM kept. `"por"`: power cycle, RAM cleared |

## `[[participant]]`

One part on a virtual bus. Repeatable.

| Key | Type | Default | Description |
|---|---|---|---|
| `bus` | string | required | `"i2c.<module>"`, an I2C module of the device (F28P65x: `"i2c.I2CA"`, `"i2c.I2CB"`; F28004x: `"i2c.I2CA"`), `"gpio.GPIO<n>"`, a pin driven by a plugin or tapped, `"gpio"` (taps, with `pins`), `"analog.<output>"` (`DACA`, `DACB` on the F28004x; `DACA`, `DACC` on the F28P65x) or `"analog"` (taps, with `pins`) |
| `model` | string | required | name of a plugin compiled into the emulator (`--list_plugins`) |
| `role` | string | `"target"` (`"input"` on a GPIO pin) | `"target"`: answers at `address`. `"tap"`: observes the bus, the GPIO pins or the analog outputs. `"input"`: drives the pin |
| `pins` | array of strings | | taps on `"gpio"` (`["GPIO0", "GPIO1"]`) or `"analog"` (`["DACA"]`): the pins one instance observes |
| `address` | integer | | targets only: 7-bit I2C address |
| `fault` | string | `"none"` | targets only: `"none"`, `"absent"`, `"nack"`, `"stuck_busy"` |
| `params` | inline table | `{}` | parameters of the model |

`address` and `fault` are refused for taps and for GPIO pins and analog
outputs. `pins` is only for taps on `gpio` and `analog`, and `bus` then names
no pin (a tap on `"gpio.GPIO0"` has none either). An analog output takes taps
only. Pin taps receive the level the board sees on each pin, after the pin mux;
analog output taps receive the voltage of a buffered DAC. See
[plugins](../how-to/plugins.md#observe-pins-and-analog-outputs).
