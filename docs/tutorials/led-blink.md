# LED blink, from source to waveform

This tutorial builds the `led_blink` example, runs it in the emulator and
shows its LED pin toggling in GTKWave.

Before starting:

* [the emulator is built](../getting-started/install.md) in release mode;
* [the TI toolchain is installed](../getting-started/toolchain.md);
* GTKWave is installed:

    === "Debian / Ubuntu"

        ```
        sudo apt install gtkwave
        ```

    === "Fedora"

        ```
        sudo dnf install gtkwave
        ```

    === "Arch"

        ```
        sudo pacman -S gtkwave
        ```

    === "Windows"

        Download `gtkwave_gtk3_mingw64_standalone.tgz` from the
        [GTKWave nightly release](https://github.com/gtkwave/gtkwave/releases/tag/nightly)
        (a standalone build, extract it anywhere), or install it through
        MSYS2 (`pacman -S mingw-w64-ucrt-x86_64-gtkwave`, then run `gtkwave`
        from the UCRT64 shell). If neither works for you, use
        [Surfer](https://surfer-project.org/) (Windows zip on its download
        page) and open `blink.vcd` in it; the save file and the live view
        below are GTKWave-specific.

All commands run from the repository root.

## 1. The firmware

`examples/led_blink/main.c` is a complete program for the LaunchPad. It sets
the system clock to 200 MHz, configures GPIO12 (LED4) as output, then toggles
it every 500 ms with a busy-wait:

```c
void main(void)
{
    SysCtl_disableWatchdog();
    SysCtl_setClock(SYSCLK_CFG);

    GPIO_setPadConfig(DEVICE_GPIO_PIN_LED1, GPIO_PIN_TYPE_STD);
    GPIO_setDirectionMode(DEVICE_GPIO_PIN_LED1, GPIO_DIR_MODE_OUT);
    GPIO_setPinConfig(DEVICE_GPIO_CFG_LED1);

    for(;;)
    {
        GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
        SysCtl_delay(HALF_PERIOD_COUNTS);
    }
}
```

Nothing in it is specific to the emulator: the same image runs on the board.

## 2. Build it

```
make led-blink
```

This builds the emulator and `examples/led_blink/led_blink.out`, the
executable a debug probe would load into the device.

??? note "What the recipe runs"

    ```
    make -C examples/led_blink
    zig build -Doptimize=ReleaseFast
    ```

## 3. Run it

```
zig-out/bin/c2kemu examples/led_blink/led_blink.out --log_pins --max_time 2s
```

The emulator first lists what it loaded (entry point, sections, global
symbols), then the run:

```
run:
cycle         4398 0.000630230002 s: GPIO12 = 1
cycle    100004444 0.500630460002 s: GPIO12 = 0
cycle    200004490 1.000630690002 s: GPIO12 = 1
cycle    300004536 1.500630920002 s: GPIO12 = 0
stopped at 0x0001b1 after 400000003 cycles, 2.000608255002 s (time_limit)
```

`--log_pins` prints one line per pin change: the CPU cycle count, the
emulated time, the pin and its new level. GPIO12 changes every 100,000,046
cycles, which is 500 ms at 200 MHz. The first change comes late in emulated
time for its cycle count (0.63 ms for 4398 cycles): the device starts at
2.5 MHz and only reaches 200 MHz once `SysCtl_setClock` has run.

Without `--max_time`, the run goes on until Ctrl-C or an `ESTOP0`.

## 4. Record a waveform

Run again for 10 s of emulated time and export the pin levels to a VCD file:

```
zig-out/bin/c2kemu examples/led_blink/led_blink.out \
    --max_time 10s --vcd blink.vcd --vcd_mark GPIO_togglePin
```

`--vcd_mark GPIO_togglePin` adds a signal that pulses each time execution
enters `GPIO_togglePin`.

## 5. Open it in GTKWave

```
gtkwave blink.vcd examples/led_blink/led_blink.gtkw
```

`led_blink.gtkw` is a GTKWave save file that puts two signals in the wave
pane:

* `gpio.GPIO12`: a square wave with a 1 s period;
* `marker.GPIO_togglePin`: a pulse just before each edge of GPIO12.

![GTKWave showing GPIO12 and the GPIO_togglePin marker over 10 s](../images/led-blink-gtkwave.png)

Use *Time → Zoom → Zoom Best Fit* to see the whole run. Click two consecutive
edges of GPIO12 with the left and middle mouse buttons: GTKWave shows 500 ms
between the markers.

!!! tip "Opening the file without the save file"

    GTKWave then starts with an empty wave pane, zoomed to a few
    picoseconds. Expand `gpio` in the signal tree, append `GPIO12`, then
    zoom to fit.

## 6. Watch it live

The emulator can stream the VCD to GTKWave while it runs. `shmidcat`, which
ships with GTKWave, feeds it:

```
zig-out/bin/c2kemu examples/led_blink/led_blink.out --max_time 20s \
    --vcd_signals 'GPIO12,marker.*' --vcd_mark GPIO_togglePin \
    --export vcd:- | shmidcat | gtkwave -v -I examples/led_blink/led_blink.gtkw
```

`--export vcd:-` writes the VCD to stdout, and `--vcd_signals` keeps only the
signals of interest. GPIO12 toggles as the run progresses and the trace
grows to the right. Closing GTKWave stops the export; the emulator finishes
its run.

## What next

* Run the same image on a LaunchPad and compare:
  [Compare with real hardware](../getting-started/hardware.md).
* Try `flash_blink`, the same program linked to flash:
  [Boot from flash and program it](../how-to/flash.md).
* Stop at a symbol, change the time budget, print statistics:
  [Control a run](../how-to/run-control.md).
* Export other signals (watchdog counter, clock frequency):
  [Export and view waveforms](../how-to/waveforms.md).
