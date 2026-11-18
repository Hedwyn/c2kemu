# fsi_spi_loopback

SPIA and FSI TX/RX A in loopback, driven by driverlib's polling code. F28004x only.

1. SPIA (16-bit characters, 1 MHz SPICLK, `SPILBK`) sends 8 words through
   `TXBUF` / `RXBUF`, one at a time, then through the 16-word FIFOs.
2. FSITXA sends a 4-word data frame (tag 3, user data 0x5A) to FSIRXA, which is
   in internal loopback; the program polls `FRAME_DONE` on both sides and
   checks the frame type, tag, user data and words.

Every wait is bounded. `spi_status` and `fsi_status` end at 0 when the exchanges
completed and the data matched (one bit per failure otherwise), `spi_received[]`
and `fsi_received[]` hold the last words read back, and `finished` is set when
both are done.

## Build

```
make DEVICE=f28004x     # f28004x/fsi_spi_loopback.out
```

## Run in the emulator

No board file is needed.

```
zig-out/bin/c2kemu examples/fsi_spi_loopback/f28004x/fsi_spi_loopback.out
```

`spi_status` and `fsi_status` read 0 once `finished` is 1.
