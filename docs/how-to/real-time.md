# Choose a real-time profile

The emulator has its own clock: emulated time, derived from the CPU cycle
count. As long as firmware only talks to emulated parts, how fast that clock
runs compared to the wall clock does not matter. It matters once the firmware
talks to the host, e.g. over a [CAN interface](host-can.md): the host
measures timeouts and periods on wall-clock time.

`--real_time_mode` sets how emulated time follows the wall clock.

| Profile | Emulated time | Use it for |
|---|---|---|
| `fast` | as fast as the host allows, unrelated to the wall clock | runs without host interface: tests, CI, waveform captures |
| `lazy` | free-running, held back only when a frame is sent to the host | firmware mostly sending (heartbeats, periodic status) |
| `accurate` | within one slice of the wall clock, all the time | request / response protocols with timeouts (flashing tools, diagnostics) |
| `lockstep` | no wall clock: an external master grants emulated time | co-simulation with a circuit simulator or a test bench (see [Lockstep session](../reference/lockstep.md)) |

The default is `accurate` when a host interface is attached (`--can`), `fast`
otherwise. `--lockstep` selects `lockstep`; it excludes `--can`, which runs on
the wall clock.

```mermaid
flowchart TD
    A{--real_time_mode given?} -- yes --> B[use it]
    A -- no --> C{--can given?}
    C -- no --> F[fast]
    C -- yes --> D[accurate]
    B --> E{fast with --can?}
    E -- yes --> W[warning: emulator and host on unrelated clocks]
```

## `fast`

No pacing. A 10 s run takes as long as the host needs to emulate it, usually
less than 10 s. Results are identical from one run to the next.

With `--can`, frames are still exchanged, but timing seen from the host is
meaningless: a 100 ms firmware period may appear as 40 ms. A warning is
printed.

## `accurate`

Emulated time advances in slices (`--real_time_resolution`, default `100us`).
Before each slice, the emulator waits until the wall clock reaches the end of
the slice, reads the host frames, then runs the slice.

* Host frames reach the firmware at the emulated time they were received.
* Frames sent by the firmware leave one slice after their end of frame: a
  host round trip takes one slice more than on hardware.
* Takes two host cores: one for the emulation, one for host I/O.

```
zig-out/bin/c2kemu fw.out --can MCANA:vcan0 --real_time_resolution 20us
```

A smaller resolution shortens the added delay and barely changes the load.

A frame sent to the host more than `--can_late_tolerance` (default `1ms`) past
its due time is reported late. Warnings read `late since the last warning: N tx
(sent to the host), M rx (delivered to the target)`, at most one per second.
They go through `std.log` (scope `pacing`, level `warn`, stderr), so they can be filtered with `std_options.log_scope_levels`.
Raise the tolerance on a host whose scheduling jitter triggers them.

## `lazy`

The emulator runs ahead of the wall clock and only stops when a frame it
sends is not due yet. Frames leave on time; frames from the host arrive late
by how far the emulator ran ahead, and can arrive in bursts.

Choose it for firmware that sends on its own and does not depend on prompt
replies. It needs one core and leaves the host mostly idle.

```
zig-out/bin/c2kemu fw.out --can MCANA:vcan0 --real_time_mode lazy
```

## `lockstep`

Emulated time only passes when an external master grants it: the master says
"run until `t`", gives the inputs the device sees (pin levels, voltages) and
receives the outputs. Nothing depends on the wall clock, so the run is
repeatable whatever the load of the host, and the emulator waits as long as the
master needs (`--lockstep_timeout`). The price is a round trip per grant: use
the largest step the plant model allows.

```
zig-out/bin/c2kemu fw.out --board board.toml --lockstep 5555
```

The signals the master drives and watches are set in the board file
([`[lockstep]`](../reference/board-file.md#lockstep)); the protocol and its
caveats (one step of latency, time quantised to SYSCLK cycles) are in
[Lockstep session](../reference/lockstep.md).

## Figures

Measured with `mcan_echo` bridged to `vcan0`, 1 kHz host requests, on a
desktop PC:

| | `lazy` | `accurate` 20 us | `accurate` 100 us | `accurate` 1 ms |
|---|---|---|---|---|
| extra response delay | run-ahead (up to ~1 s) | 20 us | 100 us | 1 ms |
| response jitter (p97 − p1) | > 100 us | ~13 us | ~13 us | ~13 us |
| real-time load | ~79 % | ~57 % | ~56 % | ~55 % |

## Check that the emulator keeps up

Real-time profiles only hold while the emulator is faster than the device.
The end-of-run report tells:

```
real time (accurate, slices of 0.000100000000 s): emulated ..., wall clock ..., drift ...
real-time load 56.0 % (...)
```

* **real-time load**: share of wall-clock time not spent waiting. Close to
  100 %, there is no headroom left.
* **drift**, late slices, largest lag: how far emulated time fell behind.
* Frames handled after their due time are counted, and warned about as they
  happen.

When the load is too high: use a `ReleaseFast` build, remove `--vcd_mark`
symbols, close other programs on the emulation core.

## Pin the emulation thread

In `lazy` and `accurate` profiles, the emulation thread is pinned to the CPU
it starts on: moved between cores by the scheduler, it slows down for
hundreds of milliseconds. `--real_time_cpu <n>` selects the CPU,
`--real_time_cpu none` leaves the thread to the scheduler.

Other tasks on that core can still preempt the emulation and delay a few
frames (0.3-1 % on a desktop, by up to ~2 ms).

## Known limits on Windows

* Pacing jitter is higher than on Linux: the timer resolution is 0.5 ms
  (sleeps wake up to that late), so the pacer spins for the last 1 ms of each
  wait instead of 20 us, which costs CPU time on the emulation core.
* No `vcan`: host CAN needs a PEAK adapter and driver, see
  [Connect to a host CAN interface](host-can.md#on-windows-peak-pcan).
* No `SCHED_FIFO` equivalent: the emulation thread keeps normal priority and
  other tasks can preempt it.
* `--real_time_cpu` pins to processor group 0 only (up to 64 logical
  processors).
* `tools/realtime_check.py` is Linux-only and exits without measuring.

## Measure on your host

`tools/realtime_check.py` measures delay, jitter and load on the current host
(needs `vcan0` and can-utils) and checks them against thresholds:

```
python3 tools/realtime_check.py
python3 tools/realtime_check.py --runs accurate:100us --count 7000
python3 tools/realtime_check.py --scenario passive --image fw.hex --duration 60 -- --board board.toml
```

The `passive` scenario runs firmware that sends on its own and reports period
and jitter per identifier.

How the two clocks are tied together is described in
[Timing model](../explanation/timing.md).
