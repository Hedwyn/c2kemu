/*
 * c2kemu plugin API.
 *
 * A plugin is user code acting as a participant on the emulator's virtual
 * buses and pins: an I2C target answering transactions, a tap observing a
 * bus or the outputs of the device, a source driving a pin.
 * Plugins are compiled into the emulator (`zig build -Dplugin=<file>`, one
 * source file per C/C++ plugin) and instantiated by name from a board file
 * (`model = "<name>"`), any number of times.
 *
 * A plugin defines one descriptor with C2K_PLUGIN_DESCRIPTOR:
 *
 *     C2K_PLUGIN_DESCRIPTOR = {
 *         .abi_version = C2K_PLUGIN_ABI_VERSION,
 *         .name = "my_part",
 *         .create = my_create,
 *         .destroy = my_destroy,
 *         .i2c_target = &my_target_ops,
 *     };
 *
 * C++ plugins need C++20 (designated initializers, in declaration order).
 *
 * Rules:
 * - Callbacks run synchronously inside the emulation step and must not block.
 * - C++ exceptions must not escape callbacks.
 * - Parameters (`params` of the board file) are only readable during create.
 *   Every parameter must be read: the others are reported as unknown keys.
 *
 * The Zig side of this API is include/c2k_plugin.zig; both must stay in sync.
 *
 * @date: 05.11.2026
 * @author: Baptiste Pestourie
 * SPDX-License-Identifier: MIT
 */

#ifndef C2K_PLUGIN_H
#define C2K_PLUGIN_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define C2K_PLUGIN_ABI_VERSION 4u

/* Emulated time of a call. */
typedef struct c2k_time {
    /* CPU cycle count. */
    uint64_t cycle;
    /* Emulated time at `cycle`, in picoseconds. */
    uint64_t ps;
} c2k_time;

/* Role of an instance, given to create. */
typedef enum c2k_role {
    C2K_ROLE_I2C_TARGET = 0,
    C2K_ROLE_I2C_TAP = 1,
    /* Reserved: no CAN bus yet. */
    C2K_ROLE_CAN_NODE = 2,
    C2K_ROLE_CAN_TAP = 3,
    C2K_ROLE_GPIO_INPUT = 4,
    C2K_ROLE_ANALOG_INPUT = 5,
    C2K_ROLE_PIN_TAP = 6,
    C2K_ROLE_ANALOG_OUTPUT_TAP = 7,
} c2k_role;

typedef enum c2k_reset_kind {
    C2K_RESET_POWER_ON = 0,
    C2K_RESET_WARM = 1,
} c2k_reset_kind;

typedef enum c2k_param_status {
    C2K_PARAM_OK = 0,
    /* Not in the board file: the plugin applies its default. */
    C2K_PARAM_ABSENT = 1,
    /* Wrong type, already reported: create must return NULL. */
    C2K_PARAM_INVALID = 2,
} c2k_param_status;

/* Emulator services available during create. Parameter getters leave *value
 * unchanged when the parameter is absent. */
typedef struct c2k_host {
    void *ctx;
    c2k_param_status (*param_int)(void *ctx, const char *key, int64_t *value);
    c2k_param_status (*param_bool)(void *ctx, const char *key, bool *value);
    /* The string lives as long as the instance. */
    c2k_param_status (*param_string)(void *ctx, const char *key, const char **value);
    /* Rejects the parameters with a message; create must then return NULL. */
    void (*reject)(void *ctx, const char *message);
} c2k_host;

typedef enum c2k_i2c_direction {
    C2K_I2C_WRITE = 0,
    C2K_I2C_READ = 1,
} c2k_i2c_direction;

/* I2C target callbacks. on_stop, on_reset and on_persist may be NULL. */
typedef struct c2k_i2c_target_ops {
    /* Start or repeated start at the target's address. Returns the ACK. */
    bool (*on_start)(void *instance, c2k_time now, c2k_i2c_direction direction);
    /* Byte written by the controller. Returns the ACK. */
    bool (*on_write)(void *instance, c2k_time now, uint8_t value);
    /* Byte read by the controller, which ACKs it unless it is the last one. */
    uint8_t (*on_read)(void *instance, c2k_time now, bool controller_ack);
    /* End of the target's transaction. */
    void (*on_stop)(void *instance, c2k_time now);
    /* Device reset; off-chip parts usually only react to power-on resets. */
    void (*on_reset)(void *instance, c2k_reset_kind kind);
    /* Saves persistent state (e.g. at the end of the run). 0 on success. */
    int (*on_persist)(void *instance);
} c2k_i2c_target_ops;

typedef enum c2k_i2c_event_kind {
    C2K_I2C_EVENT_START = 0,
    C2K_I2C_EVENT_BYTE = 1,
    C2K_I2C_EVENT_STOP = 2,
} c2k_i2c_event_kind;

typedef enum c2k_i2c_response {
    C2K_I2C_ACK = 0,
    C2K_I2C_NACK = 1,
    /* A target holds the bus. */
    C2K_I2C_STUCK = 2,
} c2k_i2c_response;

/* Bus event seen by taps. */
typedef struct c2k_i2c_event {
    c2k_i2c_event_kind kind;
    /* Start and byte events. */
    c2k_i2c_direction direction;
    /* Start: 7-bit address, following a start without stop, response. */
    uint8_t address;
    bool repeated;
    c2k_i2c_response response;
    /* Byte: value, ACK by the target (write) or the controller (read). */
    uint8_t value;
    bool acked;
} c2k_i2c_event;

typedef struct c2k_i2c_tap_ops {
    void (*on_event)(void *instance, c2k_time now, const c2k_i2c_event *event);
} c2k_i2c_tap_ops;

/* GPIO input callbacks: the plugin drives the level seen by a pin the device
 * does not drive. Both are called by the emulator, never from within a plugin
 * call. */
typedef struct c2k_gpio_input_ops {
    /* Level of the pin at `now`. Called at the start and after every edge. */
    bool (*level)(void *instance, c2k_time now);
    /* Time in picoseconds of the first level change after `now`, UINT64_MAX
     * for none. */
    uint64_t (*next_edge_ps)(void *instance, c2k_time now);
} c2k_gpio_input_ops;

/* Analog input callbacks: the plugin drives the voltage of an analog pin the
 * device reads (ADC, comparators). Both are called by the emulator, never from
 * within a plugin call. Times are emulated picoseconds; queries are not made
 * in increasing time order. */
typedef struct c2k_analog_input_ops {
    /* Voltage of `pin` at `now_ps`, in microvolts. `pin` is the pin or pin
     * group of the board file entry ("A0", "A2/B6"). The ADC asks for the
     * voltage at the end of the sample window of the SOC, not at its trigger. */
    int64_t (*microvolts)(void *instance, uint64_t now_ps, const char *pin);
    /* Slope of the voltage at `now_ps`, in microvolts per picosecond, and the
     * time up to which it holds (UINT64_MAX for ever). The comparators predict
     * their crossings from it; a plugin that cannot predict reports a slope of
     * 0 valid until now_ps + 1, which the emulator polls every cycle. May be
     * NULL, with the same effect. */
    void (*slope)(void *instance, uint64_t now_ps, const char *pin, double *uv_per_ps, uint64_t *valid_until_ps);
} c2k_analog_input_ops;

/* Pin tap callbacks: the plugin observes the level the board sees on GPIO
 * pins, after the pin mux (a GPIO output, an ePWM output with its dead band and
 * routing, a level applied by a gpio_input plugin). Pins start low: a pin high
 * from the start reports an edge at time 0. Edges are
 * delivered in order, a little after they happen, with their exact time in
 * `now`: `now.ps` may fall inside a CPU slice and is the time of the VCD export
 * of the same run. The callback may not call back into the emulator. */
typedef struct c2k_pin_tap_ops {
    /* `pin` is the pin name of the board file ("GPIO12"). */
    void (*on_edge)(void *instance, c2k_time now, const char *pin, bool level);
} c2k_pin_tap_ops;

/* Analog output tap callbacks: the plugin observes the voltage the device
 * drives on an analog output pin (buffered DAC). Delivered as
 * the pin taps are. */
typedef struct c2k_analog_output_tap_ops {
    /* New voltage of `pin` ("DACA", "DACB") in microvolts. Called for each
     * change; an output that is not enabled is 0. */
    void (*on_value)(void *instance, c2k_time now, const char *pin, int64_t microvolts);
} c2k_analog_output_tap_ops;

typedef struct c2k_plugin {
    uint32_t abi_version;
    /* Model name in board files, unique among compiled-in plugins. */
    const char *name;
    /* New instance for `role`, NULL on failure. */
    void *(*create)(const c2k_host *host, c2k_role role);
    /* May be NULL. */
    void (*destroy)(void *instance);
    /* Callbacks of each role, NULL for roles the plugin does not support. */
    const c2k_i2c_target_ops *i2c_target;
    const c2k_i2c_tap_ops *i2c_tap;
    /* Reserved: no CAN bus yet, must be NULL. */
    const void *can_node;
    const void *can_tap;
    const c2k_gpio_input_ops *gpio_input;
    const c2k_analog_input_ops *analog_input;
    const c2k_pin_tap_ops *pin_tap;
    const c2k_analog_output_tap_ops *analog_output_tap;
} c2k_plugin;

#ifdef __cplusplus
}
#endif

/*
 * Each C/C++ plugin is built with a unique C2K_PLUGIN_ID, which names its
 * descriptor symbol in the plugin registry.
 */
#ifdef C2K_PLUGIN_ID
#define C2K_PLUGIN_CONCAT_(a, b) a##b
#define C2K_PLUGIN_CONCAT(a, b) C2K_PLUGIN_CONCAT_(a, b)
#ifdef __cplusplus
#define C2K_PLUGIN_DESCRIPTOR extern "C" const c2k_plugin C2K_PLUGIN_CONCAT(c2k_plugin_descriptor_, C2K_PLUGIN_ID)
#else
#define C2K_PLUGIN_DESCRIPTOR const c2k_plugin C2K_PLUGIN_CONCAT(c2k_plugin_descriptor_, C2K_PLUGIN_ID)
#endif
#endif

#endif /* C2K_PLUGIN_H */
