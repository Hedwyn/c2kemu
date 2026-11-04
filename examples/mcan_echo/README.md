# mcan_echo

Polled CAN echo on MCANA: classic CAN at 500 kbit/s, extended (29-bit) IDs.
Every frame accepted by the extended ID filters is sent back with ID + 1 and
the same DLC and data. LED4 (GPIO12, active low) toggles per echoed frame.
No interrupts: the main loop polls the RX FIFO 0 fill level.

| Filter | Type | Accepts |
|---|---|---|
| 0 | range | `0x12345600`..`0x123456FF` |
| 1 | classic ID / mask | `0x18FF0000` / `0x1FFF0000` (i.e. `0x18FFxxxx`) |

Standard IDs, other extended IDs and remote frames are rejected by the
controller (global filter), so they never reach the application.

Controller setup:

- MCAN bit clock: SYSCLK 200 MHz / 5 = 40 MHz. Nominal bit timing:
  prescaler 4, 20 time quanta (1 + 15 + 4), sample point 80 %, SJW 4.
- Message RAM: 2 extended filters, RX FIFO 0 of 8 elements (blocking mode),
  TX FIFO of 8 elements, no dedicated buffers, no TX event FIFO, 8-byte
  payload elements.
- Internal timestamp counter, one tick per 16 bit times.
- Bus-off is recovered by leaving INIT mode.

Counters (volatile globals, read from the debugger):

| Symbol | Meaning |
|---|---|
| `rxCount` | frames read from RX FIFO 0 |
| `txCount` | echoes queued in the TX FIFO |
| `txDropped` | echoes lost because the TX FIFO was full |
| `rxLost` | RX FIFO 0 overflow events |
| `busOffCount` | bus-off events |
| `txErrCount`, `rxErrCount` | snapshot of the TEC / REC error counters |
| `lastRx` | last received frame (`MCAN_RxBufElement`) |

Built with the flash-linked settings shared by the examples
(`examples/common.mk`, `examples/common/`).

## Prerequisites

Same as [`led_blink`](../led_blink/README.md#prerequisites), plus:

- A host CAN adapter supported by SocketCAN (e.g. PEAK PCAN-USB, CANable).
- `can-utils` (`cansend`, `candump`).

## Build

```
make
# or, with non-default locations:
make C2000WARE=/path/to/C2000Ware CGT=/path/to/ti-cgt-c2000
```

Produces `mcan_echo.out`, `mcan_echo.map` and the `dis2000` listing
`mcan_echo.dis`. `make clean` removes build outputs.

## Run on the LaunchPad

### Wiring

GPIO4 (TX) and GPIO5 (RX) reach the on-board TCAN332 transceiver only with
the CAN route switch **S4 down** (XCVR); the default (up) routes them to the
BoosterPack headers. The transceiver has no standby pin.

Connect the LaunchPad CAN connector **J14** (CANH, CANL, GND) to the host
adapter. The bus needs a 120 Ω termination at each end: enable the adapter's
termination and add one on the LaunchPad side if the bus has no other node.

### Host side

```
sudo ip link set can0 type can bitrate 500000
sudo ip link set can0 up
candump can0
```

### Target side

```
.venv/bin/c2000db repl --ccxml <path/to/target.ccxml>
dbg> flash examples/mcan_echo/mcan_echo.out
dbg> run
```

### Expected result

From another terminal:

```
cansend can0 12345678#DEADBEEF     # range filter
cansend can0 18FF1234#0102030405060708   # mask filter
cansend can0 12345700#AA           # outside both filters
cansend can0 123#AA                # standard ID
```

`candump can0` shows the two accepted frames and their echoes; the last two
frames get no reply:

```
  can0  12345678   [4]  DE AD BE EF
  can0  12345679   [4]  DE AD BE EF
  can0  18FF1234   [8]  01 02 03 04 05 06 07 08
  can0  18FF1235   [8]  01 02 03 04 05 06 07 08
  can0  12345700   [1]  AA
  can0  123   [1]  AA
```

LED4 toggles twice. Then:

```
dbg> halt
dbg> print rxCount
dbg> print txCount
dbg> print lastRx.id
```

`rxCount` = `txCount` = 2, `lastRx.id` = `0x18FF1234`. `txErrCount` stays 0
while the host adapter acknowledges the frames.
