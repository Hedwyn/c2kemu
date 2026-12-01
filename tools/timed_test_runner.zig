//! Test runner that reports the wall time of each test and lists the slowest
//! ones at the end. Enabled with `zig build test -Dtest-timing`.
//!
//! @date: 30.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;

const slowest_count = 25;

const Timing = struct {
    name: []const u8,
    nanoseconds: i96,
};

pub fn main(init: std.process.Init.Minimal) void {
    const io = Io.Threaded.global_single_threaded.io();
    var timings: [slowest_count]Timing = undefined;
    var timing_count: usize = 0;
    var total_nanoseconds: i96 = 0;
    var ok_count: usize = 0;
    var fail_count: usize = 0;
    var skip_count: usize = 0;

    for (builtin.test_functions) |test_fn| {
        testing.allocator_instance = .init(std.heap.page_allocator, .{
            .canary = 0xc3a701ba,
            .check_write_after_free = true,
        });
        testing.io_instance = .init(testing.allocator, .{
            .argv0 = .init(init.args),
            .environ = init.environ,
        });
        testing.log_level = .warn;
        testing.environ = init.environ;

        const start = Io.Clock.awake.now(io);
        const result = test_fn.func();
        const elapsed = start.durationTo(Io.Clock.awake.now(io)).nanoseconds;
        testing.io_instance.deinit();
        _ = testing.allocator_instance.deinit();

        total_nanoseconds += elapsed;
        if (result) |_| {
            ok_count += 1;
        } else |err| switch (err) {
            error.SkipZigTest => skip_count += 1,
            else => {
                fail_count += 1;
                std.debug.print("FAIL {s} ({t})\n", .{ test_fn.name, err });
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            },
        }

        // Insertion into the sorted (descending) top list.
        var index: usize = timing_count;
        while (index > 0 and timings[index - 1].nanoseconds < elapsed) : (index -= 1) {}
        if (index < slowest_count) {
            const last = @min(timing_count, slowest_count - 1);
            var move: usize = last;
            while (move > index) : (move -= 1) timings[move] = timings[move - 1];
            timings[index] = .{ .name = test_fn.name, .nanoseconds = elapsed };
            if (timing_count < slowest_count) timing_count += 1;
        }
    }

    std.debug.print("\nSlowest tests:\n", .{});
    for (timings[0..timing_count]) |timing| {
        std.debug.print("{d:>9.1} ms  {s}\n", .{
            @as(f64, @floatFromInt(timing.nanoseconds)) / std.time.ns_per_ms,
            timing.name,
        });
    }
    std.debug.print("\ntotal {d:.1} s: {d} passed, {d} skipped, {d} failed\n", .{
        @as(f64, @floatFromInt(total_nanoseconds)) / std.time.ns_per_s,
        ok_count,
        skip_count,
        fail_count,
    });
    if (fail_count != 0) std.process.exit(1);
}
