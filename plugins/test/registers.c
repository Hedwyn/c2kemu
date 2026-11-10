/*
 * Test plugin, C version of registers.zig: 16-byte register file as I2C
 * target, event counter as I2C tap. Counters are exported for the plugin
 * tests.
 *
 * @date: 05.11.2026
 * @author: Baptiste Pestourie
 * SPDX-License-Identifier: LGPL-3.0-only
 */

#include <stdlib.h>
#include <string.h>

#include "c2k_plugin.h"

uint32_t c2k_test_c_live;
uint32_t c2k_test_c_tap_events;
uint32_t c2k_test_c_persists;

typedef struct registers {
    uint8_t data[16];
    uint8_t fill;
    uint8_t pointer;
    bool pointer_set;
    bool read_only;
} registers;

static void *create(const c2k_host *host, c2k_role role) {
    (void)role;
    int64_t fill = 0;
    bool read_only = false;
    const char *label = NULL;
    if (host->param_int(host->ctx, "fill", &fill) == C2K_PARAM_INVALID) return NULL;
    if (host->param_bool(host->ctx, "read_only", &read_only) == C2K_PARAM_INVALID) return NULL;
    if (host->param_string(host->ctx, "label", &label) == C2K_PARAM_INVALID) return NULL;
    if (fill < 0 || fill > 0xFF) {
        host->reject(host->ctx, "fill out of range");
        return NULL;
    }
    if (label != NULL && strcmp(label, "reject") == 0) {
        host->reject(host->ctx, "label rejected");
        return NULL;
    }
    registers *self = calloc(1, sizeof *self);
    if (self == NULL) return NULL;
    self->fill = (uint8_t)fill;
    self->read_only = read_only;
    memset(self->data, self->fill, sizeof self->data);
    c2k_test_c_live++;
    return self;
}

static void destroy(void *instance) {
    free(instance);
    c2k_test_c_live--;
}

static bool on_start(void *instance, c2k_time now, c2k_i2c_direction direction) {
    (void)now;
    (void)direction;
    registers *self = instance;
    self->pointer_set = false;
    return true;
}

static bool on_write(void *instance, c2k_time now, uint8_t value) {
    (void)now;
    registers *self = instance;
    if (!self->pointer_set) {
        self->pointer = value % sizeof self->data;
        self->pointer_set = true;
        return true;
    }
    if (self->read_only) return false;
    self->data[self->pointer] = value;
    self->pointer = (self->pointer + 1) % sizeof self->data;
    return true;
}

static uint8_t on_read(void *instance, c2k_time now, bool controller_ack) {
    (void)now;
    (void)controller_ack;
    registers *self = instance;
    uint8_t value = self->data[self->pointer];
    self->pointer = (self->pointer + 1) % sizeof self->data;
    return value;
}

static void on_reset(void *instance, c2k_reset_kind kind) {
    registers *self = instance;
    if (kind == C2K_RESET_POWER_ON) memset(self->data, self->fill, sizeof self->data);
}

static int on_persist(void *instance) {
    (void)instance;
    c2k_test_c_persists++;
    return 0;
}

static void on_event(void *instance, c2k_time now, const c2k_i2c_event *event) {
    (void)instance;
    (void)now;
    (void)event;
    c2k_test_c_tap_events++;
}

static const c2k_i2c_target_ops target_ops = {
    .on_start = on_start,
    .on_write = on_write,
    .on_read = on_read,
    .on_reset = on_reset,
    .on_persist = on_persist,
};

static const c2k_i2c_tap_ops tap_ops = {
    .on_event = on_event,
};

C2K_PLUGIN_DESCRIPTOR = {
    .abi_version = C2K_PLUGIN_ABI_VERSION,
    .name = "test_registers_c",
    .create = create,
    .destroy = destroy,
    .i2c_target = &target_ops,
    .i2c_tap = &tap_ops,
};
