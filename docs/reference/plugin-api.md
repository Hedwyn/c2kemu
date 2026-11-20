# Plugin API

Plugins of every language share one C ABI, version 3:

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
| `can_node`, `can_tap` | reserved, must be `NULL` |
| `gpio_input` | GPIO input callbacks, `NULL` when the role is not supported |
| `analog_input` | analog input callbacks, `NULL` when the role is not supported |

One instance is created per participant of the board file naming the plugin.

## Roles

`c2k_role`, given to `create`:

| Value | Role |
|---|---|
| `C2K_ROLE_I2C_TARGET` | I2C target |
| `C2K_ROLE_I2C_TAP` | I2C tap |
| `C2K_ROLE_GPIO_INPUT` | source of the level of a GPIO pin |
| `C2K_ROLE_CAN_NODE`, `C2K_ROLE_CAN_TAP` | reserved |

## Host services

`c2k_host`, valid during `create` only.

| Function | Description |
|---|---|
| `param_int(ctx, key, &value)` | integer parameter |
| `param_bool(ctx, key, &value)` | boolean parameter |
| `param_string(ctx, key, &value)` | string parameter; the string lives as long as the instance |
| `reject(ctx, message)` | refuses the parameters with a message; `create` must then return `NULL` |

Getters return a `c2k_param_status`:

| Status | Meaning |
|---|---|
| `C2K_PARAM_OK` | value written |
| `C2K_PARAM_ABSENT` | not in the board file, `*value` unchanged |
| `C2K_PARAM_INVALID` | wrong type, already reported: `create` must return `NULL` |

Parameters of the board file that `create` did not read are reported as
unknown keys.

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
| `kind` | all | `C2K_I2C_EVENT_START`, `C2K_I2C_EVENT_BYTE`, `C2K_I2C_EVENT_STOP` |
| `direction` | start, byte | write or read |
| `address` | start | 7-bit address |
| `repeated` | start | start following a start, without stop |
| `response` | start | `C2K_I2C_ACK`, `C2K_I2C_NACK`, `C2K_I2C_STUCK` (a target holds the bus) |
| `value` | byte | the byte |
| `acked` | byte | acknowledged by the target (write) or the controller (read) |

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

## Constraints

* Callbacks run synchronously inside the emulation and must not block.
* C++: C++20, exceptions must not escape callbacks.
* One source file per C/C++ plugin; Zig plugins may import files relative to
  their root file. No extra link libraries.
