---
milestone: M8
depends: ["[[M8.4 Real-time timing validation]]"]
---

# M8.5 Host I/O thread

The emulator is single-threaded: CPU, devices, virtual buses, host socket reads and sends, pacing waits and
lag warnings all run on one thread. Every wait blocks host I/O:
* host sockets are read only between slices; a TX freeze (wait until a sent frame is due on the wall clock)
  reads nothing. In `lazy` mode the freeze lasts up to the run-ahead (~0.8 s after an idle second): host
  bursts overflow the socket buffer (M8.4: 2491 / 3000 frames read at 1 kHz).
* socket `send` / `recv` and warning output are syscalls on the emulation thread, inside the slice.

The freeze itself stays: emulated time must not pass a commitment made to the outside world before the wall
clock reaches it. Only the host side keeps running.

## Principle

```mermaid
flowchart LR
    subgraph IO[I/O thread]
        R[recv, kernel timestamps] --> RQ[(RX ring per bridge)]
        TQ[(TX ring per bridge)] --> S[send at wall due time]
        WQ[(warnings ring)] --> O[stdout]
    end
    subgraph EM[emulation thread]
        RQ --> D["due time = virtualAt(ts), queued on the bus"]
        D --> B[virtual bus: delivery at the due cycle]
        B --> T["end of frame: due = wallAt(v) + S"]
        T --> TQ
        T --> F["freeze until due, draining RX rings"]
    end
```

* I/O thread: owns the sockets. Blocking receive on all bridged interfaces (`poll` / `epoll`), each frame
  pushed with its kernel timestamp into a single-producer single-consumer ring of its bridge. Sends frames
  from the TX rings at their wall-clock due time. Writes lag warnings.
* Emulation thread: no syscall on the host I/O path. Drains the RX rings at slice boundaries and during every
  wait (pace, TX freeze): frames get their emulated due time and are queued on the bus as today. At end of
  frame, pushes the frame and its wall due time, then freezes until that time as today.
* `fast`: same rings, frames delivered at the drain, sent at once.

## Pre-staging (review, M8.4)

Host frames are converted into emulated time when read: `due_ps` computed once, bus queue ordered by due
time, CPU stopped exactly at the due cycle (`Bus.scheduleDelivery`, `Controller.cyclesUntilChange`). The
cycle is derived from `due_ps` at each device sync, not stored: SYSCLK may change before the due time.

Delivery work (acceptance filters, FIFO / buffer choice, message RAM element, IR / lines) runs at the due
cycle, while emulated time is stopped: it costs host time, never emulated time, so it does not shift the
firmware-visible injection time. Its outcome depends on the controller state at that cycle (filters, FIFO
fill level, RAM layout, all writable by firmware in between): only the state-independent part could be
prepared ahead (element header and data words, timestamp counter value). Kept at delivery unless profiling
shows delivery cost in the real-time load.

## Scope
* I/O thread, rings (bounded, overflow counted and reported), wake-up of the emulation thread not needed (it
  polls the rings).
* RX: SocketCAN reads and kernel timestamps on the I/O thread; ring drain in `Run.slices` and in
  `Pacer.waitUntil` (callback or drain hook).
* TX: frames pushed with their wall due time; I/O thread sends at the due time (own timed wait); emulation
  thread freeze unchanged; send errors reported back through the ring.
* Lag warnings written by the I/O thread.
* Audit of the remaining blocking calls on the emulation thread in paced runs (live exports, stdout): moved
  or listed as follow-up.
* Tests: fake host on another thread, RX frames read during a freeze delivered at their due time, TX sent at
  the due time, ring overflow counted.

## Done when
* `tools/realtime_check.py --runs lazy:100us`: every host frame read (`from host` = frames sent) after an idle
  run-ahead.
* `accurate` numbers of M8.4 unchanged or better (delay − S p50, jitter, late TX).
* No socket or stdout syscall on the emulation thread during a paced run (code audit).
* M8.1 performance guard met.
