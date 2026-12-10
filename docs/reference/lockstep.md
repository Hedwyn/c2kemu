# Lockstep session

The lockstep run mode (`--lockstep`) hands emulated time to an external
**master**: a circuit simulator, a co-simulation framework, a test script. The
master repeatedly grants the emulator "run until `t`", supplies the voltages
and pin levels the device sees from given instants on, and receives what the
device drove meanwhile. The emulator has no wall clock in this mode: it runs
when granted, as fast as it can, and the same grants and inputs give the same
run (bit-identical traces) whatever the load of the host.

```
zig-out/bin/c2kemu fw.out --board board.toml --lockstep 5555
```

See [Command line](cli.md#real-time) for the options and the
[board file](board-file.md#lockstep) for the signals bound. To run the device
under an FMI master, see [FMI co-simulation](fmi.md).

## Session contract

**`advance(to_ps)`** runs the device to the first SYSCLK cycle boundary at or
after `to_ps` and returns the time actually reached, in picoseconds. Time never
goes backwards: there is no rollback and no state restore, so a master that
must reject and retry a step is not supported. With `sample_stops` (see
[Analog input latency](#analog-input-latency)) the reply may come before
`to_ps`: the master then sends the next `advance` from the time reached.

**Inputs** are changes given with an `advance`, each with a time stamp, applied
from that stamp on:

| Input | Value | Held |
|---|---|---|
| `gpio.GPIO<n>` | pin level, 0 or 1 | until the next change; low before the first |
| `analog.<pin>` | microvolts at the pin; micro-units of the quantity (µV, µA) when the pin has an [`[analog_scale]`](board-file.md#analog_scale) | traced as `analog.<pin>` ([Traced signals](signals.md)), so that a plot shows what the master supplied next to the gates; zero-order, until the next change; mid-scale (1.65 V at the pin) before the first. Optionally with a slope (µ-units/s), which holds from the stamp to the end of the grant and feeds the comparators' prediction (see [Plugin API](plugin-api.md)) |

A stamp may lie in the future (a plant with a transport delay stamps its new
value ahead of time). A stamp earlier than the time reached so far is an error,
and so are stamps of one input out of order within a grant. A grant with an
invalid input is applied as a whole or not at all.

**Outputs** cover `(previous, reached]` and come from the traced signals the
board file lists ([Traced signals](signals.md)): for a logic signal, every
change with its exact picosecond (not rounded to the grant); for a real signal
(DAC voltage), the last value of the interval with its time. A signal that
starts high is reported at time 0 in the first reply.

**Causality.** The device sees the inputs given with grant *k* from their
stamps, at the earliest `t_k`, the time reached by grant *k−1*. The master sees
the device's reaction after grant *k*, so a loop closed through the master has
one step of latency; the step size is the master's choice and is the modelling
error of the co-simulation (an ADC sample taken inside a step sees the value
the master held for it, unless `sample_stops` applies; a PWM edge reaches the
plant at the end of its step).
Two ways to reduce it:

* shorter steps (a step of one SYSCLK cycle reproduces a plugin plant exactly,
  provided the plant has a transport delay longer than the step plus the
  longest instruction: the master stamps its answer in the future);
* a slope on analog inputs, so that a sample inside the step sees the trend;
* `sample_stops`, which makes the device return before each conversion so that
  the master supplies the value of the sampling instant (next section).

## Analog input latency

An ADC conversion started inside a grant samples the value the master supplied
with the grant: the plant state at the previous exchange, plus the slope when
there is one. On a switching stage that error grows with the step: a sample
taken 5 µs into a step, at a current ramping 1 A/µs, reads 5 A of ripple that
is not there. Binding the trigger (`epwm1.SOCA`) as an output does not help:
the master learns of the trigger after the grant, when the sample is taken.

`sample_stops` in [`[lockstep]`](board-file.md#lockstep) lists analog inputs
(`sample_stops = ["analog.A2"]`) for which the device returns to the master
when a conversion of that pin is granted the sample-and-hold unit: the
`reached` reply comes with `reached_ps` before `to_ps`, and the master's next
`advance` carries the voltage of the pin stamped at the time reached, which is
the value the conversion reads at the end of its acquisition window. The
master sends the same or a later `to_ps` and the device runs on; a master that
loops on `reached_ps < target` needs no other change. Without the option the
reply always reaches `to_ps`.

* The value applies if it is stamped at or before the end of the acquisition
  window (`ACQPS` + 1 SYSCLK cycles after the stop). The device stops at the
  first instruction boundary at or after the start of the window, so a window
  shorter than the instruction in progress (a repeated instruction, an
  interrupt entry) is missed: the end of the run reports the number of returns
  that came too late.
* Every conversion of the pin stops the device, from any SOC, trigger or ADC
  sharing the pin (`A2` and `B6` are one pin). The cost is one round trip per
  conversion, on top of the grants.
* A comparator or the ADC of another pin sees the values held between exchanges
  as before.
* An FMI master gets the stop as an early return (see [FMI](fmi.md)): without
  early return the device is granted the rest of the step and the conversion
  reads the value held.

**Quantisation.** The device runs in SYSCLK cycles and instructions of several
cycles: the time reached may exceed the grant by the end of the instruction in
progress. A master must use `reached_ps`, never assume the grant.

**Debugger.** With `--dap`, a halt freezes the session: the master waits. The
grant timeout of the emulator is off by default then; the master should not
time out either. With `--observable`, the run does not wait for a debugger and
keeps its grant timeout; a debugger that attaches and detaches without stopping
the CPU leaves the session unchanged.

**End of run.** The emulator ends the run for the reasons of any run
(`--max_time`, `--max_cycles`, breakpoint, fault, Ctrl-C), plus two of its own:
`master_disconnect` (the master closed the connection or sent `bye`) and
`grant_timeout` (no grant within `--lockstep_timeout`). The reason is sent to
the master in an `end` frame when the connection is still there.

**Determinism.** Nothing depends on the host clock, so a lockstep run is
repeatable. What does is rejected: `--can` (host CAN interfaces) is an error at
startup; the pacing options are not available. CAN traffic on the emulated time
base is allowed: scripted nodes (`[[can]]` in the board file) and CAN plugins
give the same bus traffic and VCD in a lockstep run as in a plain one. The grant timeout only decides when a silent master ends
the run, never what the device does.

**Cost of outputs.** A signal listed in `outputs` is an observable event: the
CPU stops at each of its changes, like it does for a `--vcd` signal or a plugin
tap. Listing the signals the model needs and no more keeps the run fast.

**Throughput.** One round trip per grant: a small step costs far more host time
than the emulation of the step. Use the largest step the plant accuracy
allows (figures at the end).

## Transport

`--lockstep <port>` listens on `127.0.0.1:<port>` (`0`: a free port, printed at
startup as `lockstep: waiting for the master on 127.0.0.1:<port>`);
`--lockstep unix:<path>` listens on a Unix domain socket the emulator creates.
One master per run. The emulator listens first, loads the program, then waits
for the master (without time limit: Ctrl-C ends it); connections made meanwhile
queue up. A master written in any
language implements the frames below; Zig masters can use
`c2kemu.lockstep.client`.

Times are `u64` picoseconds on the wire. A master that converts to
floating-point seconds keeps picosecond resolution up to about 2.5 hours of
emulated time (a `double` holds 53 bits).

## Frames

A frame is a `u32` length (type byte and payload, at most 16 MiB), a `u8` type
and the payload. Integers are little endian. A frame with a length out of range,
a truncated payload, a count that does not fit it, or trailing bytes is
malformed: the emulator answers with an `error` frame, ends the run and exits
(no hang: a master that stops sending is covered by the grant timeout).

| Type | Name | Direction | Payload |
|---|---|---|---|
| 1 | `hello` | master → emulator | `u16` version (2) |
| 2 | `bindings` | emulator → master | `u16` version, `u16` input count, per input (`u8` kind, name); `u16` output count, per output (`u8` kind, `u8` width, name); `u16` CAN bus count, per bus (name) |
| 3 | `advance` | master → emulator | `u64` `to_ps`, `u32` count, per change (27 bytes): `u16` input, `u8` flags (bit 0: slope given), `u64` stamp_ps, `i64` value, `i64` slope_uv_per_s; `u32` CAN frame count, per frame (CAN frame record) |
| 4 | `reached` | emulator → master | `u64` reached_ps, `u32` count, per event (18 bytes): `u16` output, `u64` ps, `u64` value; `u32` CAN frame count, per frame (CAN frame record) |
| 5 | `end` | emulator → master | `u8` stop reason (`cpu.stop_reason`, [values](signals.md#cpustop_reason-values)), then as `reached` |
| 6 | `error` | emulator → master | `u16` code, name (text); the connection closes |
| 7 | `bye` | master → emulator | empty: ends the run |

A name is a `u16` length and the bytes. Input kinds: 0 pin level, 1 pin
voltage. Output kinds: 0 logic signal (every change), 1 real (last value).
Inputs and outputs are numbered in the order of their lists. A `real` value is
the trace value of the signal (microvolts for the DAC).

Exchange: `hello`, `bindings`, then repeated `advance` / `reached`, ending with
`end` (the run is over), `bye` from the master, or an `error`. Error codes: 1
malformed frame, 2 unsupported version, 3 unexpected frame, 4 unknown input, 5
stamp in the past, 6 stamps out of order, 7 bad value.

The first `reached` answers the first `advance`; the emulator does not run
before it.

## CAN buses

A CAN bus bound in the board file (`can` of [`[lockstep]`](board-file.md#lockstep))
lets the master stand for the rest of the CAN network of a module. The emulator
puts a node on the virtual bus of the module: it acknowledges the frames it
receives, and sends the frames of the master. Buses are numbered in the order of
the `bindings` list, by module name (`MCANA`, `CANA`).

CAN frame record: `u16` bus, `u64` ps, `u32` identifier (29 bits at most), `u8`
flags (bit 0 extended, 1 remote, 2 FD, 3 bit rate switch, 4 error state
indicator), `u8` DLC, `u8` data length, the data bytes. The length follows from
the DLC and the format (classic: min(DLC, 8), none for a remote frame; FD: 0 to
64 by DLC), and must agree with it.

* In `advance`, `ps` is the time stamp from which the frame is queued. It may
  not precede the time reached (error 5), nor the previous frame of the same bus
  (error 6). Frames of a bus are sent in order, each no earlier than its stamp;
  a busy bus or a lost arbitration delays them, and a frame nobody acknowledges
  is sent again. An unknown bus is error 4.
* In `reached` and `end`, `ps` is the end of frame, when receivers get it, of
  every frame other nodes sent on the bus up to the time reached: the device's
  and its scripted nodes' (`[[can]]`), not the master's own. A frame ending past
  the time reached comes with the next reply. Acknowledged frames only:
  unacknowledged attempts are not reported.

The run stays deterministic: the same grants and frames give the same bus
traffic, whatever the grant sizes. A frame the device answers within a grant is
reported by the reply of that grant when it ended before the time reached.

## Cost per grant

The emulator side of a round trip is two socket system calls and the
bookkeeping of the grant; the figures below are host cycles of the emulator
process per grant (`perf stat`, `cycles`), not wall time, which swings with the
CPU governor.

Measured on `control_loop` (ReleaseFast, Unix socket, user-space cycles of the
emulator process over 200 µs of emulated time with the PWM running, steps of
10 ns to 200 µs): about **5,300 host cycles per grant**, on top of about 18
million cycles for the emulation of the 14.2 ms run before it and the 200 µs
window. A grant of 1 µs costs the emulation of ~100 SYSCLK cycles at the same
order of magnitude as the round trip; below that, the round trip dominates.
Kernel time of the socket calls and the master's own time come on top.
