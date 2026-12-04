//! Three-phase interleaved buck stage as a plugin: the plant `control_loop`
//! drives. It closes the loop around the emulated device in-process: the
//! device cannot reduce a scripted current sense, a model that sees the PWM
//! edges can.
//!
//! The plugin has two sides, which the board file wires:
//! * pin tap (role `tap` on the high-side gate pins): every edge of a gate,
//!   with its exact time, changes the switching state of the stage;
//! * analog input (`[analog]` entries): the current sense, the output voltage
//!   or one phase current as the voltage of a pin, at the time the ADC or the
//!   comparator asks for it.
//!
//! Model: each phase is an inductor L fed from Vin by its high-side switch or,
//! while the switch is off, through a freewheel diode from ground (the diode
//! stops conducting at zero current: discontinuous conduction). The phases
//! share an output capacitor C and a load R. Between two edges the switching
//! state is constant and the stage is linear, so the state is advanced with
//! the exact matrix exponential of the segment; the conduction instant of a
//! diode that runs out of current is found to the picosecond. The result does
//! not depend (up to rounding) on when it is asked for, only on the edges received: a query may
//! be made before or after later edges were delivered. The history of edges is
//! kept (bounded: the last `history_limit` edges), so queries need not arrive
//! in increasing time order. The arithmetic uses `+ - * /` only, so that the C
//! version (`buck_plant.c`) gives the same bits.
//!
//! The plugin also publishes `il1_mA`, `il2_mA`, `il3_mA` and `vout_mV` on the
//! trace bus (signals `buck_plant.*`), at each gate edge, for the sample stream
//! of a debugger front end or a waveform export (`--vcd_signals
//! 'buck_plant.*'`). The C version does not.
//!
//! One plant per process, shared by every instance of the plugin: parameters
//! can be given on any entry of the board file, they all configure the same
//! plant.
//!
//! Parameters (integers, SI prefixes in the name):
//! * `l_nh` (220000): inductance of each phase;
//! * `c_nf` (470000): output capacitance;
//! * `r_mohm` (1000): load;
//! * `dcr_mohm` (20): series resistance of each phase (winding and switch), which
//!   evens the phase currents out;
//! * `vin_mv` (24000): input voltage;
//! * `load_step_at_us`, `load_step_mohm`: the load changes to the given value
//!   at the given emulated time (absent: never);
//! * `overload_at_us`, `overload_mohm`: a second change, meant for a fault;
//! * `offset_uv` (1700000), `gain_uv_per_a` (100000): current sense, the
//!   voltage at zero current and per ampere of total output current;
//! * `vout_div` (10): the output voltage pin carries vout / `vout_div`;
//! * `slope_ns` (1000): horizon of the slope the analog input announces to the
//!   comparator (see `slope`); 0 announces none, the comparator then checks
//!   at every cycle;
//! * `gates` (`GPIO0,GPIO2,GPIO4`): pins of the high-side gates, in phase
//!   order;
//! * `trace`: file of a VCD with the gates, the phase currents, the output
//!   voltage and the duty of phase 1 at each edge (written at the end of the
//!   run);
//! * analog entries only, `quantity` (`sense`): `sense`, `vout`, `il1`, `il2`
//!   or `il3` (phase current at the scale of the sense).
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const c2k = @import("c2k_plugin");

const phases = 3;
const history_limit = 1 << 16;
const never = std.math.maxInt(u64);

/// Linear system of one segment, over (total current, output voltage, filtered
/// voltage integral, filtered time, 1).
const order = 5;
const Matrix = [order][order]f64;

/// Switching state and electrical state at an instant: the gates hold from
/// `ps` on, the currents and voltage are the values at `ps`.
const State = struct {
    ps: u64,
    gates: [phases]bool,
    current: [phases]f64,
    voltage: f64,
};

const Change = struct {
    at_ps: u64 = never,
    ohm: f64 = 1.0,
};

const Plant = struct {
    inductance: f64 = 220e-6,
    capacitance: f64 = 470e-6,
    load_ohm: f64 = 1.0,
    /// Series resistance of each phase: winding and switch.
    phase_ohm: f64 = 0.02,
    bus_v: f64 = 24.0,
    offset_uv: f64 = 1_700_000,
    gain_uv_per_a: f64 = 100_000,
    vout_div: f64 = 10,
    slope_ps: u64 = 1_000_000,
    changes: [2]Change = .{ .{}, .{} },
    gate_names: [phases][16]u8 = names("GPIO0", "GPIO2", "GPIO4"),
    history: std.ArrayList(State) = .empty,
    /// State at the last query after the last edge: the next query, which
    /// usually comes a little later, continues from it instead of the edge.
    cursor: State = undefined,
    cursor_valid: bool = false,
    /// Duty of phase 1: on-time and period of the last complete cycle.
    rise_ps: u64 = 0,
    fall_ps: u64 = 0,
    duty_permille: i64 = 0,
    trace: std.ArrayList(u8) = .empty,
    trace_path: ?[]u8 = null,
    live: u32 = 0,
    /// Phase currents and output voltage on the trace bus (`publish`),
    /// null when the board does not provide them.
    signals: [phases + 1]?*const c2k.Signal = @splat(null),

    fn names(a: []const u8, b: []const u8, c: []const u8) [phases][16]u8 {
        var out: [phases][16]u8 = @splat(@splat(0));
        @memcpy(out[0][0..a.len], a);
        @memcpy(out[1][0..b.len], b);
        @memcpy(out[2][0..c.len], c);
        return out;
    }

    fn start(self: *Plant) !void {
        if (self.history.items.len != 0) return;
        try self.history.append(allocator, .{ .ps = 0, .gates = @splat(false), .current = @splat(0), .voltage = 0 });
    }

    // Exact integration.

    fn multiply(a: Matrix, b: Matrix) Matrix {
        var out: Matrix = undefined;
        for (0..order) |row| {
            for (0..order) |column| {
                var sum: f64 = 0;
                for (0..order) |k| sum += a[row][k] * b[k][column];
                out[row][column] = sum;
            }
        }
        return out;
    }

    /// exp(m * dt): Taylor series of the scaled matrix, then squaring.
    fn exponential(m: Matrix, dt: f64) Matrix {
        var a = m;
        var norm: f64 = 0;
        for (0..order) |row| {
            var sum: f64 = 0;
            for (0..order) |column| {
                a[row][column] = m[row][column] * dt;
                sum += @abs(a[row][column]);
            }
            norm = @max(norm, sum);
        }
        var halvings: u32 = 0;
        while (norm > 0.5) {
            norm *= 0.5;
            halvings += 1;
        }
        for (0..halvings) |_| {
            for (0..order) |row| for (0..order) |column| {
                a[row][column] *= 0.5;
            };
        }
        var result: Matrix = undefined;
        for (0..order) |row| for (0..order) |column| {
            result[row][column] = if (row == column) 1 else 0;
        };
        var term = result;
        for (1..21) |k| {
            term = multiply(term, a);
            const divisor: f64 = @floatFromInt(k);
            var largest: f64 = 0;
            for (0..order) |row| for (0..order) |column| {
                term[row][column] /= divisor;
                result[row][column] += term[row][column];
                largest = @max(largest, @abs(term[row][column]));
            };
            if (largest < 1e-18) break;
        }
        for (0..halvings) |_| result = multiply(result, result);
        return result;
    }

    const Conduction = struct {
        active: [phases]bool,
        source: [phases]f64,
        count: f64,
        drive: f64,
        total: f64,
    };

    /// Phases carrying current: a closed switch, or a diode with current.
    fn conduction(self: *const Plant, from: State) Conduction {
        var out: Conduction = .{ .active = @splat(false), .source = @splat(0), .count = 0, .drive = 0, .total = 0 };
        for (0..phases) |k| {
            if (from.gates[k]) {
                out.source[k] = self.bus_v;
            } else if (from.current[k] > 0) {
                out.source[k] = 0;
            } else continue;
            out.active[k] = true;
            out.count += 1;
            out.drive += out.source[k];
            out.total += from.current[k];
        }
        return out;
    }

    /// State `dt` seconds after `from` with the same conduction.
    fn evolve(self: *const Plant, from: State, resistance: f64, dt: f64) State {
        const mode = self.conduction(from);
        const l = self.inductance;
        const c = self.capacitance;
        // The series resistance r of a phase makes the currents decay at a = r / L between
        // edges: psi is the integral of the output voltage seen through that decay,
        // time the integral of the decay itself.
        const a = self.phase_ohm / l;
        const m: Matrix = .{
            .{ -a, -mode.count / l, 0, 0, mode.drive / l },
            .{ 1 / c, -1 / (resistance * c), 0, 0, 0 },
            .{ 0, 1, -a, 0, 0 },
            .{ 0, 0, 0, -a, 1 },
            .{ 0, 0, 0, 0, 0 },
        };
        const e = exponential(m, dt);
        const x = [order]f64{ mode.total, from.voltage, 0, 0, 1 };
        var y: [order]f64 = undefined;
        for (0..order) |row| {
            var sum: f64 = 0;
            for (0..order) |k| sum += e[row][k] * x[k];
            y[row] = sum;
        }
        const psi = y[2];
        const time = y[3];
        var out = from;
        out.voltage = y[1];
        for (0..phases) |k| {
            out.current[k] = if (mode.active[k]) (1 - a * time) * from.current[k] + (mode.source[k] * time - psi) / l else 0;
        }
        return out;
    }

    fn load(self: *const Plant, ps: u64) f64 {
        var at_ps: u64 = 0;
        var ohm = self.load_ohm;
        for (self.changes) |change| {
            if (change.at_ps != never and change.at_ps <= ps and change.at_ps >= at_ps) {
                at_ps = change.at_ps;
                ohm = change.ohm;
            }
        }
        return ohm;
    }

    fn seconds(ps: u64) f64 {
        return @as(f64, @floatFromInt(ps)) * 1e-12;
    }

    /// Some diode current is exhausted in `state`, which `evolve` took past it.
    fn exhausted(from: State, state: State) bool {
        for (0..phases) |k| {
            if (!from.gates[k] and from.current[k] > 0 and state.current[k] <= 0) return true;
        }
        return false;
    }

    /// A phase whose diode carries current.
    fn freewheeling(state: State) bool {
        for (0..phases) |k| {
            if (!state.gates[k] and state.current[k] > 0) return true;
        }
        return false;
    }

    /// Longest stretch checked for an exhausted diode in one go: a tenth of
    /// the resonance of one inductor with the output capacitor, short enough
    /// that a current which crossed zero is still below it at the end of the
    /// stretch.
    fn chunk(self: *const Plant) u64 {
        return @intFromFloat(0.1 * @sqrt(self.inductance * self.capacitance) * 1e12);
    }

    /// `from` advanced to `end_ps`, with the load of `from.ps` all along.
    fn segment(self: *const Plant, from: State, end_ps: u64) State {
        var current = from;
        const resistance = self.load(from.ps);
        while (current.ps < end_ps) {
            var span = end_ps - current.ps;
            if (freewheeling(current)) span = @min(span, self.chunk());
            var next = self.evolve(current, resistance, seconds(span));
            if (!exhausted(current, next)) {
                next.ps = current.ps + span;
                current = next;
                continue;
            }
            // A diode current reaches zero inside the stretch: first picosecond at which it has.
            var below: u64 = 0;
            var above: u64 = span;
            while (above - below > 1) {
                const middle = below + (above - below) / 2;
                if (exhausted(current, self.evolve(current, resistance, seconds(middle)))) above = middle else below = middle;
            }
            var cut = self.evolve(current, resistance, seconds(above));
            cut.ps = current.ps + above;
            for (0..phases) |k| {
                if (!current.gates[k] and cut.current[k] <= 0) cut.current[k] = 0;
            }
            current = cut;
        }
        return current;
    }

    fn advance(self: *const Plant, from: State, to_ps: u64) State {
        var current = from;
        while (current.ps < to_ps) {
            var end_ps = to_ps;
            for (self.changes) |change| {
                if (change.at_ps > current.ps and change.at_ps < end_ps) end_ps = change.at_ps;
            }
            current = self.segment(current, end_ps);
        }
        return current;
    }

    /// State at `ps`, from the last edge at or before it.
    fn at(self: *Plant, ps: u64) State {
        const last = self.history.items[self.history.items.len - 1];
        if (ps >= last.ps) {
            const from = if (self.cursor_valid and self.cursor.ps <= ps) self.cursor else last;
            self.cursor = self.advance(from, ps);
            self.cursor_valid = true;
            return self.cursor;
        }
        var low: usize = 0;
        var high: usize = self.history.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.history.items[middle].ps <= ps) low = middle + 1 else high = middle;
        }
        // A query older than the history kept is answered from its oldest state.
        return self.advance(self.history.items[if (low == 0) 0 else low - 1], ps);
    }

    // Edges.

    fn phaseOf(self: *const Plant, pin: []const u8) ?usize {
        for (self.gate_names, 0..) |name, k| {
            if (std.mem.eql(u8, std.mem.sliceTo(&name, 0), pin)) return k;
        }
        return null;
    }

    fn onEdge(self: *Plant, ps: u64, pin: []const u8, level: bool) !void {
        const phase = self.phaseOf(pin) orelse return;
        try self.start();
        const last = self.history.items[self.history.items.len - 1];
        var state = self.advance(last, @max(ps, last.ps));
        state.gates[phase] = level;
        if (self.history.items.len >= history_limit) {
            const half = history_limit / 2;
            std.mem.copyForwards(State, self.history.items[0..half], self.history.items[half..]);
            self.history.shrinkRetainingCapacity(half);
        }
        try self.history.append(allocator, state);
        self.cursor_valid = false;
        if (self.trace_path != null) try self.record(state, phase, level);
    }

    // Outputs.

    fn round(value: f64) i64 {
        return @intFromFloat(value + (if (value >= 0) @as(f64, 0.5) else -0.5));
    }

    fn total(state: State) f64 {
        return state.current[0] + state.current[1] + state.current[2];
    }

    fn microvolts(self: *Plant, ps: u64, quantity: Quantity) i64 {
        self.start() catch return 0;
        const state = self.at(ps);
        return switch (quantity) {
            .sense => round(self.offset_uv + self.gain_uv_per_a * total(state)),
            .vout => round(state.voltage * 1e6 / self.vout_div),
            .il1 => round(self.offset_uv + self.gain_uv_per_a * state.current[0]),
            .il2 => round(self.offset_uv + self.gain_uv_per_a * state.current[1]),
            .il3 => round(self.offset_uv + self.gain_uv_per_a * state.current[2]),
        };
    }

    /// Derivatives of the electrical state at `state`.
    fn slopeOf(self: *const Plant, state: State, quantity: Quantity) f64 {
        const mode = self.conduction(state);
        const per_phase = [phases]f64{
            if (mode.active[0]) (mode.source[0] - state.voltage - self.phase_ohm * state.current[0]) / self.inductance else 0,
            if (mode.active[1]) (mode.source[1] - state.voltage - self.phase_ohm * state.current[1]) / self.inductance else 0,
            if (mode.active[2]) (mode.source[2] - state.voltage - self.phase_ohm * state.current[2]) / self.inductance else 0,
        };
        const amps_per_second: f64 = switch (quantity) {
            .sense => per_phase[0] + per_phase[1] + per_phase[2],
            .il1 => per_phase[0],
            .il2 => per_phase[1],
            .il3 => per_phase[2],
            .vout => return (mode.total - state.voltage / self.load(state.ps)) / self.capacitance / self.vout_div * 1e6 * 1e-12,
        };
        return self.gain_uv_per_a * amps_per_second * 1e-12;
    }

    fn slope(self: *Plant, ps: u64, quantity: Quantity, uv_per_ps: *f64, valid_until_ps: *u64) void {
        self.start() catch {};
        if (self.slope_ps == 0) {
            uv_per_ps.* = 0;
            valid_until_ps.* = ps + 1;
            return;
        }
        uv_per_ps.* = self.slopeOf(self.at(ps), quantity);
        var until = ps + self.slope_ps;
        for (self.changes) |change| {
            if (change.at_ps > ps and change.at_ps < until) until = change.at_ps;
        }
        valid_until_ps.* = until;
    }

    // Trace.

    fn emit(self: *Plant, comptime format: []const u8, args: anytype) !void {
        try self.trace.print(allocator, format, args);
    }

    fn header(self: *Plant) !void {
        try self.emit("$timescale 1ps $end\n$scope module buck $end\n", .{});
        for (0..phases) |k| try self.emit("$var wire 1 {c} gate{d} $end\n", .{ @as(u8, 'a') + @as(u8, @intCast(k)), k + 1 });
        try self.emit("$var real 64 d il1_mA $end\n$var real 64 e il2_mA $end\n$var real 64 f il3_mA $end\n", .{});
        try self.emit("$var real 64 g il_total_mA $end\n$var real 64 h vout_mV $end\n$var real 64 i duty1_permille $end\n", .{});
        try self.emit("$upscope $end\n$enddefinitions $end\n#0\n", .{});
        for (0..phases) |k| try self.emit("0{c}\n", .{@as(u8, 'a') + @as(u8, @intCast(k))});
        for ("defghi") |code| try self.emit("r0 {c}\n", .{code});
    }

    fn record(self: *Plant, state: State, phase: usize, level: bool) !void {
        try self.emit("#{d}\n{d}{c}\n", .{ state.ps, @intFromBool(level), @as(u8, 'a') + @as(u8, @intCast(phase)) });
        if (phase == 0) {
            if (level) {
                if (self.fall_ps > self.rise_ps and state.ps > self.rise_ps) {
                    const on = self.fall_ps - self.rise_ps;
                    const period = state.ps - self.rise_ps;
                    self.duty_permille = @intCast((on * 1000 + period / 2) / period);
                    try self.emit("r{d} i\n", .{self.duty_permille});
                }
                self.rise_ps = state.ps;
            } else self.fall_ps = state.ps;
        }
        for (0..phases) |k| try self.emit("r{d} {c}\n", .{ round(state.current[k] * 1e3), @as(u8, 'd') + @as(u8, @intCast(k)) });
        try self.emit("r{d} g\nr{d} h\n", .{ round(total(state) * 1e3), round(state.voltage * 1e3) });
    }

    /// Declares the signals `il1_mA`, `il2_mA`, `il3_mA` and `vout_mV`.
    fn declare(self: *Plant, host: *const c2k.Host) void {
        const names_list = [_][*:0]const u8{ "il1_mA", "il2_mA", "il3_mA", "vout_mV" };
        for (&self.signals, names_list) |*slot, name| slot.* = host.register_signal(host.ctx, name);
    }

    /// Publishes the state after the edge at `now`.
    fn publish(self: *const Plant, now: c2k.Time) void {
        if (self.history.items.len == 0) return;
        const state = self.history.items[self.history.items.len - 1];
        for (0..phases) |k| if (self.signals[k]) |signal| signal.publish(signal.ctx, now, round(state.current[k] * 1e3));
        if (self.signals[phases]) |signal| signal.publish(signal.ctx, now, round(state.voltage * 1e3));
    }

    fn finish(self: *Plant) void {
        const path = self.trace_path orelse return;
        std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = self.trace.items }) catch {};
    }
};

const Quantity = enum { sense, vout, il1, il2, il3 };

const allocator = std.heap.page_allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

var plant: Plant = .{};

const Instance = struct {
    quantity: Quantity,
};

/// Reads an integer parameter into `value`: false when the host rejected it.
fn integer(host: *const c2k.Host, key: [*:0]const u8, value: *i64) bool {
    return host.param_int(host.ctx, key, value) != .invalid;
}

fn text(host: *const c2k.Host, key: [*:0]const u8, value: *[*:0]const u8) bool {
    return host.param_string(host.ctx, key, value) != .invalid;
}

fn create(host: *const c2k.Host, role: c2k.Role) callconv(.c) ?*anyopaque {
    var l_nh: i64 = 0;
    var c_nf: i64 = 0;
    var r_mohm: i64 = 0;
    var dcr_mohm: i64 = -1;
    var vin_mv: i64 = 0;
    var offset_uv: i64 = -1;
    var gain_uv_per_a: i64 = 0;
    var vout_div: i64 = 0;
    var slope_ns: i64 = -1;
    var step_at_us: i64 = -1;
    var step_mohm: i64 = 0;
    var overload_at_us: i64 = -1;
    var overload_mohm: i64 = 0;
    var gates: [*:0]const u8 = "";
    var trace: [*:0]const u8 = "";
    var quantity_name: [*:0]const u8 = "sense";
    if (!integer(host, "l_nh", &l_nh) or !integer(host, "c_nf", &c_nf) or !integer(host, "r_mohm", &r_mohm) or !integer(host, "dcr_mohm", &dcr_mohm) or
        !integer(host, "vin_mv", &vin_mv) or !integer(host, "offset_uv", &offset_uv) or
        !integer(host, "gain_uv_per_a", &gain_uv_per_a) or !integer(host, "vout_div", &vout_div) or
        !integer(host, "slope_ns", &slope_ns) or !integer(host, "load_step_at_us", &step_at_us) or
        !integer(host, "load_step_mohm", &step_mohm) or !integer(host, "overload_at_us", &overload_at_us) or
        !integer(host, "overload_mohm", &overload_mohm) or !text(host, "gates", &gates) or
        !text(host, "trace", &trace) or !text(host, "quantity", &quantity_name)) return null;
    if (l_nh < 0 or c_nf < 0 or r_mohm < 0 or vin_mv < 0 or gain_uv_per_a < 0 or vout_div < 0 or step_mohm < 0 or overload_mohm < 0) {
        host.reject(host.ctx, "negative parameter");
        return null;
    }
    if (l_nh != 0) plant.inductance = @as(f64, @floatFromInt(l_nh)) * 1e-9;
    if (c_nf != 0) plant.capacitance = @as(f64, @floatFromInt(c_nf)) * 1e-9;
    if (dcr_mohm >= 0) plant.phase_ohm = @as(f64, @floatFromInt(dcr_mohm)) * 1e-3;
    if (r_mohm != 0) plant.load_ohm = @as(f64, @floatFromInt(r_mohm)) * 1e-3;
    if (vin_mv != 0) plant.bus_v = @as(f64, @floatFromInt(vin_mv)) * 1e-3;
    if (offset_uv >= 0) plant.offset_uv = @floatFromInt(offset_uv);
    if (gain_uv_per_a != 0) plant.gain_uv_per_a = @floatFromInt(gain_uv_per_a);
    if (vout_div != 0) plant.vout_div = @floatFromInt(vout_div);
    if (slope_ns >= 0) plant.slope_ps = @as(u64, @intCast(slope_ns)) * 1000;
    if (step_at_us >= 0) plant.changes[0] = .{ .at_ps = @as(u64, @intCast(step_at_us)) * 1_000_000, .ohm = @as(f64, @floatFromInt(step_mohm)) * 1e-3 };
    if (overload_at_us >= 0) plant.changes[1] = .{ .at_ps = @as(u64, @intCast(overload_at_us)) * 1_000_000, .ohm = @as(f64, @floatFromInt(overload_mohm)) * 1e-3 };
    if (gates[0] != 0 and !configureGates(host, std.mem.span(gates))) return null;
    if (trace[0] != 0 and plant.trace_path == null) {
        plant.trace_path = allocator.dupe(u8, std.mem.span(trace)) catch return null;
        plant.header() catch return null;
    }
    const quantity = std.meta.stringToEnum(Quantity, std.mem.span(quantity_name)) orelse {
        host.reject(host.ctx, "quantity: expected sense, vout, il1, il2 or il3");
        return null;
    };
    plant.start() catch return null;
    // Signals belong to the board that declared them: a new board (no
    // instance left from the previous one) declares its own.
    if (plant.live == 0) plant.declare(host);
    const instance = allocator.create(Instance) catch return null;
    instance.* = .{ .quantity = if (role == .analog_input) quantity else .sense };
    plant.live += 1;
    return instance;
}

/// `gates` is three pin names separated by commas.
fn configureGates(host: *const c2k.Host, list: []const u8) bool {
    var parts = std.mem.splitScalar(u8, list, ',');
    var parsed: [phases][16]u8 = @splat(@splat(0));
    for (0..phases) |k| {
        const part = parts.next() orelse "";
        if (part.len == 0 or part.len >= 16) {
            host.reject(host.ctx, "gates: expected three pin names separated by commas");
            return false;
        }
        @memcpy(parsed[k][0..part.len], part);
    }
    plant.gate_names = parsed;
    return true;
}

fn destroy(instance: *anyopaque) callconv(.c) void {
    allocator.destroy(@as(*Instance, @ptrCast(@alignCast(instance))));
    plant.live -= 1;
    if (plant.live == 0) {
        plant.signals = @splat(null);
        plant.finish();
    }
}

fn onEdge(_: *anyopaque, now: c2k.Time, pin: [*:0]const u8, level: bool) callconv(.c) void {
    const edge_pin = std.mem.span(pin);
    plant.onEdge(now.ps, edge_pin, level) catch return;
    if (plant.phaseOf(edge_pin) != null) plant.publish(now);
}

fn microvolts(instance: *anyopaque, now_ps: u64, _: [*:0]const u8) callconv(.c) i64 {
    const self: *Instance = @ptrCast(@alignCast(instance));
    return plant.microvolts(now_ps, self.quantity);
}

fn slope(instance: *anyopaque, now_ps: u64, _: [*:0]const u8, uv_per_ps: *f64, valid_until_ps: *u64) callconv(.c) void {
    const self: *Instance = @ptrCast(@alignCast(instance));
    plant.slope(now_ps, self.quantity, uv_per_ps, valid_until_ps);
}

pub const descriptor: c2k.Plugin = .{
    .abi_version = c2k.abi_version,
    .name = "buck_plant",
    .create = create,
    .destroy = destroy,
    .analog_input = &.{ .microvolts = microvolts, .slope = slope },
    .pin_tap = &.{ .on_edge = onEdge },
    .manifest = manifest.ptr,
    .manifest_len = manifest.len,
};

const manifest = @embedFile("buck_plant.manifest.toml");

// Tests.

const testing = std.testing;

/// Open-loop drive: phase `k` high for `duty` of a 20 us period, phases 120 degrees apart.
fn drive(model: *Plant, from_us: u64, to_us: u64, duty_permille: u64) !void {
    const period_ps: u64 = 20_000_000;
    var cycle = from_us * 1_000_000 / period_ps;
    while (cycle * period_ps < to_us * 1_000_000) : (cycle += 1) {
        const start_ps = cycle * period_ps;
        const names_list = [phases][]const u8{ "GPIO0", "GPIO2", "GPIO4" };
        // Edges of the three phases in time order.
        var edges: [6]struct { ps: u64, phase: usize, level: bool } = undefined;
        for (0..phases) |k| {
            const rise = start_ps + period_ps * k / 3;
            edges[2 * k] = .{ .ps = rise, .phase = k, .level = true };
            edges[2 * k + 1] = .{ .ps = rise + period_ps * duty_permille / 1000, .phase = k, .level = false };
        }
        std.mem.sort(@TypeOf(edges[0]), &edges, {}, struct {
            fn less(_: void, a: @TypeOf(edges[0]), b: @TypeOf(edges[0])) bool {
                return a.ps < b.ps;
            }
        }.less);
        for (edges) |edge| {
            if (edge.ps >= from_us * 1_000_000) try model.onEdge(edge.ps, names_list[edge.phase], edge.level);
        }
    }
}

test "open loop, the output settles at duty times the input voltage" {
    var model: Plant = .{};
    defer model.history.deinit(allocator);
    try model.start();
    try drive(&model, 0, 20_000, 333);
    const vout = @as(f64, @floatFromInt(model.microvolts(20_000_000_000, .vout))) * 1e-6 * model.vout_div;
    try testing.expectApproxEqAbs(@as(f64, 24.0 * 0.333), vout, 0.1);
    // The current of the load, shared by three phases.
    const sense_a = (@as(f64, @floatFromInt(model.microvolts(20_000_000_000, .sense))) - model.offset_uv) / model.gain_uv_per_a;
    try testing.expectApproxEqAbs(vout / model.load_ohm, sense_a, 0.3);
}

test "the series resistance evens the phase currents out" {
    var model: Plant = .{};
    defer model.history.deinit(allocator);
    try model.start();
    try drive(&model, 0, 100_000, 333);
    const state = model.at(100_000_000_000);
    const mean = Plant.total(state) / 3;
    for (state.current) |current| try testing.expectApproxEqAbs(mean, current, 0.3);
}

test "a query does not depend on the edges received after it" {
    var model: Plant = .{};
    defer model.history.deinit(allocator);
    try model.start();
    try drive(&model, 0, 400, 300);
    const early = model.microvolts(300_000_000, .sense);
    try drive(&model, 400, 1000, 300);
    try testing.expectEqual(early, model.microvolts(300_000_000, .sense));
}

test "a diode current stops at zero and stays there" {
    var model: Plant = .{ .load_ohm = 100, .bus_v = 24 };
    defer model.history.deinit(allocator);
    try model.start();
    // One short pulse on phase 1, from a charged output: the current must end at 0, not below.
    try model.onEdge(0, "GPIO0", true);
    try model.onEdge(1_000_000, "GPIO0", false);
    const state_at_end = model.at(3_000_000_000);
    try testing.expectEqual(@as(f64, 0), state_at_end.current[0]);
    try testing.expect(state_at_end.voltage > 0);
    const peak = model.at(1_000_000);
    try testing.expect(peak.current[0] > 0);
}

test "the load step changes the output current of the same state" {
    var model: Plant = .{};
    defer model.history.deinit(allocator);
    model.changes[0] = .{ .at_ps = 10_000_000_000, .ohm = 0.5 };
    try model.start();
    try drive(&model, 0, 20_000, 333);
    const before = model.at(9_000_000_000).voltage;
    const after = model.at(19_000_000_000).voltage;
    try testing.expect(after < before);
}
