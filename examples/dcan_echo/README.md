# dcan_echo

Polled CAN echo on CANA, the DCAN module: classic CAN at 500 kbit/s, standard
and extended IDs. Every frame accepted by a receive message object is sent back
with ID + 1, the same frame format, DLC and data. The board LED (`DEVICE_GPIO_PIN_LED1`)
toggles per echoed frame. No interrupts: the main loop polls the new data flags
(NDAT).

Built for the F28P65x (default) and the F28004x (`make DEVICE=f28004x`).

| Object | Direction | Accepts / sends |
|---|---|---|
| 1 | receive | standard IDs `0x100`..`0x1FF` (ID / mask `0x100` / `0x700`) |
| 2, 3, 4 | receive FIFO | extended IDs `0x123456xx` (ID / mask `0x12345600` / `0x1FFFFF00`) |
| 5 | receive | extended ID `0x18FF1234` only (no mask) |
| 6 | transmit | answers remote frames `0x7E0` with the echo count (4 bytes, little endian) |
| 10 | transmit | echoes, reprogrammed for each frame |

The masks of objects 1 to 4 also check the frame format (MXTD): an extended
frame never matches a standard object and conversely. Other frames are
ignored by the controller.

Controller setup:

- CAN bit clock: SYSCLK (200 MHz on the F28P65x, 100 MHz on the F28004x),
  `CAN_setBitRate` with 20 time quanta per bit.
- FIFO: objects 2 and 3 without EOB, object 4 with EOB. The main loop reads
  objects in increasing order, so FIFO frames come out in reception order.
- Bus-off is recovered by leaving INIT mode.

Counters (volatile globals, read from the debugger):

| Symbol | Meaning |
|---|---|
| `rxCount` | frames read from the receive objects |
| `txCount` | echoes requested |
| `busOffCount` | bus-off events |
| `txErrCount`, `rxErrCount` | snapshot of the TEC / REC error counters |
| `lastRxId`, `lastRxExtended`, `lastRxLen`, `lastRxData` | last received frame |

Built with the flash-linked settings shared by the examples
(`examples/common.mk`, `examples/common/`).

## Build

```
make                    # F28P65x: dcan_echo.out
make DEVICE=f28004x     # F28004x: f28004x/dcan_echo.out
```

## Run in the emulator

On a virtual CAN interface:

```
sudo ip link add dev vcan0 type vcan && sudo ip link set vcan0 up
zig-out/bin/c2kemu examples/dcan_echo/dcan_echo.out --can CANA:vcan0
```

For the F28004x build, with a board file holding
`preset = "LAUNCHXL-F280049C"`:

```
zig-out/bin/c2kemu examples/dcan_echo/f28004x/dcan_echo.out --board f280049.toml --can CANA:vcan0
```

From other terminals:

```
candump vcan0
cansend vcan0 150#DEADBEEF          # object 1
cansend vcan0 12345678#0102         # FIFO
cansend vcan0 18FF1234#AA           # object 5
cansend vcan0 250#AA                # outside every object
cansend vcan0 7E0#R                 # remote frame, answered by object 6
```

`candump vcan0` shows the three accepted frames and their echoes (`151`,
`12345679`, `18FF1235`), no reply to `250`, and the answer to the remote
frame, `7E0#03000000`.

## Run on the LaunchPad

Not checked on hardware. The CANA pins are those of `device.h`
(`DEVICE_GPIO_CFG_CANRXA` / `CANTXA`); on the LAUNCHXL-F28P65X they reach the
on-board transceiver only with the CAN route switch set to it, as for
[`mcan_echo`](../mcan_echo/README.md#wiring).
