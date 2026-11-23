/*
 * Test plugin, C++ version of taps.c: pin tap and analog output tap, recording
 * the changes it is told of in exported arrays (the first 32).
 *
 * @date: 20.11.2026
 * @author: Baptiste Pestourie
 * SPDX-License-Identifier: LGPL-3.0-only
 */

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <new>

#include "c2k_plugin.h"

constexpr uint32_t records = 32;

extern "C" {
uint32_t c2k_test_taps_cpp_live;
uint32_t c2k_test_taps_cpp_edges;
uint64_t c2k_test_taps_cpp_edge_cycle[records];
uint64_t c2k_test_taps_cpp_edge_ps[records];
uint32_t c2k_test_taps_cpp_edge_pin[records];
uint8_t c2k_test_taps_cpp_edge_level[records];
uint32_t c2k_test_taps_cpp_values;
uint64_t c2k_test_taps_cpp_value_cycle[records];
uint64_t c2k_test_taps_cpp_value_ps[records];
char c2k_test_taps_cpp_value_pin[records][8];
int64_t c2k_test_taps_cpp_value_uv[records];
}

namespace {

struct Taps {
    Taps() { c2k_test_taps_cpp_live++; }
    ~Taps() { c2k_test_taps_cpp_live--; }

    void on_edge(c2k_time now, const char *pin, bool level) {
        uint32_t n = c2k_test_taps_cpp_edges++;
        if (n >= records) return;
        c2k_test_taps_cpp_edge_cycle[n] = now.cycle;
        c2k_test_taps_cpp_edge_ps[n] = now.ps;
        c2k_test_taps_cpp_edge_pin[n] = static_cast<uint32_t>(std::atoi(pin + 4));
        c2k_test_taps_cpp_edge_level[n] = level;
    }

    void on_value(c2k_time now, const char *pin, int64_t microvolts) {
        uint32_t n = c2k_test_taps_cpp_values++;
        if (n >= records) return;
        c2k_test_taps_cpp_value_cycle[n] = now.cycle;
        c2k_test_taps_cpp_value_ps[n] = now.ps;
        std::strncpy(c2k_test_taps_cpp_value_pin[n], pin, 7);
        c2k_test_taps_cpp_value_uv[n] = microvolts;
    }
};

void *create(const c2k_host *, c2k_role) {
    return new (std::nothrow) Taps;
}

void destroy(void *instance) {
    delete static_cast<Taps *>(instance);
}

void on_edge(void *instance, c2k_time now, const char *pin, bool level) {
    static_cast<Taps *>(instance)->on_edge(now, pin, level);
}

void on_value(void *instance, c2k_time now, const char *pin, int64_t microvolts) {
    static_cast<Taps *>(instance)->on_value(now, pin, microvolts);
}

constexpr c2k_pin_tap_ops pin_tap_ops = {.on_edge = on_edge};
constexpr c2k_analog_output_tap_ops analog_output_tap_ops = {.on_value = on_value};

}  // namespace

C2K_PLUGIN_DESCRIPTOR = {
    .abi_version = C2K_PLUGIN_ABI_VERSION,
    .name = "test_taps_cpp",
    .create = create,
    .destroy = destroy,
    .pin_tap = &pin_tap_ops,
    .analog_output_tap = &analog_output_tap_ops,
};
