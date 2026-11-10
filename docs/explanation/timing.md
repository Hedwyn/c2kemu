# Timing model

## Emulated time

Each instruction costs its documented number of CPU cycles. The emulator
counts cycles, and derives emulated time from the cycle count and the SYSCLK
frequency. When firmware reconfigures the clock tree (oscillator source, PLL,
dividers), the conversion follows: a device out of reset runs at 2.5 MHz, and
`led_blink` reaches 200 MHz once its PLL is set up. Time is kept in
picoseconds.

The accuracy is that of instruction cycle counts. The pipeline and flash wait
states are not modelled, so code running from flash is slightly faster in the
emulator than on the device. A busy-wait loop running from RAM, such as
`SysCtl_delay`, takes the same number of cycles as on hardware.

Emulated time does not depend on the host: the same image with the same
inputs produces the same events at the same cycle counts on every run.

## Emulated time and the wall clock

Emulation speed varies with the host and with what the firmware does; it is
usually above real time. For a run without host interface this only changes
how long the run takes.

A host CAN interface brings a second clock in: host tools timestamp and time
out on the wall clock. The two clocks are tied by a linear map, anchored at
the start of the run:

```
emulated(wall) = anchor_emulated + (wall − anchor_wall)
wall(emulated) = anchor_wall + (emulated − anchor_emulated)
```

Every frame crossing the bridge is converted through the map:

* a frame from the host is due on the virtual bus at the emulated time of its
  kernel receive timestamp;
* a frame from the firmware is due on the host at the wall-clock time of its
  emulated end of frame.

The [real-time profiles](../how-to/real-time.md) differ in how closely the
emulation is kept to the map.

## `accurate`: wait, then run

A host frame can only be delivered at its emulated time if the emulator has
not passed that time yet. The emulator therefore advances in slices of
emulated time, and waits for the wall clock to reach the *end* of a slice
before running it: every frame received by then falls inside or before the
slice.

```mermaid
sequenceDiagram
    participant E as Emulator
    participant W as Wall clock
    participant H as Host socket
    loop each slice [v, v + S]
        E->>W: wait until wall(v + S)
        E->>H: take frames received so far (all due ≤ v + S)
        Note over E: run CPU from v to v + S
    end
```

Emulated time thus stays between 0 and one slice `S` behind the map. Frames
sent by the firmware leave at `wall(end of frame) + S`, so that a reply from
the host maps after the point the emulation has reached:

```mermaid
sequenceDiagram
    participant C as CPU + devices
    participant B as Host bridge
    participant W as Wall clock
    participant H as Host
    C->>B: end of frame at v_tx
    B->>W: hold until wall(v_tx) + S
    B->>H: send
    H-->>B: reply at w_r
    Note over B: due at emulated(w_r) = v_tx + S + host reaction time
    B->>C: delivered when emulated time reaches it
```

A request / response exchange is therefore exact, up to a constant delay of
one slice.

## `lazy`: run, wait only to send

The emulator runs freely and stops only when a frame it sends is not due yet
on the wall clock. Sent frames are on time. Between two sends, the emulation
runs ahead of the map, so that a host frame is often already in the past when
it is read: it is delivered at once, late by the run-ahead.

```mermaid
sequenceDiagram
    participant C as CPU + devices
    participant W as Wall clock
    participant H as Host
    C->>W: TX at v_tx: hold until wall(v_tx)
    C->>H: send
    Note over C: runs ahead of the map
    H-->>C: reply at w_r, due at v_tx + r
    Note over C: already past it: delivered at once, late
```

## `fast`: no map

No waiting. Host frames enter the virtual bus when they are read, and frames
are sent as soon as they end. The emulator and the host are on unrelated
clocks.

## Host I/O

Host sockets are owned by a dedicated thread. It keeps reading the host
interface while the emulation waits, and sends each frame at its due
wall-clock time, so that the emulation thread never blocks on a socket and no
host frame is lost during a wait.

```mermaid
flowchart LR
    subgraph IO[I/O thread]
        R[receive, kernel timestamps] --> RQ[(RX ring)]
        TQ[(TX ring)] --> S[send at due wall time]
    end
    subgraph EM[emulation thread]
        RQ --> D["due time = emulated(timestamp)"]
        D --> B[virtual bus: delivery at the due time]
        B --> T["end of frame: due = wall(v)"]
        T --> TQ
    end
```

## When the emulator is too slow

If the host cannot emulate a slice within its wall-clock duration, emulated
time falls behind the map and frames are handled after their due time. The
emulator does not hide it: late slices, the largest lag and late frames are
counted and reported, and the real-time load shows how much headroom is left.
