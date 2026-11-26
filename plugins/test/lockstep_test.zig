//! Lockstep run mode against the emulator executable: a master written with
//! the lockstep client drives `control_loop` through a Unix socket, with the
//! plant of `plant_model.zig` closing the loop.
//!
//! * the run is deterministic: same grants and inputs, same trace, under host
//!   load or not;
//! * with a step of one SYSCLK cycle, the master's plant gives the same trace
//!   as the same plant as a plugin (`plant.zig`);
//! * with `sample_stops`, so does a master with steps of several microseconds:
//!   the device returns before each conversion and gets the plant value of the
//!   sampling instant;
//! * faults (disconnect, silent master, bad time stamp, unknown binding,
//!   malformed frame) end the run with a message, without hanging.
//!
//! The executable (`build_options.emulator`) is the emulator with `plant.zig`
//! compiled in. Run from the repository root.
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const emu = @import("c2kemu");
const build_options = @import("build_options");
const plant_model = @import("plant_model.zig");

const Io = std.Io;
const testing = std.testing;
const lockstep = emu.lockstep;
const protocol = lockstep.protocol;

const firmware = "examples/control_loop/f28004x/control_loop.out";
const work_dir = ".zig-cache/lockstep-test";
const cycle_ps: u64 = 10_000;

/// The emulator run as a child process.
const Emulator = struct {
    child: std.process.Child,

    fn spawn(io: Io, args: []const []const u8) !Emulator {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(testing.allocator);
        try argv.append(testing.allocator, build_options.emulator);
        try argv.appendSlice(testing.allocator, args);
        return .{ .child = try std.process.spawn(io, .{ .argv = argv.items, .stdout = .pipe, .stderr = .ignore }) };
    }

    /// Waits for the end of the run, returns its text output.
    fn finish(self: *Emulator, io: Io) ![]u8 {
        var buffer: [1024]u8 = undefined;
        var reader = self.child.stdout.?.reader(io, &buffer);
        const text = try reader.interface.allocRemaining(testing.allocator, .unlimited);
        errdefer testing.allocator.free(text);
        _ = try self.child.wait(io);
        return text;
    }
};

fn prepare(io: Io) !void {
    try Io.Dir.cwd().createDirPath(io, work_dir);
}

fn write(io: Io, name: []const u8, text: []const u8) !void {
    var path_buffer: [128]u8 = undefined;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ work_dir, name }), .data = text });
}

fn path(buffer: []u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}/{s}", .{ work_dir, name }) catch unreachable;
}

const lockstep_board =
    \\preset = "LAUNCHXL-F280049C"
    \\[gpio]
    \\GPIO8 = 1
    \\[lockstep]
    \\inputs = ["analog.A2"]
    \\outputs = ["gpio.GPIO0"]
;

const stops_board =
    \\preset = "LAUNCHXL-F280049C"
    \\[gpio]
    \\GPIO8 = 1
    \\[lockstep]
    \\inputs = ["analog.A2"]
    \\outputs = ["gpio.GPIO0"]
    \\sample_stops = ["analog.A2"]
;

const plugin_board =
    \\preset = "LAUNCHXL-F280049C"
    \\[analog]
    \\A2 = { source = "plugin", model = "test_plant" }
    \\[gpio]
    \\GPIO8 = 1
    \\[[participant]]
    \\bus = "gpio"
    \\role = "tap"
    \\pins = ["GPIO0"]
    \\model = "test_plant"
;

fn connect(io: Io, socket: []const u8) !lockstep.client.Client {
    // The emulator creates the socket while it sets up.
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        if (lockstep.transport.connect(io, .{ .unix = socket })) |stream| {
            const link = try testing.allocator.create(lockstep.transport.StreamLink);
            link.init(io, stream);
            return try .init(testing.allocator, link.link());
        } else |err| {
            if (attempts > 500) return err;
            try io.sleep(.fromMilliseconds(20), .awake);
        }
    }
}

fn closeLink(client: *lockstep.client.Client) void {
    const link: *lockstep.transport.StreamLink = @ptrCast(@alignCast(client.link.ptr));
    link.close();
    testing.allocator.destroy(link);
    client.deinit();
}

/// What a master does.
const Plan = struct {
    /// Steps until `coarse_until_ps`, then `fine_step_ps` until `end_ps`.
    coarse_step_ps: u64,
    coarse_until_ps: u64,
    fine_step_ps: u64,
    end_ps: u64,
    /// The plant's voltage is fed back, from the PWM edges seen.
    feedback: bool = true,
    /// A voltage that would be stamped before the time reached is stamped
    /// there instead (the master reacts one step late), instead of failing.
    clamp: bool = false,
    /// Ends the run at the first edge of the pin.
    stop_at_first_edge: bool = false,
    /// The board file has `sample_stops`: a grant may end before its time.
    sample_stops: bool = false,
};

const Trace = struct {
    /// Edges of GPIO0 seen by the master.
    events: std.ArrayList(protocol.OutputEvent) = .empty,
    reached_ps: u64 = 0,
    grants: u64 = 0,
    stop_reason: ?u8 = null,
    /// Text output of the emulator.
    report: []u8 = &.{},

    fn deinit(self: *Trace) void {
        self.events.deinit(testing.allocator);
        testing.allocator.free(self.report);
    }
};

/// Master loop of `plan` on a connected emulator, which it ends with `bye`.
fn master(client: *lockstep.client.Client, plan: Plan) !Trace {
    var trace: Trace = .{};
    errdefer trace.deinit();
    const pwm = try client.output("gpio.GPIO0");
    const sense = try client.input("analog.A2");
    var plant: plant_model.Plant = .{ .gpa = testing.allocator };
    defer plant.deinit();
    var changes: std.ArrayList(protocol.InputChange) = .empty;
    defer changes.deinit(testing.allocator);
    // The voltage the plant starts at.
    try changes.append(testing.allocator, .{ .input = sense, .stamp_ps = 0, .value = plant_model.low_uv });
    var now_ps: u64 = 0;
    while (now_ps < plan.end_ps) {
        const coarse = now_ps < plan.coarse_until_ps;
        const to_ps = if (coarse) @min(now_ps + plan.coarse_step_ps, plan.coarse_until_ps) else @min(now_ps + plan.fine_step_ps, plan.end_ps);
        const outcome = try client.advance(to_ps, changes.items);
        trace.grants += 1;
        // The first cycle boundary at or after the grant, never before.
        if (outcome.end_reason == null and !plan.sample_stops) try testing.expect(outcome.reached_ps >= to_ps);
        changes.clearRetainingCapacity();
        for (outcome.events) |event| {
            if (event.output != pwm) continue;
            try trace.events.append(testing.allocator, event);
            if (!plan.feedback) continue;
            try plant.onEdge(event.ps, event.value == 1);
            const last = plant.last();
            const stamp_ps = if (plan.clamp) @max(last.at_ps, outcome.reached_ps) else last.at_ps;
            try changes.append(testing.allocator, .{ .input = sense, .stamp_ps = stamp_ps, .value = last.uv });
        }
        now_ps = outcome.reached_ps;
        trace.reached_ps = now_ps;
        if (outcome.end_reason) |reason| {
            trace.stop_reason = reason;
            return trace;
        }
        if (plan.stop_at_first_edge and trace.events.items.len != 0) break;
    }
    client.bye();
    return trace;
}

/// Runs `plan` on a fresh emulator writing `vcd_name`; returns the trace.
fn lockstepRun(io: Io, name: []const u8, plan: Plan, vcd_name: []const u8) !Trace {
    return lockstepRunOn(io, name, "lockstep.toml", plan, vcd_name);
}

/// As `lockstepRun`, with the board file `board_name`.
fn lockstepRunOn(io: Io, name: []const u8, board_name: []const u8, plan: Plan, vcd_name: []const u8) !Trace {
    var socket_buffer: [128]u8 = undefined;
    const socket = path(&socket_buffer, name);
    var vcd_buffer: [128]u8 = undefined;
    var spec_buffer: [160]u8 = undefined;
    const spec = try std.fmt.bufPrint(&spec_buffer, "unix:{s}", .{socket});
    var board_buffer: [128]u8 = undefined;
    var emulator: Emulator = try .spawn(io, &.{ firmware, "--board", path(&board_buffer, board_name), "--lockstep", spec, "--vcd", path(&vcd_buffer, vcd_name), "--vcd_signals", "gpio.*" });
    var client = try connect(io, socket);
    var trace = master(&client, plan) catch |err| {
        closeLink(&client);
        const text = emulator.finish(io) catch "";
        std.debug.print("emulator output:\n{s}\n", .{text});
        return err;
    };
    errdefer trace.deinit();
    closeLink(&client);
    trace.report = try emulator.finish(io);
    return trace;
}

/// Value changes of a VCD (time, text), without the header and its date.
const Changes = struct {
    times: std.ArrayList(u64) = .empty,
    lines: std.ArrayList([]const u8) = .empty,
    text: []u8,

    fn load(io: Io, name: []const u8, limit_ps: u64) !Changes {
        var name_buffer: [128]u8 = undefined;
        const text = try Io.Dir.cwd().readFileAlloc(io, path(&name_buffer, name), testing.allocator, .limited(256 << 20));
        var self: Changes = .{ .text = text };
        errdefer self.deinit();
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, "$enddefinitions")) break;
        var time_ps: u64 = 0;
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '$') continue;
            if (line[0] == '#') {
                time_ps = try std.fmt.parseInt(u64, line[1..], 10);
                continue;
            }
            if (time_ps > limit_ps) break;
            try self.times.append(testing.allocator, time_ps);
            try self.lines.append(testing.allocator, line);
        }
        return self;
    }

    fn deinit(self: *Changes) void {
        self.times.deinit(testing.allocator);
        self.lines.deinit(testing.allocator);
        testing.allocator.free(self.text);
    }

    fn expectEqual(self: *const Changes, other: *const Changes) !void {
        try testing.expectEqual(self.lines.items.len, other.lines.items.len);
        for (self.lines.items, other.lines.items, self.times.items, other.times.items) |a, b, ta, tb| {
            try testing.expectEqual(ta, tb);
            try testing.expectEqualStrings(a, b);
        }
    }
};

fn expectSameEvents(a: *const Trace, b: *const Trace) !void {
    try testing.expectEqual(a.reached_ps, b.reached_ps);
    try testing.expectEqual(a.grants, b.grants);
    try testing.expectEqualSlices(protocol.OutputEvent, a.events.items, b.events.items);
}

/// Time of the first edge of GPIO0 of `control_loop`, found with a master that
/// does not feed anything back.
fn firstEdge(io: Io) !u64 {
    var trace = try lockstepRun(io, "calibration.sock", .{
        .coarse_step_ps = 100_000_000,
        .coarse_until_ps = std.math.maxInt(u64),
        .fine_step_ps = 0,
        .end_ps = 100_000_000_000,
        .feedback = false,
        .stop_at_first_edge = true,
    }, "calibration.vcd");
    defer trace.deinit();
    try testing.expect(trace.events.items.len != 0);
    return trace.events.items[0].ps;
}

test "lockstep: same grants and inputs give the same trace, under host load or not" {
    const io = testing.io;
    try prepare(io);
    try write(io, "lockstep.toml", lockstep_board);
    const plan: Plan = .{ .coarse_step_ps = 20_000_000, .coarse_until_ps = 14_000_000_000, .fine_step_ps = 0, .end_ps = 14_000_000_000, .clamp = true };

    var quiet = try lockstepRun(io, "determinism_a.sock", plan, "determinism_a.vcd");
    defer quiet.deinit();
    try testing.expect(quiet.events.items.len > 50);

    // Every core busy while the second run goes on.
    const Load = struct {
        stop: std.atomic.Value(bool) = .init(false),
        fn spin(self: *@This()) void {
            var x: u64 = 1;
            while (!self.stop.load(.monotonic)) x = x *% 6364136223846793005 +% 1442695040888963407;
            std.mem.doNotOptimizeAway(x);
        }
    };
    var load: Load = .{};
    const cores = @max(2, std.Thread.getCpuCount() catch 2);
    const threads = try testing.allocator.alloc(std.Thread, cores);
    defer testing.allocator.free(threads);
    for (threads) |*thread| thread.* = try std.Thread.spawn(.{}, Load.spin, .{&load});
    var loaded = lockstepRun(io, "determinism_b.sock", plan, "determinism_b.vcd");
    load.stop.store(true, .monotonic);
    for (threads) |thread| thread.join();
    defer if (loaded) |*trace| trace.deinit() else |_| {};
    try expectSameEvents(&quiet, &(try loaded));

    var a: Changes = try .load(io, "determinism_a.vcd", std.math.maxInt(u64));
    defer a.deinit();
    var b: Changes = try .load(io, "determinism_b.vcd", std.math.maxInt(u64));
    defer b.deinit();
    try a.expectEqual(&b);
}

test "lockstep: a master stepping one SYSCLK cycle gives the trace of the same plant as a plugin" {
    const io = testing.io;
    try prepare(io);
    try write(io, "lockstep.toml", lockstep_board);
    try write(io, "plugin.toml", plugin_board);
    const first_edge_ps = try firstEdge(io);

    // Coarse steps up to just before the PWM starts, one cycle after it.
    const plan: Plan = .{
        .coarse_step_ps = 100_000_000,
        .coarse_until_ps = first_edge_ps - 5_000_000,
        .fine_step_ps = cycle_ps,
        .end_ps = first_edge_ps + 150_000_000,
    };
    var stepped = try lockstepRun(io, "stepped.sock", plan, "stepped.vcd");
    defer stepped.deinit();

    // The same plant without feedback, to show the loop is closed.
    var open_plan = plan;
    open_plan.feedback = false;
    var open = try lockstepRun(io, "open.sock", open_plan, "open.vcd");
    defer open.deinit();

    // The plugin run, up to the time the master reached.
    var board_buffer: [128]u8 = undefined;
    var vcd_buffer: [128]u8 = undefined;
    var limit_buffer: [64]u8 = undefined;
    const limit = try std.fmt.bufPrint(&limit_buffer, "{d}.{d:0>6}us", .{ stepped.reached_ps / 1_000_000, stepped.reached_ps % 1_000_000 });
    var emulator: Emulator = try .spawn(io, &.{ firmware, "--board", path(&board_buffer, "plugin.toml"), "--max_time", limit, "--vcd", path(&vcd_buffer, "plugin.vcd"), "--vcd_signals", "gpio.*" });
    testing.allocator.free(try emulator.finish(io));

    var from_master: Changes = try .load(io, "stepped.vcd", stepped.reached_ps);
    defer from_master.deinit();
    var from_plugin: Changes = try .load(io, "plugin.vcd", stepped.reached_ps);
    defer from_plugin.deinit();
    var without_feedback: Changes = try .load(io, "open.vcd", stepped.reached_ps);
    defer without_feedback.deinit();

    try testing.expect(from_master.lines.items.len > 100);
    try from_master.expectEqual(&from_plugin);
    // The plant matters: without it the PWM goes elsewhere.
    try testing.expect(without_feedback.lines.items.len != from_master.lines.items.len or
        !std.mem.eql(u8, std.mem.sliceAsBytes(without_feedback.times.items), std.mem.sliceAsBytes(from_master.times.items)));
}

test "lockstep: with sample stops, a master with coarse steps gives the trace of the same plant as a plugin" {
    const io = testing.io;
    try prepare(io);
    try write(io, "lockstep.toml", lockstep_board);
    try write(io, "stops.toml", stops_board);
    try write(io, "plugin.toml", plugin_board);
    const first_edge_ps = try firstEdge(io);

    // Steps of 9 us: the PWM period is 20 us, so a conversion starts at a
    // different point of the step every time.
    const plan: Plan = .{
        .coarse_step_ps = 9_000_000,
        .coarse_until_ps = std.math.maxInt(u64),
        .fine_step_ps = 0,
        .end_ps = first_edge_ps + 3_000_000_000,
        .clamp = true,
        .sample_stops = true,
    };
    var stopped = try lockstepRunOn(io, "stopped.sock", "stops.toml", plan, "stopped.vcd");
    defer stopped.deinit();
    // The device returned before conversions, none of them too late.
    try expectText(stopped.report, "returns before a sample");
    try testing.expect(std.mem.indexOf(u8, stopped.report, "too late") == null);

    // The same master without the stops: the conversions read values up to a
    // step old.
    var plain_plan = plan;
    plain_plan.sample_stops = false;
    var plain = try lockstepRunOn(io, "unstopped.sock", "lockstep.toml", plain_plan, "unstopped.vcd");
    defer plain.deinit();

    var board_buffer: [128]u8 = undefined;
    var vcd_buffer: [128]u8 = undefined;
    var limit_buffer: [64]u8 = undefined;
    const limit = try std.fmt.bufPrint(&limit_buffer, "{d}.{d:0>6}us", .{ stopped.reached_ps / 1_000_000, stopped.reached_ps % 1_000_000 });
    var emulator: Emulator = try .spawn(io, &.{ firmware, "--board", path(&board_buffer, "plugin.toml"), "--max_time", limit, "--vcd", path(&vcd_buffer, "plugin_stopped.vcd"), "--vcd_signals", "gpio.*" });
    testing.allocator.free(try emulator.finish(io));

    var from_stops: Changes = try .load(io, "stopped.vcd", stopped.reached_ps);
    defer from_stops.deinit();
    var from_plugin: Changes = try .load(io, "plugin_stopped.vcd", stopped.reached_ps);
    defer from_plugin.deinit();
    var without_stops: Changes = try .load(io, "unstopped.vcd", stopped.reached_ps);
    defer without_stops.deinit();

    try testing.expect(from_stops.lines.items.len > 20);
    try from_stops.expectEqual(&from_plugin);
    try testing.expect(without_stops.lines.items.len != from_plugin.lines.items.len or
        !std.mem.eql(u8, std.mem.sliceAsBytes(without_stops.times.items), std.mem.sliceAsBytes(from_plugin.times.items)));
}

/// Starts the emulator on `board` with `extra` options and hands the connected
/// master to `script`; returns the emulator's text output once it is over.
fn faultRun(io: Io, name: []const u8, board: []const u8, extra: []const []const u8, comptime script: fn (*lockstep.client.Client) anyerror!void) ![]u8 {
    var socket_buffer: [128]u8 = undefined;
    const socket = path(&socket_buffer, name);
    var spec_buffer: [160]u8 = undefined;
    const spec = try std.fmt.bufPrint(&spec_buffer, "unix:{s}", .{socket});
    try write(io, "fault.toml", board);
    var board_buffer: [128]u8 = undefined;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ firmware, "--board", path(&board_buffer, "fault.toml"), "--lockstep", spec });
    try argv.appendSlice(testing.allocator, extra);
    var emulator: Emulator = try .spawn(io, argv.items);
    var client = try connect(io, socket);
    script(&client) catch |err| {
        closeLink(&client);
        const text = emulator.finish(io) catch "";
        std.debug.print("emulator output:\n{s}\n", .{text});
        return err;
    };
    closeLink(&client);
    return emulator.finish(io);
}

fn expectText(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) == null) {
        std.debug.print("expected '{s}' in:\n{s}\n", .{ needle, text });
        return error.TestExpectedText;
    }
}

const Faults = struct {
    fn leave(client: *lockstep.client.Client) anyerror!void {
        _ = try client.advance(1_000_000, &.{});
    }

    fn silent(client: *lockstep.client.Client) anyerror!void {
        _ = try client.advance(1_000_000, &.{});
        // Keeps the connection open, says nothing; the emulator gives up and
        // tells it why.
        const outcome = try client.outcome();
        try testing.expectEqual(@as(?u8, @backingInt(emu.probes.StopReason.grant_timeout)), outcome.end_reason);
    }

    fn stampInPast(client: *lockstep.client.Client) anyerror!void {
        const input = try client.input("analog.A2");
        const reached = (try client.advance(1_000_000, &.{})).reached_ps;
        try testing.expectError(error.Rejected, client.advance(2_000_000, &.{.{ .input = input, .stamp_ps = reached - 1, .value = 1 }}));
        try expectText(client.rejectionText(), "before the current time");
    }

    fn unknownInput(client: *lockstep.client.Client) anyerror!void {
        try testing.expectError(error.UnboundName, client.input("analog.A9"));
        try testing.expectError(error.Rejected, client.advance(1_000_000, &.{.{ .input = 7, .stamp_ps = 0, .value = 1 }}));
        try expectText(client.rejectionText(), "input 7 is not bound");
    }

    fn malformed(client: *lockstep.client.Client) anyerror!void {
        // A length field beyond the limit, then a frame of a type that does not exist.
        try client.sendRaw(&.{ 0xff, 0xff, 0xff, 0x7f });
        try testing.expectError(error.Rejected, client.outcome());
        try expectText(client.rejectionText(), "out of range");
    }
};

test "lockstep: faults end the run with a message and no hang" {
    const io = testing.io;
    try prepare(io);

    var text = try faultRun(io, "leave.sock", lockstep_board, &.{ "--lockstep_timeout", "5s" }, Faults.leave);
    try expectText(text, "(master_disconnect)");
    testing.allocator.free(text);

    text = try faultRun(io, "silent.sock", lockstep_board, &.{ "--lockstep_timeout", "300ms" }, Faults.silent);
    try expectText(text, "(grant_timeout)");
    testing.allocator.free(text);

    text = try faultRun(io, "past.sock", lockstep_board, &.{ "--lockstep_timeout", "5s" }, Faults.stampInPast);
    try expectText(text, "lockstep: analog.A2: time stamp");
    testing.allocator.free(text);

    text = try faultRun(io, "unknown.sock", lockstep_board, &.{ "--lockstep_timeout", "5s" }, Faults.unknownInput);
    try expectText(text, "lockstep: input 7 is not bound");
    testing.allocator.free(text);

    text = try faultRun(io, "malformed.sock", lockstep_board, &.{ "--lockstep_timeout", "5s" }, Faults.malformed);
    try expectText(text, "lockstep: frame length");
    testing.allocator.free(text);
}

test "lockstep: setup errors stop the emulator before any master is served" {
    const io = testing.io;
    try prepare(io);
    var board_buffer: [128]u8 = undefined;
    var socket_buffer: [160]u8 = undefined;
    const spec = try std.fmt.bufPrint(&socket_buffer, "unix:{s}/setup.sock", .{work_dir});
    const cases = [_]struct { board: []const u8, args: []const []const u8, text: []const u8 }{
        // Unbound output.
        .{ .board = "preset = 'LAUNCHXL-F280049C'\n[lockstep]\noutputs = ['epwm9.A']\n", .args = &.{}, .text = "unknown signal 'epwm9.A'" },
        // Unknown input pin, input also scripted.
        .{ .board = "preset = 'LAUNCHXL-F280049C'\n[lockstep]\ninputs = ['analog.Q1']\n", .args = &.{}, .text = "not an analog pin" },
        .{ .board = "preset = 'LAUNCHXL-F280049C'\n[analog]\nA2 = 1000\n[lockstep]\ninputs = ['analog.A2']\n", .args = &.{}, .text = "already has a stimulus" },
        // Host CAN interface: runs on the wall clock.
        .{ .board = "preset = 'LAUNCHXL-F280049C'\n", .args = &.{ "--can", "CANA:vcan0" }, .text = "--can is not available with --lockstep" },
        .{ .board = "preset = 'LAUNCHXL-F280049C'\n", .args = &.{ "--real_time_mode", "accurate" }, .text = "runs in the lockstep real-time mode" },
    };
    for (cases) |case| {
        try write(io, "setup.toml", case.board);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(testing.allocator);
        try argv.appendSlice(testing.allocator, &.{ firmware, "--board", path(&board_buffer, "setup.toml"), "--lockstep", spec });
        try argv.appendSlice(testing.allocator, case.args);
        var emulator: Emulator = try .spawn(io, argv.items);
        const text = try emulator.finish(io);
        defer testing.allocator.free(text);
        try expectText(text, case.text);
    }
}

const can_firmware = "examples/dcan_echo/f28004x/dcan_echo.out";
const can_end_ps: u64 = 16_000_000_000;

// A host controller on CANA: a mode and a setpoint frame at set times, a
// keep-alive every millisecond. `dcan_echo` accepts frames from about 6.7 ms
// and answers each frame 0x100..0x1FF with the identifier + 1.
const can_board =
    \\preset = "LAUNCHXL-F280049C"
    \\[[can]]
    \\bus = "CANA"
    \\script = ".zig-cache/lockstep-test/can_commands.log"
    \\[[can]]
    \\bus = "CANA"
    \\script = ".zig-cache/lockstep-test/can_keepalive.log"
    \\offset = "500us"
    \\repeat = "1ms"
    \\log = ".zig-cache/lockstep-test/can_rx.log"
;

const can_commands =
    \\(0000000000.010000) can0 100#01
    \\(0000000000.012000) can0 110#00000FA0
;

const can_keepalive =
    \\(0000000000.000000) can0 1F0#AA
;

/// Lines of `text` starting with `(`: the candump lines of `--log_bus`.
fn candumpLines(text: []const u8) ![]u8 {
    var lines: std.ArrayList(u8) = .empty;
    errdefer lines.deinit(testing.allocator);
    var iterator = std.mem.splitScalar(u8, text, '\n');
    while (iterator.next()) |line| {
        if (line.len == 0 or line[0] != '(') continue;
        try lines.appendSlice(testing.allocator, line);
        try lines.append(testing.allocator, '\n');
    }
    return lines.toOwnedSlice(testing.allocator);
}

test "lockstep: scripted CAN traffic gives the trace of a plain run" {
    const io = testing.io;
    try prepare(io);
    try write(io, "can_commands.log", can_commands);
    try write(io, "can_keepalive.log", can_keepalive);
    try write(io, "can_board.toml", can_board);
    var board_buffer: [128]u8 = undefined;
    var plain_vcd: [128]u8 = undefined;
    var lockstep_vcd: [128]u8 = undefined;

    var plain: Emulator = try .spawn(io, &.{
        can_firmware,    "--board", path(&board_buffer, "can_board.toml"),
        "--max_time",    "16ms",    "--log_bus",
        "can.*",         "--vcd",   path(&plain_vcd, "can_plain.vcd"),
        "--vcd_signals", "can.*",
    });
    const plain_text = try plain.finish(io);
    defer testing.allocator.free(plain_text);
    const plain_lines = try candumpLines(plain_text);
    defer testing.allocator.free(plain_lines);

    // Grants of 70 us and of 1.3 ms (not a divisor of the script times).
    const steps = [_]u64{ 70_000_000, 1_300_000_000 };
    var lockstep_lines: [steps.len][]u8 = undefined;
    for (steps, &lockstep_lines, 0..) |step_ps, *lines_out, index| {
        var name_buffer: [32]u8 = undefined;
        var socket_buffer: [128]u8 = undefined;
        const socket = path(&socket_buffer, try std.fmt.bufPrint(&name_buffer, "can_{d}.sock", .{index}));
        var spec_buffer: [160]u8 = undefined;
        const spec = try std.fmt.bufPrint(&spec_buffer, "unix:{s}", .{socket});
        var vcd_name_buffer: [32]u8 = undefined;
        const vcd_name = try std.fmt.bufPrint(&vcd_name_buffer, "can_lockstep_{d}.vcd", .{index});
        var emulator: Emulator = try .spawn(io, &.{
            can_firmware,    "--board", path(&board_buffer, "can_board.toml"),
            "--lockstep",    spec,      "--log_bus",
            "can.*",         "--vcd",   path(&lockstep_vcd, vcd_name),
            "--vcd_signals", "can.*",
        });
        var client = try connect(io, socket);
        var now_ps: u64 = 0;
        while (now_ps < can_end_ps) {
            const outcome = try client.advance(@min(now_ps + step_ps, can_end_ps), &.{});
            now_ps = outcome.reached_ps;
        }
        client.bye();
        closeLink(&client);
        const text = try emulator.finish(io);
        defer testing.allocator.free(text);
        lines_out.* = try candumpLines(text);
    }
    defer for (lockstep_lines) |lines| testing.allocator.free(lines);

    // The commands reach the firmware, which answers; the keep-alive lasts.
    try expectText(plain_lines, "100#01");
    try expectText(plain_lines, "101#01");
    try expectText(plain_lines, "110#00000FA0");
    try expectText(plain_lines, "111#00000FA0");
    try expectText(plain_lines, "(0000000000.015610) CANA 1F0#AA");
    var a: Changes = try .load(io, "can_plain.vcd", can_end_ps);
    defer a.deinit();
    try testing.expect(a.lines.items.len > 40);
    for (lockstep_lines, 0..) |lines, index| {
        try testing.expectEqualStrings(plain_lines, lines);
        var name_buffer: [32]u8 = undefined;
        var b: Changes = try .load(io, try std.fmt.bufPrint(&name_buffer, "can_lockstep_{d}.vcd", .{index}), can_end_ps);
        defer b.deinit();
        try a.expectEqual(&b);
    }

    // The node's own log has what it received.
    var log_buffer: [128]u8 = undefined;
    const rx_log = try Io.Dir.cwd().readFileAlloc(io, path(&log_buffer, "can_rx.log"), testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(rx_log);
    try expectText(rx_log, "101#01");
}

const can_master_board =
    \\preset = "LAUNCHXL-F280049C"
    \\[lockstep]
    \\can = ["CANA"]
;

/// Frames the master received on its CAN bus: (end of frame, identifier).
const CanTrace = struct {
    frames: std.ArrayList(protocol.CanEvent) = .empty,

    fn deinit(self: *CanTrace) void {
        self.frames.deinit(testing.allocator);
    }
};

/// A master standing for a host controller on CANA: sends a mode frame at
/// 10 ms and a setpoint frame at 12 ms, in grants of `step_ps`, and records
/// what comes back (the firmware's answers, the frames ending on the bus).
fn canMasterRun(io: Io, name: []const u8, step_ps: u64) !CanTrace {
    var socket_buffer: [128]u8 = undefined;
    const socket = path(&socket_buffer, name);
    var spec_buffer: [160]u8 = undefined;
    const spec = try std.fmt.bufPrint(&spec_buffer, "unix:{s}", .{socket});
    var board_buffer: [128]u8 = undefined;
    var emulator: Emulator = try .spawn(io, &.{ can_firmware, "--board", path(&board_buffer, "can_master.toml"), "--lockstep", spec });
    var client = try connect(io, socket);
    var trace: CanTrace = .{};
    errdefer trace.deinit();
    const bus = try client.canBus("CANA");
    const commands = [_]protocol.CanEvent{
        .{ .bus = bus, .ps = 10_000_000_000, .frame = .classic(0x100, false, &.{0x01}) },
        .{ .bus = bus, .ps = 12_000_000_000, .frame = .classic(0x110, false, &.{ 0x00, 0x00, 0x0F, 0xA0 }) },
    };
    var next_command: usize = 0;
    var now_ps: u64 = 0;
    while (now_ps < can_end_ps) {
        const to_ps = @min(now_ps + step_ps, can_end_ps);
        const first = next_command;
        while (next_command < commands.len and commands[next_command].ps < to_ps) next_command += 1;
        const outcome = try client.advanceWithCan(to_ps, &.{}, commands[first..next_command]);
        try trace.frames.appendSlice(testing.allocator, outcome.can_frames);
        now_ps = outcome.reached_ps;
    }
    client.bye();
    closeLink(&client);
    testing.allocator.free(try emulator.finish(io));
    return trace;
}

test "lockstep: the master is a node of a CAN bus, whatever its grant size" {
    const io = testing.io;
    try prepare(io);
    try write(io, "can_master.toml", can_master_board);

    var fine = try canMasterRun(io, "can_master_a.sock", 70_000_000);
    defer fine.deinit();
    var coarse = try canMasterRun(io, "can_master_b.sock", 1_300_000_000);
    defer coarse.deinit();

    // The firmware answers the mode and the setpoint (identifier + 1).
    try testing.expectEqual(2, fine.frames.items.len);
    try testing.expectEqual(0x101, fine.frames.items[0].frame.id);
    try testing.expectEqual(0x111, fine.frames.items[1].frame.id);
    try testing.expect(fine.frames.items[0].ps > 10_000_000_000 and fine.frames.items[0].ps < 10_500_000_000);
    try testing.expectEqual(coarse.frames.items.len, fine.frames.items.len);
    for (fine.frames.items, coarse.frames.items) |a, b| {
        try testing.expectEqual(a.ps, b.ps);
        try testing.expect(a.frame.eql(&b.frame));
    }
}
