# Model a peripheral with a plugin

The emulator models the chip. What is soldered next to it (EEPROMs, sensors,
port expanders) differs on every board. A plugin is a model of such a part,
written by you in Zig, C or C++, compiled into the emulator and placed on a
bus by the [board file](board-file.md).

A plugin can take two roles on an I2C bus, and can also drive a GPIO pin or
an analog pin:

* **target**: answers at an address, like a real part;
* **tap**: observes every transaction on the bus, without taking part
  (protocol checker, custom logger).

On a CAN bus (`bus = "can.MCANA"`) a plugin is a **node** that sends and
receives frames like the other ECUs, or a **tap** that sees every frame:
`.can_node` and `.can_tap` in the descriptor, described in the
[plugin API](../reference/plugin-api.md#can-node).

## Use a built-in plugin

Plugins shipped with the emulator are in `plugins/`. They are compiled in on
request, like any other:

```
zig build -Doptimize=ReleaseFast -Dplugin=plugins/eeprom_24xx/eeprom_24xx.zig
zig-out/bin/c2kemu --list_plugins
```

### `eeprom_24xx`: 24xx serial EEPROM

Page writes, ack polling during the write cycle, write protection, content
kept in a file across runs.

```toml
[[participant]]
bus = "i2c.I2CA"
address = 0x50
model = "eeprom_24xx"
params = { part = "24AA256UID", file = "eeprom.bin", serial = 0x1234 }
```

| Parameter | Meaning | Default |
|---|---|---|
| `part` | `24LC64`, `24LC256`, `24LC512`, `24AA256UID` | `24AA256UID` |
| `file` | backing file; created erased (0xFF) when missing, saved at the end of the run. Without it, content is lost at exit | none |
| `write_cycle_us` | internal write cycle time | 5000 |
| `write_protect` | WP pin tied high: writes are acknowledged but ignored | false |
| `eui48`, `eui64`, `serial` | factory values of the 24AA256UID read-only area | |

### `buck_plant`: three-phase buck stage

A model of a power stage for closed-loop runs: it taps the gate pins and drives
the current sense and the output voltage on analog pins, exactly integrated
between edges. Zig (`buck_plant`) and C (`buck_plant_c`) versions give the same
waveforms. Its parameters are described in `plugins/examples/buck_plant.zig` and
used in the [closed-loop tutorial](../tutorials/closed-loop-plant.md).

## Write a plugin

A plugin is one source file defining a *descriptor*: its name, how to create
an instance, and its callbacks for each role it supports. The example below
is an I2C target with one register: a write stores a byte, a read returns it.

=== "C"

    ```c title="my_part.c"
    #include <stdlib.h>
    #include "c2k_plugin.h"

    typedef struct { uint8_t value; } my_part;

    static void *create(const c2k_host *host, c2k_role role) {
        int64_t initial = 0;
        if (host->param_int(host->ctx, "initial", &initial) == C2K_PARAM_INVALID)
            return NULL;
        my_part *self = calloc(1, sizeof *self);
        if (self != NULL) self->value = (uint8_t)initial;
        return self;
    }

    static void destroy(void *instance) { free(instance); }

    static bool on_start(void *instance, c2k_time now, c2k_i2c_direction direction) {
        return true;                       /* ACK the address */
    }

    static bool on_write(void *instance, c2k_time now, uint8_t value) {
        ((my_part *)instance)->value = value;
        return true;                       /* ACK the byte */
    }

    static uint8_t on_read(void *instance, c2k_time now, bool controller_ack) {
        return ((my_part *)instance)->value;
    }

    static const c2k_i2c_target_ops target_ops = {
        .on_start = on_start,
        .on_write = on_write,
        .on_read = on_read,
    };

    C2K_PLUGIN_DESCRIPTOR = {
        .abi_version = C2K_PLUGIN_ABI_VERSION,
        .name = "my_part",
        .create = create,
        .destroy = destroy,
        .i2c_target = &target_ops,
    };
    ```

=== "Zig"

    ```zig title="my_part.zig"
    const std = @import("std");
    const c2k = @import("c2k_plugin");

    const MyPart = struct {
        value: u8,

        fn cast(instance: *anyopaque) *MyPart {
            return @ptrCast(@alignCast(instance));
        }
    };

    fn create(host: *const c2k.Host, _: c2k.Role) callconv(.c) ?*anyopaque {
        var initial: i64 = 0;
        if (host.param_int(host.ctx, "initial", &initial) == .invalid) return null;
        const self = std.heap.page_allocator.create(MyPart) catch return null;
        self.* = .{ .value = @truncate(@as(u64, @bitCast(initial))) };
        return self;
    }

    fn destroy(instance: *anyopaque) callconv(.c) void {
        std.heap.page_allocator.destroy(MyPart.cast(instance));
    }

    fn onStart(_: *anyopaque, _: c2k.Time, _: c2k.I2cDirection) callconv(.c) bool {
        return true; // ACK the address
    }

    fn onWrite(instance: *anyopaque, _: c2k.Time, value: u8) callconv(.c) bool {
        MyPart.cast(instance).value = value;
        return true; // ACK the byte
    }

    fn onRead(instance: *anyopaque, _: c2k.Time, _: bool) callconv(.c) u8 {
        return MyPart.cast(instance).value;
    }

    pub const descriptor: c2k.Plugin = .{
        .abi_version = c2k.abi_version,
        .name = "my_part",
        .create = create,
        .destroy = destroy,
        .i2c_target = &.{
            .on_start = onStart,
            .on_write = onWrite,
            .on_read = onRead,
        },
    };
    ```

C++ plugins include the same header as C and need C++20.

### Compile it in

```
zig build -Doptimize=ReleaseFast -Dplugin=path/to/my_part.c
zig-out/bin/c2kemu --list_plugins
```

`-Dplugin` takes one `.zig`, `.c` or `.cpp` file, relative to the directory
`zig build` is run from, and can be repeated. No other toolchain is needed:
Zig compiles C and C++.

### Use it

```toml
[[participant]]
bus = "i2c.I2CA"
address = 0x48
model = "my_part"
params = { initial = 0x5A }
```

### Read parameters

`create` reads the participant's `params` through the host
(`param_int`, `param_bool`, `param_string`). An absent parameter leaves the
default untouched. Parameters the plugin never reads are reported as unknown
keys: a typo in a board file is caught at startup. To refuse a value, call
`host->reject(host->ctx, "message")` and return `NULL`.

### Use emulated time

Every bus callback receives `now`: the CPU cycle count and the emulated time
in picoseconds. A part with internal delays compares timestamps; the EEPROM
plugin does it to stay busy for its write cycle:

```c
static bool on_start(void *instance, c2k_time now, c2k_i2c_direction direction) {
    my_part *self = instance;
    return now.ps >= self->busy_until_ps;   /* NACK while busy */
}
```

### Keep state across resets and runs

* `on_reset` is called at each device reset, with its kind. Off-chip parts
  usually only react to `C2K_RESET_POWER_ON`.
* `on_persist` is called at the end of the run: save what must survive (e.g.
  memory content to a file).

## Observe a bus with a tap

A tap implements `on_event` and receives each start, byte and stop of the
bus:

```c
static void on_event(void *instance, c2k_time now, const c2k_i2c_event *event) {
    if (event->kind == C2K_I2C_EVENT_START && event->response == C2K_I2C_NACK)
        ((my_tap *)instance)->nacked_starts++;
}

static const c2k_i2c_tap_ops tap_ops = { .on_event = on_event };
```

Set `.i2c_tap = &tap_ops` in the descriptor, and `role = "tap"` in the board
file (no `address`).

## Drive a GPIO pin

A GPIO input plugin gives the level a pin carries over emulated time, e.g. a
button, an interlock or a sensor output. It implements `level`, the level at
a given time, and `next_edge_ps`, the time of the next change (`UINT64_MAX`
when there is none):

```c
typedef struct { uint64_t press_ps; } button;

static bool level(void *instance, c2k_time now) {
    return now.ps < ((button *)instance)->press_ps;   // active low: 1 until pressed
}

static uint64_t next_edge_ps(void *instance, c2k_time now) {
    uint64_t press_ps = ((button *)instance)->press_ps;
    return now.ps < press_ps ? press_ps : UINT64_MAX;
}

static const c2k_gpio_input_ops gpio_input_ops = { .level = level, .next_edge_ps = next_edge_ps };
```

Set `.gpio_input = &gpio_input_ops` in the descriptor and place the plugin on
a pin in the board file:

```toml
[[participant]]
bus = "gpio.GPIO20"
model = "button"
params = { press_us = 250 }
```

The emulator stops at each edge, so firmware sees it at the right cycle,
including in a pin read through `GPxDAT`. Constant levels and square waves do
not need a plugin: see `[gpio]` in the [board file](board-file.md#drive-gpio-inputs).
A pin takes one source; the plugin's level applies while the firmware does
not drive the pin as an output. See `plugins/test/button.c`.

## Drive an analog pin

An analog input plugin gives the voltage an analog pin carries over emulated
time, where a scripted `[analog]` source (constant, ramp, table) is not enough,
e.g. a thermistor, a sensor depending on the run. It implements `microvolts`,
the voltage at a given time, and `slope`, the slope at that time and until
when it holds:

```c
typedef struct { int64_t from_uv, to_uv; uint64_t period_ps; } ramp;

static int64_t microvolts(void *instance, uint64_t now_ps, const char *pin) {
    const ramp *r = instance;
    return r->from_uv + (int64_t)(((__int128)(r->to_uv - r->from_uv) * (now_ps % r->period_ps)) / r->period_ps);
}

static void slope(void *instance, uint64_t now_ps, const char *pin, double *uv_per_ps, uint64_t *valid_until_ps) {
    const ramp *r = instance;
    *uv_per_ps = (double)(r->to_uv - r->from_uv) / (double)r->period_ps;
    *valid_until_ps = now_ps - now_ps % r->period_ps + r->period_ps;   // until the wrap
}

static const c2k_analog_input_ops analog_input_ops = { .microvolts = microvolts, .slope = slope };
```

Set `.analog_input = &analog_input_ops` in the descriptor and put the plugin on
an analog pin in the board file:

```toml
[analog]
A0 = { source = "plugin", model = "ramp", params = { period_us = 1000 }, noise_mv = 2 }
```

The comparators use the slope to compute when their input crosses the
threshold instead of polling. A plugin that cannot predict reports slope 0
valid until `now_ps + 1`: the comparator then polls every cycle, which is
correct but slower. A model driven by the device (a plant) cannot know when its
inputs change the slope: it announces the current slope for a short horizon, and
the comparator looks again after it (`buck_plant`: 1 us, the resolution of the
trip time). The ADC reads the voltage at the end of the sample window of
the SOC. See `plugins/test/analog.c`.

## Observe pins and analog outputs

A pin tap receives each level change of GPIO pins as the board sees them, for
instance the gate signals of a power stage driven by ePWM outputs, after the pin
mux, the dead band and the trip zone actions. It implements `on_edge`:

```c
static void on_edge(void *instance, c2k_time now, const char *pin, bool level) {
    stage *s = instance;
    s->gate_changed_at_ps = now.ps;   // exact time of the edge
    s->gate_high = level;
}

static const c2k_pin_tap_ops pin_tap_ops = { .on_edge = on_edge };
```

Set `.pin_tap = &pin_tap_ops` in the descriptor and list the pins in the board
file, one instance for all of them:

```toml
[[participant]]
bus = "gpio"
pins = ["GPIO0", "GPIO1"]
role = "tap"
model = "power_stage"
```

`bus = "gpio.GPIO0"` taps a single pin. An analog output tap has the same shape
with `on_value(instance, now, pin, microvolts)`, `.analog_output_tap` in the
descriptor, and `bus = "analog"`, `pins = ["DACA"]` in the board file (the
buffered DAC outputs of the device).

Edges are delivered with their exact time, after the emulator has run its
current slice, and always before one of your analog input plugins is asked for a
voltage: a plant model that reads the gate pins and drives an ADC pin sees every
edge before the time it is asked about. It must not call back into the emulator.

Each participant gets its own instance, whatever the roles the plugin supports:
a model that drives an analog pin from the PWM edges is two participants (an
analog input in `[analog]`, a pin tap) which share their state through a
variable of the plugin's source file. See `plugins/test/taps.c`, and
`plugins/examples/buck_plant.zig` for a complete model closing the loop around
`control_loop` ([tutorial](../tutorials/closed-loop-plant.md)).

## Describe it to the UI

A plugin may embed a manifest: a TOML file that gives the System panel its name, kind, a description, which
inputs feed which outputs and the labels of its signals. Without one it is drawn as a block named after its model.

1. Write `<plugin>.manifest.toml` next to the source (see `plugins/examples/buck_plant.manifest.toml`):

    ```toml
    name = "24xx serial EEPROM"
    kind = "memory"
    ```

2. Embed it in the descriptor: in Zig `.manifest = manifest.ptr, .manifest_len = manifest.len` with
   `const manifest = @embedFile("<plugin>.manifest.toml");`; in C
   `static const char manifest[] = {\n#embed "<plugin>.manifest.toml"\n};` with `.manifest = manifest,
   .manifest_len = sizeof manifest`.

The keys are in the [plugin API reference](../reference/plugin-api.md#manifest). A mistake in the manifest stops
the run at start with the plugin and the key named.

## Rules

* Callbacks run inside the emulation and must not block.
* C++ exceptions must not escape callbacks.
* One source file per C/C++ plugin (Zig: the root file and its relative
  imports); no extra link libraries.

Complete examples: `plugins/test/registers.c`, `registers.cpp` and
`registers.zig` (the same register file in the three languages), and
`plugins/eeprom_24xx/eeprom_24xx.zig`. All types and callbacks are in the
[plugin API reference](../reference/plugin-api.md).
