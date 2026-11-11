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
| `bus` | string | required | `"i2c.<module>"`, an I2C module of the device (F28P65x: `"i2c.I2CA"`, `"i2c.I2CB"`; F28004x: `"i2c.I2CA"`) |
| `model` | string | required | name of a plugin compiled into the emulator (`--list_plugins`) |
| `role` | string | `"target"` | `"target"`: answers at `address`. `"tap"`: observes the bus |
| `address` | integer | | targets only: 7-bit I2C address |
| `fault` | string | `"none"` | targets only: `"none"`, `"absent"`, `"nack"`, `"stuck_busy"` |
| `params` | inline table | `{}` | parameters of the model |

`address` and `fault` are refused for taps.
