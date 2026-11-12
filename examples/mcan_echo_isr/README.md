# mcan_echo_isr

Interrupt-driven variant of [`mcan_echo`](../mcan_echo/README.md): same MCANA
setup (classic CAN at 500 kbit/s, extended ID filters, RX FIFO 0, TX FIFO) and
same echo with ID + 1, but frames are read by an ISR instead of a polling loop.
The main loop sleeps in `IDLE`.

| Interrupt | Sources (`IE`) | Line | PIE |
|---|---|---|---|
| `INT_MCANA_1` | RX FIFO 0 new message (RF0N), message lost (RF0L), bus-off (BO) | 1 (`ILS`, `ILE`) | 9.10 |

The ISR clears the flags it read, counts lost messages, recovers from bus-off,
drains RX FIFO 0 and echoes every frame, then writes the MCANSS end of
interrupt for line 1 (`MCAN_clearInterrupt(base, 0x2)`) and acknowledges PIE
group 9. A frame received while the ISR drains the FIFO sets RF0N again: the
end of interrupt raises the line once more.

Counters are those of `mcan_echo`, plus `isrCount` (interrupts taken).

F28P65x only (the F28004x has no MCAN).

## Build

```
make
```

## Run in the emulator

```
zig-out/bin/c2kemu examples/mcan_echo_isr/mcan_echo_isr.out --can MCANA:vcan0
```

then, from another terminal:

```
candump vcan0 &
cansend vcan0 12345600#11223344
```

Each accepted frame comes back with ID + 1. With `--stats`, the instruction
count stays in the thousands: the CPU only runs when a frame arrives.
