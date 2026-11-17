# Export and view waveforms

The emulator traces signals during a run: pin levels, watchdog counter, clock
frequency, bus activity. They can be exported as a VCD file and opened in a
waveform viewer such as GTKWave or Surfer. Times are in picoseconds of
emulated time.

## Install a viewer on Windows

GTKWave: the standalone `gtkwave_gtk3_mingw64_standalone.tgz` of the
[nightly release](https://github.com/gtkwave/gtkwave/releases/tag/nightly), or
MSYS2 (`pacman -S mingw-w64-ucrt-x86_64-gtkwave`, run from the UCRT64 shell).
Alternative: [Surfer](https://surfer-project.org/), which has a Windows binary
and opens VCD files directly. `shmidcat`, used by the live view below, is a
Linux tool: on Windows, export to a file and open it after the run.

## Export to a file

```
zig-out/bin/c2kemu examples/led_blink/led_blink.out --vcd blink.vcd --max_time 2s
gtkwave blink.vcd
```

`--vcd <file>` is short for `--export vcd:<file>`. `--export` can be
repeated.

## Select signals

GPIO pins and markers are exported by default. `--vcd_signals` selects
signals by comma-separated globs (`*`, `?`). A pattern without dot matches
the signal name; with a dot, scope and name:

```
zig-out/bin/c2kemu examples/led_blink/led_blink.out --vcd blink.vcd \
    --vcd_signals 'GPIO12,clocks.*,cpu.*' --max_time 2s
```

Available signals are listed in
[Traced signals](../reference/signals.md).

## Mark function entries

`--vcd_mark <symbols>` adds a `marker.<symbol>` signal per symbol
(comma-separated), pulsing when execution reaches it. Markers show where the
firmware is relative to the pins, and measure the time between two calls.

```
zig-out/bin/c2kemu examples/led_blink/led_blink.out --vcd blink.vcd \
    --vcd_mark GPIO_togglePin,SysCtl_delay --max_time 2s
```

Each marker costs a comparison per executed instruction.

## Watch a run live

An export to stdout (`-`) or to a named pipe is a stream: it is written every
`--flush_ms` of wall-clock time (default 50), so that a viewer follows the
run.

=== "Pipe to GTKWave"

    ```
    zig-out/bin/c2kemu examples/led_blink/led_blink.out --max_time 20s \
        --vcd_signals 'GPIO12,marker.*' --vcd_mark GPIO_togglePin \
        --export vcd:- | shmidcat | gtkwave -v -I examples/led_blink/led_blink.gtkw
    ```

    The emulator's own text output goes to stderr, since the VCD takes
    stdout.

=== "Named pipe, two terminals"

    ```
    mkfifo /tmp/blink.fifo
    shmidcat /tmp/blink.fifo | gtkwave -v -I examples/led_blink/led_blink.gtkw
    ```

    ```
    zig-out/bin/c2kemu examples/led_blink/led_blink.out --max_time 20s \
        --vcd_signals 'GPIO12,marker.*' --vcd_mark GPIO_togglePin \
        --export vcd:/tmp/blink.fifo
    ```

    The emulator waits for the reader before starting.

`shmidcat` ships with GTKWave. Closing the viewer stops the export; the
emulator prints `reader gone, export stopped` and finishes its run.

!!! tip

    Give `--max_time` to bound a live view; without it the run goes on until
    Ctrl-C.

## Reuse a view

A GTKWave save file (`.gtkw`) stores the displayed signals and the zoom
level. Two are provided:

| Save file | Shows |
|---|---|
| `examples/led_blink/led_blink.gtkw` | GPIO12 and the `GPIO_togglePin` marker, 20 s |
| `examples/watchdog_reset/watchdog_reset.gtkw` | GPIO12 and the watchdog counter, 4 s |

```
zig-out/bin/c2kemu examples/watchdog_reset/watchdog_reset.out \
    --max_cycles 1000000000 --vcd_signals 'GPIO12,watchdog.*' --export vcd:- \
    | shmidcat | gtkwave -v -I examples/watchdog_reset/watchdog_reset.gtkw
```

Without a save file, GTKWave opens with no signal displayed: add them from
the signal tree and zoom to fit.
