# tick_poll

Throughput reference for polled production firmware. Not a hardware demo: it
reproduces the hot loop of a CAN gateway main loop.

CPU Timer2 free-runs (period 0xFFFFFFFF, SYSCLK / 1). Each iteration:

1. extends the 32-bit down-counter to a 64-bit tick count,
2. converts it to milliseconds with a 64-bit division (RTS `__c28xabi_divull`),
3. toggles LED4 every 1000 ms,
4. polls the MCANA RX FIFO 0 status and acknowledges received frames.

MCANA runs at 500 kbit/s with the global filter accepting every frame into RX
FIFO 0. No interrupts.

Counters (volatile globals): `rxCount`, `rxLost`, `statusCount`, `uptimeMs`.

Used by `zig build bench`. Same flash-linked build as the other examples
(`examples/common.mk`).

## Prerequisites

Same as [`led_blink`](../led_blink/README.md#prerequisites).

## Build

```
make
# or, with non-default locations:
make C2000WARE=/path/to/C2000Ware CGT=/path/to/ti-cgt-c2000
```

Produces `tick_poll.out`, `tick_poll.map` and the `dis2000` listing
`tick_poll.dis`. `make clean` removes build outputs.
