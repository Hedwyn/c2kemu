# Watch protocol

Live view of a run for front ends (plots, watch panels): a debugger session
(`--dap`) chooses which traced signals to follow and the run speed; a binary
stream on a local socket carries the samples. The stream is available in every
run started with `--dap`: standalone, paced to real time, lockstep slave.

Nothing is traced for the stream until a client subscribes, and the run is never
held back by a slow client.

## Requests

Custom DAP requests, sent on the session once a run exists (after `launch` or
`attach`); the stream can be set up while the run is held at its entry point.

| Request | Arguments | Response body |
|---|---|---|
| `c2k/watch/open` | `endpoint`: `tcp:<port>` (0: a free port, default) or `unix:<path>` | `kind` (`tcp`, `unix`), `port`, `path` |
| `c2k/watch/sources` | | `version`, `signals`: list of `id`, `scope`, `name`, `width`, `kind` (`wire`, `real`) |
| `c2k/watch/subscribe` | `patterns`: signal globs, as `--vcd_signals` (`gpio.GPIO1*`) | `matched`: signals matching |
| `c2k/watch/unsubscribe` | `patterns` | `matched` |
| `c2k/watch/speed` | `factor` (optional): emulated time per wall-clock time, 0 for as fast as possible | `factor`, `adjustable` |
| `c2k/watch/figures` | | see below |

Signals are those of [Traced signals](signals.md); `id` is the number used in
the stream. Subscriptions take effect before the next run slice, so signals
subscribed while the run is held at entry see every change from the first
instruction. A signal's value at the time of subscription is not sent: only
changes are, a front end starts from the signal's value in `sources` (initial
value) or waits for the first change.

`c2k/watch/speed` is refused (`adjustable` false) when the run mode sets the
speed: real-time runs (`--can`, `--real_time_mode`) and lockstep. Pauses of the
debugger do not count towards the speed.

`c2k/watch/figures` answers `emulatedPs`, `cycles`, `sysclkHz`, `wallRatio`
(wall time per emulated time over the last quarter second, above 1 is slower
than real time), `lagPs` (paced runs: how far behind the wall clock),
`droppedSamples`, `subscribed` (signal count), `clientConnected`, `state`
(`running`, `stopped`, `exited`, `ended`). Figures are refreshed once per run
slice.

## Stream

`open` listens; one client connects at a time (another may connect after the
first left). Integers are little-endian. A frame is `length: u32` (bytes that
follow), `type: u8`, payload; frames of an unknown type are skipped.

| Type | Payload |
|---|---|
| 0, `hello`: first frame | `version: u16` (1), `signal_count: u16` |
| 1, `samples` | `seq: u32`, `dropped: u64`, `end_ps: u64`, `count: u32`, `count` records of `signal: u16`, `value: u64`, `time_ps: u64` |

* `seq` counts batches, those lost included: a jump is a gap.
* `dropped` is the number of samples lost so far, whole batches that the
  client was too slow to take.
* `end_ps` is the emulated time reached when the batch was cut: a batch without
  records is sent every 50 ms of wall time when nothing changes, to keep the
  time axis moving.
* `time_ps` is the emulated time of the change in picoseconds, the same as in
  the VCD export of the run: an event stamped before the previous one is
  reported at the previous one's time.
* Batches are cut at the end of each run slice (1 M cycles at most) and when 900
  records are reached.

Up to 128 batches (2 MiB) wait for a slow client; past that, batches are dropped.

## Cost

Measured on `control_loop` (120 ms of emulated time, six signals: three
GPIO, `epwm1.A`, `epwm1.SOCA`, `cmpss1.CTRIPH`; 33,070 changes, 275,000 per
emulated second), as host user cycles of the whole emulator with and without a
subscription: about 150 host cycles per sample, 1.6 % of the run, covering bus
publication, encoding and sending. A sample takes 18 bytes on the stream. Without
a subscription the stream adds one figures update per run slice and nothing per
instruction. A client that does not read makes the emulator drop batches
(counted) once the 2 MiB queue and the socket buffers are full; the run is not
slowed.

## Client

`data_backends/watch_client.zig` parses the frames of a stream from any
`std.Io.Reader`; its tests are a reference for the sequence of requests and
frames.
