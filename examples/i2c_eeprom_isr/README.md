# i2c_eeprom_isr

Interrupt-driven variant of [`i2c_eeprom`](../i2c_eeprom/README.md): same test
against a 24xx serial EEPROM (read the test page, write a new pattern, ack-poll
the write cycle, read back and compare), same status codes in
`eeprom_status`, same wiring.

The I2C FIFOs are on and data moves through interrupts:

| Interrupt | PIE | Sources | ISR |
|---|---|---|---|
| `INT_I2CA_FIFO` (I2CINT2) | 8.2 | TX FIFO level (TXFFINT), RX FIFO level (RXFFINT) | refills the TX FIFO from the transfer buffer; drains the RX FIFO, re-arms the RX level to the bytes still expected |
| `INT_I2CA` (I2CINT1) | 8.1 | NACK, stop condition (SCD), register access ready (ARDY) | reads `ISRC`: NACK sends a stop and marks the transfer failed, SCD / ARDY end it |

The main code starts each transfer, then sleeps in `IDLE` until the ISRs
report it done. Before each write, the TX FIFO is reset: a NACKed transfer
leaves its unsent bytes there. `i2c_basic_isr_count` and `i2c_fifo_isr_count`
count the interrupts taken.

Built for the F28P65x (default) and the F28004x (`make DEVICE=f28004x`).

## Build

```
make                    # F28P65x: i2c_eeprom_isr.out
make DEVICE=f28004x     # F28004x: f28004x/i2c_eeprom_isr.out
```

## Run in the emulator

The emulator must be built with the EEPROM plugin
(`zig build -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig`), and run with a
board file placing it on I2CA:

```
preset = "LAUNCHXL-F28P65X"
[[participant]]
bus = "i2c.I2CA"
address = 0x50
model = "eeprom_24xx"
```

```
zig-out/bin/c2kemu examples/i2c_eeprom_isr/i2c_eeprom_isr.out --board eeprom.toml \
    --max_time 100ms --log_bus 'i2c.*' --log_pins
```

The bus log shows the same transactions as `i2c_eeprom`; the LED turns on
(GPIO12 = 0) once the read-back matches.
