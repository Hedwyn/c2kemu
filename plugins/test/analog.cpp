/*
 * Test plugin, C++ version of analog.c: analog input source, parameter
 * `shape` (constant, ramp, step, noslope), `from_uv`, `to_uv`, `period_us`,
 * `step_at_us`.
 *
 * @date: 20.11.2026
 * @author: Baptiste Pestourie
 * SPDX-License-Identifier: LGPL-3.0-only
 */

#include <cstdint>
#include <limits>
#include <new>
#include <string_view>

#include "c2k_plugin.h"

namespace {

enum class Shape { constant, ramp, step, noslope };

struct Source {
    Shape shape = Shape::constant;
    int64_t from_uv = 0;
    int64_t to_uv = 0;
    uint64_t period_ps = 0;
    uint64_t step_at_ps = 0;

    int64_t microvolts(uint64_t now_ps) const {
        switch (shape) {
        case Shape::step:
            return now_ps < step_at_ps ? from_uv : to_uv;
        case Shape::ramp:
        case Shape::noslope:
            if (period_ps == 0) return from_uv;
            return from_uv + static_cast<int64_t>(static_cast<__int128>(to_uv - from_uv) * static_cast<__int128>(now_ps % period_ps) / static_cast<__int128>(period_ps));
        default:
            return from_uv;
        }
    }

    void slope(uint64_t now_ps, double *uv_per_ps, uint64_t *valid_until_ps) const {
        *uv_per_ps = 0;
        *valid_until_ps = std::numeric_limits<uint64_t>::max();
        switch (shape) {
        case Shape::step:
            if (now_ps < step_at_ps) *valid_until_ps = step_at_ps;
            break;
        case Shape::ramp:
            if (period_ps != 0) {
                *uv_per_ps = static_cast<double>(to_uv - from_uv) / static_cast<double>(period_ps);
                *valid_until_ps = now_ps - now_ps % period_ps + period_ps;
            }
            break;
        case Shape::noslope:
            *valid_until_ps = now_ps + 1;
            break;
        default:
            break;
        }
    }
};

const Source *self(void *instance) { return static_cast<const Source *>(instance); }

void *create(const c2k_host *host, c2k_role) {
    const char *shape_name = "constant";
    int64_t period_us = 0;
    int64_t step_at_us = 0;
    Source source;
    if (host->param_string(host->ctx, "shape", &shape_name) == C2K_PARAM_INVALID ||
        host->param_int(host->ctx, "from_uv", &source.from_uv) == C2K_PARAM_INVALID ||
        host->param_int(host->ctx, "to_uv", &source.to_uv) == C2K_PARAM_INVALID ||
        host->param_int(host->ctx, "period_us", &period_us) == C2K_PARAM_INVALID ||
        host->param_int(host->ctx, "step_at_us", &step_at_us) == C2K_PARAM_INVALID) {
        return nullptr;
    }
    const std::string_view name = shape_name;
    if (name == "constant") source.shape = Shape::constant;
    else if (name == "ramp") source.shape = Shape::ramp;
    else if (name == "step") source.shape = Shape::step;
    else if (name == "noslope") source.shape = Shape::noslope;
    else {
        host->reject(host->ctx, "unknown shape");
        return nullptr;
    }
    source.period_ps = static_cast<uint64_t>(period_us) * 1000000u;
    source.step_at_ps = static_cast<uint64_t>(step_at_us) * 1000000u;
    return new (std::nothrow) Source(source);
}

void destroy(void *instance) { delete static_cast<Source *>(instance); }

int64_t microvolts(void *instance, uint64_t now_ps, const char *) { return self(instance)->microvolts(now_ps); }

void slope(void *instance, uint64_t now_ps, const char *, double *uv_per_ps, uint64_t *valid_until_ps) {
    self(instance)->slope(now_ps, uv_per_ps, valid_until_ps);
}

const c2k_analog_input_ops analog_input_ops = {
    .microvolts = microvolts,
    .slope = slope,
};

} // namespace

C2K_PLUGIN_DESCRIPTOR = {
    .abi_version = C2K_PLUGIN_ABI_VERSION,
    .name = "test_analog_cpp",
    .create = create,
    .destroy = destroy,
    .analog_input = &analog_input_ops,
};
