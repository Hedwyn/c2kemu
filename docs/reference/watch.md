# Watch protocol

Live view of a run for front ends (plots, watch panels): a debugger session
(`--dap`) chooses which traced signals to follow and the run speed; a binary
stream on a local socket carries the samples. The stream is available in every
run started with `--dap` or `--observable`: standalone, paced to real time,
lockstep slave.

Nothing is traced for the stream until a client subscribes, and the run is never
held back by a slow client.

## Requests

Custom DAP requests, sent on the session once a run exists (after `launch` or
`attach`); the stream can be set up while the run is held at its entry point.

| Request | Arguments | Response body |
|---|---|---|
| `c2k/watch/open` | `endpoint`: `tcp:<port>` (0: a free port, default) or `unix:<path>` | `kind` (`tcp`, `unix`), `port`, `path` |
| `c2k/watch/sources` | | `version`, `signals`: list of `id`, `scope`, `name`, `width`, `kind` (`wire`, `real`), `signed` (a `real` holding a two's complement integer), `initial` (value at the start of the run), `unit` (`V`, `A`; null for a signal without one) and `scale` (factor from the raw value to `unit`: 1e-6 for the `analog.*` signals, 1 otherwise) |
| `c2k/watch/subscribe` | `patterns`: signal globs, as `--vcd_signals` (`gpio.GPIO1*`) | `matched`: signals matching |
| `c2k/watch/unsubscribe` | `patterns` | `matched` |
| `c2k/watch/speed` | `factor` (optional): emulated time per wall-clock time, 0 for as fast as possible | `factor`, `adjustable` |
| `c2k/watch/figures` | | see below |

Variable watches (below) add `c2k/watch/variable` and
`c2k/watch/removeVariable` to these.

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

## Image

| Request | Arguments | Response body |
|---|---|---|
| `c2k/info` | | `hasLines`: the image has line information (source files to show), `hasVariables`: it has variable information. Both false for an image without debug information (a hex file) |

## Inputs

Pins the UI file hands to the front end (`inputs` and `[[component]]`, see [UI file](ui-file.md)):

| Request | Arguments | Response body |
|---|---|---|
| `c2k/inputs/list` | | `inputs`: every GPIO and analog input of the board: `name` (`gpio.GPIO8`, `analog.A2`), `kind` (`gpio`, `analog`), `owner` (`ui`: settable; `lockstep`, `board`: read-only), `unit` (null for volts), `min`, `max`, `value` (last value set, the idle value before). `components`: `kind`, `label`, `pins`, `activeLow` |
| `c2k/inputs/set` | `name`, `value`: 0 or 1 for a GPIO pin, the quantity (volts without a scale) for an analog one | |

A request for a pin another source owns, an unknown pin or a value outside `min` to `max`
fails. The value applies at the start of the next run slice.

## UI start

What the UI file (see [UI file](ui-file.md)) says the UI opens on; read once at link time, by a UI started without a layout file.

| Request | Arguments | Response body |
|---|---|---|
| `c2k/ui/config` | | `preloadedSignals`: signals to plot, each `signal` (label) and optional `label` (name to show); `view`: panel name to boolean (shown or hidden). Both empty without a UI file |

Panel names are not checked by the emulator: the UI warns about an unknown one.

## System

What the board file and the UI file declare around the device, for the System panel; built once at link time. A diagram of the configuration, not a netlist.

| Request | Arguments | Response body |
|---|---|---|
| `c2k/system/graph` | | `chip`: `name`, `facts`. `connectors`: `key` (`analog.A2/B6`, `gpio.GPIO8`, `dac.DACA`, `epwm1.A`, `bus.I2CA`, `system.XRSn`), `label`, `kind` (`adc`, `dac`, `gpio`, `pwm`, `bus`, `system`), `facts`. `nodes`: `kind` (`stimulus`, `plugin`, `bus`, `master`, `parts`, `reset`), `title`, `facts`, and for a plugin with a [manifest](plugin-api.md#manifest) `display_name`, `class` (its kind), `description` and `flows` (`label`, `from`, `to`: connector indexes of the inputs that feed the outputs). `wires`: `node`, `connector` (indexes), `direction` (`to_chip`, `from_chip`, `both`). A fact is `key` and `value` text |

A CAN module bridged to a host interface by `--can` has a `bus` node named after the interface, with a `Host CAN` fact (`MCANA <-> can0`), wired to the module's bus port. The request fails without a board file. A plugin model is one node however many entries use it; the manifest adds its ports and signal labels to the node facts (`Port <role> <name>`, `Signal <model>.<name>`).

## CAN

Frames of the buses the UI file hands to the front end (`can`, see [UI file](ui-file.md); none in lockstep runs).

| Request | Arguments | Response body |
|---|---|---|
| `c2k/can/list` | | `buses`: in the order frame records number them, each `name` and `messages` from the signal database (empty without one): `id`, `extended`, `name`, `length`, `intervalMs`, `signals` (`name`, `start`, `length`, `bigEndian`, `kind` (`unsigned`, `signed`, `float32`, `float64`), `factor`, `offset`, `unit`, `min`, `max`, `labels` of `value`, `name`) |
| `c2k/can/frames` | `since` (default 0), `limit` (default 512, at most 4096) | `frames`: `seq`, `timePs`, `bus` (index in `buses`), `id`, `extended`, `remote`, `fd`, `dlc`, `data` (hexadecimal), `direction` (`tx`: sent by the device, `rx`: by another node), `acked`; `next`: the `since` of the following request; `lost`: frames the emulator no longer held |
| `c2k/can/send` | `bus` (name), `id`, `extended`, `fd`, `remote`, `data` (hexadecimal, up to 8 bytes, 64 for FD) | |

A frame is listed when it ends on the bus, with the emulated time of its end; a frame nobody
acknowledges is listed with `acked` false. The emulator keeps the last 16384 frames: a client
polling less often than that fills up loses the oldest ones (`lost`). A frame to send is
queued by a node of the front end at the start of the next run slice and sent again until some
node acknowledges it; at most 32 wait.

## Variable watches

Firmware variables are followed while the run goes on, as signals of the
stream: a plot does not tell them from a pin. The signal list has 32 slots
`watch.0` to `watch.31`; a watch takes a free one. Variables are read without
a stopped CPU, so the expression must name fixed storage: a global variable,
then members (`.name`) and constant indexes (`[3]`) of it (`mc.state`,
`history[2]`, `settings.kp_e4`). Locals, registers, pointer chains,
arithmetic, bit fields, structures and arrays as a whole are refused, as is
anything wider than 4 words.

| Request | Arguments | Response body |
|---|---|---|
| `c2k/watch/variable` | `expression`; `mode`: `boundary` (default) or `trigger`; `at`: where `trigger` samples, an address, a symbol or `symbol+n`; `subscribe` (default true) | `slot`, `signal` (id in the stream), `address`, `words`, `kind`, `type` |
| `c2k/watch/removeVariable` | `slot` | |

The value of the signal is the raw words of the variable, word 0 in the low
16 bits: the front end decodes it from `words` and `kind` (`signed`,
`unsigned`, `boolean`, `float` (IEEE 754 single or double from the words),
`pointer`, `enumeration`). Watches can be added and removed while the run goes
on, and while it is stopped; they are taken between run slices.

Every reading is a sample, changed or not:

* `boundary`: read once at the end of each run slice (and at a stop). No cost
  on the CPU; the period is the slice length (up to 1 M cycles), so it is
  coarse and not uniform.
* `trigger`: read each time execution reaches `at` (the end of a control
  ISR: one sample per control period). The reading happens before the
  instruction at `at` executes, with the memory a log point at that address
  would read. The address is a debugger breakpoint that never stops (the CPU
  runs the slice on): it costs nothing per instruction elsewhere, and the
  samples are not taken while the debugger single-steps through `at`.

## Stream

`open` listens; one client is served at a time: a new connection replaces the
previous one (a UI attaching again after another left), and gets the batches cut
from then on. `open` again, from a later debug session of the same run, returns
the same endpoint. Integers are little-endian. A frame is `length: u32` (bytes that
follow), `type: u8`, payload; frames of an unknown type are skipped.

| Type | Payload |
|---|---|
| 0, `hello`: first frame | `version: u16` (2), `signal_count: u16` |
| 1, `samples` | `seq: u32`, `dropped: u64`, `end_ps: u64`, `count: u32`, `count` records of `signal: u16`, `value: u64`, `time_ps: u64` |

* `seq` counts batches, those lost included: a jump is a gap.
* `dropped` is the number of samples lost so far, whole batches that the
  client was too slow to take.
* `end_ps` is the emulated time reached when the batch was cut: a batch without
  records is sent every 50 ms of wall time when nothing changes, to keep the
  time axis moving.
* `time_ps` is the emulated time of the change in picoseconds. Records of a
  batch are in time order: an event reported late (a plugin signal, stamped
  before the device events of the slice) is put at its place. A record
  stamped before the end of the previous batch is reported at that time.
* Batches are cut at the end of each run slice (1 M cycles at most) and when 900
  records are reached.

Up to 128 batches (2 MiB) wait for a slow client; past that, batches are dropped.

## Cost

Measured on `control_loop` (120 ms of emulated time, six signals: three
GPIO, `epwm1.A`, `epwm1.SOCA`, `cmpss1.CTRIPH`; 33,070 changes, 275,000 per
emulated second), as host user cycles of the whole emulator with and without a
subscription: about 150 host cycles per sample, 1.6 % of the run, covering bus
publication, encoding and sending. Sorting and encoding run on the sender thread
(pinned to the host I/O cores in paced runs); the emulation thread only copies
the events, about 12 TSC ticks per sample (0.3 % of the emulation thread on
`control_loop` with the buck plant and ten signals followed, against 1.8 % when
it encoded them itself). A sample takes 18 bytes on the stream. Without
a subscription the stream adds one figures update per run slice and nothing per
instruction. A client that does not read makes the emulator drop batches
(counted) once the 2 MiB queue and the socket buffers are full; the run is not
slowed.

Variable watches, measured on the same run (120 ms, 4975 control periods,
`current_a` read at the end of the ISR, host user cycles of the whole
emulator with the client draining the stream):

| Watches | Host cycles | Over the run without watches |
|---|---|---|
| none (debugger attached) | 262.5 M | |
| `trigger`, 0 active (request not used) | 262.4 M | 0 % |
| `trigger`, 1 | 292.0 M | +11 %, 5.9 k cycles per hit |
| `trigger`, 16 | 298.6 M | +14 %, about 90 more cycles per extra value |

The fixed cost is the breakpoint hit itself (leaving the decoded code, one
instruction through the slow path, re-entry), shared by all the watches of an
address. `boundary` watches cost one read per slice.

## Plugin signals

A plugin can publish named integer signals (a plant's inductor current) with
`register_signal` of its host, see [Plugin API](plugin-api.md). They are
signals of the list like the device's (`buck_plant.il1_mA`), subscribed with
`c2k/watch/subscribe`, on the same time axis as the pin edges. They are
reported after the slice, with the time of the event that caused them. The
stream sorts them in; the VCD export writes them at the last timestamp when
they come late.

## Client

`data_backends/watch_client.zig` parses the frames of a stream from any
`std.Io.Reader`; its tests are a reference for the sequence of requests and
frames.
