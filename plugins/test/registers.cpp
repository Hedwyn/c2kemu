/*
 * Test plugin, C++ version of registers.zig: 16-byte register file as I2C
 * target, event counter as I2C tap. Counters are exported for the plugin
 * tests.
 *
 * @date: 05.11.2026
 * @author: Baptiste Pestourie
 * SPDX-License-Identifier: LGPL-3.0-only
 */

#include <array>
#include <cstdint>
#include <new>
#include <string_view>

#include "c2k_plugin.h"

extern "C" {
uint32_t c2k_test_cpp_live;
uint32_t c2k_test_cpp_tap_events;
uint32_t c2k_test_cpp_persists;
}

namespace {

class Registers {
public:
    Registers(uint8_t fill, bool read_only) : fill_(fill), read_only_(read_only) {
        data_.fill(fill_);
        c2k_test_cpp_live++;
    }

    ~Registers() { c2k_test_cpp_live--; }

    bool start() {
        pointer_set_ = false;
        return true;
    }

    bool write(uint8_t value) {
        if (!pointer_set_) {
            pointer_ = value % data_.size();
            pointer_set_ = true;
            return true;
        }
        if (read_only_) return false;
        data_[pointer_] = value;
        pointer_ = (pointer_ + 1) % data_.size();
        return true;
    }

    uint8_t read() {
        const uint8_t value = data_[pointer_];
        pointer_ = (pointer_ + 1) % data_.size();
        return value;
    }

    void reset(c2k_reset_kind kind) {
        if (kind == C2K_RESET_POWER_ON) data_.fill(fill_);
    }

private:
    std::array<uint8_t, 16> data_{};
    uint8_t fill_;
    bool read_only_;
    std::size_t pointer_ = 0;
    bool pointer_set_ = false;
};

Registers *self(void *instance) { return static_cast<Registers *>(instance); }

void *create(const c2k_host *host, c2k_role) {
    int64_t fill = 0;
    bool read_only = false;
    const char *label = nullptr;
    if (host->param_int(host->ctx, "fill", &fill) == C2K_PARAM_INVALID) return nullptr;
    if (host->param_bool(host->ctx, "read_only", &read_only) == C2K_PARAM_INVALID) return nullptr;
    if (host->param_string(host->ctx, "label", &label) == C2K_PARAM_INVALID) return nullptr;
    if (fill < 0 || fill > 0xFF) {
        host->reject(host->ctx, "fill out of range");
        return nullptr;
    }
    if (label != nullptr && std::string_view(label) == "reject") {
        host->reject(host->ctx, "label rejected");
        return nullptr;
    }
    return new (std::nothrow) Registers(static_cast<uint8_t>(fill), read_only);
}

void destroy(void *instance) { delete self(instance); }

bool on_start(void *instance, c2k_time, c2k_i2c_direction) { return self(instance)->start(); }

bool on_write(void *instance, c2k_time, uint8_t value) { return self(instance)->write(value); }

uint8_t on_read(void *instance, c2k_time, bool) { return self(instance)->read(); }

void on_reset(void *instance, c2k_reset_kind kind) { self(instance)->reset(kind); }

int on_persist(void *) {
    c2k_test_cpp_persists++;
    return 0;
}

void on_event(void *, c2k_time, const c2k_i2c_event *) { c2k_test_cpp_tap_events++; }

const c2k_i2c_target_ops target_ops = {
    .on_start = on_start,
    .on_write = on_write,
    .on_read = on_read,
    .on_stop = nullptr,
    .on_reset = on_reset,
    .on_persist = on_persist,
};

const c2k_i2c_tap_ops tap_ops = {
    .on_event = on_event,
};

} // namespace

C2K_PLUGIN_DESCRIPTOR = {
    .abi_version = C2K_PLUGIN_ABI_VERSION,
    .name = "test_registers_cpp",
    .create = create,
    .destroy = destroy,
    .i2c_target = &target_ops,
    .i2c_tap = &tap_ops,
};
