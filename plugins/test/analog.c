/*
 * Test plugin: analog input source. Parameter `shape`:
 *   constant  `from_uv` for ever (default);
 *   ramp      sawtooth from `from_uv` to `to_uv` every `period_us`, exact slope
 *             valid until the wrap;
 *   step      `from_uv`, then `to_uv` from `step_at_us`; the slope is 0 and
 *             invalid from the step on;
 *   noslope   the ramp, without predictions (the emulator polls).
 *
 * @date: 20.11.2026
 * @author: Baptiste Pestourie
 * SPDX-License-Identifier: LGPL-3.0-only
 */

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "c2k_plugin.h"

enum shape { CONSTANT, RAMP, STEP, NOSLOPE };

typedef struct source {
    enum shape shape;
    int64_t from_uv;
    int64_t to_uv;
    uint64_t period_ps;
    uint64_t step_at_ps;
} source;

static void *create(const c2k_host *host, c2k_role role) {
    (void)role;
    source *self = calloc(1, sizeof *self);
    if (self == NULL) return NULL;
    const char *shape = "constant";
    int64_t period_us = 0;
    int64_t step_at_us = 0;
    if (host->param_string(host->ctx, "shape", &shape) == C2K_PARAM_INVALID ||
        host->param_int(host->ctx, "from_uv", &self->from_uv) == C2K_PARAM_INVALID ||
        host->param_int(host->ctx, "to_uv", &self->to_uv) == C2K_PARAM_INVALID ||
        host->param_int(host->ctx, "period_us", &period_us) == C2K_PARAM_INVALID ||
        host->param_int(host->ctx, "step_at_us", &step_at_us) == C2K_PARAM_INVALID) {
        free(self);
        return NULL;
    }
    if (strcmp(shape, "constant") == 0) self->shape = CONSTANT;
    else if (strcmp(shape, "ramp") == 0) self->shape = RAMP;
    else if (strcmp(shape, "step") == 0) self->shape = STEP;
    else if (strcmp(shape, "noslope") == 0) self->shape = NOSLOPE;
    else {
        host->reject(host->ctx, "unknown shape");
        free(self);
        return NULL;
    }
    self->period_ps = (uint64_t)period_us * 1000000u;
    self->step_at_ps = (uint64_t)step_at_us * 1000000u;
    return self;
}

static void destroy(void *instance) {
    free(instance);
}

static int64_t microvolts(void *instance, uint64_t now_ps, const char *pin) {
    (void)pin;
    const source *self = instance;
    switch (self->shape) {
    case STEP:
        return now_ps < self->step_at_ps ? self->from_uv : self->to_uv;
    case RAMP:
    case NOSLOPE:
        if (self->period_ps == 0) return self->from_uv;
        return self->from_uv + (int64_t)(((__int128)(self->to_uv - self->from_uv) * (__int128)(now_ps % self->period_ps)) / (__int128)self->period_ps);
    default:
        return self->from_uv;
    }
}

static void slope(void *instance, uint64_t now_ps, const char *pin, double *uv_per_ps, uint64_t *valid_until_ps) {
    (void)pin;
    const source *self = instance;
    *uv_per_ps = 0;
    *valid_until_ps = UINT64_MAX;
    switch (self->shape) {
    case STEP:
        if (now_ps < self->step_at_ps) *valid_until_ps = self->step_at_ps;
        break;
    case RAMP:
        if (self->period_ps != 0) {
            *uv_per_ps = (double)(self->to_uv - self->from_uv) / (double)self->period_ps;
            *valid_until_ps = now_ps - now_ps % self->period_ps + self->period_ps;
        }
        break;
    case NOSLOPE:
        *valid_until_ps = now_ps + 1;
        break;
    default:
        break;
    }
}

static const c2k_analog_input_ops analog_input_ops = {
    .microvolts = microvolts,
    .slope = slope,
};

C2K_PLUGIN_DESCRIPTOR = {
    .abi_version = C2K_PLUGIN_ABI_VERSION,
    .name = "test_analog_c",
    .create = create,
    .destroy = destroy,
    .analog_input = &analog_input_ops,
};
