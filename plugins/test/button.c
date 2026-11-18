/*
 * Test plugin: an active-low button on a GPIO pin. Reads 1 until `press_us`
 * microseconds, then 0.
 *
 * @date: 18.11.2026
 * @author: Baptiste Pestourie
 * SPDX-License-Identifier: LGPL-3.0-only
 */

#include <stdint.h>
#include <stdlib.h>

#include "c2k_plugin.h"

typedef struct button {
    uint64_t press_ps;
} button;

static void *create(const c2k_host *host, c2k_role role) {
    (void)role;
    int64_t press_us = 0;
    if (host->param_int(host->ctx, "press_us", &press_us) == C2K_PARAM_INVALID) return NULL;
    if (press_us < 0) {
        host->reject(host->ctx, "press_us must not be negative");
        return NULL;
    }
    button *self = calloc(1, sizeof *self);
    if (self == NULL) return NULL;
    self->press_ps = (uint64_t)press_us * 1000000u;
    return self;
}

static void destroy(void *instance) {
    free(instance);
}

static bool level(void *instance, c2k_time now) {
    return now.ps < ((button *)instance)->press_ps;
}

static uint64_t next_edge_ps(void *instance, c2k_time now) {
    uint64_t press_ps = ((button *)instance)->press_ps;
    return now.ps < press_ps ? press_ps : UINT64_MAX;
}

static const c2k_gpio_input_ops gpio_input_ops = {
    .level = level,
    .next_edge_ps = next_edge_ps,
};

C2K_PLUGIN_DESCRIPTOR = {
    .abi_version = C2K_PLUGIN_ABI_VERSION,
    .name = "test_button_c",
    .create = create,
    .destroy = destroy,
    .gpio_input = &gpio_input_ops,
};
