# c2kemu

**Documentation: <https://hedwyn.github.io/c2kemu/>**

Emulator for Texas Instruments C2000 (C28x) devices. It takes executables built
for a C2000 target (`.out` ELF or COFF files from the TI linker) and runs them with
cycle-accurate timing, virtual peripherals and debugger features.

Devices: F28P650DK and F28004x (F280049, F280041), CPU1 only (no CLA)

## Documentation

Online: <https://hedwyn.github.io/c2kemu/> (install, tutorials, how-to guides,
reference, device support).

To run the documentation locally (requires `uvx`):
`uvx zensical serve`

Debugging from Neovim or VS Code (`--dap`): `docs/how-to/debug.md`.

Native UI (`c2kemu-ui`, run controls and live run figures): `docs/how-to/ui.md`.

## Status

The emulator loads an executable (or an Intel hex image, along with other
images) into the emulated device's CPU1 memory map (F28P65x by default) the way a debugger or flash
programmer would (sections copied to their load
addresses, flash included) and executes it on a C28x core model with
per-instruction cycle counts. Flash images start at 0x80000, as after a device
reset in "boot to flash" mode; RAM images and applications linked for a flash
slot behind a bootloader start at their entry point. The
core covers the instructions the compiler emits for the firmware in `examples/`
(C28x, FPU32, FPU64, TMU, fast integer division); `make -C examples audit` checks an
image for missing ones. The peripherals `led_blink` and `flash_blink` use
(watchdog, clock tree and PLL, DCC, GPIO, flash wrapper) are modelled, so both run
their main loop and their LED pin changes are reported with cycle count and
emulated time. Interrupts (PIE), CPU timers, the watchdog, GPIO, I2C, MCAN,
DCAN, SPI, FSI, ePWM, ADC, CMPSS and DAC are modelled; the I2C modules run
controller-mode transfers on virtual I2C buses, where the board file places
off-chip parts (see below). The MCAN and DCAN modules are modelled against
virtual CAN buses, which can be bridged to host CAN interfaces (see below).
Flash, OTP and ROM ignore CPU writes; firmware programs flash through TI's
Flash API, whose functions run as a model of the flash state machine (see
below). CPU2 and the CLA are not emulated; other peripherals are plain memory.
The per-device list is in `docs/reference/device-support.md`.

Device resets (watchdog expiry, service outside the window or wrong `WDCHK`
write, `SIMRESET` writes) restart execution
from the start address without stopping the run: devices and CPU registers go
back to their reset state, RAM is kept (a power-on reset clears it), and `RESC`
holds the reset causes. The number of resets is printed after the run.

## Requirements

* Zig 0.17.0
* Native UI only (`zig build ui`): OpenGL and, on Linux, the X11 and Wayland development packages and `wayland-scanner` (list in `docs/how-to/ui.md`)

## Build and test

```
zig build          # produces zig-out/bin/c2kemu and zig-out/bin/c2kemu-ui
zig build test
zig build bench    # throughput on the example images, release build
```

`zig build bench` runs each example for 2 s of emulated time and reports
executed instructions, emulated MIPS and speed relative to real time
(`zig build bench -- [--cycles <n>] [--board <file>] <image.out>...` for other
images). On a recent x86-64 desktop, busy-wait and FPU code runs at 200-300 MIPS
(real time at 200 MHz), firmware polling a peripheral register at about 180 MIPS.
`examples/tick_poll` is the reference for polled production firmware: free-running
timer, 64-bit tick to millisecond division, MCAN RX FIFO polling.

The F28004x builds of `control_loop`, `epwm_soc` and `adc_isr` are device-bound:
the CPU mostly idles and the time goes into peripheral bookkeeping (ePWM events,
CMPSS, ADC), so they are judged on speed relative to real time rather than MIPS.
Their board files are in `tools/bench_boards`.

* `--stats` adds the device bookkeeping counters of each run: device advances,
  register reads and writes that had to advance a device, and the devices
  advanced more or less often than the others.
* `--check` exits non-zero when an image runs below its floor in
  `tools/bench_floors.txt` (loose, to absorb host noise).

### Profiling

```
perf stat -e cycles,instructions,branches,branch-misses \
    zig build bench -- examples/tick_poll/tick_poll.out
perf record -g zig build bench -- examples/tick_poll/tick_poll.out && perf report
```

Without `perf` (e.g. ptrace attach blocked), run the bench under `gdb -batch`,
send SIGINT from a shell loop (`handle SIGINT stop nopass`) and take `bt 8`
then `continue` per sample: a few hundred samples show where the time goes.

perf follows the child process; the report lists `bench` symbols next to the
short-lived `zig` ones. Host
`cycles / instructions` gives the cost per emulated instruction; branch
misses point at the interpreter dispatch.

## Run the example

`examples/led_blink` is a minimal LED blink firmware for the LaunchPad. Its
`led_blink.out` must exist: see `examples/led_blink/README.md` to build it with
the TI tools.

```
zig build run -- examples/led_blink/led_blink.out --log_pins --max_time 2s
# or, after `zig build`:
zig-out/bin/c2kemu examples/led_blink/led_blink.out --log_pins --max_time 2s
```

The run has no limit by default. It stops after a cycle budget (`--max_cycles`),
after an emulated time (`--max_time`, e.g. `10s`, `250ms`), on an `ESTOP0`, or on Ctrl-C,
which finalizes exports before exiting (a second Ctrl-C kills the process).
`--stop_at <symbol>` stops it when execution reaches that symbol, e.g.
`--stop_at main`. `--stats` prints the executed instructions and the emulation
speed at the end. `--log_pins` prints GPIO
pin changes as they happen, with the cycle count and the emulated time. Time
follows SYSCLK as firmware reconfigures it (2.5 MHz out of reset, 200 MHz for
`led_blink` once the PLL is set up), in picoseconds.

The output lists the emulated device, the entry point, each loaded section with
its word address, size in words and the memory region it lands in, the global
symbols, then each GPIO pin change during the run (with `--log_pins`) and where
the run stopped:

```
device: F28P65x
entry point: 0x000000

sections (words):
  codestart        0x000000 0x000002  RAMM0
  .cinit           0x0001b6 0x000010  RAMM0
  .stack           0x000400 0x0003f8  RAMM1
  ...

global symbols:
  0x00c3f9 main
  ...

run:
cycle         4398 0.000630230002 s: GPIO12 = 1
cycle    100004444 0.500630460002 s: GPIO12 = 0
cycle    200004490 1.000630690002 s: GPIO12 = 1
cycle    300004536 1.500630920002 s: GPIO12 = 0
stopped at 0x0001b1 after 400000003 cycles, 2.000608255002 s (time_limit)
```

Sections and symbols match the linker map, `examples/led_blink/led_blink.map`.

## Run from flash

`examples/flash_blink` is `led_blink` built as production firmware: linked to
flash, `-O4`, RAM functions copied at boot by the C runtime. Build it with
`make -C examples/flash_blink` (TI tools, see `examples/flash_blink/README.md`).

```
zig-out/bin/c2kemu examples/flash_blink/flash_blink.out --log_pins --max_time 2s
```

The image programs flash at 0x80000, so execution starts there, as after a
device reset with the boot pins on "boot to flash". `--boot flash|app|<address>`
forces the start address (default `auto`: 0x80000 when the image programs it,
the image's entry point otherwise). An application linked for another flash
address runs without its bootloader with `--boot app`, from the device's reset
state: watchdog enabled, clocks at reset values (see
`docs/how-to/run-control.md`).

```
device: F28P65x
entry point: 0x080000

sections (words):
  codestart        0x080000 0x000002  FLASH_BANK0
  .cinit           0x0805b8 0x000010  FLASH_BANK0
  .binit           0x0805c8 0x000008  FLASH_BANK0
  .stack           0x000400 0x0003f8  RAMM1
  .data            0x00a800 0x000008  RAMLS5
  .TI.ramfunc      0x00c000 0x000095  RAMD0
  .text            0x0800a0 0x000515  FLASH_BANK0
  ...

run:
cycle         4302 0.000897880002 s: GPIO12 = 1
cycle         4383 0.000898285002 s: GPIO12 = 0
cycle    100004405 0.500898395002 s: GPIO12 = 1
cycle    200004427 1.000898505002 s: GPIO12 = 0
cycle    300004449 1.500898615002 s: GPIO12 = 1
stopped at 0x00c091 after 400000000 cycles, 2.000876370002 s (time_limit)
```

Sections are listed at their run address: `.TI.ramfunc` runs from RAMD0 but is
loaded in flash (0x80008); `_c_int00` copies it through the `.binit` table
before `main`. The first two GPIO12 changes are the LED pin set up (driven off,
then on by the first toggle). The half period then matches `led_blink`:
500 ms at 200 MHz. CPU writes to flash, OTP or ROM are ignored; their count is
printed after the run when non-zero.

## Flash programming

Firmware linking TI's Flash API library (`Fapi_*`) erases and programs flash
in the emulator: the library functions are not executed but replaced by a
model of the flash state machine (F28P65x Flash API v3, F28004x F021 Flash
API). Erase sets a sector to 0xFFFF, program ANDs data into flash, and the
state machine stays busy for the datasheet's typical durations. On the
F28P65x, sectors stay write/erase protected unless enabled with
`Fapi_setupBankSectorEnable`, and commands are ignored while CPU1 does not
hold the flash pump semaphore (`IPC_claimFlashSemaphore`). ECC is not
modelled.

```
zig-out/bin/c2kemu examples/flash_program/flash_program.out --max_time 100ms --log_pins
```

```
run:
flash API model: 11 functions hooked (hook.*)
cycle        13065 0.004403080002 s: GPIO12 = 1
cycle      3064156 0.019658535002 s: GPIO12 = 0
stopped at 0x00c551 after 19132450 cycles, 0.100000005002 s (time_limit)
```

The LED turns on once the sector is erased, programmed and verified. Each
call to a hooked function is published on the trace bus as `hook.<function>`.

### Persistent flash

`--flash_image <file>` keeps flash and OTP content across runs, as on a
device: the file is restored before the program images are loaded and saved
at the end of the run (created when missing). What firmware programs is then
still there on the next run, e.g. sector 0 of bank 2 after `flash_program`:

```
zig-out/bin/c2kemu examples/flash_program/flash_program.out --max_time 30ms --flash_image flash.bin
zig-out/bin/c2kemu examples/flash_blink/flash_blink.out --flash_image flash.bin --max_time 2s
```

Program images loaded in the run are written into the file too. RAM is not
kept. Without a file (or with a new one), flash and OTP start erased (0xFFFF),
as on a fresh device. The file holds every flash and OTP region of the memory map
(`C2KFLASH`, then per region its start address and length in words, then the
words, little-endian).

## Program images

Besides the program, `--load <file>` loads other images after it, in order
(repeatable), e.g. a bootloader and its application. Images are executables
(ELF, or COFF from `--abi=coffabi` builds) or Intel hex files as produced by
`hex2000 --romwidth=16 --memwidth=16 -i` (word addresses, most significant
byte first); `make` in the flash-linked examples produces one
(`examples/flash_blink/flash_blink.hex`). Ranges written by several images
are reported, the last image loaded wins:

```
zig-out/bin/c2kemu examples/flash_blink/flash_blink.hex --load examples/led_blink/led_blink.out --max_time 2s
```

The program gives the start address (`--boot`): an Intel hex image without
start address record needs to program 0x80000 or run with `--boot flash` or
`--boot <address>`. Symbols (`--stop_at`, `--vcd_mark`, Flash API functions)
come from the first executable; in a COFF one, C names are found without the
`_` prefix the COFF ABI adds (`--stop_at main` finds `_main`).

## Board file

`--board <file>` describes the hardware around the device, in TOML: device,
crystal frequency, external resets, parts on the virtual buses. Without it, the
emulator assumes a LAUNCHXL-F28P65X (F28P65x, 25 MHz crystal) and no external
parts; `preset = "LAUNCHXL-F280049C"` selects a F280049 with a 20 MHz crystal.

```toml
preset = "LAUNCHXL-F28P65X"      # defaults, overridden by the file

[clock]
xtal_hz = 20_000_000             # 0 for no crystal

[[reset]]
at = "250ms"                     # emulated time
source = "xrs"                   # xrs (XRSn pin, default) or por (power cycle)

[[participant]]
bus = "i2c.I2CA"                 # i2c.I2CA, i2c.I2CB
role = "target"                  # target (default) or tap
address = 0x50                   # targets only
model = "<model>"
fault = "none"                   # none, absent, nack, stuck_busy
params = { }                     # model parameters
```

Unknown keys, buses, models and model parameters are rejected with the
offending line. No native model exists yet: models come from plugins. Without a
part at the addressed I2C address, the I2C module sees a NACK.

### Bus traffic

`--log_bus <globs>` prints the transactions of the selected board buses
(comma-separated globs, e.g. `i2c.*`), one line per transaction, stamped with
the cycle count and emulated time of its start:

```
cycle      3463400 0.019762310002 s: i2c.I2CA: S 0x50 W A 0x01 A 0x00 A P
```

`S` start, `Sr` repeated start, address and direction (`W`, `R`), bytes, `A` /
`N` acknowledge (by the target on writes, by the controller on reads), `stuck`
when a target holds the bus, `P` stop, `abandoned (<reason>)` for a transaction
that ends without a stop (module reset by firmware, device reset, end of the
run). Bus activity is also traced for waveform
exports (`i2c.*` signals, below).

## Host CAN interfaces

`--can <module>:<interface>` (comma-separated for several) bridges a CAN
module (MCAN or DCAN, e.g. `MCANA`, `CANA`) to a Linux SocketCAN interface, virtual (`vcan0`) or a real adapter, so
that firmware exchanges frames with host tools and ECUs:

```
sudo ip link add dev vcan0 type vcan && sudo ip link set vcan0 up
zig build -Doptimize=ReleaseFast
./zig-out/bin/c2kemu examples/mcan_echo/mcan_echo.out --can MCANA:vcan0
cansend vcan0 12345678#DEADBEEF     # candump vcan0 shows the echo, 12345679#DEADBEEF
```

The virtual bus runs at 500 kbit/s. Classic frames only: FD frames of the
virtual bus are not forwarded.

Host traffic runs on wall-clock time. `--real_time_mode` sets how emulated time
follows it:

* `accurate` (default with `--can`): before each slice of emulated time
  (`--real_time_resolution`, default `100us`), the emulator waits until the wall
  clock reaches the end of the slice, then polls the host and runs the slice.
  Emulated time stays within one slice behind the wall clock. Host frames enter the
  virtual bus at the emulated time of their kernel receive timestamp; frames
  sent to the host leave one slice after their end of frame (the emulation
  freezes until then), so a host round trip takes one slice more than on
  hardware.
* `lazy`: the emulator runs as fast as it can, and freezes only until frames it
  sends to the host are due on the wall clock (end of frame). It reads the host
  every `--real_time_resolution` of emulated time. Host frames are
  timed as in `accurate` mode while the emulator is behind the wall clock;
  ahead of it, they are delivered as soon as they are read, late by how far it
  ran ahead (reported after the run). Suited to firmware mostly sending.
* `fast` (default without `--can`): no pacing, the emulator runs as fast as it
  can. Host frames enter the virtual bus when they are read (every million
  cycles, 5 ms at 200 MHz), frames are sent as soon as they end. With `--can`, the
  emulator and the host run on unrelated clocks (warning printed).

When the emulator is slower than real time, emulated time falls behind; the
drift, the number of late slices, the largest lag and the real-time load (share
of wall-clock time not spent waiting: the headroom left to keep up) are printed
after the run. Host frames handled past their due time (sent after it on the
wall clock, or delivered after it in emulated time in `accurate` mode) have
wrong timing as seen by the host: they are counted in the run report, and
warned about as they happen (the first one at once, then at most one summary per
second while frames stay late).

In `lazy` and `accurate` modes the emulation thread is pinned to one CPU
(`--real_time_cpu <n>`, default: the CPU it starts on; `none` to leave it to the
scheduler): moved between cores, it ran up to 2.4x slower for hundreds of
milliseconds. Host sockets belong to an I/O thread running on the other cores;
in `accurate` mode it never sleeps, so that mode takes two cores. Text output
and exports are written by a background thread, so that a slow terminal or
viewer does not hold the emulation back.

### Choosing a mode

Measured with `mcan_echo` bridged to `vcan0`, 1 kHz host requests, on a desktop
host (`delay` = request to echo on the host, minus the echo's own frame time
and firmware reaction):

| | `lazy` | `accurate` 20 us | `accurate` 100 us | `accurate` 1 ms |
|---|---|---|---|---|
| extra response delay | run-ahead (up to ~1 s) | 20 us | 100 us | 1 ms |
| response jitter (p97 − p1) | > 100 us | ~13 us | ~13 us | ~13 us |
| real-time load | ~79 % | ~57 % | ~56 % | ~55 % |

* `accurate` keeps request / response timing exact up to the constant delay of
  one slice. The resolution barely changes the load: smaller slices only cost
  more waits.
* `lazy` suits firmware mostly sending: replies to the host come late by the
  run-ahead, and host frames read during a run-ahead reach the firmware all at
  once, which can overflow its receive FIFO (about 3 requests in 4 echoed in the
  test above).
* The emulation thread being preempted (other tasks on its core) still sends
  frames late, by up to ~2 ms: 0.3-1 % of the frames on a desktop. Real-time
  scheduling or an isolated core would avoid it; both need privileges.

`tools/realtime_check.py` measures these numbers on the current host (`vcan0`
and can-utils required, skipped otherwise) and checks them against thresholds:

```
python3 tools/realtime_check.py                     # mcan_echo, cangen bursts, per mode
python3 tools/realtime_check.py --runs accurate:100us --count 7000
python3 tools/realtime_check.py --scenario passive --image fw.hex --duration 60 -- --board board.toml
```

The `passive` scenario runs firmware sending on its own: period and jitter per
identifier, no frame sent late.

## Plugins

Plugins are bus participants written by users, in Zig, C or C++, compiled into
the emulator and instantiated by name from board files (`model = "<name>"`):

```
zig build -Dplugin=path/to/my_part.c -Dplugin=path/to/sniffer.zig
zig-out/bin/c2kemu --list_plugins
```

Each `-Dplugin` is one `.zig`, `.c` or `.cpp` file, relative to the invocation
directory. All languages share one C ABI: `include/c2k_plugin.h` for C/C++
(define the descriptor with `C2K_PLUGIN_DESCRIPTOR`), the `c2k_plugin` module
for Zig (declare `pub const descriptor: c2k_plugin.Plugin`). A descriptor gives
the plugin name, ABI version, `create(host, role)` / `destroy` and the callbacks
of each supported role (I2C target, I2C tap, GPIO input, analog input, pin tap, analog output tap). `create` reads the participant's
`params` through the host; unread parameters are rejected as unknown.
`plugins/test/registers.zig` (with C and C++ versions) is a reference.

Plugins shipped with the emulator:

* `plugins/eeprom_24xx/eeprom_24xx.zig` (`eeprom_24xx`): 24xx serial EEPROM
  (24LC64, 24LC256, 24LC512, 24AA256UID with its factory EUI-48 / EUI-64 /
  serial number), page write, ack polling during the write cycle, write
  protection, contents kept in a backing file across runs:

  ```toml
  [[participant]]
  bus = "i2c.I2CA"
  address = 0x50
  model = "eeprom_24xx"
  params = { part = "24AA256UID", file = "eeprom.bin", serial = 0x1234 }
  ```

Limits: one source file per C/C++ plugin (Zig: root file and its relative
imports), no extra link libraries, C++ needs C++20 and its exceptions must not
escape callbacks, callbacks must not block.

## Waveform export

Traced signals (GPIO pin levels) can be exported as a VCD file, for waveform
viewers such as GTKWave or Surfer:

```
zig-out/bin/c2kemu examples/led_blink/led_blink.out --vcd blink.vcd --max_time 2s
gtkwave blink.vcd
```

`--export <kind>:<target>` selects an export backend and its destination, a file
path or `-` for stdout (the emulator's own text output then goes to stderr). It can
be repeated; `--vcd <file>` is short for `--export vcd:<file>`. Only `vcd` exists
for now. Times are in picoseconds, one VCD module per signal scope:

| Signal | |
|---|---|
| `gpio.GPIO0` .. `gpio.GPIO255` | pin levels |
| `marker.<symbol>` | pulse while executing the first instruction of each `--vcd_mark` symbol |
| `clocks.sysclk_hz` | SYSCLK frequency (real) |
| `watchdog.WDCNTR` | watchdog counter (8 bits) |
| `cpu.reset` | pulse during the first instruction after a device reset, holding its cause: 1 = POR, 2 = XRSn, 3 = watchdog, 4 = NMI watchdog, 5 = SIMRESET CPU1RSn, 6 = SIMRESET XRSn |
| `cpu.int_vector`, `cpu.int_depth` | CPU vector number of the last interrupt taken (5 bits), nesting depth of interrupt service routines (8 bits) |
| `mcana.INT0`, `mcana.INT1`, `mcanb.INT0`, `mcanb.INT1` | MCAN interrupt lines (IR & IE, routed by ILS, enabled by ILE) |
| `cana.INT0`, `cana.INT1`, `canb.INT0`, `canb.INT1` | DCAN interrupt lines (INT0ID / INT1ID, routed by IP_MUX21, enabled by CTL.IE0 / IE1) |
| `i2c.<bus>_busy`, `i2c.<bus>_address`, `i2c.<bus>_byte` | with a board file: bus between a start and a stop, address of the last start (7 bits), last byte (8 bits), for I2CA and I2CB |
| `cpu.halted`, `cpu.stop_reason` | end of run; reason 1 = ESTOP0, 2 = cycle budget, 3 = `--stop_at`, 4 = emulation error, 5 = `--max_time`, 6 = Ctrl-C |

Pins and markers are exported by default. `--vcd_signals` selects signals by
comma-separated globs instead (`*` and `?`, matched against the name, or against
scope and name when the pattern has a dot), e.g.:

```
zig-out/bin/c2kemu examples/led_blink/led_blink.out --vcd blink.vcd \
    --vcd_mark GPIO_togglePin --vcd_signals 'GPIO12,marker.*,clocks.*,cpu.*' --max_time 2s
```

`--vcd_mark` takes comma-separated symbols. Each marker costs a PC compare per
instruction, for the whole run.

### Live view

Exports to stdout or to an existing named pipe are streams: they are written out
every `--flush_ms` of wall-clock time (default 50 ms), with a timestamp even when
nothing changed, so that a viewer follows the run as it goes. Plain files are
written when their buffer fills. Opening a named pipe waits for its reader. If the
reader goes away, the export stops and the run carries on.

#### LED blink in GTKWave

Needs `gtkwave` and `shmidcat`, which ships with it. Build in release mode, the
debug build runs too slowly to follow:

```
zig build -Doptimize=ReleaseFast
zig-out/bin/c2kemu examples/led_blink/led_blink.out --max_time 20s \
    --vcd_signals 'GPIO12,marker.*' --vcd_mark GPIO_togglePin \
    --export vcd:- | shmidcat | gtkwave -v -I examples/led_blink/led_blink.gtkw
```

`--max_time 20s` takes about 25 s of wall-clock time; the run
is unbounded without it. The
emulator's own text output goes to stderr since the VCD takes stdout.

`examples/led_blink/led_blink.gtkw` is a GTKWave save file that adds GPIO12 and
the `GPIO_togglePin` marker to the wave pane and zooms out to about 20 s.
Without it GTKWave starts with no signal shown and a view a few picoseconds
wide, which looks empty: add the signals from the SST tree and use *Zoom Fit*.
GPIO12 toggles every 0.5 s of emulated time, the trace grows as the run goes.

The same with a named pipe, emulator and viewer in separate terminals:

```
mkfifo /tmp/blink.fifo
shmidcat /tmp/blink.fifo | gtkwave -v -I examples/led_blink/led_blink.gtkw
zig-out/bin/c2kemu examples/led_blink/led_blink.out --max_time 20s \
    --vcd_signals 'GPIO12,marker.*' --vcd_mark GPIO_togglePin --export vcd:/tmp/blink.fifo
```

Closing GTKWave before the end of the run stops the export; the emulator prints
`export vcd:...: reader gone, export stopped` and finishes the run.

The tests also use `examples/led_blink/led_blink.dis`, the `dis2000` listing
produced by the example's Makefile, to cross-check the instruction decoder.

## License

The emulator is licensed under the LGPL-3.0 (`LICENSE`, `COPYING`, `NOTICE`).
The plugin API headers are MIT, and plugins can be closed source. Files under
`examples/` are not LGPL: MIT, except the linker script, which is derived from
C2000Ware (BSD-3-Clause, see `examples/NOTICE`).

Not affiliated with, nor endorsed by, Texas Instruments.
