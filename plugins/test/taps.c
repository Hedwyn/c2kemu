/*
 * Test plugin: pin tap and analog output tap. Records the changes it is told
 * of in exported arrays (the first 32), which the plugin tests read.
 *
 * @date: 20.11.2026
 * @author: Baptiste Pestourie
 * SPDX-License-Identifier: LGPL-3.0-only
 */

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "c2k_plugin.h"

#define RECORDS 32

uint32_t c2k_test_taps_c_live;
uint32_t c2k_test_taps_c_edges;
uint64_t c2k_test_taps_c_edge_cycle[RECORDS];
uint64_t c2k_test_taps_c_edge_ps[RECORDS];
uint32_t c2k_test_taps_c_edge_pin[RECORDS];
uint8_t c2k_test_taps_c_edge_level[RECORDS];
uint32_t c2k_test_taps_c_values;
uint64_t c2k_test_taps_c_value_cycle[RECORDS];
uint64_t c2k_test_taps_c_value_ps[RECORDS];
char c2k_test_taps_c_value_pin[RECORDS][8];
int64_t c2k_test_taps_c_value_uv[RECORDS];

static void *create(const c2k_host *host, c2k_role role) {
    (void)host;
    (void)role;
    c2k_test_taps_c_live++;
    return &c2k_test_taps_c_live;
}

static void destroy(void *instance) {
    (void)instance;
    c2k_test_taps_c_live--;
}

static void on_edge(void *instance, c2k_time now, const char *pin, bool level) {
    (void)instance;
    uint32_t n = c2k_test_taps_c_edges++;
    if (n >= RECORDS) return;
    c2k_test_taps_c_edge_cycle[n] = now.cycle;
    c2k_test_taps_c_edge_ps[n] = now.ps;
    c2k_test_taps_c_edge_pin[n] = (uint32_t)atoi(pin + 4);
    c2k_test_taps_c_edge_level[n] = level;
}

static void on_value(void *instance, c2k_time now, const char *pin, int64_t microvolts) {
    (void)instance;
    uint32_t n = c2k_test_taps_c_values++;
    if (n >= RECORDS) return;
    c2k_test_taps_c_value_cycle[n] = now.cycle;
    c2k_test_taps_c_value_ps[n] = now.ps;
    strncpy(c2k_test_taps_c_value_pin[n], pin, 7);
    c2k_test_taps_c_value_uv[n] = microvolts;
}

static const c2k_pin_tap_ops pin_tap_ops = {.on_edge = on_edge};
static const c2k_analog_output_tap_ops analog_output_tap_ops = {.on_value = on_value};

C2K_PLUGIN_DESCRIPTOR = {
    .abi_version = C2K_PLUGIN_ABI_VERSION,
    .name = "test_taps_c",
    .create = create,
    .destroy = destroy,
    .pin_tap = &pin_tap_ops,
    .analog_output_tap = &analog_output_tap_ops,
};
