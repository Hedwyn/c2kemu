/*
 * Three-phase interleaved buck stage as a plugin, in C: the same model as
 * `buck_plant.zig` (see its description of the model and of the parameters,
 * which are the same), written against the C header to show the ABI from C.
 * Both give the same bits: the arithmetic is the same operations in the same
 * order, and the build disables floating-point contraction.
 *
 * Model name `buck_plant_c`. One plant per process, shared by every instance.
 *
 * @date: 23.11.2026
 * @author: Baptiste Pestourie
 * SPDX-License-Identifier: LGPL-3.0-only
 */

#include <math.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "c2k_plugin.h"

#define PHASES 3
#define HISTORY_LIMIT (1 << 16)
#define NEVER UINT64_MAX

/* Linear system of one segment, over (total current, output voltage, filtered
 * voltage integral, filtered time, 1). */
#define ORDER 5

typedef struct {
    double m[ORDER][ORDER];
} matrix;

/* Switching state and electrical state at an instant: the gates hold from
 * `ps` on, the currents and voltage are the values at `ps`. */
typedef struct {
    uint64_t ps;
    bool gates[PHASES];
    double current[PHASES];
    double voltage;
} state;

typedef struct {
    uint64_t at_ps;
    double ohm;
} change;

typedef enum { SENSE, VOUT, IL1, IL2, IL3 } quantity;

typedef struct {
    double inductance;
    double capacitance;
    double load_ohm;
    double phase_ohm;
    double bus_v;
    double offset_uv;
    double gain_uv_per_a;
    double vout_div;
    uint64_t slope_ps;
    change changes[2];
    char gate_names[PHASES][16];
    state *history;
    size_t history_length;
    size_t history_capacity;
    state cursor;
    bool cursor_valid;
    uint64_t rise_ps;
    uint64_t fall_ps;
    int64_t duty_permille;
    char *trace;
    size_t trace_length;
    size_t trace_capacity;
    char *trace_path;
    uint32_t live;
} plant_model;

static plant_model plant = {
    .inductance = 220e-6,
    .capacitance = 470e-6,
    .load_ohm = 1.0,
    .phase_ohm = 0.02,
    .bus_v = 24.0,
    .offset_uv = 1700000,
    .gain_uv_per_a = 100000,
    .vout_div = 10,
    .slope_ps = 1000000,
    .changes = {{NEVER, 1.0}, {NEVER, 1.0}},
    .gate_names = {"GPIO0", "GPIO2", "GPIO4"},
};

typedef struct {
    quantity quantity;
} instance_data;

static bool start(plant_model *self) {
    if (self->history_length != 0) return true;
    self->history = malloc(HISTORY_LIMIT * sizeof(state));
    if (self->history == NULL) return false;
    self->history_capacity = HISTORY_LIMIT;
    state initial = {.ps = 0};
    self->history[self->history_length++] = initial;
    return true;
}

/* Exact integration. */

static matrix multiply(matrix a, matrix b) {
    matrix out;
    for (int row = 0; row < ORDER; row++) {
        for (int column = 0; column < ORDER; column++) {
            double sum = 0;
            for (int k = 0; k < ORDER; k++) sum += a.m[row][k] * b.m[k][column];
            out.m[row][column] = sum;
        }
    }
    return out;
}

static double larger(double a, double b) {
    return a > b ? a : b;
}

static double magnitude(double a) {
    return a < 0 ? -a : a;
}

/* exp(m * dt): Taylor series of the scaled matrix, then squaring. */
static matrix exponential(matrix m, double dt) {
    matrix a = m;
    double norm = 0;
    for (int row = 0; row < ORDER; row++) {
        double sum = 0;
        for (int column = 0; column < ORDER; column++) {
            a.m[row][column] = m.m[row][column] * dt;
            sum += magnitude(a.m[row][column]);
        }
        norm = larger(norm, sum);
    }
    uint32_t halvings = 0;
    while (norm > 0.5) {
        norm *= 0.5;
        halvings++;
    }
    for (uint32_t h = 0; h < halvings; h++) {
        for (int row = 0; row < ORDER; row++)
            for (int column = 0; column < ORDER; column++) a.m[row][column] *= 0.5;
    }
    matrix result;
    for (int row = 0; row < ORDER; row++)
        for (int column = 0; column < ORDER; column++) result.m[row][column] = row == column ? 1 : 0;
    matrix term = result;
    for (int k = 1; k < 21; k++) {
        term = multiply(term, a);
        double divisor = (double)k;
        double largest = 0;
        for (int row = 0; row < ORDER; row++) {
            for (int column = 0; column < ORDER; column++) {
                term.m[row][column] /= divisor;
                result.m[row][column] += term.m[row][column];
                largest = larger(largest, magnitude(term.m[row][column]));
            }
        }
        if (largest < 1e-18) break;
    }
    for (uint32_t h = 0; h < halvings; h++) result = multiply(result, result);
    return result;
}

typedef struct {
    bool active[PHASES];
    double source[PHASES];
    double count;
    double drive;
    double total;
} conduction_state;

/* Phases carrying current: a closed switch, or a diode with current. */
static conduction_state conduction(const plant_model *self, state from) {
    conduction_state out = {.count = 0, .drive = 0, .total = 0};
    for (int k = 0; k < PHASES; k++) {
        if (from.gates[k]) {
            out.source[k] = self->bus_v;
        } else if (from.current[k] > 0) {
            out.source[k] = 0;
        } else {
            continue;
        }
        out.active[k] = true;
        out.count += 1;
        out.drive += out.source[k];
        out.total += from.current[k];
    }
    return out;
}

/* State `dt` seconds after `from` with the same conduction. */
static state evolve(const plant_model *self, state from, double resistance, double dt) {
    conduction_state mode = conduction(self, from);
    double l = self->inductance;
    double c = self->capacitance;
    /* The series resistance r of a phase makes the currents decay at a = r / L between
     * edges: psi is the integral of the output voltage seen through that decay, time the
     * integral of the decay itself. */
    double a = self->phase_ohm / l;
    matrix m = {{
        {-a, -mode.count / l, 0, 0, mode.drive / l},
        {1 / c, -1 / (resistance * c), 0, 0, 0},
        {0, 1, -a, 0, 0},
        {0, 0, 0, -a, 1},
        {0, 0, 0, 0, 0},
    }};
    matrix e = exponential(m, dt);
    double x[ORDER] = {mode.total, from.voltage, 0, 0, 1};
    double y[ORDER];
    for (int row = 0; row < ORDER; row++) {
        double sum = 0;
        for (int k = 0; k < ORDER; k++) sum += e.m[row][k] * x[k];
        y[row] = sum;
    }
    double psi = y[2];
    double time = y[3];
    state out = from;
    out.voltage = y[1];
    for (int k = 0; k < PHASES; k++) {
        out.current[k] = mode.active[k] ? (1 - a * time) * from.current[k] + (mode.source[k] * time - psi) / l : 0;
    }
    return out;
}

static double load(const plant_model *self, uint64_t ps) {
    uint64_t at_ps = 0;
    double ohm = self->load_ohm;
    for (int i = 0; i < 2; i++) {
        const change *entry = &self->changes[i];
        if (entry->at_ps != NEVER && entry->at_ps <= ps && entry->at_ps >= at_ps) {
            at_ps = entry->at_ps;
            ohm = entry->ohm;
        }
    }
    return ohm;
}

static double seconds(uint64_t ps) {
    return (double)ps * 1e-12;
}

/* Some diode current is exhausted in `after`, which `evolve` took past it. */
static bool exhausted(state from, state after) {
    for (int k = 0; k < PHASES; k++) {
        if (!from.gates[k] && from.current[k] > 0 && after.current[k] <= 0) return true;
    }
    return false;
}

/* A phase whose diode carries current. */
static bool freewheeling(state at) {
    for (int k = 0; k < PHASES; k++) {
        if (!at.gates[k] && at.current[k] > 0) return true;
    }
    return false;
}

/* Longest stretch checked for an exhausted diode in one go: a tenth of the
 * resonance of one inductor with the output capacitor. */
static uint64_t chunk(const plant_model *self) {
    return (uint64_t)(0.1 * sqrt(self->inductance * self->capacitance) * 1e12);
}

/* `from` advanced to `end_ps`, with the load of `from.ps` all along. */
static state segment(const plant_model *self, state from, uint64_t end_ps) {
    state current = from;
    double resistance = load(self, from.ps);
    while (current.ps < end_ps) {
        uint64_t span = end_ps - current.ps;
        if (freewheeling(current)) {
            uint64_t limit = chunk(self);
            if (limit < span) span = limit;
        }
        state next = evolve(self, current, resistance, seconds(span));
        if (!exhausted(current, next)) {
            next.ps = current.ps + span;
            current = next;
            continue;
        }
        /* A diode current reaches zero inside the stretch: first picosecond at which it has. */
        uint64_t below = 0;
        uint64_t above = span;
        while (above - below > 1) {
            uint64_t middle = below + (above - below) / 2;
            if (exhausted(current, evolve(self, current, resistance, seconds(middle)))) above = middle;
            else below = middle;
        }
        state cut = evolve(self, current, resistance, seconds(above));
        cut.ps = current.ps + above;
        for (int k = 0; k < PHASES; k++) {
            if (!current.gates[k] && cut.current[k] <= 0) cut.current[k] = 0;
        }
        current = cut;
    }
    return current;
}

static state advance(const plant_model *self, state from, uint64_t to_ps) {
    state current = from;
    while (current.ps < to_ps) {
        uint64_t end_ps = to_ps;
        for (int i = 0; i < 2; i++) {
            uint64_t at_ps = self->changes[i].at_ps;
            if (at_ps > current.ps && at_ps < end_ps) end_ps = at_ps;
        }
        current = segment(self, current, end_ps);
    }
    return current;
}

/* State at `ps`, from the last edge at or before it. */
static state at(plant_model *self, uint64_t ps) {
    state last = self->history[self->history_length - 1];
    if (ps >= last.ps) {
        state from = self->cursor_valid && self->cursor.ps <= ps ? self->cursor : last;
        self->cursor = advance(self, from, ps);
        self->cursor_valid = true;
        return self->cursor;
    }
    size_t low = 0;
    size_t high = self->history_length;
    while (low < high) {
        size_t middle = low + (high - low) / 2;
        if (self->history[middle].ps <= ps) low = middle + 1;
        else high = middle;
    }
    /* A query older than the history kept is answered from its oldest state. */
    return advance(self, self->history[low == 0 ? 0 : low - 1], ps);
}

/* Trace. */

static bool emit(plant_model *self, const char *format, ...) {
    char line[160];
    va_list arguments;
    va_start(arguments, format);
    int length = vsnprintf(line, sizeof line, format, arguments);
    va_end(arguments);
    if (length < 0 || (size_t)length >= sizeof line) return false;
    if (self->trace_length + (size_t)length > self->trace_capacity) {
        size_t capacity = self->trace_capacity == 0 ? 1 << 16 : self->trace_capacity * 2;
        char *grown = realloc(self->trace, capacity);
        if (grown == NULL) return false;
        self->trace = grown;
        self->trace_capacity = capacity;
    }
    memcpy(self->trace + self->trace_length, line, (size_t)length);
    self->trace_length += (size_t)length;
    return true;
}

static bool header(plant_model *self) {
    bool ok = emit(self, "$timescale 1ps $end\n$scope module buck $end\n");
    for (int k = 0; k < PHASES; k++) ok = emit(self, "$var wire 1 %c gate%d $end\n", 'a' + k, k + 1) && ok;
    ok = emit(self, "$var real 64 d il1_mA $end\n$var real 64 e il2_mA $end\n$var real 64 f il3_mA $end\n") && ok;
    ok = emit(self, "$var real 64 g il_total_mA $end\n$var real 64 h vout_mV $end\n$var real 64 i duty1_permille $end\n") && ok;
    ok = emit(self, "$upscope $end\n$enddefinitions $end\n#0\n") && ok;
    for (int k = 0; k < PHASES; k++) ok = emit(self, "0%c\n", 'a' + k) && ok;
    for (const char *code = "defghi"; *code != 0; code++) ok = emit(self, "r0 %c\n", *code) && ok;
    return ok;
}

static int64_t round_value(double value) {
    return (int64_t)(value + (value >= 0 ? 0.5 : -0.5));
}

static double total(state at_state) {
    return at_state.current[0] + at_state.current[1] + at_state.current[2];
}

static bool record(plant_model *self, state at_state, int phase, bool level) {
    bool ok = emit(self, "#%llu\n%d%c\n", (unsigned long long)at_state.ps, level ? 1 : 0, 'a' + phase);
    if (phase == 0) {
        if (level) {
            if (self->fall_ps > self->rise_ps && at_state.ps > self->rise_ps) {
                uint64_t on = self->fall_ps - self->rise_ps;
                uint64_t period = at_state.ps - self->rise_ps;
                self->duty_permille = (int64_t)((on * 1000 + period / 2) / period);
                ok = emit(self, "r%lld i\n", (long long)self->duty_permille) && ok;
            }
            self->rise_ps = at_state.ps;
        } else {
            self->fall_ps = at_state.ps;
        }
    }
    for (int k = 0; k < PHASES; k++) ok = emit(self, "r%lld %c\n", (long long)round_value(at_state.current[k] * 1e3), 'd' + k) && ok;
    ok = emit(self, "r%lld g\nr%lld h\n", (long long)round_value(total(at_state) * 1e3), (long long)round_value(at_state.voltage * 1e3)) && ok;
    return ok;
}

/* Edges. */

static int phase_of(const plant_model *self, const char *pin) {
    for (int k = 0; k < PHASES; k++) {
        if (strcmp(self->gate_names[k], pin) == 0) return k;
    }
    return -1;
}

static void on_edge(void *instance, c2k_time now, const char *pin, bool level) {
    (void)instance;
    plant_model *self = &plant;
    int phase = phase_of(self, pin);
    if (phase < 0 || !start(self)) return;
    state last = self->history[self->history_length - 1];
    state current = advance(self, last, now.ps > last.ps ? now.ps : last.ps);
    current.gates[phase] = level;
    if (self->history_length >= HISTORY_LIMIT) {
        size_t half = HISTORY_LIMIT / 2;
        memmove(self->history, self->history + half, (self->history_length - half) * sizeof(state));
        self->history_length -= half;
    }
    self->history[self->history_length++] = current;
    self->cursor_valid = false;
    if (self->trace_path != NULL) record(self, current, phase, level);
}

/* Outputs. */

static int64_t microvolts(void *instance, uint64_t now_ps, const char *pin) {
    (void)pin;
    const instance_data *data = instance;
    plant_model *self = &plant;
    if (!start(self)) return 0;
    state now = at(self, now_ps);
    switch (data->quantity) {
    case SENSE: return round_value(self->offset_uv + self->gain_uv_per_a * total(now));
    case VOUT: return round_value(now.voltage * 1e6 / self->vout_div);
    case IL1: return round_value(self->offset_uv + self->gain_uv_per_a * now.current[0]);
    case IL2: return round_value(self->offset_uv + self->gain_uv_per_a * now.current[1]);
    default: return round_value(self->offset_uv + self->gain_uv_per_a * now.current[2]);
    }
}

/* Slope of the voltage at `ps`, valid for `slope_ps` (or until the next load change). */
static void slope(void *instance, uint64_t now_ps, const char *pin, double *uv_per_ps, uint64_t *valid_until_ps) {
    (void)pin;
    const instance_data *data = instance;
    plant_model *self = &plant;
    start(self);
    if (self->slope_ps == 0) {
        *uv_per_ps = 0;
        *valid_until_ps = now_ps + 1;
        return;
    }
    state now = at(self, now_ps);
    conduction_state mode = conduction(self, now);
    double per_phase[PHASES];
    for (int k = 0; k < PHASES; k++) {
        per_phase[k] = mode.active[k] ? (mode.source[k] - now.voltage - self->phase_ohm * now.current[k]) / self->inductance : 0;
    }
    switch (data->quantity) {
    case VOUT:
        *uv_per_ps = (mode.total - now.voltage / load(self, now.ps)) / self->capacitance / self->vout_div * 1e6 * 1e-12;
        break;
    case IL1: *uv_per_ps = self->gain_uv_per_a * per_phase[0] * 1e-12; break;
    case IL2: *uv_per_ps = self->gain_uv_per_a * per_phase[1] * 1e-12; break;
    case IL3: *uv_per_ps = self->gain_uv_per_a * per_phase[2] * 1e-12; break;
    default: *uv_per_ps = self->gain_uv_per_a * (per_phase[0] + per_phase[1] + per_phase[2]) * 1e-12; break;
    }
    uint64_t until = now_ps + self->slope_ps;
    for (int i = 0; i < 2; i++) {
        uint64_t at_ps = self->changes[i].at_ps;
        if (at_ps > now_ps && at_ps < until) until = at_ps;
    }
    *valid_until_ps = until;
}

/* Creation. */

static bool integer(const c2k_host *host, const char *key, int64_t *value) {
    return host->param_int(host->ctx, key, value) != C2K_PARAM_INVALID;
}

static bool text(const c2k_host *host, const char *key, const char **value) {
    return host->param_string(host->ctx, key, value) != C2K_PARAM_INVALID;
}

/* `list` is three pin names separated by commas. */
static bool configure_gates(const c2k_host *host, const char *list) {
    char parsed[PHASES][16];
    memset(parsed, 0, sizeof parsed);
    const char *cursor = list;
    for (int k = 0; k < PHASES; k++) {
        const char *end = strchr(cursor, ',');
        size_t length = end == NULL ? strlen(cursor) : (size_t)(end - cursor);
        if (length == 0 || length >= 16) {
            host->reject(host->ctx, "gates: expected three pin names separated by commas");
            return false;
        }
        memcpy(parsed[k], cursor, length);
        cursor = end == NULL ? cursor + length : end + 1;
    }
    memcpy(plant.gate_names, parsed, sizeof parsed);
    return true;
}

static void *create(const c2k_host *host, c2k_role role) {
    int64_t l_nh = 0, c_nf = 0, r_mohm = 0, dcr_mohm = -1, vin_mv = 0, offset_uv = -1, gain_uv_per_a = 0, vout_div = 0, slope_ns = -1;
    int64_t step_at_us = -1, step_mohm = 0, overload_at_us = -1, overload_mohm = 0;
    const char *gates = "";
    const char *trace = "";
    const char *quantity_name = "sense";
    if (!integer(host, "l_nh", &l_nh) || !integer(host, "c_nf", &c_nf) || !integer(host, "r_mohm", &r_mohm) || !integer(host, "dcr_mohm", &dcr_mohm) ||
        !integer(host, "vin_mv", &vin_mv) || !integer(host, "offset_uv", &offset_uv) ||
        !integer(host, "gain_uv_per_a", &gain_uv_per_a) || !integer(host, "vout_div", &vout_div) ||
        !integer(host, "slope_ns", &slope_ns) || !integer(host, "load_step_at_us", &step_at_us) ||
        !integer(host, "load_step_mohm", &step_mohm) || !integer(host, "overload_at_us", &overload_at_us) ||
        !integer(host, "overload_mohm", &overload_mohm) || !text(host, "gates", &gates) ||
        !text(host, "trace", &trace) || !text(host, "quantity", &quantity_name))
        return NULL;
    if (l_nh < 0 || c_nf < 0 || r_mohm < 0 || vin_mv < 0 || gain_uv_per_a < 0 || vout_div < 0 || step_mohm < 0 || overload_mohm < 0) {
        host->reject(host->ctx, "negative parameter");
        return NULL;
    }
    quantity selected;
    if (strcmp(quantity_name, "sense") == 0) selected = SENSE;
    else if (strcmp(quantity_name, "vout") == 0) selected = VOUT;
    else if (strcmp(quantity_name, "il1") == 0) selected = IL1;
    else if (strcmp(quantity_name, "il2") == 0) selected = IL2;
    else if (strcmp(quantity_name, "il3") == 0) selected = IL3;
    else {
        host->reject(host->ctx, "quantity: expected sense, vout, il1, il2 or il3");
        return NULL;
    }
    if (l_nh != 0) plant.inductance = (double)l_nh * 1e-9;
    if (c_nf != 0) plant.capacitance = (double)c_nf * 1e-9;
    if (dcr_mohm >= 0) plant.phase_ohm = (double)dcr_mohm * 1e-3;
    if (r_mohm != 0) plant.load_ohm = (double)r_mohm * 1e-3;
    if (vin_mv != 0) plant.bus_v = (double)vin_mv * 1e-3;
    if (offset_uv >= 0) plant.offset_uv = (double)offset_uv;
    if (gain_uv_per_a != 0) plant.gain_uv_per_a = (double)gain_uv_per_a;
    if (vout_div != 0) plant.vout_div = (double)vout_div;
    if (slope_ns >= 0) plant.slope_ps = (uint64_t)slope_ns * 1000;
    if (step_at_us >= 0) plant.changes[0] = (change){(uint64_t)step_at_us * 1000000, (double)step_mohm * 1e-3};
    if (overload_at_us >= 0) plant.changes[1] = (change){(uint64_t)overload_at_us * 1000000, (double)overload_mohm * 1e-3};
    if (gates[0] != 0 && !configure_gates(host, gates)) return NULL;
    if (trace[0] != 0 && plant.trace_path == NULL) {
        size_t length = strlen(trace) + 1;
        plant.trace_path = malloc(length);
        if (plant.trace_path == NULL) return NULL;
        memcpy(plant.trace_path, trace, length);
        if (!header(&plant)) return NULL;
    }
    if (!start(&plant)) return NULL;
    instance_data *data = malloc(sizeof *data);
    if (data == NULL) return NULL;
    data->quantity = role == C2K_ROLE_ANALOG_INPUT ? selected : SENSE;
    plant.live++;
    return data;
}

static void destroy(void *instance) {
    free(instance);
    plant.live--;
    if (plant.live == 0 && plant.trace_path != NULL) {
        FILE *file = fopen(plant.trace_path, "wb");
        if (file != NULL) {
            fwrite(plant.trace, 1, plant.trace_length, file);
            fclose(file);
        }
    }
}

static const c2k_analog_input_ops analog_input_ops = {
    .microvolts = microvolts,
    .slope = slope,
};

static const c2k_pin_tap_ops pin_tap_ops = {.on_edge = on_edge};

/* Manifest for the UI (System panel), embedded at compile time (#embed is C23; clang accepts it under C11). */
static const char manifest[] = {
#embed "buck_plant_c.manifest.toml"
};

C2K_PLUGIN_DESCRIPTOR = {
    .abi_version = C2K_PLUGIN_ABI_VERSION,
    .name = "buck_plant_c",
    .create = create,
    .destroy = destroy,
    .analog_input = &analog_input_ops,
    .pin_tap = &pin_tap_ops,
    .manifest = manifest,
    .manifest_len = sizeof manifest,
};
