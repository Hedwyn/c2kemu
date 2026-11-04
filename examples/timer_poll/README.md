# timer_poll

LED4 (GPIO12, active low) toggles every 500 ms, i.e. a 1 s blink period,
timed by CPU Timer2 instead of a busy-wait.

Timer2 is clocked by SYSCLK (200 MHz) with a period of 200,000 ticks, so it
overflows every millisecond. The main loop polls the overflow flag (`TIF`),
clears it, increments the global `millis` and toggles the LED every 500
counts. No interrupts are used.

Same boot and build flags as [`flash_blink`](../flash_blink/README.md):
flash-linked, booting from 0x80000.

## Prerequisites

Same as [`led_blink`](../led_blink/README.md#prerequisites).

## Build

```
make
# or, with non-default locations:
make C2000WARE=/path/to/C2000Ware CGT=/path/to/ti-cgt-c2000
```

Produces `timer_poll.out`, `timer_poll.map` and the `dis2000` listing
`timer_poll.dis`. `make clean` removes build outputs.

## Run on the LaunchPad

1. Connect the XDS110 and create a CCXML target configuration as for
   [`led_blink`](../led_blink/README.md#run-on-the-launchpad).
2. Program the flash and run:

   ```
   .venv/bin/c2000db repl --ccxml <path/to/target.ccxml>
   dbg> flash examples/timer_poll/timer_poll.out
   dbg> run
   ```

   LED4 blinks at 1 Hz. Standalone boot as for `flash_blink`.

### Checking the time base

```
dbg> break GPIO_togglePin
dbg> run
dbg> print millis
dbg> run
dbg> print millis
```

`millis` is a multiple of 500 at each stop and grows by 500 between two
stops. Timer2 runs in *stop after next decrement* emulation mode, so it
freezes while the CPU is halted and `millis` does not jump across
breakpoints.

The timer registers (base 0xC10) can be read directly:

```
dbg> mem 0xC10 8
```

Words 0-1: `TIM` (counter, counts down from 199,999), words 2-3: `PRD`
(0x30D3F = 199,999), word 4: `TCR`.
