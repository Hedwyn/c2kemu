//! `control_loop` against the buck plant plugin, run in the emulator
//! executable (`build_options.emulator`, with the EEPROM and both plants
//! compiled in):
//!
//! * the output current regulates to the setpoint (8 A over whole periods of the
//!   100 Hz reference modulation) and the output voltage follows the load;
//! * the Zig and C plants give the same trace, bit for bit;
//! * a short on the load makes the overcurrent comparator trip the PWM: the
//!   gates stay low from then on.
//!
//! The board file is the one of the tutorial, with the trace path and the fault
//! of each run. Run from the repository root.
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const build_options = @import("build_options");

const Io = std.Io;
const testing = std.testing;

const firmware = "examples/control_loop/f28004x/control_loop.out";
const board_file = "examples/control_loop/board_plant.toml";
const work_dir = ".zig-cache/buck-test";

/// What a plant wrote: total current (mA) and output voltage (mV) at each edge, and the last gate edge.
const Trace = struct {
    times_ps: std.ArrayList(u64) = .empty,
    current_ma: std.ArrayList(f64) = .empty,
    vout_mv: std.ArrayList(f64) = .empty,
    last_gate_edge_ps: u64 = 0,
    text: []u8,

    fn load(io: Io, name: []const u8) !Trace {
        var path_buffer: [128]u8 = undefined;
        const text = try Io.Dir.cwd().readFileAlloc(io, try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ work_dir, name }), testing.allocator, .limited(256 << 20));
        var self: Trace = .{ .text = text };
        errdefer self.deinit();
        var time_ps: u64 = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (line[0] == '#') {
                time_ps = try std.fmt.parseInt(u64, line[1..], 10);
            } else if (line[0] == 'r' and line.len > 3 and line[line.len - 2] == ' ') {
                const value = try std.fmt.parseFloat(f64, line[1 .. line.len - 2]);
                switch (line[line.len - 1]) {
                    'g' => {
                        try self.times_ps.append(testing.allocator, time_ps);
                        try self.current_ma.append(testing.allocator, value);
                    },
                    'h' => try self.vout_mv.append(testing.allocator, value),
                    else => {},
                }
            } else if (line.len == 2 and (line[0] == '0' or line[0] == '1') and line[1] >= 'a' and line[1] <= 'c') {
                self.last_gate_edge_ps = time_ps;
            }
        }
        return self;
    }

    fn deinit(self: *Trace) void {
        self.times_ps.deinit(testing.allocator);
        self.current_ma.deinit(testing.allocator);
        self.vout_mv.deinit(testing.allocator);
        testing.allocator.free(self.text);
    }

    /// Mean of the points in [from_ms, to_ms), `values` being `current_ma` or `vout_mv`.
    fn mean(self: *const Trace, values: []const f64, from_ms: u64, to_ms: u64) f64 {
        var sum: f64 = 0;
        var count: f64 = 0;
        for (self.times_ps.items, values) |time_ps, value| {
            if (time_ps >= from_ms * 1_000_000_000 and time_ps < to_ms * 1_000_000_000) {
                sum += value;
                count += 1;
            }
        }
        return sum / count;
    }

    fn peak(values: []const f64) f64 {
        var largest: f64 = 0;
        for (values) |value| largest = @max(largest, value);
        return largest;
    }
};

/// Runs `control_loop` for `max_time` against the plant model `model` with `extra` appended to the
/// parameters of the plant (`, key = value`), the plant trace in `<name>.vcd`.
fn run(io: Io, model: []const u8, name: []const u8, extra: []const u8, max_time: []const u8) !Trace {
    try Io.Dir.cwd().createDirPath(io, work_dir);
    const board = try Io.Dir.cwd().readFileAlloc(io, board_file, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(board);
    var trace_param_buffer: [256]u8 = undefined;
    const trace_param = try std.fmt.bufPrint(&trace_param_buffer, "trace = \"{s}/{s}.vcd\"{s}", .{ work_dir, name, extra });
    const with_trace = try std.mem.replaceOwned(u8, testing.allocator, board, "trace = \"buck_plant.vcd\"", trace_param);
    defer testing.allocator.free(with_trace);
    var model_buffer: [64]u8 = undefined;
    const model_line = try std.fmt.bufPrint(&model_buffer, "model = \"{s}\"", .{model});
    const with_model = try std.mem.replaceOwned(u8, testing.allocator, with_trace, "model = \"buck_plant\"", model_line);
    defer testing.allocator.free(with_model);
    var board_buffer: [128]u8 = undefined;
    const board_path = try std.fmt.bufPrint(&board_buffer, "{s}/{s}.toml", .{ work_dir, name });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = board_path, .data = with_model });

    var child = try std.process.spawn(io, .{
        .argv = &.{ build_options.emulator, firmware, "--board", board_path, "--max_time", max_time },
        .stdout = .pipe,
        .stderr = .ignore,
    });
    var buffer: [1024]u8 = undefined;
    var reader = child.stdout.?.reader(io, &buffer);
    testing.allocator.free(try reader.interface.allocRemaining(testing.allocator, .unlimited));
    _ = try child.wait(io);
    var file_buffer: [128]u8 = undefined;
    return .load(io, try std.fmt.bufPrint(&file_buffer, "{s}.vcd", .{name}));
}

test "closed loop: the current settles at the setpoint and the voltage follows the load" {
    const io = testing.io;
    var trace = try run(io, "buck_plant", "regulation", ", load_step_at_us = 40000, load_step_mohm = 600", "60ms");
    defer trace.deinit();
    // 10 ms is one period of the 100 Hz modulation of the reference; the first 10 ms of PWM
    // and the 5 ms after the load step are left out.
    const before = trace.mean(trace.current_ma.items, 30, 40) / 1000;
    const after = trace.mean(trace.current_ma.items, 50, 60) / 1000;
    try testing.expectApproxEqRel(@as(f64, 8.0), before, 0.05);
    try testing.expectApproxEqRel(@as(f64, 8.0), after, 0.05);
    // The loop regulates the current: the voltage is current times load, 9.6 V then 4.8 V.
    try testing.expectApproxEqRel(@as(f64, 9.6), trace.mean(trace.vout_mv.items, 30, 40) / 1000, 0.1);
    try testing.expectApproxEqRel(@as(f64, 4.8), trace.mean(trace.vout_mv.items, 50, 60) / 1000, 0.1);
    // Nothing tripped.
    try testing.expect(trace.last_gate_edge_ps > 59_000_000_000);
}

test "closed loop: the Zig and the C plant give the same trace" {
    const io = testing.io;
    var zig_trace = try run(io, "buck_plant", "same_zig", ", load_step_at_us = 30000, load_step_mohm = 700", "40ms");
    defer zig_trace.deinit();
    var c_trace = try run(io, "buck_plant_c", "same_c", ", load_step_at_us = 30000, load_step_mohm = 700", "40ms");
    defer c_trace.deinit();
    try testing.expect(zig_trace.times_ps.items.len > 1000);
    try testing.expectEqualSlices(u8, zig_trace.text, c_trace.text);
}

test "closed loop: a short on the load trips the overcurrent comparator" {
    const io = testing.io;
    var trace = try run(io, "buck_plant", "trip", ", overload_at_us = 60000, overload_mohm = 10", "70ms");
    defer trace.deinit();
    // The current crosses the 14 A trip level, the PWM stops within a few periods and stays off.
    try testing.expect(Trace.peak(trace.current_ma.items) >= 14_000);
    try testing.expect(Trace.peak(trace.current_ma.items) < 16_000);
    try testing.expect(trace.last_gate_edge_ps > 60_000_000_000);
    try testing.expect(trace.last_gate_edge_ps < 60_500_000_000);
}
