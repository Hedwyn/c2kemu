//! Plot decimation benchmark: 16 traces of 10 M samples (half digital edges,
//! half analog samples) reduced to the points of one frame, for a full window
//! and for zoomed ones.
//!
//! Usage: `zig build plot-bench [-- <samples per trace> <columns>]`. Always built in ReleaseFast.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const history = @import("history");

const worker_count = 4;

const Job = struct {
    gpa: std.mem.Allocator,
    histories: []history.History,
    points: []history.Points,
    t0: f64,
    t1: f64,
    columns: usize,

    fn run(self: *const Job, first: usize, end: usize) void {
        for (first..end) |trace| {
            self.histories[trace].decimate(self.gpa, self.t0, self.t1, self.columns, if (trace % 2 == 0) .digital else .analog, .{}, &self.points[trace]) catch {};
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const samples: usize = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 10_000_000;
    const columns: usize = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 1000;
    const traces = 16;

    var out_buffer: [2048]u8 = undefined;
    var out_writer: Io.File.Writer = .init(.stdout(), io, &out_buffer);
    const out = &out_writer.interface;

    var histories: [traces]history.History = undefined;
    var points: [traces]history.Points = @splat(.{});
    for (&histories, 0..) |*slot, trace| {
        slot.* = .init(gpa, samples);
        var prng = std.Random.DefaultPrng.init(trace);
        const random = prng.random();
        var time: u64 = 0;
        for (0..samples) |i| {
            if (trace % 2 == 0) {
                // Edges every 100 ns on average (5 MHz), with jitter.
                time += 99_000 + random.uintLessThan(u64, 2000);
                try slot.append(time, @floatFromInt(i % 2));
            } else {
                time += 1_000_000 / 10;
                const phase = @as(f64, @floatFromInt(i)) * 1e-4;
                try slot.append(time, @sin(phase) * 1000 + random.float(f64) * 5);
            }
        }
    }
    defer for (&histories, &points) |*slot, *trace_points| {
        slot.deinit();
        trace_points.deinit(gpa);
    };
    var total_bytes: usize = 0;
    for (&histories) |*slot| total_bytes += slot.bytes();
    try out.print("{d} traces x {d} samples, {d:.2} GiB, {d} columns\n\n", .{ traces, samples, @as(f64, @floatFromInt(total_bytes)) / (1 << 30), columns });
    try out.print("| window | cold, 1 thread | cold, {d} threads | warm, 1 thread | points per trace |\n|---|---|---|---|---|\n", .{worker_count});

    const end: f64 = @floatFromInt(histories[0].lastTime().?);
    const windows = [_]struct { name: []const u8, start: f64, span: f64 }{
        .{ .name = "full", .start = 0, .span = end },
        .{ .name = "1/100", .start = end / 2, .span = end / 100 },
        .{ .name = "1/10000", .start = end / 2, .span = end / 10_000 },
        .{ .name = "1/1000000", .start = end / 2, .span = end / 1_000_000 },
    };
    for (windows) |window| {
        var best_cold: u64 = std.math.maxInt(u64);
        var best_cold_parallel: u64 = std.math.maxInt(u64);
        var best_warm: u64 = std.math.maxInt(u64);
        var job: Job = .{ .gpa = gpa, .histories = &histories, .points = &points, .t0 = window.start, .t1 = window.start + window.span, .columns = columns };
        for (0..5) |_| {
            for (&histories) |*slot| slot.dropCache();
            var start = Io.Clock.awake.now(io);
            job.run(0, traces);
            best_cold = @min(best_cold, @as(u64, @intCast(start.untilNow(io, .awake).toNanoseconds())));
            start = Io.Clock.awake.now(io);
            job.run(0, traces);
            best_warm = @min(best_warm, @as(u64, @intCast(start.untilNow(io, .awake).toNanoseconds())));
            for (&histories) |*slot| slot.dropCache();
            start = Io.Clock.awake.now(io);
            var threads: [worker_count - 1]std.Thread = undefined;
            for (&threads, 1..) |*thread, worker| thread.* = try std.Thread.spawn(.{}, Job.run, .{ &job, worker * traces / worker_count, (worker + 1) * traces / worker_count });
            job.run(0, traces / worker_count);
            for (threads) |thread| thread.join();
            best_cold_parallel = @min(best_cold_parallel, @as(u64, @intCast(start.untilNow(io, .awake).toNanoseconds())));
        }
        try out.print("| {s} | {d:.3} ms | {d:.3} ms | {d:.3} ms | {d} |\n", .{
            window.name,
            @as(f64, @floatFromInt(best_cold)) / 1e6,
            @as(f64, @floatFromInt(best_cold_parallel)) / 1e6,
            @as(f64, @floatFromInt(best_warm)) / 1e6,
            points[0].len(),
        });
    }

    // Live: the window of the whole history keeps its end at "now" while 1 % more samples arrive each frame.
    {
        var job: Job = .{ .gpa = gpa, .histories = &histories, .points = &points, .t0 = 0, .t1 = end, .columns = columns };
        job.run(0, traces);
        const extra = @max(samples / 100, 1);
        var worst: u64 = 0;
        var total: u64 = 0;
        const frames = 20;
        for (0..frames) |_| {
            for (&histories, 0..) |*slot, trace| {
                var time = slot.lastTime().?;
                for (0..extra) |i| {
                    time += 100_000;
                    try slot.append(time, if (trace % 2 == 0) @floatFromInt(i % 2) else @floatFromInt(i % 7));
                }
            }
            job.t1 = @floatFromInt(histories[0].lastTime().?);
            job.t0 = job.t1 - end;
            const start = Io.Clock.awake.now(io);
            job.run(0, traces);
            const ns: u64 = @intCast(start.untilNow(io, .awake).toNanoseconds());
            total += ns;
            worst = @max(worst, ns);
        }
        try out.print("\nlive (full-length window sliding, +1 % samples per frame): mean {d:.3} ms, worst {d:.3} ms, 1 thread\n", .{
            @as(f64, @floatFromInt(total)) / frames / 1e6,
            @as(f64, @floatFromInt(worst)) / 1e6,
        });
    }
    try out.flush();
}
