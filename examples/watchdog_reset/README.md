# watchdog_reset

Warm resets by the watchdog, with RAM state kept across them. Each boot
arms the next reset, alternating two causes:

| Boot | Reset cause | Time to reset after the watchdog is enabled |
|---|---|---|
| odd (`reset_mode = 0`) | expiry: never serviced | 839 ms |
| even (`reset_mode = 1`) | service before the window opens | 200 ms |

Watchdog clock: INTOSC1 (10 MHz) / 4096 (predivider) / 8 (prescaler) =
305 Hz, so the 8-bit counter overflows after 839 ms. In windowed boots the
window minimum is 128 counts (420 ms): the service issued 200 ms after the
previous one is out of window and resets the device at once.

Exercised:

- `code_start` disables the watchdog; `main` re-enables it in reset mode.
- `boot_record` is declared `__attribute__((noinit))` (section `.TI.noinit`,
  RAMLS6 at 0xB000): the RTS init leaves it alone, so it survives warm
  resets. It is initialized when its magic word is wrong or on a power-on
  reset that is not also a watchdog reset.
- Reset cause read through `SysCtl_getResetCause` (`RESC` + boot ROM
  status), stored, then cleared (`RESCCLR`) since `RESC` flags are sticky
  across warm resets.

At each boot LED4 (GPIO12, active low) flashes `(wd_reset_count % 4) + 1`
times (100 ms on, 100 ms off), then the watchdog is armed. A full cycle of
the four flash counts takes about 4 s.

Same boot and build flags as [`flash_blink`](../flash_blink/README.md).

## Prerequisites

Same as [`led_blink`](../led_blink/README.md#prerequisites).

## Build

```
make
# or, with non-default locations:
make C2000WARE=/path/to/C2000Ware CGT=/path/to/ti-cgt-c2000
```

Produces `watchdog_reset.out`, `watchdog_reset.map` and the `dis2000`
listing `watchdog_reset.dis`. `make clean` removes build outputs.

## Run on the LaunchPad

A watchdog reset goes through the boot ROM, which must branch back to
flash: the boot mode switches must select *boot to flash* (see the
LAUNCHXL-F28P65X user's guide).

1. Connect the XDS110 and create a CCXML target configuration as for
   [`led_blink`](../led_blink/README.md#run-on-the-launchpad).
2. Program the flash, then let the board run free:

   ```
   .venv/bin/c2000db repl --ccxml <path/to/target.ccxml>
   dbg> flash examples/watchdog_reset/watchdog_reset.out
   dbg> quit
   DSS_CCXML=<path/to/target.ccxml> .venv/bin/c2000db reset
   ```

   LED4 repeats 1, 2, 3, 4 flashes, one group per boot.

### Checking the boot record

Reconnect without reprogramming, halt and read the record:

```
.venv/bin/c2000db repl --ccxml <path/to/target.ccxml>
dbg> load examples/watchdog_reset/watchdog_reset.out
dbg> halt
dbg> print boot_record.boot_count
dbg> print boot_record.wd_reset_count
dbg> print boot_record.reset_cause
dbg> print boot_record.reset_mode
dbg> mem 0xB000 12
```

After the first boot, `wd_reset_count == boot_count - 1` and
`reset_cause` has `SYSCTL_CAUSE_WDRS` (0x4) set. Repeat `run` / `halt`:
both counters grow. A power cycle restarts them from 1 and 0.
`expiry_loop_count` is non-zero only when halted in an odd boot, while
waiting for the watchdog to expire.

If the watchdog keeps counting while the CPU is halted, `run` after a long
halt is followed by an immediate reset; the counters stay consistent.

## Emulator view

`watchdog_reset.gtkw` shows GPIO12 and `watchdog.WDCNTR`, zoomed to about
4 s (one cycle of the four flash counts). Watchdog resets restart the run
from 0x80000 with RAM kept; the out-of-window service of even boots does not
reset the device yet, they end on expiry 839 ms later:

```
zig-out/bin/c2000_emulator examples/watchdog_reset/watchdog_reset.out \
    --max_cycles 1000000000 --vcd_signals 'GPIO12,watchdog.*' --export vcd:- \
    | shmidcat | gtkwave -v -I examples/watchdog_reset/watchdog_reset.gtkw
```
