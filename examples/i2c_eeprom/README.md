# i2c_eeprom

Polled I2C controller talking to an external 24xx serial EEPROM: page write,
ack polling during the internal write cycle, random-address + sequential read
back, compare. Reference target for the emulator's I2C controller and EEPROM
models.

One run, from reset:

1. Read the 64-byte test page at word address 0x0100. Its first byte, plus
   one, seeds the pattern written by this run (`eeprom_run_count`), so each
   run writes different data and the previous run's data is visible.
2. Page write: START, 0x50+W, address high, address low, 64 data bytes, STOP.
3. Ack polling: address-only writes until the device ACKs again
   (`eeprom_ack_polls` counts the NACKed attempts).
4. Random read: address write, repeated START, 0x50+R, 64 bytes, STOP.
5. Compare. LED4 (GPIO12) steady on = pass; 10 Hz blink = failure,
   reason in `eeprom_status`.

I2CA at 100 kHz, 7-bit addressing, FIFO off, no interrupts. Flash-linked
with the shared production flags (`examples/common.mk`).

## Hardware

| EEPROM pin | Connect to |
|---|---|
| VCC | 3.3 V |
| GND | GND |
| SDA | GPIO104 (I2CA SDA) |
| SCL | GPIO105 (I2CA SCL) |
| A0, A1, A2 | GND (address 0x50) |
| WP | GND (writes enabled) |

GPIO104/105 are on the LaunchPad BoosterPack headers (see the
LAUNCHXL-F28P65X user's guide pin map). SDA and SCL need pull-ups to 3.3 V,
typically 4.7 kΩ; most EEPROM breakout modules have them. The internal GPIO
pull-ups enabled by the firmware are too weak to be relied on.

Tested part family: 24LC256 / 24AA256UID (32 KiB, 64-byte pages, 16-bit word
address). Any 24xx device with 16-bit addressing and pages of at least 64
bytes works.

## Prerequisites

Same as [`led_blink`](../led_blink/README.md#prerequisites).

## Build

```
make
```

Produces `i2c_eeprom.out`, `i2c_eeprom.map` and the `dis2000` listing
`i2c_eeprom.dis`. `make clean` removes build outputs.

## Run on the LaunchPad

```
.venv/bin/c2000db repl --ccxml <path/to/target.ccxml>
dbg> flash examples/i2c_eeprom/i2c_eeprom.out
dbg> run
```

Halt (Ctrl-C or a breakpoint) and check the result:

```
dbg> print eeprom_status
dbg> print eeprom_run_count
dbg> print eeprom_ack_polls
```

| `eeprom_status` | Meaning |
|---|---|
| 1 `EEPROM_PASS` | Page written and read back identical |
| 2 `EEPROM_ERR_NACK` | No ACK from 0x50: wiring, address pins, missing pull-ups |
| 3 `EEPROM_ERR_TIMEOUT` | Bus stuck (SDA/SCL held low, no pull-ups) |
| 4 `EEPROM_ERR_WRITE_CYCLE` | Device NACKed for the whole ack-polling window |
| 5 `EEPROM_ERR_MISMATCH` | Read-back differs at `eeprom_mismatch_index` (WP high?) |

`eeprom_ack_polls` is typically 10–20 at 100 kHz (5 ms write cycle).

Buffers: `eeprom_tx` / `eeprom_rx` (one byte per 16-bit word), addresses in
`i2c_eeprom.map`; e.g. `mem 0xA800 64` for `eeprom_rx` in the current build.

Persistence: `restart` + `run` (or a power cycle) a second time;
`eeprom_run_count` is the previous value plus one, which shows that the
previous run's data was read back from the EEPROM.
