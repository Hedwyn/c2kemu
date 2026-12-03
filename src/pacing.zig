//! Real-time pacing: relates emulated time to the wall clock for runs
//! exchanging traffic with the host (host CAN interfaces), which runs on
//! wall-clock time.
//!
//! `Mode` sets how strictly the two clock domains are kept together. In
//! `accurate` mode the run loop calls `pace` before each CPU slice: it waits
//! until the wall clock map (`wallclock.zig`) reaches the end of the slice, so
//! that every host frame due within the slice has arrived before it runs.
//! Emulated time then stays between one slice and zero behind the map. When
//! the emulator is too slow to keep up, it falls further behind; slices
//! starting late by more than `tolerance_ps` are counted, and the drift is
//! reported at the end of the run along with the real-time load: the share of
//! wall time not spent waiting, i.e. how much of the host CPU the emulation
//! needs to keep up.
//!
//! The host frames read at the end of a wait are only complete once the host
//! reader thread has caught up with it (`ReadBarrier`).
//!
//! Host bridges also freeze the emulation (`waitForPs`) until frames they send
//! are due on the wall clock; in `lazy` mode, these are the only waits. Waits
//! call the `idle_hook` regularly, so that the emulation thread keeps taking
//! host frames in while it waits.
//!
//! A host frame handled after its due time (`Lag`) means the host sees wrong
//! timing. Nothing recovers from it, but bridges report it to a `LagHandler`;
//! `LagLog`, the default one, logs rate-limited warnings (`std.log`, scope
//! `.pacing`).
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const timebase = @import("timebase.zig");
const WallClock = @import("wallclock.zig").WallClock;
const Waker = @import("util/root.zig").Waker;

const ps_per_ns = 1000;

/// Waits end with a busy-wait over this last part: sleeps wake up late by up
/// to tens of microseconds on Linux (timer slack, scheduling latency); on
/// Windows by up to the timer resolution (`raiseTimerResolution`).
const spin_margin: Io.Duration = if (builtin.os.tag == .windows) .fromMilliseconds(1) else .fromMicroseconds(20);

/// Windows: asks for the finest system timer period (0.5 ms), so that sleeps
/// end within it instead of the default 15.6 ms. Process-wide, lasts until
/// exit. Replaces `PR_SET_TIMERSLACK` of Linux.
fn raiseTimerResolution() void {
    const ntdll = struct {
        extern "ntdll" fn NtSetTimerResolution(requested_100ns: u32, set: u8, actual_100ns: *u32) callconv(.winapi) i32;
    };
    var actual: u32 = 0;
    _ = ntdll.NtSetTimerResolution(5000, 1, &actual);
}

/// How emulated time follows the wall clock (`--real_time_mode`).
pub const Mode = enum {
    /// No pacing: the emulator runs as fast as it can, host frames are taken
    /// in at the slice they are polled in and sent when processed. The default
    /// without host interface.
    fast,
    /// Runs as fast as it can, frozen only until host frames it sends are due
    /// on the wall clock.
    lazy,
    /// Emulated time kept within one slice of the wall clock map. The default
    /// with a host interface.
    accurate,
    /// No wall clock at all: an external master grants emulated time
    /// (`lockstep.zig`), which only passes when it says so. Nothing that
    /// depends on host time (host CAN interfaces) is allowed.
    lockstep,

    /// Whether the run is related to the wall clock: pacing, host polls,
    /// background output.
    pub fn followsWallClock(self: Mode) bool {
        return self == .lazy or self == .accurate;
    }
};

/// Host frame handled after its due time.
pub const Lag = struct {
    direction: Direction,
    /// How far past its due time the frame was handled: emulated time (RX),
    /// wall time (TX).
    lateness_ps: u64,
    /// Emulated time it was handled at.
    now_ps: u64,

    pub const Direction = enum {
        /// Received from the host, delivered after its due emulated time.
        rx,
        /// Sent to the host after its due wall-clock time.
        tx,
    };
};

/// Hook told about every host frame handled late.
pub const LagHandler = struct {
    ctx: *anyopaque,
    on_lag: *const fn (ctx: *anyopaque, lag: Lag) void,

    /// Wraps `ptr`, whose type provides public `onLag(*T, Lag) void`.
    pub fn of(comptime T: type, ptr: *T) LagHandler {
        const gen = struct {
            fn onLagFn(ctx: *anyopaque, lag: Lag) void {
                const self: *T = @ptrCast(@alignCast(ctx));
                self.onLag(lag);
            }
        };
        return .{ .ctx = ptr, .on_lag = gen.onLagFn };
    }

    pub fn call(self: LagHandler, lag: Lag) void {
        self.on_lag(self.ctx, lag);
    }
};

/// Work done during waits, e.g. draining host frame rings.
pub const IdleHook = struct {
    ctx: *anyopaque,
    on_idle: *const fn (ctx: *anyopaque) void,

    /// Wraps `ptr`, whose type provides public `onIdle(*T) void`.
    pub fn of(comptime T: type, ptr: *T) IdleHook {
        const gen = struct {
            fn onIdleFn(ctx: *anyopaque) void {
                const self: *T = @ptrCast(@alignCast(ctx));
                self.onIdle();
            }
        };
        return .{ .ctx = ptr, .on_idle = gen.onIdleFn };
    }

    pub fn call(self: IdleHook) void {
        self.on_idle(self.ctx);
    }
};

/// Host input read up to a wall time. In `accurate` mode the pacer takes host
/// frames in at the end of each wait: the frames the kernel received before
/// then must be in the rings by that time. A reader thread (host I/O) sleeping
/// when a frame arrives only reads it tens of microseconds later, and the frame
/// would be taken a slice late. The pacer therefore requests the end of each
/// wait (`requested_ns`); the reader wakes up for it, reads the host and
/// publishes how far it read (`read_ns`), and the pacer waits for it.
pub const ReadBarrier = struct {
    /// End of the pacer's wait (awake clock), 0: none.
    requested_ns: std.atomic.Value(i64) = .init(0),
    /// Every host frame received before this wall time (awake clock) was read.
    read_ns: std.atomic.Value(i64) = .init(0),
    /// Wakes the reader after a request, null: never asleep.
    waker: ?*Waker = null,
    /// Waits for the reader given up after `max_read_wait`.
    timeouts: u64 = 0,

    /// Reader: wall time to read the host at, past `read_ns`; null when none
    /// is requested.
    pub fn pending(self: *const ReadBarrier) ?i64 {
        const requested = self.requested_ns.load(.acquire);
        return if (requested > self.read_ns.load(.monotonic)) requested else null;
    }

    /// Reader: every frame received before `start_ns`, when its pass over the
    /// host interfaces started, was read.
    pub fn publish(self: *ReadBarrier, start_ns: i64) void {
        self.read_ns.store(start_ns, .release);
    }

    fn request(self: *ReadBarrier, deadline_ns: i64) void {
        self.requested_ns.store(deadline_ns, .release);
        if (self.waker) |waker| waker.wake();
    }
};

/// Longest wait for the reader past the end of a wait (`ReadBarrier`).
const max_read_wait: Io.Duration = .fromMicroseconds(500);

/// Time between two calls of the idle hook during a wait.
const idle_period: Io.Duration = .fromMilliseconds(1);

/// Default lag handler: warnings through `std.log`, scope `.pacing`. The first
/// late frame after a second without any is reported at once; later ones are
/// summed up, at most one summary per second while frames stay late.
pub const LagLog = struct {
    io: Io,
    /// Prefix of every warning, e.g. `can MCANA`.
    name: []const u8,
    /// Receives the warnings instead of `std.log` when set (tests).
    capture: ?*Io.Writer = null,
    last_warning: ?Io.Timestamp = null,
    last_lag: ?Io.Timestamp = null,
    /// Late frames since the last warning, by direction, and the largest
    /// lateness among them.
    pending: std.EnumArray(Lag.Direction, u64) = .initFill(0),
    pending_max_ps: u64 = 0,
    /// First `capture` error. Warnings are lost, the run goes on.
    err: ?Io.Writer.Error = null,

    const log = std.log.scoped(.pacing);
    const period: Io.Duration = .fromSeconds(1);

    pub fn handler(self: *LagLog) LagHandler {
        return .of(LagLog, self);
    }

    pub fn onLag(self: *LagLog, lag: Lag) void {
        self.record(lag, .now(self.io, .awake));
    }

    fn record(self: *LagLog, lag: Lag, wall: Io.Timestamp) void {
        if (periodElapsed(self.last_warning, wall)) {
            self.finish();
            self.last_warning = wall;
            if (periodElapsed(self.last_lag, wall)) {
                self.last_lag = wall;
                self.output(writeLag, .{ self, lag });
                return;
            }
        }
        self.last_lag = wall;
        self.pending.getPtr(lag.direction).* += 1;
        self.pending_max_ps = @max(self.pending_max_ps, lag.lateness_ps);
    }

    /// Writes the summary of the late frames not reported yet, if any.
    pub fn finish(self: *LagLog) void {
        if (self.pending.get(.rx) + self.pending.get(.tx) == 0) return;
        self.output(writeSummary, .{self});
        self.pending = .initFill(0);
        self.pending_max_ps = 0;
    }

    fn periodElapsed(since: ?Io.Timestamp, wall: Io.Timestamp) bool {
        const start = since orelse return true;
        return start.durationTo(wall).nanoseconds >= period.nanoseconds;
    }

    /// Renders the message with `writeFn`, then logs it as one warning.
    fn output(self: *LagLog, comptime writeFn: anytype, args: anytype) void {
        var buffer: [256]u8 = undefined;
        var message: Io.Writer = .fixed(&buffer);
        @call(.auto, writeFn, args ++ .{&message}) catch |err| {
            self.err = self.err orelse err;
            return;
        };
        if (self.capture) |capture| {
            capture.print("warning: {s}\n", .{message.buffered()}) catch |err| {
                self.err = self.err orelse err;
            };
            return;
        }
        log.warn("{s}", .{message.buffered()});
    }

    fn writeLag(self: *LagLog, lag: Lag, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{s}: {s} ", .{ self.name, switch (lag.direction) {
            .rx => "host frame delivered",
            .tx => "frame sent to the host",
        } });
        try timebase.formatSeconds(lag.lateness_ps, w);
        try w.writeAll(" past its due time (emulated ");
        try timebase.formatSeconds(lag.now_ps, w);
        try w.writeAll(")");
    }

    fn writeSummary(self: *LagLog, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{s}: late since the last warning: {d} tx (sent to the host), {d} rx (delivered to the target), max ", .{
            self.name,
            self.pending.get(.tx),
            self.pending.get(.rx),
        });
        try timebase.formatSeconds(self.pending_max_ps, w);
    }
};

pub const Pacer = struct {
    io: Io,
    clock: WallClock,
    /// Lag behind the wall clock map tolerated before a slice is counted late.
    tolerance_ps: u64 = 1_000_000_000,
    /// Slices ending behind the wall clock map by more than `tolerance_ps`.
    late_slices: u64 = 0,
    /// Largest lag seen at the end of a slice.
    max_lag_ps: u64 = 0,
    /// Waits, wall time spent in them, and how late they ended past their
    /// deadline.
    wait_count: u64 = 0,
    waited_ns: u64 = 0,
    wait_error_total_ns: u64 = 0,
    max_wait_error_ns: u64 = 0,
    /// Called at least every `idle_period` during waits.
    idle_hook: ?IdleHook = null,
    /// `pace` waits for the host to be read up to the end of its waits.
    read_barrier: ?*ReadBarrier = null,

    /// Anchors the wall clock map at `now_ps`. Lowers the timer slack of the
    /// calling thread (Linux) or the timer period (Windows) so that short
    /// sleeps wake up on time.
    pub fn start(io: Io, now_ps: u64) Pacer {
        switch (builtin.os.tag) {
            .linux => _ = std.os.linux.prctl(@intFromEnum(std.os.linux.PR.SET_TIMERSLACK), 1, 0, 0, 0),
            .windows => raiseTimerResolution(),
            else => {},
        }
        return .{ .io = io, .clock = .start(io, now_ps) };
    }

    /// Anchors the wall clock map again at `now_ps`, when the emulation goes
    /// on after being stopped (debugger halt): the wall time spent stopped is
    /// neither caught up nor counted as lag.
    pub fn reanchor(self: *Pacer, now_ps: u64) void {
        self.clock = .start(self.io, now_ps);
    }

    /// Emulated time minus the emulated time the wall clock maps to now:
    /// positive when emulated time is ahead.
    pub fn driftPs(self: *const Pacer, now_ps: u64) i128 {
        return self.driftAt(now_ps, .now(self.io, .awake));
    }

    fn driftAt(self: *const Pacer, now_ps: u64, wall: Io.Timestamp) i128 {
        return @as(i128, wall.durationTo(self.clock.wallAt(now_ps)).nanoseconds) * ps_per_ns;
    }

    /// Waits until the wall clock map reaches `slice_end_ps`, the end of the
    /// slice about to run, or records how late the slice starts.
    pub fn pace(self: *Pacer, slice_end_ps: u64) Io.Cancelable!void {
        const wall: Io.Timestamp = .now(self.io, .awake);
        self.clock.refresh(self.io, wall);
        const deadline = self.clock.wallAt(slice_end_ps);
        if (deadline.nanoseconds > wall.nanoseconds) {
            if (self.read_barrier) |barrier| barrier.request(@intCast(deadline.nanoseconds));
            try self.waitUntil(wall, deadline);
            if (self.read_barrier) |barrier| self.awaitRead(barrier, deadline);
            return;
        }
        // Behind: frames still unread are late anyway.
        const lag_ps: u64 = @intCast(@min(-self.driftAt(slice_end_ps, wall), std.math.maxInt(u64)));
        self.max_lag_ps = @max(self.max_lag_ps, lag_ps);
        if (lag_ps > self.tolerance_ps) self.late_slices += 1;
    }

    /// Freezes the emulation until the wall clock map reaches `ps` (host frame
    /// commitments). Returns how far the wall clock already is past it, 0
    /// when it waited.
    pub fn waitForPs(self: *Pacer, ps: u64) Io.Cancelable!u64 {
        const wall: Io.Timestamp = .now(self.io, .awake);
        const deadline = self.clock.wallAt(ps);
        if (deadline.nanoseconds > wall.nanoseconds) {
            try self.waitUntil(wall, deadline);
            return 0;
        }
        return @intCast(@as(i128, deadline.durationTo(wall).nanoseconds) * ps_per_ns);
    }

    /// Busy-waits until the reader read the host up to `deadline`, at most
    /// `max_read_wait`. Counted in the waited time.
    fn awaitRead(self: *Pacer, barrier: *ReadBarrier, deadline: Io.Timestamp) void {
        const deadline_ns: i64 = @intCast(deadline.nanoseconds);
        if (barrier.read_ns.load(.acquire) >= deadline_ns) return;
        const wait_start: Io.Timestamp = .now(self.io, .awake);
        const give_up = deadline.addDuration(max_read_wait);
        var now = wait_start;
        while (barrier.read_ns.load(.acquire) < deadline_ns) : (now = .now(self.io, .awake)) {
            if (now.nanoseconds >= give_up.nanoseconds) {
                barrier.timeouts += 1;
                break;
            }
            std.atomic.spinLoopHint();
        }
        self.waited_ns += @intCast(wait_start.durationTo(now).nanoseconds);
    }

    /// Samples the REALTIME - MONOTONIC offset of the map again when due, for
    /// runs not calling `pace`.
    pub fn refresh(self: *Pacer) void {
        self.clock.refresh(self.io, .now(self.io, .awake));
    }

    /// Sleeps until `spin_margin` before `deadline`, then busy-waits.
    fn waitUntil(self: *Pacer, wall: Io.Timestamp, deadline: Io.Timestamp) Io.Cancelable!void {
        const wake = deadline.subDuration(spin_margin);
        if (self.idle_hook) |hook| {
            var now = wall;
            while (now.nanoseconds < wake.nanoseconds) {
                const step = now.addDuration(idle_period);
                try (if (step.nanoseconds < wake.nanoseconds) step else wake).withClock(.awake).wait(self.io);
                hook.call();
                now = .now(self.io, .awake);
            }
        } else if (wake.nanoseconds > wall.nanoseconds) try wake.withClock(.awake).wait(self.io);
        var now: Io.Timestamp = .now(self.io, .awake);
        while (now.nanoseconds < deadline.nanoseconds) : (now = .now(self.io, .awake)) std.atomic.spinLoopHint();
        const wait_error_ns: u64 = @intCast(deadline.durationTo(now).nanoseconds);
        self.wait_count += 1;
        self.waited_ns += @intCast(wall.durationTo(now).nanoseconds);
        self.wait_error_total_ns += wait_error_ns;
        self.max_wait_error_ns = @max(self.max_wait_error_ns, wait_error_ns);
    }

    /// `emulated <s>, wall clock <s>, drift <s>`, then
    /// the real-time load and wait error.
    pub fn writeReport(self: *const Pacer, now_ps: u64, writer: *Io.Writer) Io.Writer.Error!void {
        const wall: Io.Timestamp = .now(self.io, .awake);
        const drift_ps = self.driftAt(now_ps, wall);
        const emulated_ps = now_ps - self.clock.anchor_ps;
        const wall_ns: u64 = @intCast(@max(self.clock.anchor_wall.durationTo(wall).nanoseconds, 1));
        try writer.writeAll("emulated ");
        try timebase.formatSeconds(emulated_ps, writer);
        try writer.writeAll(", wall clock ");
        try timebase.formatSeconds(wall_ns * ps_per_ns, writer);
        try writer.writeAll(", drift ");
        if (drift_ps < 0) try writer.writeAll("-");
        try timebase.formatSeconds(@intCast(@abs(drift_ps)), writer);
        const busy_ns = wall_ns -| self.waited_ns;
        try writer.print("\nreal-time load {d:.1} % ({d} waits", .{
            100.0 * @as(f64, @floatFromInt(busy_ns)) / @as(f64, @floatFromInt(wall_ns)),
            self.wait_count,
        });
        if (self.wait_count != 0) try writer.print(", ended {d:.1} us late on average, {d:.1} us max", .{
            @as(f64, @floatFromInt(self.wait_error_total_ns / self.wait_count)) / 1000.0,
            @as(f64, @floatFromInt(self.max_wait_error_ns)) / 1000.0,
        });
        try writer.writeAll(")");
    }
};

test "waits for the wall clock to reach the slice end, counts late slices" {
    const io = std.testing.io;
    var pacer: Pacer = .start(io, 0);
    pacer.tolerance_ps = 1_000_000_000; // 1 ms
    try pacer.pace(2_000_000_000);
    try std.testing.expect(pacer.driftPs(2_000_000_000) <= 0);
    try std.testing.expectEqual(0, pacer.late_slices);
    try std.testing.expectEqual(1, pacer.wait_count);
    try std.testing.expect(pacer.waited_ns > 0);
    io.sleep(.fromMilliseconds(5), .awake) catch {};
    try pacer.pace(2_000_000_000);
    try std.testing.expectEqual(1, pacer.late_slices);
    try std.testing.expect(pacer.max_lag_ps >= 3_000_000_000);
}

test "lag log: first late frame at once, then one summary per second while frames stay late" {
    var buffer: [1024]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);
    var log: LagLog = .{ .io = std.testing.io, .capture = &out, .name = "can MCANA" };
    const ms = std.time.ns_per_ms;
    log.record(.{ .direction = .tx, .lateness_ps = 2_000_000_000, .now_ps = 5_000_000_000 }, .fromNanoseconds(0));
    log.record(.{ .direction = .tx, .lateness_ps = 3_000_000_000, .now_ps = 6_000_000_000 }, .fromNanoseconds(400 * ms));
    log.record(.{ .direction = .rx, .lateness_ps = 1_000_000, .now_ps = 6_000_000_000 }, .fromNanoseconds(800 * ms));
    try std.testing.expectEqualStrings(
        "warning: can MCANA: frame sent to the host 0.002000000000 s past its due time (emulated 0.005000000000 s)\n",
        out.buffered(),
    );
    out.end = 0;
    // Still late a second after the first warning: summary.
    log.record(.{ .direction = .tx, .lateness_ps = 1_000_000_000, .now_ps = 7_000_000_000 }, .fromNanoseconds(1200 * ms));
    try std.testing.expectEqualStrings(
        "warning: can MCANA: late since the last warning: 1 tx (sent to the host), 1 rx (delivered to the target), max 0.003000000000 s\n",
        out.buffered(),
    );
    out.end = 0;
    log.finish();
    try std.testing.expectEqualStrings(
        "warning: can MCANA: late since the last warning: 1 tx (sent to the host), 0 rx (delivered to the target), max 0.001000000000 s\n",
        out.buffered(),
    );
    out.end = 0;
    // A second without late frames: the next one is reported at once.
    log.record(.{ .direction = .rx, .lateness_ps = 4_000_000, .now_ps = 9_000_000_000 }, .fromNanoseconds(3000 * ms));
    try std.testing.expectEqualStrings(
        "warning: can MCANA: host frame delivered 0.000004000000 s past its due time (emulated 0.009000000000 s)\n",
        out.buffered(),
    );
    log.finish();
    try std.testing.expectEqual(null, log.err);
}

test "short waits end within tens of microseconds of the deadline" {
    const io = std.testing.io;
    var pacer: Pacer = .start(io, 0);
    var end_ps: u64 = 0;
    for (0..20) |_| {
        end_ps += 50_000_000; // 50 us
        try pacer.pace(end_ps);
    }
    try std.testing.expect(pacer.wait_count > 0);
    try std.testing.expect(pacer.wait_error_total_ns / pacer.wait_count < 50_000);
}

test "waits call the idle hook about every millisecond" {
    const Counter = struct {
        calls: u32 = 0,

        pub fn onIdle(self: *@This()) void {
            self.calls += 1;
        }
    };
    var counter: Counter = .{};
    var pacer: Pacer = .start(std.testing.io, 0);
    pacer.idle_hook = .of(Counter, &counter);
    try pacer.pace(20_000_000_000); // 20 ms
    try std.testing.expect(counter.calls >= 10);
    try std.testing.expect(counter.calls <= 21);
}
