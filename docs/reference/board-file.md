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

[[can]]
bus = "MCANA"
bit_rate = 500_000
script = "commands.log"
repeat = "100ms"
log = "rx.log"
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

## `[analog_scale]`

Conditioning between a quantity and its ADC pin: a bus voltage behind a divider,
a current behind a sense amplifier with a mid-point offset. A pin with a scale
takes the stimuli of [`[analog]`](#analog) and the [lockstep](lockstep.md) /
[FMI](fmi.md) input in the unit of the quantity, and the pin sees

```
pin_V = offset + quantity * gain        (held to 0 V to 3.3 V)
```

```toml
[analog_scale]
C0 = { unit = "V", full_scale = 893.0, offset = 0.04 }   # divider: 893 V reads 3.3 V
B3 = { unit = "A", gain = 0.0222, offset = 1.78 }        # sense amplifier: 0 A reads 1.78 V
```

| Key | Type | Default | Description |
|---|---|---|---|
| `<pin>` | inline table | | ADC channel name, as in `[analog]`; one scale per pin (channels sharing a pin count as one) |
| `unit` | string | required | `"V"` or `"A"` |
| `gain` | number | | pin volts per unit of the quantity (may be negative) |
| `full_scale` | number | | in place of `gain`: the quantity that puts the pin at 3.3 V, so `gain = (3.3 - offset) / full_scale` |
| `offset` | number | `0` | pin volts for a null quantity, 0 to 3.3 |

A pin without a scale keeps the millivolt form of `[analog]`; the two forms
cannot be mixed on one pin. A pin with a scale and no stimulus still idles at
mid-scale (1.65 V at the pin).

## `[analog]`

Voltages on the analog pins, in millivolts; the ADC full scale is 3.3 V. On a pin with an
[`[analog_scale]`](#analog_scale) the values are in the unit of the quantity and the keys
are `value`, `from` / `to` and `table` values (integers or floats), in place of
`mv`, `from_mv` / `to_mv` and the millivolt table values; `noise_mv` stays at the pin and a plugin
returns micro-units of the quantity. A pin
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
sample_stops = ["analog.A2"]
can = ["MCANA"]
```

| Key | Type | Description |
|---|---|---|
| `inputs` | array of strings | pins the master stimulates: `analog.<pin>` (ADC channel name, as in `[analog]`) or `gpio.GPIO<n>`. A pin takes one source: it cannot also be in `[analog]` or `[gpio]`, nor a participant |
| `outputs` | array of strings | traced signals the master receives, named as in [Traced signals](signals.md) (`gpio.GPIO12`, `epwm1.A`, `dac.DACA`). A name that is not a signal of the device stops the run at startup |
| `sample_stops` | array of strings | analog inputs (listed in `inputs`) the device returns to the master for before each conversion of the pin, so that the master supplies the voltage of the sampling instant. A grant may then end before its time. See [Analog input latency](lockstep.md#analog-input-latency) |
| `can` | array of strings | CAN modules (`"MCANA"`, `"CANA"`) whose bus the master is a node of: it sends frames from time stamps it chooses and receives the frames the device and the scripted nodes send, for masters that model the rest of the network. See [CAN buses](lockstep.md#can-buses) |

The master addresses inputs, outputs and CAN buses by their index in these
lists (the `bindings` frame carries the names). A bound CAN bus uses the bit
rate of the bus (`bit_rate` of a [`[[can]]`](#can) entry, else 500 kbit/s) and
exists in lockstep runs only.

## `[ui]` and `[[component]]`

What the [UI](../how-to/ui.md) of a debug session (`--dap`, `--observable`) drives and draws. Without a UI
the pins sit at their idle level (a GPIO pin low, an analog pin at mid-scale), as for
`[lockstep]`.

```toml
[ui]
inputs = ["analog.A2", "gpio.GPIO8"]

[[component]]
kind = "led"
pin = "GPIO23"
label = "LED1"
```

| Key | Type | Description |
|---|---|---|
| `inputs` | array of strings | pins the UI drives, named as in [`[lockstep]`](#lockstep): `analog.<pin>` (set in the quantity of the pin when it has an `[analog_scale]`, in volts otherwise) or `gpio.GPIO<n>`. A pin takes one source: it cannot also be in `[analog]`, `[gpio]` or `[lockstep]`, nor a participant |
| `can` | array of strings | CAN modules (`MCANA`, `CANA`, ...) the UI shows in its CAN panel and sends frames on, as one more node of their bus. The node is on the bus in every run of the board, a UI attached or not, and acknowledges frames as a CAN tool plugged into the bus would. Not available in lockstep runs |
| `can_db` | string | signal database in KCD (Kayak XML) format, read with the board file (relative paths as for `[[can]]` scripts). The panel names and decodes the frames of its messages and builds frames from signal values. The `<Bus>` of the file named like the module is used, or the only bus of the file. Needs `can` |

The UI sets a value at any time; the emulator applies it at the start of its next run slice,
stamped with the emulated time reached then (a value set while the run is stopped applies
when it resumes). The Inputs panel lists the pins of other sources read-only, with their owner.

`[[component]]` entries are parts of the board the Board panel draws:

| Key | Type | Default | Description |
|---|---|---|---|
| `kind` | string | required | `"led"` (follows its pin), `"button"` (holds its pin at the pressed level while the mouse button is down; the pin is an input of the UI), `"segment7"` (a 7-segment display) |
| `pin` | string | required for `led`, `button` | `GPIO<n>` |
| `pins` | array of strings | required for `segment7` | eight `GPIO<n>`: segments a to g, then the decimal point |
| `label` | string | the pin | name shown next to the part |
| `active_low` | boolean | `false` | lit (or pressed) when the pin is low; a button idles high, a display is a common anode |

LEDs and displays read the pin level from the [sample stream](watch.md), which the panel
subscribes to when it draws them.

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

## `[otp]`

Words of the TI OTP that drivers copy into the ADC trim registers (F28004x;
the F28P65x has no modelled trims). Defaults are representative values, not
those of a given silicon; every key is optional. `Device_cal` and the
driver's `ADC_setVREF` / `ADC_setINLTrim` then load them, and firmware reads
them back in `ADCOFFTRIM`, `ADCINLTRIM2` and `ADCINLTRIM3`.

| Key | Type | Description |
|---|---|---|
| `key` | integer | trimmed-device key (default `0x7700`); any other value makes the driver and `Device_cal` skip the INL trims |
| `adca_offset`, `adcb_offset`, `adcc_offset` | integer | offset trim word of the module: upper byte for the internal 3.3 V reference, lower byte for the other references |
| `adca_inl2`, `adca_inl3` (also `adcb_*`, `adcc_*`) | integer | 32-bit values the INL trims put in `INLTRIM2` / `INLTRIM3` |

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

## `[[can]]`

Scripted node on the CAN bus of a module: the rest of a CAN network (a host
controller, other ECUs) replaying a candump log on the emulated time base.
Repeatable, with any number of nodes per bus. It works in every run mode and
does not need a host interface; the run is the same in a plain and a
[lockstep](lockstep.md) run.

| Key | Type | Default | Description |
|---|---|---|---|
| `bus` | string | required | CAN module of the device: `"MCANA"`, `"MCANB"` (F28P65x), `"CANA"`, `"CANB"` (as the device has them); `"can.<module>"` is accepted too |
| `script` | string | required | candump log file (`(seconds) interface ID#DATA`, as written by `candump -L` and by `--log_bus`), relative to the working directory. CAN FD lines (`##`) are accepted |
| `bit_rate` | integer | `500000` | nominal bit rate of the bus, in bit/s. It belongs to the bus: nodes of the same bus that set it must agree |
| `timing` | string | `"absolute"` | `"absolute"`: the time stamps are emulated times. `"relative"`: relative to the first frame of the file (replay of a capture) |
| `offset` | duration string | `"0s"` | added to every frame time |
| `interface` | string | all lines | replays only the lines of this interface (`can0`) |
| `repeat` | duration string | played once | plays the script again every period (keep-alive frames). Must exceed the time from the first frame to the last |
| `log` | string | none | candump log written with the frames the node receives (from the firmware and from the other nodes), interface field = module name |

Frames are sent in file order, no earlier than their time. A busy bus or a lost
arbitration delays them, and so the following frames. A frame nobody
acknowledges (no controller enabled yet) is sent again, as a CAN controller
would. With `repeat`, a cycle still unfinished when the next one is due is
dropped instead of piling up: the traffic resumes on schedule once the firmware
listens. Nothing reaches the firmware before it enables the controller: a
frame sent earlier is acknowledged by another node, or not at all.

A module nobody uses (no `[[can]]`, no CAN participant, no `--can`) stays
unconnected, as on a bare chip. The bus is shared with `--can` in the same run
(the host interface is one more node) and with `--log_bus 'can.*'`, which logs
every frame of the bus.

## `[[participant]]`

One part on a virtual bus. Repeatable.

| Key | Type | Default | Description |
|---|---|---|---|
| `bus` | string | required | `"i2c.<module>"`, an I2C module of the device (F28P65x: `"i2c.I2CA"`, `"i2c.I2CB"`; F28004x: `"i2c.I2CA"`), `"can.<module>"`, a CAN module (`"can.MCANA"`, `"can.CANA"`), `"gpio.GPIO<n>"`, a pin driven by a plugin or tapped, `"gpio"` (taps, with `pins`), `"analog.<output>"` (`DACA`, `DACB` on the F28004x; `DACA`, `DACC` on the F28P65x) or `"analog"` (taps, with `pins`) |
| `model` | string | required | name of a plugin compiled into the emulator (`--list_plugins`) |
| `role` | string | `"target"` (`"node"` on a CAN bus, `"input"` on a GPIO pin) | `"target"`: answers at `address`. `"node"`: node of a CAN bus. `"tap"`: observes the bus, the GPIO pins or the analog outputs. `"input"`: drives the pin |
| `pins` | array of strings | | taps on `"gpio"` (`["GPIO0", "GPIO1"]`) or `"analog"` (`["DACA"]`): the pins one instance observes |
| `address` | integer | | targets only: 7-bit I2C address |
| `fault` | string | `"none"` | targets only: `"none"`, `"absent"`, `"nack"`, `"stuck_busy"` |
| `params` | inline table | `{}` | parameters of the model |

`address` and `fault` are refused for taps, for CAN buses, and for GPIO pins and
analog outputs. A CAN participant is a plugin sending frames and receiving
those of the other nodes (`node`) or observing every frame (`tap`); its bit
rate is that of the bus (`bit_rate` of a `[[can]]` entry, else 500 kbit/s). `pins` is only for taps on `gpio` and `analog`, and `bus` then names
no pin (a tap on `"gpio.GPIO0"` has none either). An analog output takes taps
only. Pin taps receive the level the board sees on each pin, after the pin mux;
analog output taps receive the voltage of a buffered DAC. See
[plugins](../how-to/plugins.md#observe-pins-and-analog-outputs).
