# dcan_echo_isr

Interrupt-driven variant of [`dcan_echo`](../dcan_echo/README.md): same CANA
message objects (standard range, extended FIFO, extended exact ID, remote
frame answer) and same echo with ID + 1, but frames are read by an ISR. The
main loop sleeps in `IDLE`.

| Interrupt | Sources | PIE |
|---|---|---|
| `INT_CANA0` (CAN line 0) | receive objects 1 to 5 (`RXIE`), error interrupt (`EIE`: bus-off, error passive / warning) | 9.5 |

The ISR reads the cause (`INT0ID`): a receive object is read, echoed, and its
interrupt cleared (`CAN_clearInterruptStatus`); the status cause is cleared by
reading the status register and runs the bus-off recovery. It then clears the
global flag (`CAN_clearGlobalInterruptStatus`) and acknowledges PIE group 9:
with another object still pending, the global flag sets again and the ISR
runs once more.

Counters are those of `dcan_echo`, plus `isrCount` (interrupts taken).

Built for the F28P65x (default) and the F28004x (`make DEVICE=f28004x`).

## Build

```
make                    # F28P65x: dcan_echo_isr.out
make DEVICE=f28004x     # F28004x: f28004x/dcan_echo_isr.out
```

## Run in the emulator

On a virtual CAN interface:

```
sudo ip link add dev vcan0 type vcan && sudo ip link set vcan0 up
zig-out/bin/c2kemu examples/dcan_echo_isr/dcan_echo_isr.out --can CANA:vcan0
```

then, from another terminal:

```
candump vcan0 &
cansend vcan0 150#DEADBEEF
```

For the F28004x build, add a board file holding
`preset = "LAUNCHXL-F280049C"` (`--board`).
