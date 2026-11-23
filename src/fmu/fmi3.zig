//! FMI 3.0 co-simulation slave over a lockstep session: the shared library of
//! the FMU. An FMI master (FMPy, a circuit simulator, any tool importing FMUs)
//! can then run the emulated device inside a larger simulation.
//!
//! Each instance starts its own emulator process (`c2kemu --lockstep`) from the
//! FMU's `binaries/<platform>` directory and drives it through a Unix socket,
//! so instances share nothing. `fmi3DoStep` becomes a lockstep grant (see
//! `engine.zig`); the variables are the `[lockstep]` bindings of the board
//! file, numbered by the packer (`tools/fmu_pack.zig`) and by `Layout` here in
//! the same way.
//!
//! The emulator command line is read from `resources/c2k_fmu.args` (one
//! argument per line, `{resources}` replaced by the resource directory). The
//! emulator is looked up next to this library, or in `C2K_FMU_EMULATOR`.
//!
//! Not supported, answered with `fmi3Error`: model exchange and scheduled
//! execution, FMU state, derivatives, reset, input clocks.
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const emu = @import("c2kemu");
const engine_mod = @import("engine.zig");

const Io = std.Io;
const lockstep = emu.lockstep;

pub const engine = engine_mod;

/// Numbering of the variables of the model description: inputs from 0,
/// outputs from `output_base`, the output clock of a wire output from
/// `clock_base`, in binding order.
pub const Layout = struct {
    pub const output_base: u32 = 1000;
    pub const clock_base: u32 = 2000;
    /// Analog values are volts in FMI, microvolts on the lockstep wire.
    pub const volts_per_unit: f64 = 1e-6;
    /// Value of an analog input before the master sets it.
    pub const analog_idle_microvolts: i64 = 1_650_000;
};

const Status = enum(c_int) { ok = 0, warning = 1, discard = 2, @"error" = 3, fatal = 4 };
const IntervalQualifier = enum(c_int) { not_yet_known = 0, unchanged = 1, changed = 2 };
const LogMessageCallback = ?*const fn (environment: ?*anyopaque, status: Status, category: [*:0]const u8, message: [*:0]const u8) callconv(.c) void;

const Instance = struct {
    gpa: std.mem.Allocator,
    threaded: Io.Threaded,
    io: Io,
    child: ?std.process.Child = null,
    stream: lockstep.transport.StreamLink = undefined,
    stream_open: bool = false,
    client: lockstep.client.Client = undefined,
    client_open: bool = false,
    engine: engine_mod.Engine = undefined,
    /// Kinds of the bindings, kept after the session ends: the master may read
    /// values in the terminated state.
    input_kinds: []lockstep.protocol.InputKind = &.{},
    output_kinds: []lockstep.protocol.OutputKind = &.{},
    engine_open: bool = false,
    environment: ?*anyopaque,
    log_message: LogMessageCallback,
    event_mode: bool,
    early_return: bool,
    start_ps: u64 = 0,
    name: []const u8,

    fn log(self: *Instance, status: Status, comptime format: []const u8, args: anytype) void {
        const callback = self.log_message orelse return;
        var buffer: [512]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buffer, format, args, 0) catch return;
        callback(self.environment, status, "logStatusError", text);
    }
};

var instance_counter: std.atomic.Value(u32) = .init(0);

const Dl_info = extern struct {
    fname: ?[*:0]const u8,
    fbase: ?*anyopaque,
    sname: ?[*:0]const u8,
    saddr: ?*anyopaque,
};
extern "c" fn dladdr(address: ?*const anyopaque, info: *Dl_info) c_int;

/// Directory holding this library.
fn libraryDirectory() ?[]const u8 {
    var info: Dl_info = undefined;
    if (dladdr(@ptrCast(&libraryDirectory), &info) == 0) return null;
    const file = std.mem.span(info.fname orelse return null);
    return std.fs.path.dirname(file);
}

const spawn_wait_ms = 20_000;

/// Starts the emulator for `resources` and connects to it.
fn launch(self: *Instance, resources: []const u8) !void {
    const gpa = self.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const emulator = if (std.c.getenv("C2K_FMU_EMULATOR")) |path| std.mem.span(path) else blk: {
        const directory = libraryDirectory() orelse return error.NoEmulator;
        break :blk try std.fs.path.join(arena, &.{ directory, "c2kemu" });
    };
    const args_path = try std.fs.path.join(arena, &.{ resources, "c2k_fmu.args" });
    const args_text = try Io.Dir.cwd().readFileAlloc(self.io, args_path, arena, .limited(64 * 1024));

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, emulator);
    var lines = std.mem.tokenizeScalar(u8, args_text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        try argv.append(arena, try std.mem.replaceOwned(u8, arena, trimmed, "{resources}", resources));
    }
    const socket_path = try std.fmt.allocPrint(arena, "/tmp/c2k-fmu-{d}-{d}.sock", .{
        std.os.linux.getpid(),
        instance_counter.fetchAdd(1, .monotonic),
    });
    try argv.appendSlice(arena, &.{ "--lockstep", try std.fmt.allocPrint(arena, "unix:{s}", .{socket_path}), "--lockstep_timeout", "0s" });

    // An archive extractor may drop the executable bit.
    if (std.mem.eql(u8, std.fs.path.basename(emulator), "c2kemu")) _ = std.c.chmod(try arena.dupeSentinel(u8, emulator, 0), 0o755);
    self.child = try std.process.spawn(self.io, .{ .argv = argv.items, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    errdefer shutdown(self);

    const endpoint: lockstep.transport.Endpoint = .{ .unix = socket_path };
    var waited_ms: u64 = 0;
    const stream = while (true) {
        if (lockstep.transport.connect(self.io, endpoint)) |stream| break stream else |err| {
            if (waited_ms >= spawn_wait_ms) {
                self.log(.@"error", "{s}: the emulator does not listen on {s} ({t})", .{ self.name, socket_path, err });
                return error.NoEmulator;
            }
            try self.io.sleep(.fromMilliseconds(10), .awake);
            waited_ms += 10;
        }
    };
    self.stream.init(self.io, stream);
    self.stream_open = true;
    self.client = try lockstep.client.Client.init(gpa, self.stream.link());
    self.client_open = true;
}

fn shutdown(self: *Instance) void {
    if (self.client_open) {
        self.client.bye();
        self.client.deinit();
        self.client_open = false;
    }
    if (self.stream_open) {
        self.stream.close();
        self.stream_open = false;
    }
    if (self.child) |*child| {
        _ = child.wait(self.io) catch {};
        self.child = null;
    }
}

fn instanceOf(handle: ?*anyopaque) *Instance {
    return @ptrCast(@alignCast(handle.?));
}

// -- Instantiation ---------------------------------------------------------

export fn fmi3GetVersion() callconv(.c) [*:0]const u8 {
    return "3.0";
}

export fn fmi3SetDebugLogging(handle: ?*anyopaque, logging_on: bool, count: usize, categories: ?[*]const [*:0]const u8) callconv(.c) Status {
    _ = .{ handle, logging_on, count, categories };
    return .ok;
}

export fn fmi3InstantiateModelExchange() callconv(.c) ?*anyopaque {
    return null;
}

export fn fmi3InstantiateScheduledExecution() callconv(.c) ?*anyopaque {
    return null;
}

export fn fmi3InstantiateCoSimulation(
    instance_name: [*:0]const u8,
    token: [*:0]const u8,
    resource_path: ?[*:0]const u8,
    visible: bool,
    logging_on: bool,
    event_mode_used: bool,
    early_return_allowed: bool,
    required_intermediate: ?[*]const u32,
    required_intermediate_count: usize,
    environment: ?*anyopaque,
    log_message: LogMessageCallback,
    intermediate_update: ?*const anyopaque,
) callconv(.c) ?*anyopaque {
    _ = .{ token, visible, logging_on, required_intermediate, required_intermediate_count, intermediate_update };
    const gpa = std.heap.smp_allocator;
    const self = gpa.create(Instance) catch return null;
    self.* = .{
        .gpa = gpa,
        .threaded = .init(gpa, .{}),
        .io = undefined,
        .environment = environment,
        .log_message = log_message,
        .event_mode = event_mode_used,
        .early_return = early_return_allowed,
        .name = gpa.dupe(u8, std.mem.span(instance_name)) catch return null,
    };
    self.io = self.threaded.io();
    const failed = fail: {
        const raw = resource_path orelse {
            self.log(.@"error", "{s}: no resource path", .{self.name});
            break :fail true;
        };
        var resources: []const u8 = std.mem.span(raw);
        if (std.mem.startsWith(u8, resources, "file://")) resources = resources["file://".len..];
        resources = std.mem.trimEnd(u8, resources, "/");
        launch(self, resources) catch |err| {
            self.log(.@"error", "{s}: starting the emulator failed ({t})", .{ self.name, err });
            break :fail true;
        };
        const client = &self.client;
        const kinds = gpa.alloc(lockstep.protocol.OutputKind, client.outputs.len) catch break :fail true;
        for (client.outputs, kinds) |binding, *kind| kind.* = binding.kind;
        self.output_kinds = kinds;
        const input_kinds = gpa.alloc(lockstep.protocol.InputKind, client.inputs.len) catch break :fail true;
        for (client.inputs, input_kinds) |binding, *kind| kind.* = binding.kind;
        self.input_kinds = input_kinds;
        self.engine = engine_mod.Engine.init(gpa, kinds, client.inputs.len, event_mode_used, early_return_allowed) catch break :fail true;
        self.engine_open = true;
        // The device sees a pin voltage at mid-scale until the master sets it.
        for (input_kinds, self.engine.input_values) |kind, *value| {
            if (kind == .analog) value.* = Layout.analog_idle_microvolts;
        }
        break :fail false;
    };
    if (failed) {
        destroy(self);
        return null;
    }
    return self;
}

fn destroy(self: *Instance) void {
    shutdown(self);
    const gpa = self.gpa;
    if (self.engine_open) self.engine.deinit();
    gpa.free(self.output_kinds);
    gpa.free(self.input_kinds);
    gpa.free(self.name);
    self.threaded.deinit();
    gpa.destroy(self);
}

export fn fmi3FreeInstance(handle: ?*anyopaque) callconv(.c) void {
    if (handle) |ptr| destroy(@ptrCast(@alignCast(ptr)));
}

// -- Modes -----------------------------------------------------------------

export fn fmi3EnterInitializationMode(
    handle: ?*anyopaque,
    tolerance_defined: bool,
    tolerance: f64,
    start_time: f64,
    stop_time_defined: bool,
    stop_time: f64,
) callconv(.c) Status {
    _ = .{ tolerance_defined, tolerance, stop_time_defined, stop_time };
    instanceOf(handle).start_ps = engine_mod.psFromSeconds(start_time);
    return .ok;
}

export fn fmi3ExitInitializationMode(handle: ?*anyopaque) callconv(.c) Status {
    const self = instanceOf(handle);
    self.engine.start(&self.client, self.start_ps) catch |err| return failure(self, err);
    return .ok;
}

export fn fmi3EnterEventMode(handle: ?*anyopaque) callconv(.c) Status {
    _ = handle;
    return .ok;
}

export fn fmi3EnterStepMode(handle: ?*anyopaque) callconv(.c) Status {
    _ = handle;
    return .ok;
}

export fn fmi3Terminate(handle: ?*anyopaque) callconv(.c) Status {
    shutdown(instanceOf(handle));
    return .ok;
}

export fn fmi3UpdateDiscreteStates(
    handle: ?*anyopaque,
    need_update: *bool,
    terminate_simulation: *bool,
    nominals_changed: *bool,
    values_changed: *bool,
    next_event_defined: *bool,
    next_event_time: *f64,
) callconv(.c) Status {
    const self = instanceOf(handle);
    need_update.* = false;
    terminate_simulation.* = self.engine.ended;
    nominals_changed.* = false;
    values_changed.* = false;
    next_event_defined.* = false;
    next_event_time.* = 0;
    return .ok;
}

fn failure(self: *Instance, err: anyerror) Status {
    if (self.client_open and err == error.Rejected) {
        self.log(.@"error", "{s}: {s}", .{ self.name, self.client.rejectionText() });
    } else {
        self.log(.@"error", "{s}: the emulator session failed ({t})", .{ self.name, err });
    }
    return .@"error";
}

// -- Variables -------------------------------------------------------------

/// What a value reference stands for.
const Variable = union(enum) {
    input: usize,
    output: usize,
    clock: usize,
};

fn variable(self: *const Instance, value_reference: u32) ?Variable {
    if (value_reference >= Layout.clock_base) {
        const index = value_reference - Layout.clock_base;
        return if (index < self.output_kinds.len and self.output_kinds[index] == .wire) .{ .clock = index } else null;
    }
    if (value_reference >= Layout.output_base) {
        const index = value_reference - Layout.output_base;
        return if (index < self.output_kinds.len) .{ .output = index } else null;
    }
    return if (value_reference < self.input_kinds.len) .{ .input = value_reference } else null;
}

export fn fmi3GetFloat64(handle: ?*anyopaque, references: [*]const u32, count: usize, values: [*]f64, value_count: usize) callconv(.c) Status {
    _ = value_count;
    const self = instanceOf(handle);
    for (references[0..count], values[0..count]) |reference, *value| {
        const found = variable(self, reference) orelse return .@"error";
        switch (found) {
            .input => |index| {
                if (self.input_kinds[index] != .analog) return .@"error";
                value.* = @as(f64, @floatFromInt(self.engine.input_values[index])) * Layout.volts_per_unit;
            },
            .output => |index| {
                if (self.output_kinds[index] != .real) return .@"error";
                const microvolts: i64 = @bitCast(self.engine.values[index]);
                value.* = @as(f64, @floatFromInt(microvolts)) * Layout.volts_per_unit;
            },
            .clock => return .@"error",
        }
    }
    return .ok;
}

export fn fmi3SetFloat64(handle: ?*anyopaque, references: [*]const u32, count: usize, values: [*]const f64, value_count: usize) callconv(.c) Status {
    _ = value_count;
    const self = instanceOf(handle);
    for (references[0..count], values[0..count]) |reference, value| {
        const found = variable(self, reference) orelse return .@"error";
        switch (found) {
            .input => |index| {
                if (self.input_kinds[index] != .analog) return .@"error";
                self.engine.setInput(index, @intFromFloat(@round(value / Layout.volts_per_unit)));
            },
            else => return .@"error",
        }
    }
    return .ok;
}

export fn fmi3GetBoolean(handle: ?*anyopaque, references: [*]const u32, count: usize, values: [*]bool, value_count: usize) callconv(.c) Status {
    _ = value_count;
    const self = instanceOf(handle);
    for (references[0..count], values[0..count]) |reference, *value| {
        const found = variable(self, reference) orelse return .@"error";
        switch (found) {
            .input => |index| {
                if (self.input_kinds[index] != .gpio) return .@"error";
                value.* = self.engine.input_values[index] != 0;
            },
            .output => |index| {
                if (self.output_kinds[index] != .wire) return .@"error";
                value.* = self.engine.values[index] != 0;
            },
            .clock => return .@"error",
        }
    }
    return .ok;
}

export fn fmi3SetBoolean(handle: ?*anyopaque, references: [*]const u32, count: usize, values: [*]const bool, value_count: usize) callconv(.c) Status {
    _ = value_count;
    const self = instanceOf(handle);
    for (references[0..count], values[0..count]) |reference, value| {
        const found = variable(self, reference) orelse return .@"error";
        switch (found) {
            .input => |index| {
                if (self.input_kinds[index] != .gpio) return .@"error";
                self.engine.setInput(index, @intFromBool(value));
            },
            else => return .@"error",
        }
    }
    return .ok;
}

// -- Clocks ----------------------------------------------------------------

export fn fmi3GetClock(handle: ?*anyopaque, references: [*]const u32, count: usize, values: [*]bool) callconv(.c) Status {
    const self = instanceOf(handle);
    for (references[0..count], values[0..count]) |reference, *value| {
        const found = variable(self, reference) orelse return .@"error";
        switch (found) {
            .clock => |index| value.* = self.engine.ticks[index],
            else => return .@"error",
        }
    }
    return .ok;
}

/// Input clocks do not exist: the master has nothing to activate.
export fn fmi3SetClock(handle: ?*anyopaque, references: [*]const u32, count: usize, values: [*]const bool) callconv(.c) Status {
    _ = .{ handle, references, values };
    return if (count == 0) .ok else .@"error";
}

export fn fmi3GetIntervalDecimal(handle: ?*anyopaque, references: [*]const u32, count: usize, intervals: [*]f64, qualifiers: [*]IntervalQualifier) callconv(.c) Status {
    const self = instanceOf(handle);
    for (references[0..count], intervals[0..count], qualifiers[0..count]) |reference, *interval, *qualifier| {
        const found = variable(self, reference) orelse return .@"error";
        switch (found) {
            .clock => |index| {
                interval.* = engine_mod.secondsFromPs(self.engine.intervalPs(index));
                qualifier.* = .changed;
            },
            else => return .@"error",
        }
    }
    return .ok;
}

export fn fmi3GetIntervalFraction(handle: ?*anyopaque, references: [*]const u32, count: usize, counters: [*]u64, resolutions: [*]u64, qualifiers: [*]IntervalQualifier) callconv(.c) Status {
    const self = instanceOf(handle);
    for (references[0..count], counters[0..count], resolutions[0..count], qualifiers[0..count]) |reference, *counter, *resolution, *qualifier| {
        const found = variable(self, reference) orelse return .@"error";
        switch (found) {
            .clock => |index| {
                counter.* = self.engine.intervalPs(index);
                resolution.* = 1_000_000_000_000;
                qualifier.* = .changed;
            },
            else => return .@"error",
        }
    }
    return .ok;
}

// -- Stepping --------------------------------------------------------------

export fn fmi3DoStep(
    handle: ?*anyopaque,
    current_point: f64,
    step_size: f64,
    no_set_state_prior: bool,
    event_handling_needed: *bool,
    terminate_simulation: *bool,
    early_return: *bool,
    last_successful_time: *f64,
) callconv(.c) Status {
    _ = no_set_state_prior;
    const self = instanceOf(handle);
    const start_ps = engine_mod.psFromSeconds(current_point);
    const end_ps = engine_mod.psFromSeconds(current_point + step_size);
    const result = self.engine.step(&self.client, start_ps, end_ps) catch |err| return failure(self, err);
    event_handling_needed.* = result.event_handling_needed;
    terminate_simulation.* = result.terminate;
    early_return.* = result.early_return;
    // The end of a full step is reported as the master computed it.
    last_successful_time.* = if (result.early_return) engine_mod.secondsFromPs(result.last_successful_ps) else current_point + step_size;
    return .ok;
}

// -- What is not supported -------------------------------------------------

fn unsupported() callconv(.c) Status {
    return .@"error";
}

comptime {
    const names = [_][]const u8{
        "fmi3Reset",
        "fmi3GetFloat32",
        "fmi3GetInt8",
        "fmi3GetUInt8",
        "fmi3GetInt16",
        "fmi3GetUInt16",
        "fmi3GetInt32",
        "fmi3GetUInt32",
        "fmi3GetInt64",
        "fmi3GetUInt64",
        "fmi3GetString",
        "fmi3GetBinary",
        "fmi3SetFloat32",
        "fmi3SetInt8",
        "fmi3SetUInt8",
        "fmi3SetInt16",
        "fmi3SetUInt16",
        "fmi3SetInt32",
        "fmi3SetUInt32",
        "fmi3SetInt64",
        "fmi3SetUInt64",
        "fmi3SetString",
        "fmi3SetBinary",
        "fmi3GetNumberOfVariableDependencies",
        "fmi3GetVariableDependencies",
        "fmi3GetFMUState",
        "fmi3SetFMUState",
        "fmi3FreeFMUState",
        "fmi3SerializedFMUStateSize",
        "fmi3SerializeFMUState",
        "fmi3DeserializeFMUState",
        "fmi3GetDirectionalDerivative",
        "fmi3GetAdjointDerivative",
        "fmi3EnterConfigurationMode",
        "fmi3ExitConfigurationMode",
        "fmi3GetShiftDecimal",
        "fmi3GetShiftFraction",
        "fmi3SetIntervalDecimal",
        "fmi3SetIntervalFraction",
        "fmi3SetShiftDecimal",
        "fmi3SetShiftFraction",
        "fmi3EvaluateDiscreteStates",
        "fmi3EnterContinuousTimeMode",
        "fmi3CompletedIntegratorStep",
        "fmi3SetTime",
        "fmi3SetContinuousStates",
        "fmi3GetContinuousStateDerivatives",
        "fmi3GetEventIndicators",
        "fmi3GetContinuousStates",
        "fmi3GetNominalsOfContinuousStates",
        "fmi3GetNumberOfEventIndicators",
        "fmi3GetNumberOfContinuousStates",
        "fmi3GetOutputDerivatives",
        "fmi3ActivateModelPartition",
    };
    for (names) |name| @export(&unsupported, .{ .name = name });
}

test {
    _ = engine_mod;
}
