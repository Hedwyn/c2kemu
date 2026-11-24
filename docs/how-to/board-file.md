# Describe your board

Firmware runs against a board, not a bare chip: the crystal sets its clocks,
other parts sit on its buses, the reset pin can be pulled at any time. The
board file describes that hardware, in TOML, and is passed with
`--board <file>`.

Without a board file, the emulator assumes a LAUNCHXL-F28P65X: F28P65x device,
25 MHz crystal, nothing on the buses. A board file selects the device with the
`device` key (default: the device of its preset, else `F28P65x`).

On-chip configuration (pin muxing, peripheral setup) is not part of the board
file: firmware does it through register writes, as on the device.

## Start from a preset

```toml
preset = "LAUNCHXL-F28P65X"
```

A preset gives the defaults (device, crystal); the rest of the file overrides
them. For a F28004x board:

```toml
preset = "LAUNCHXL-F280049C"   # F280049, 20 MHz crystal
device = "F280041"             # optional: other part, same board defaults
```

## Set the crystal

```toml
[clock]
xtal_hz = 20_000_000    # 0 when the board has no crystal
```

Firmware selecting the crystal as PLL source then gets the SYSCLK that the
real board would give, and emulated time follows it.

## Pull the reset pin during a run

```toml
[[reset]]
at = "250ms"
source = "xrs"          # reset pin

[[reset]]
at = "1s"
source = "por"          # power cycle: RAM is cleared
```

Each `[[reset]]` resets the device at that emulated time. Use it to test
start-up code, reset cause handling, or data that must survive a warm reset.

## Drive GPIO inputs

Without help, an input pin reads 0, so an active-low status line (interlock,
enable) looks asserted. The `[gpio]` table says what each pin carries:

```toml
[gpio]
GPIO7 = 1                                    # pulled up, released
GPIO12 = { freq_hz = 1000 }                  # square wave, 50 % duty
GPIO13 = { freq_hz = 50, duty_pct = 25 }     # high 25 % of each period
```

A number is a constant for the whole run; a table is a square wave starting
high. Firmware reads the level in `GPxDAT` once the pin is an input. Pins not
listed still read 0. For a level that changes in other ways (a button pressed
at a given time, a bouncing contact), a [plugin](plugins.md#drive-a-gpio-pin)
can drive the pin.

Try it with the `gpio_switch` example:

```
c2kemu examples/gpio_switch/gpio_switch.out --board board.toml --log_pins --max_time 20ms
```

## Put a part on an I2C bus

A `[[participant]]` places one part on a bus. This one puts a serial EEPROM
at address 0x50 on I2CA:

```toml
[[participant]]
bus = "i2c.I2CA"
address = 0x50
model = "eeprom_24xx"
params = { part = "24LC256", file = "eeprom.bin" }
```

`model` names what answers at that address. Models are
[plugins](plugins.md) compiled into the emulator; `params` are passed to the
model. The same model can be used any number of times.

Try it with the `i2c_eeprom` example:

```
zig build -Doptimize=ReleaseFast -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig
zig-out/bin/c2kemu examples/i2c_eeprom/i2c_eeprom.out \
    --board board.toml --log_bus 'i2c.*' --log_pins --max_time 2s
```

Each transaction is printed on one line:

```
cycle      3463400 0.019762310002 s: i2c.I2CA: S 0x50 W A 0x01 A 0x00 A P
```

`S` start, `Sr` repeated start, address and direction (`W`, `R`), bytes, `A`
/ `N` acknowledge, `P` stop. A transaction that ends without a stop (firmware
reset the I2C module, e.g. after a timeout; device reset; end of the run) ends
with `abandoned (<reason>)`.

An address without any part gets a NACK, as on a real bus.

## Simulate a faulty part

`fault` changes how a target behaves on the bus, without touching its model:

```toml
[[participant]]
bus = "i2c.I2CA"
address = 0x50
model = "eeprom_24xx"
fault = "nack"
```

| `fault` | Behaviour |
|---|---|
| `none` | default |
| `absent` | as if the part were not populated |
| `nack` | the part never acknowledges |
| `stuck_busy` | the part holds the bus |

This exercises the error paths of a driver (timeouts, retries), which are
hard to trigger on real hardware.

## Script traffic on a CAN bus

A `[[can]]` entry plays a candump log on the bus of a CAN module, as a host
controller or another ECU would, on the emulated time base. It works in any run
mode, with no host interface:

```toml
[[can]]
bus = "CANA"
script = "commands.log"      # (seconds) interface ID#DATA, absolute emulated times
log = "rx.log"               # what the node receives

[[can]]                      # keep-alive: 1F0#AA every millisecond, from 0.5 ms
bus = "CANA"
script = "keepalive.log"
offset = "500us"
repeat = "1ms"
```

`--log_bus 'can.*'` prints every frame of the bus; `--vcd_signals 'can.*'` adds
its activity to the waveforms (`can.<module>_busy`, `can.<module>_id`).
Firmware ignores frames sent before it enables the controller: schedule the
first command after the firmware's startup. `examples/can_script` runs
`dcan_echo` this way, mode and setpoint commands included. Reference:
[`[[can]]`](../reference/board-file.md#can).

## Check the file

Unknown keys, buses, models and model parameters are rejected at startup,
with the line at fault. The [board file reference](../reference/board-file.md)
lists every key.
