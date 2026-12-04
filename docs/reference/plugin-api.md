# Plugin API

Plugins of every language share one C ABI, version 6:

* C and C++: `include/c2k_plugin.h`
* Zig: module `c2k_plugin` (`include/c2k_plugin.zig`), same types in Zig
  naming (`c2k.Plugin`, `c2k.Host`, `c2k.Time`, `c2k.I2cDirection`, ...)

Names below are the C ones.

## Descriptor

One per plugin, defined with `C2K_PLUGIN_DESCRIPTOR` in C/C++, or as
`pub const descriptor: c2k_plugin.Plugin` in Zig.

| Field | Description |
|---|---|
| `abi_version` | `C2K_PLUGIN_ABI_VERSION` |
| `name` | model name in board files, unique among compiled-in plugins |
| `create(host, role)` | new instance for a participant; `NULL` on failure |
| `destroy(instance)` | may be `NULL` |
| `i2c_target` | I2C target callbacks, `NULL` when the role is not supported |
| `i2c_tap` | I2C tap callbacks, `NULL` when the role is not supported |
| `can_node` | CAN node callbacks, `NULL` when the role is not supported |
| `can_tap` | CAN tap callbacks, `NULL` when the role is not supported |
| `gpio_input` | GPIO input callbacks, `NULL` when the role is not supported |
| `analog_input` | analog input callbacks, `NULL` when the role is not supported |
| `pin_tap` | pin tap callbacks, `NULL` when the role is not supported |
| `analog_output_tap` | analog output tap callbacks, `NULL` when the role is not supported |
| `manifest`, `manifest_len` | [manifest](#manifest) text and its length, `NULL` and 0 when absent |

One instance is created per participant of the board file naming the plugin.

## Manifest

An optional TOML text embedded in the plugin (`@embedFile` in Zig, `#embed` in C23, which clang accepts in C11
with a warning, or an `xxd -i` array). It tells the UI what the plugin is; the System panel draws it in place of
what the board file alone says. It is read once at start and never changes behaviour. Only `name` is required.

```toml
name = "Buck converter"          # display name
description = "Three-phase buck stage with an RL load"
kind = "plant"                   # plant, memory, sensor, load, source, node or other

[[flow]]                         # inputs the plugin reads feed outputs it drives
from = "pin_tap"                 # a role of the plugin (names of the roles table)
to = "analog_input"
label = "gates to currents and voltage"

[[port]]                         # what a role accepts, shown in the inspector
role = "analog_input"
name = "quantity"
meaning = "sense, vout, il1, il2 or il3"

[[signal]]                       # signals the plugin registers
name = "il1_mA"
unit = "mA"
label = "inductor current, phase 1"
```

The emulator checks it at start and refuses to run on a manifest with an unknown key, a kind or a role that does
not exist, or a flow or port naming a role the descriptor has no callbacks for. Each message cites the plugin and
the key. A signal the manifest lists must be registered with `register_signal` by the instances of the board file;
otherwise the board is rejected.

## Roles

`c2k_role`, given to `create`:

| Value | Role |
|---|---|
| `C2K_ROLE_I2C_TARGET` | I2C target |
| `C2K_ROLE_I2C_TAP` | I2C tap |
| `C2K_ROLE_GPIO_INPUT` | source of the level of a GPIO pin |
| `C2K_ROLE_ANALOG_INPUT` | source of the voltage of an analog pin |
| `C2K_ROLE_PIN_TAP` | observer of GPIO pin levels |
| `C2K_ROLE_ANALOG_OUTPUT_TAP` | observer of analog output voltages |
| `C2K_ROLE_CAN_NODE` | node of a CAN bus: sends and receives frames |
| `C2K_ROLE_CAN_TAP` | observer of the frames of a CAN bus |

## Host services

`c2k_host`, valid during `create` only.

| Function | Description |
|---|---|
| `param_int(ctx, key, &value)` | integer parameter |
| `param_bool(ctx, key, &value)` | boolean parameter |
| `param_string(ctx, key, &value)` | string parameter; the string lives as long as the instance |
| `reject(ctx, message)` | refuses the parameters with a message; `create` must then return `NULL` |
| `register_signal(ctx, name)` | declares a [signal](#signals) of the plugin; `NULL` when it cannot |

Getters return a `c2k_param_status`:

| Status | Meaning |
|---|---|
| `C2K_PARAM_OK` | value written |
| `C2K_PARAM_ABSENT` | not in the board file, `*value` unchanged |
| `C2K_PARAM_INVALID` | wrong type, already reported: `create` must return `NULL` |

Parameters of the board file that `create` did not read are reported as
unknown keys.

## Signals

A plugin can show quantities of its model that the device does not expose (a
plant's inductor current, a temperature) next to the device signals, in
waveform exports and the [sample stream](watch.md). `register_signal`, during
`create`, declares a signal named `<plugin name>.<name>` and returns a
`c2k_signal`, which stays valid until `destroy`. `publish(ctx, now, value)`
reports a signed 64-bit integer, in the unit the name states (`il1_mA`), as
of `now`: the time of the callback the plugin is in, usually the edge it was
told of. Reports may come with times earlier than events already reported (a
plugin hears of device events after the run slice): the sample stream puts
them in time order, the VCD export writes them at the last timestamp.
Publishing costs a selection check when nothing records the signal. A plugin
that is instantiated more than once declares its signals once per board, not
once per instance.

## Time

`c2k_time`, given to every bus callback:

| Field | Description |
|---|---|
| `cycle` | CPU cycle count |
| `ps` | emulated time at `cycle`, in picoseconds |

## I2C target

`c2k_i2c_target_ops`. `on_stop`, `on_reset` and `on_persist` may be `NULL`.

| Callback | Called on | Returns |
|---|---|---|
| `on_start(instance, now, direction)` | start or repeated start at the target's address | ACK (`true`) or NACK |
| `on_write(instance, now, value)` | byte written by the controller | ACK or NACK |
| `on_read(instance, now, controller_ack)` | byte read by the controller, which acknowledges it unless it is the last one | the byte |
| `on_stop(instance, now)` | end of the target's transaction | |
| `on_reset(instance, kind)` | device reset: `C2K_RESET_POWER_ON` or `C2K_RESET_WARM` | |
| `on_persist(instance)` | end of the run: save persistent state | 0 on success |

`direction` is `C2K_I2C_WRITE` or `C2K_I2C_READ`.

## I2C tap

`c2k_i2c_tap_ops` has one callback, `on_event(instance, now, event)`, called
for every event of the bus.

`c2k_i2c_event`:

| Field | Valid for | Description |
|---|---|---|
| `kind` | all | `C2K_I2C_EVENT_START`, `C2K_I2C_EVENT_BYTE`, `C2K_I2C_EVENT_STOP`, `C2K_I2C_EVENT_ABANDONED` (transaction dropped by a module or device reset, no stop; targets get no `on_stop`) |
| `direction` | start, byte | write or read |
| `address` | start | 7-bit address |
| `repeated` | start | start following a start, without stop |
| `response` | start | `C2K_I2C_ACK`, `C2K_I2C_NACK`, `C2K_I2C_STUCK` (a target holds the bus) |
| `value` | byte | the byte |
| `acked` | byte | acknowledged by the target (write) or the controller (read) |

## CAN node

The plugin is a node of the virtual CAN bus of an MCAN or DCAN module, like the
other ECUs of the network. It sends one frame at a time and receives the frames
of the other nodes (`[[participant]]` with `bus = "can.MCANA"`, role `node`).
`c2k_can_node_ops`:

| Callback | Description |
|---|---|
| `next_tx(instance, frame, ready_ps)` | the frame to send next and the earliest time it may start, in picoseconds; `false` when there is nothing to send. Called at every arbitration and by the scheduler, often: it must not change the state of the node and keeps returning the same frame until `on_tx_done` |
| `on_tx_done(instance, now, acked)` | end of the transmission of that frame. Unacknowledged (no other node listening, error frame): the frame stays queued and is sent again, unless `next_tx` returns another one |
| `on_rx(instance, now, frame)` | frame sent by another node, at its end of frame |
| `on_reset(instance, kind)` | device reset; may be `NULL`. Off-chip nodes usually react to power-on resets only |

`c2k_can_frame`: `id` (11 bits, 29 when `extended`), `extended`, `remote`
(classic frames), `fd`, `bit_rate_switch`, `error_state_indicator`, `dlc`
(0 to 15), `length` (data bytes of a frame the emulator gives, ignored for one
the plugin gives: `dlc` and the format decide), `data[64]`. Out-of-range values
are brought back into range (identifier masked, DLC limited to 15, no remote
frame in FD).

Frames are placed on the bus timeline by the bit rate of the bus; the node sees
a frame at its end. Nothing reaches the firmware before it enables its
controller.

## CAN tap

`c2k_can_tap_ops` has one callback, `on_frame(instance, now, frame, acked)`,
called at the end of every frame of the bus, in order. `acked` is false for an
attempt nobody acknowledged (it ends with an error frame). The bus is evaluated
lazily: `now` is the time of the frame on the bus and may precede the cycle
count the emulator has reached.

## GPIO input

`c2k_gpio_input_ops`: the plugin gives the level seen by one pin over emulated
time. The emulator calls both functions; they must not call back into it.

| Callback | Called on | Returns |
|---|---|---|
| `level(instance, now)` | start of the run and after every edge | level of the pin at `now` |
| `next_edge_ps(instance, now)` | same | time in picoseconds of the first level change after `now`, `UINT64_MAX` for none |

The emulator stops at each edge time, then calls `level` and `next_edge_ps`
again. A pin the firmware drives as an output shows its own output instead.

## Analog input

`c2k_analog_input_ops`: the plugin gives the voltage of one analog pin over
emulated time, for the ADC and the comparators (CMPSS). The emulator calls both
functions; they must not call back into it. Times are emulated picoseconds, and
queries do not come in increasing time order.

| Callback | Returns |
|---|---|
| `microvolts(instance, now_ps, pin)` | voltage of the pin at `now_ps`, in microvolts |
| `slope(instance, now_ps, pin, &uv_per_ps, &valid_until_ps)` | slope at `now_ps` in microvolts per picosecond, and the time up to which it holds (`UINT64_MAX` for ever). May be `NULL` |

`pin` is the pin or pin group of the board file entry (`A0`, `A2/B6`).
The comparators predict when their inputs cross from the slope, and
re-evaluate when it stops holding, so a plugin must report the end of every
segment (a step, a corner) in `valid_until_ps`. A plugin that cannot predict
reports a slope of 0 valid until `now_ps + 1` (or leaves `slope` `NULL`): the
comparator then polls every cycle, which is always correct and costs events.
The noise of the board entry is added to the plugin voltage, and is not part of
the slope.

The ADC asks for the voltage at the end of the sample window of the SOC, that
is trigger arbitration plus `ACQPS + 1` cycles, not at the trigger time.

## Pin tap

`c2k_pin_tap_ops` has one callback, `on_edge(instance, now, pin, level)`,
called for every level change of the pins the board file lists for the
instance. `pin` is the pin name (`"GPIO12"`).

The level is the one the board sees: the output of a pin muxed to GPIO, the
output of an ePWM module after its action qualifier, dead band and trip zone
actions, routed to the pin muxed to it (not the `epwmN.A` signal before the
pin mux), or a level applied by a GPIO input source on a pin the firmware does
not drive. Pins start low; a pin that is high from time 0 reports an edge at 0.

`now` is the exact time of the edge, the same as the time stamp of the VCD
export of the run, to the picosecond; it may fall inside a CPU slice. Edges are
delivered in order, but a little after they happen: when the emulator has run
its current slice (up to 1,000,000 cycles, 5 ms at 200 MHz; shorter when the
run is paced to real time), and before it asks any analog input plugin for a voltage or a slope, so that a
model feeding an analog pin from PWM edges has seen every edge the emulator
produced before the time of the query. The model must evaluate its answer at
the `now_ps` of the query, not at its latest edge: a tap may already hold an
edge slightly after that time. Delivery cannot change what the device does: a
tap observes only.

A pin without a tap costs nothing. A tap on a pin routed from an ePWM module
makes every output event of the module a stop of the run loop (the same as a
VCD export of that pin).

## Analog output tap

`c2k_analog_output_tap_ops` has one callback,
`on_value(instance, now, pin, microvolts)`, called for each change of the
voltage the device drives on an analog output pin (`"DACA"`, `"DACB"` on the
F28004x, `"DACA"`, `"DACC"` on the F28P65x), delivered as for the pin taps. An
output that is not enabled (`DACOUTEN`) is 0 V.

The buffered DAC drives the voltage `DACVALA * DACREF / 4096` (3.3 V at most).
`DACVALA` follows `DACVALS` at once, or on the period event of the ePWM module
chosen by `DACCTL.SYNCSEL` when `DACCTL.LOADMODE` is 1, and the tap sees the
change at that event. `DACREF` is the ADC reference, 3.3 V, with
`DACCTL.DACREFSEL` = 1, and the voltage of the VDAC pin (ADCINB3 on the
F28004x, ADCINB0 on the F28P65x) with `DACREFSEL` = 0, taken from the board
file `[analog]` section at the time the output is recomputed (mid-scale when the
pin is not described). The comparator DACs of the CMPSS modules are not
analog outputs. The gain mode, offset trim, power-up and settling times are not
modelled, and the DAC output does not reach the ADC channel sharing its pin.

## Constraints

* Callbacks run synchronously inside the emulation and must not block.
* C++: C++20, exceptions must not escape callbacks.
* C and C++ plugins are compiled with `-ffp-contract=off`: a plugin that must
  give the same bits as another implementation of its model (the buck plant
  in Zig and C) is not changed by fused multiply-adds.
* One source file per C/C++ plugin; Zig plugins may import files relative to
  their root file. No extra link libraries.
