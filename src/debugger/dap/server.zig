//! Debug Adapter Protocol session: lets an editor (nvim-dap, VS Code) start
//! an emulator run, hold it at entry while it sets its breakpoints, and end
//! it, and receive the run's text output and its stops.
//!
//! Two threads share a `Server`:
//! * the DAP thread (`serve`) reads requests and answers them;
//! * the emulation thread builds the run when the client asks for it
//!   (`waitStart`, `started` / `startFailed`), runs it with a debugger
//!   `Control` (held at entry until `configurationDone`), and reports its end
//!   (`ended`).
//!
//! Session: `initialize`, then `launch` (the run is built from the request's
//! arguments) or `attach` (built from the command line), depending on the
//! server's `Mode`; then `configurationDone`, which starts the CPU. The run
//! ends on its own (`exited` and `terminated` events) or on `terminate` /
//! `disconnect`.
//!
//! A `launch` server, or one on stdio, has one client, whose leaving ends the
//! run. An `attach` server on a TCP port is `detachable`: clients connect one
//! after another (`serveConnection`); `disconnect` without
//! `terminateDebuggee` detaches (the client's breakpoints, watches and
//! subscriptions are cleared, a stopped CPU resumes) and the run goes on; a
//! connection that just closes ends the run. With `run_first`
//! (`--observable`), the run does not wait for a client at all, `attach`
//! joins it wherever it is, and a closed connection detaches too.
//!
//! Debugging: one thread (CPU1), pause, continue; steps by source line
//! (`stepping.zig`) or, with the `instruction` granularity, by instruction;
//! source, function and instruction breakpoints (conditions, hit counts, log
//! points), data breakpoints, exception breakpoints (illegal instruction, NMI,
//! watchdog reset); locals, globals and registers as variables, C
//! expressions (`evaluate`), memory, disassembly, the call stack with source
//! positions and source paths mapped between the build and the editor
//! (`views.zig`, `variables.zig`, `sources.zig`). Memory and instruction references
//! are word addresses or symbol names (`program.zig`).
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const json = std.json;
const protocol = @import("protocol.zig");
const views = @import("views.zig");
const dap_variables = @import("variables.zig");
const sources = @import("sources.zig");
const control_mod = @import("../control.zig");
const points = @import("../points.zig");
const program_mod = @import("../program.zig");
const register_map = @import("../register_map.zig");
const device_mod = @import("../../device/root.zig");
const stepping = @import("../stepping.zig");
const expression = @import("../expression.zig");

const affinity = @import("../../affinity.zig");
const watch_stream = @import("../../data_backends/watch.zig");
const live_watch = @import("../../live_watch.zig");
const ui_inputs = @import("../../ui_inputs.zig");
const ui_can = @import("../../ui_can.zig");
const ui_file = @import("../../ui_file.zig");
const system_graph = @import("../../board/system_graph.zig");
const can_kcd = @import("../../can_db/kcd.zig");
const live_resolve = @import("../live_resolve.zig");

const Control = control_mod.Control;
const Program = program_mod.Program;
const Request = protocol.Request;
const transport = @import("transport.zig");

/// Request expected to start the run.
pub const Mode = enum {
    /// The client names the program and options (no program on the command
    /// line).
    launch,
    /// The run is configured on the command line; the client attaches to it.
    attach,
};

/// `launch` or `attach` request handed to the emulation thread.
pub const Start = struct {
    request: Request,
};

/// The only thread of the target (CPU1).
pub const thread_id = 1;

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: Io,
    reader: *Io.Reader,
    /// Null between clients of a `detachable` server: messages are dropped.
    writer: ?*Io.Writer,
    mode: Mode,
    /// Clients may leave without ending the run, and others attach later.
    detachable: bool = false,
    /// The run starts without a client (and without a hold at entry).
    run_first: bool = false,

    /// Guards `writer` and `next_seq`.
    write_mutex: Io.Mutex = .init,
    next_seq: u32 = 1,
    /// A write to the client failed: the session is over.
    broken: std.atomic.Value(bool) = .init(false),

    /// Guards the fields below.
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    phase: Phase = .new,
    /// The connected client sent `initialize`.
    client_initialized: bool = false,
    /// The connected client got the run (`launch` / `attach` answered).
    client_attached: bool = false,
    /// CPUs of the DAP thread (`placeThreads`), taken at its next request.
    io_cpus: ?affinity.CpuSet = null,
    /// The client asked to detach (`disconnect` without `terminateDebuggee`).
    /// DAP thread.
    detach_requested: bool = false,
    /// Pending `launch` / `attach`, while `phase` is `.starting`.
    start: ?Start = null,
    /// Why the last start failed (allocated with `gpa`).
    start_error: ?[]u8 = null,
    control: ?*Control = null,
    /// Debug information of the run, with `control`.
    program: ?*const Program = null,
    /// Peripheral instances of the device (`c2k/peripherals`), set by `attachDevice`.
    peripheral_set: ?*const device_mod.PeripheralSet = null,
    /// Sample stream of the run (`c2k/watch/*`), set by `attachWatch`.
    hub: ?*watch_stream.Hub = null,
    /// Variable watches of the run, with `hub`.
    sampler: ?*live_watch.Sampler = null,
    /// Pins the UI drives (`c2k/inputs/*`), set by `attachInputs`.
    pin_inputs: ?*ui_inputs.Inputs = null,
    /// CAN traffic and commands of the UI (`c2k/can/*`), set by `attachCan`.
    can_ui: ?*ui_can.Ui = null,
    can_wiring: ui_can.Wiring = .{},
    /// What the UI file says the UI opens on (`c2k/ui/config`), set by `attachUiConfig`.
    ui_start: ?*const ui_file.Loaded = null,
    /// What the board and UI files declare around the device (`c2k/system/graph`), set by `attachSystemGraph`.
    system: ?*const system_graph.Graph = null,
    /// DAP-thread handlers holding `control` (`acquire`): `ended` waits for
    /// them before the run goes away.
    users: u32 = 0,
    stop_on_entry: bool = false,
    /// The client ends the run: the stop it takes for that is not reported.
    terminating: bool = false,
    /// Source, function and instruction breakpoints of the client.
    breakpoints: std.ArrayList(Breakpoint) = .empty,
    /// Addresses of `breakpoints` set in `Control`.
    installed: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    /// Data breakpoints, in `Control.watches` order.
    data_breakpoints: std.ArrayList(DataBreakpoint) = .empty,
    next_breakpoint_id: u32 = 1,
    /// Breakpoints the last user breakpoint hit stopped for (set by
    /// `breakpointStops`, read by `onStop`).
    hit_addr: ?u32 = null,
    hit_ids: [max_hit_ids]u32 = undefined,
    hit_kind: Breakpoint.Kind = .source,
    hit_len: usize = 0,
    /// Source path mapping of the `launch` / `attach` request.
    paths: sources.PathMap = .{},
    /// Holds `paths`.
    session_arena: std.heap.ArenaAllocator,
    /// Line step under way (the CPU runs it, see `runCommand`).
    line_step: stepping.LineStep = undefined,
    /// Variables references of the current stop (DAP thread).
    handles: dap_variables.Handles,

    pub const Phase = enum {
        /// Before `initialize`.
        new,
        initialized,
        /// `launch` / `attach` handed to the emulation thread.
        starting,
        /// The run exists, held at entry until `configurationDone`.
        started,
        configured,
        /// The run is over (`exited` and `terminated` sent).
        ended,
        /// No more requests (client disconnected or gone).
        closed,
    };

    pub fn init(gpa: std.mem.Allocator, io: Io, reader: *Io.Reader, writer: *Io.Writer, mode: Mode) Server {
        return .{ .gpa = gpa, .io = io, .reader = reader, .writer = writer, .mode = mode, .session_arena = .init(gpa), .handles = .init(gpa) };
    }

    /// `attach` server whose clients connect one after another
    /// (`serveConnection`); with `run_first`, the run starts without one.
    pub fn initDetachable(gpa: std.mem.Allocator, io: Io, run_first: bool) Server {
        return .{
            .gpa = gpa,
            .io = io,
            // Set by `serveConnection`.
            .reader = undefined,
            .writer = null,
            .mode = .attach,
            .detachable = true,
            .run_first = run_first,
            .session_arena = .init(gpa),
            .handles = .init(gpa),
        };
    }

    pub fn deinit(self: *Server) void {
        if (self.start_error) |message| self.gpa.free(message);
        for (self.breakpoints.items) |*point| point.deinit(self.gpa);
        self.breakpoints.deinit(self.gpa);
        self.installed.deinit(self.gpa);
        self.data_breakpoints.deinit(self.gpa);
        self.session_arena.deinit();
        self.handles.deinit();
    }

    const max_hit_ids = 8;

    /// Source, function or instruction breakpoint. Strings and addresses are
    /// owned (`gpa`).
    const Breakpoint = struct {
        id: u32 = 0,
        kind: Kind,
        /// Where it stops: every start of a source line.
        addresses: []const u32,
        /// `.source`: index in `Program.sources`.
        source: u32 = 0,
        condition: ?[]const u8 = null,
        hit_condition: ?HitCondition = null,
        log_message: ?[]const u8 = null,
        /// Hits with the condition true.
        hits: u32 = 0,

        const Kind = enum { source, function, instruction };

        fn deinit(self: *Breakpoint, gpa: std.mem.Allocator) void {
            gpa.free(self.addresses);
            if (self.condition) |text| gpa.free(text);
            if (self.log_message) |text| gpa.free(text);
        }

        fn reason(kind: Kind) []const u8 {
            return switch (kind) {
                .source => "breakpoint",
                .function => "function breakpoint",
                .instruction => "instruction breakpoint",
            };
        }
    };

    /// When a hit stops, by the number of hits so far: `N` or `>= N` (from
    /// the Nth hit on), `> N`, `== N`, `< N`, `<= N`, `% N` (every Nth).
    const HitCondition = struct {
        op: enum { ge, gt, eq, lt, le, every },
        count: u32,

        fn parse(text: []const u8) ?HitCondition {
            const trimmed = std.mem.trim(u8, text, " ");
            const prefixes = [_]struct { []const u8, @FieldType(HitCondition, "op") }{
                .{ ">=", .ge }, .{ "<=", .le }, .{ "==", .eq }, .{ ">", .gt }, .{ "<", .lt }, .{ "=", .eq }, .{ "%", .every },
            };
            var op: @FieldType(HitCondition, "op") = .ge;
            var rest = trimmed;
            for (prefixes) |prefix| {
                if (std.mem.startsWith(u8, trimmed, prefix[0])) {
                    op = prefix[1];
                    rest = std.mem.trim(u8, trimmed[prefix[0].len..], " ");
                    break;
                }
            }
            const count = std.fmt.parseInt(u32, rest, 10) catch return null;
            if (op == .every and count == 0) return null;
            return .{ .op = op, .count = count };
        }

        fn matches(self: HitCondition, hits: u32) bool {
            return switch (self.op) {
                .ge => hits >= self.count,
                .gt => hits > self.count,
                .eq => hits == self.count,
                .lt => hits < self.count,
                .le => hits <= self.count,
                .every => hits % self.count == 0,
            };
        }
    };

    const DataBreakpoint = struct { watch: points.Watch, id: u32 };

    // DAP thread.

    /// Serves the client of `reader` and `writer` until it leaves (see
    /// `serve`), for `detachable` servers, whose clients come one after
    /// another.
    pub fn serveConnection(self: *Server, reader: *Io.Reader, writer: *Io.Writer) void {
        self.write_mutex.lockUncancelable(self.io);
        self.reader = reader;
        self.writer = writer;
        self.next_seq = 1;
        self.broken.store(false, .release);
        self.write_mutex.unlock(self.io);
        self.serve();
        self.write_mutex.lockUncancelable(self.io);
        self.writer = null;
        self.write_mutex.unlock(self.io);
    }

    /// Answers requests until the client disconnects or its stream ends. A
    /// run still going on is ended first, unless the client detaches from a
    /// `detachable` server.
    pub fn serve(self: *Server) void {
        defer self.leave();
        var pinned = false;
        while (!self.broken.load(.acquire)) {
            if (!pinned) if (self.ioCpus()) |cpus| {
                affinity.pinCurrentThread(&cpus) catch {};
                pinned = true;
            };
            const body = protocol.readMessage(self.reader, self.gpa) catch |err| switch (err) {
                // Not a DAP stream: nothing sensible to answer.
                else => return,
            };
            defer self.gpa.free(body);
            const parsed = json.parseFromSlice(json.Value, self.gpa, body, .{}) catch continue;
            defer parsed.deinit();
            const request = Request.of(parsed.value) orelse continue;
            if (!self.handle(request)) return;
        }
    }

    /// The client is gone: the run ends, or the client detaches from a
    /// `detachable` server when it asked to, or from a `run_first` one
    /// whatever the way it left (a closed connection: a UI killed). An editor
    /// or UI that started the run and vanished ends it.
    fn leave(self: *Server) void {
        const detach_requested = self.detach_requested;
        self.detach_requested = false;
        if (self.detachable and (detach_requested or self.run_first)) return self.detach();
        self.endRun();
        // Another client may still start the run, or attach to it.
        if (self.detachable) return self.detach();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.phase = .closed;
        self.changed.broadcast(self.io);
    }

    /// Emulation thread, `detachable` servers: no more clients (the run is
    /// over). `waitStart` returns null from now on.
    pub fn closeClients(self: *Server) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.phase = .closed;
        self.changed.broadcast(self.io);
    }

    /// False once the session is over (`disconnect`).
    fn handle(self: *Server, request: Request) bool {
        const command = std.meta.stringToEnum(Command, request.command) orelse {
            self.fail(request, "unsupported request");
            return true;
        };
        if (command != .initialize and command != .disconnect and !self.clientInitialized()) {
            self.fail(request, "initialize first");
            return true;
        }
        switch (command) {
            .initialize => self.initialize(request),
            .launch => self.startRun(request, .launch),
            .attach => self.startRun(request, .attach),
            .configurationDone => self.configurationDone(request),
            .terminate => {
                self.endRun();
                self.respond(request, null);
            },
            .disconnect => {
                // Per DAP, a launched run ends, an attached one goes on.
                var buffer: [256]u8 = undefined;
                var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
                const Arguments = struct { terminateDebuggee: ?bool = null };
                const arguments = request.parseArguments(Arguments, fixed.allocator()) catch Arguments{};
                const terminate = arguments.terminateDebuggee orelse (self.mode == .launch);
                if (terminate or !self.detachable) self.endRun();
                self.detach_requested = !terminate;
                // Detached in `leave`, once this answer is out.
                self.respond(request, null);
                return false;
            },
            .threads => self.respond(request, .{ .threads = &[_]struct { id: u32, name: []const u8 }{.{ .id = thread_id, .name = "CPU1" }} }),
            .pause => self.pause(request),
            .@"continue" => self.runCommand(request, .resume_run),
            .stepInstruction => self.runCommand(request, .step_instruction),
            .stepIn => self.runCommand(request, if (byInstruction(request)) .step_instruction else .step_in_line),
            .next => self.runCommand(request, if (byInstruction(request)) .next_instruction else .next_line),
            .stepOut => self.runCommand(request, .step_out),
            .setBreakpoints => self.setBreakpoints(request),
            .setFunctionBreakpoints => self.setFunctionBreakpoints(request),
            .setExceptionBreakpoints => self.setExceptionBreakpoints(request),
            .setInstructionBreakpoints => self.setInstructionBreakpoints(request),
            .source => self.source(request),
            .loadedSources => self.loadedSources(request),
            .dataBreakpointInfo => self.dataBreakpointInfo(request),
            .setDataBreakpoints => self.setDataBreakpoints(request),
            .readMemory => self.readMemory(request),
            .writeMemory => self.writeMemory(request),
            .disassemble => self.disassemble(request),
            .breakpointLocations => self.breakpointLocations(request),
            .@"c2k/locate" => self.locateSymbol(request),
            .@"c2k/info" => self.imageInfo(request),
            .@"c2k/controlFlowHistory" => self.controlFlowHistory(request),
            .@"c2k/peripherals" => self.peripheralList(request),
            .@"c2k/peripheralRegisters" => self.peripheralRegisters(request),
            .@"c2k/watch/open" => self.watchOpen(request),
            .@"c2k/watch/sources" => self.watchSources(request),
            .@"c2k/watch/subscribe" => self.watchSubscribe(request, true),
            .@"c2k/watch/unsubscribe" => self.watchSubscribe(request, false),
            .@"c2k/watch/speed" => self.watchSpeed(request),
            .@"c2k/watch/figures" => self.watchFigures(request),
            .@"c2k/inputs/list" => self.inputsList(request),
            .@"c2k/inputs/set" => self.inputsSet(request),
            .@"c2k/ui/config" => self.uiConfig(request),
            .@"c2k/system/graph" => self.systemGraph(request),
            .@"c2k/can/list" => self.canList(request),
            .@"c2k/can/frames" => self.canFrames(request),
            .@"c2k/can/send" => self.canSend(request),
            .@"c2k/watch/variable" => self.watchVariable(request),
            .@"c2k/watch/removeVariable" => self.watchRemoveVariable(request),
            .stackTrace => self.stackTrace(request),
            .scopes => self.scopes(request),
            .variables => self.variables(request),
            .setVariable => self.setVariable(request),
            .evaluate => self.evaluate(request),
            .setExpression => self.setExpression(request),
        }
        return true;
    }

    const Command = enum {
        initialize,
        launch,
        attach,
        configurationDone,
        terminate,
        disconnect,
        threads,
        pause,
        @"continue",
        next,
        stepIn,
        stepOut,
        stepInstruction,
        setBreakpoints,
        setFunctionBreakpoints,
        setExceptionBreakpoints,
        setInstructionBreakpoints,
        source,
        loadedSources,
        dataBreakpointInfo,
        setDataBreakpoints,
        readMemory,
        writeMemory,
        disassemble,
        breakpointLocations,
        @"c2k/locate",
        @"c2k/info",
        @"c2k/peripherals",
        @"c2k/peripheralRegisters",
        /// Custom request: the control-flow history (`--history`).
        @"c2k/controlFlowHistory",
        /// Custom requests: the live sample stream (`data_backends/watch.zig`).
        @"c2k/watch/open",
        @"c2k/watch/sources",
        @"c2k/watch/subscribe",
        @"c2k/watch/unsubscribe",
        @"c2k/watch/speed",
        @"c2k/watch/figures",
        /// Custom requests: pins driven by the UI (UI file).
        @"c2k/inputs/list",
        @"c2k/inputs/set",
        /// Custom requests: CAN traffic and commands of the UI (UI file).
        /// Custom request: what the UI opens on (UI file).
        @"c2k/ui/config",
        /// Custom request: the declared surroundings of the device.
        @"c2k/system/graph",
        @"c2k/can/list",
        @"c2k/can/frames",
        @"c2k/can/send",
        @"c2k/watch/variable",
        @"c2k/watch/removeVariable",
        stackTrace,
        scopes,
        variables,
        setVariable,
        evaluate,
        setExpression,
    };

    fn phaseNow(self: *Server) Phase {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.phase;
    }

    fn ioCpus(self: *Server) ?affinity.CpuSet {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.io_cpus;
    }

    fn clientInitialized(self: *Server) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.client_initialized;
    }

    fn initialize(self: *Server, request: Request) void {
        const first = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.client_initialized) break :blk false;
            self.client_initialized = true;
            if (self.phase == .new) self.phase = .initialized;
            break :blk true;
        };
        if (!first) return self.fail(request, "already initialized");
        self.respond(request, .{
            .supportsConfigurationDoneRequest = true,
            .supportsTerminateRequest = true,
            .supportsConditionalBreakpoints = true,
            .supportsHitConditionalBreakpoints = true,
            .supportsLogPoints = true,
            .supportsFunctionBreakpoints = true,
            .exceptionBreakpointFilters = &exception_filters,
            .supportsLoadedSourcesRequest = true,
            .supportsInstructionBreakpoints = true,
            .supportsDataBreakpoints = true,
            .supportsDataBreakpointBytes = true,
            .supportsReadMemoryRequest = true,
            .supportsWriteMemoryRequest = true,
            .supportsDisassembleRequest = true,
            .supportsBreakpointLocationsRequest = true,
            .supportsSetVariable = true,
            .supportsSetExpression = true,
            .supportsEvaluateForHovers = true,
            .supportsSteppingGranularity = true,
        });
    }

    const ExceptionFilter = struct {
        filter: []const u8,
        label: []const u8,
        description: []const u8,
        default: bool = false,
        exception: points.Exception,
    };

    const exception_filters = [_]ExceptionFilter{
        .{ .filter = "illegal_instruction", .label = "Illegal instruction", .description = "Stop in the illegal-instruction trap handler", .default = true, .exception = .illegal_instruction },
        .{ .filter = "nmi", .label = "NMI", .description = "Stop in the NMI handler", .exception = .nmi },
        .{ .filter = "watchdog_reset", .label = "Watchdog reset", .description = "Stop before a watchdog or NMI watchdog reset (the reset happens on resume)", .exception = .watchdog_reset },
    };

    fn startRun(self: *Server, request: Request, kind: Mode) void {
        if (kind != self.mode) return self.fail(request, switch (self.mode) {
            .launch => "no program on the emulator's command line: use a launch request",
            .attach => "the emulator runs the program of its command line: use an attach request",
        });
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const Arguments = struct { stop_on_entry: bool = false };
        const arguments = request.parseArguments(Arguments, arena.allocator()) catch
            return self.fail(request, "invalid arguments");
        const paths = self.parseSourceMap(request) catch return self.fail(request, "invalid sourceMap: expected an object of path prefixes, as built to local");
        const Outcome = enum { started, joined, refused };
        const outcome: Outcome = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.client_attached) break :blk .refused;
            // The run is being built from the command line.
            if (self.run_first) while (self.phase == .new or self.phase == .initialized) self.changed.waitUncancelable(self.io, &self.mutex);
            switch (self.phase) {
                .started, .configured => if (self.detachable) {
                    // A run left by an earlier client, or started without one.
                    self.client_attached = true;
                    self.paths = paths;
                    // Applies to a run still held at entry only.
                    self.stop_on_entry = arguments.stop_on_entry;
                    break :blk .joined;
                },
                else => {},
            }
            if (self.phase != .initialized) break :blk .refused;
            self.phase = .starting;
            self.start = .{ .request = request };
            self.stop_on_entry = arguments.stop_on_entry;
            self.paths = paths;
            self.changed.broadcast(self.io);
            while (self.phase == .starting) self.changed.waitUncancelable(self.io, &self.mutex);
            break :blk .started;
        };
        switch (outcome) {
            .refused => return self.fail(request, if (self.phaseNow() == .ended) "the run is over" else "the run is already started"),
            .joined => {
                if (self.acquire(request)) |target| {
                    defer self.release();
                    target.control.setAttended(true);
                } else return;
                self.respond(request, null);
                self.sendEvent("initialized", null);
                return;
            },
            .started => {},
        }
        switch (self.phaseNow()) {
            .started => {
                self.mutex.lockUncancelable(self.io);
                self.client_attached = true;
                self.mutex.unlock(self.io);
                self.respond(request, null);
                // Breakpoints can be set from now on.
                self.sendEvent("initialized", null);
            },
            else => {
                self.mutex.lockUncancelable(self.io);
                const message = self.start_error;
                self.mutex.unlock(self.io);
                self.fail(request, message orelse "the run could not start");
            },
        }
    }

    /// `sourceMap` argument: `{"<build prefix>": "<local prefix>", ...}`.
    fn parseSourceMap(self: *Server, request: Request) error{ Invalid, OutOfMemory }!sources.PathMap {
        const arguments = request.arguments orelse return .{};
        if (arguments != .object) return .{};
        const value = arguments.object.get("sourceMap") orelse return .{};
        if (value != .object) return error.Invalid;
        const arena = self.session_arena.allocator();
        const pairs = try arena.alloc(sources.PathMap.Pair, value.object.count());
        var it = value.object.iterator();
        var k: usize = 0;
        while (it.next()) |entry| : (k += 1) {
            if (entry.value_ptr.* != .string) return error.Invalid;
            pairs[k] = .{ .build = try arena.dupe(u8, entry.key_ptr.*), .local = try arena.dupe(u8, entry.value_ptr.string) };
        }
        return .{ .pairs = pairs };
    }

    fn configurationDone(self: *Server, request: Request) void {
        const joined = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :blk self.phase == .configured and self.client_attached and self.detachable;
        };
        // Joined a run that is going on: nothing is held.
        if (joined) return self.respond(request, null);
        const control, const stop_on_entry = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.phase != .started) break :blk .{ null, false };
            self.phase = .configured;
            self.users += 1;
            break :blk .{ self.control, self.stop_on_entry };
        };
        const target = control orelse return self.fail(request, "no run held at entry");
        defer self.release();
        self.respond(request, null);
        // Held at entry (`Stop.entry`) or already over.
        if (target.waitStopped() != .stopped) return;
        if (stop_on_entry) {
            self.sendEvent("stopped", StoppedBody{ .reason = "entry" });
        } else {
            self.handles.clear();
            _ = target.send(.resume_run);
        }
    }

    /// Ends the run, if any, and waits until it is over.
    fn endRun(self: *Server) void {
        const target = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            switch (self.phase) {
                .started, .configured => {},
                else => return,
            }
            self.terminating = true;
            self.users += 1;
            break :blk self.control.?;
        };
        target.requestHalt();
        while (target.waitStopped() == .stopped) {
            if (target.send(.terminate)) break;
        }
        self.release();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.phase == .started or self.phase == .configured) self.changed.waitUncancelable(self.io, &self.mutex);
    }

    /// The client leaves a `detachable` server: what it set in the run goes
    /// (breakpoints, data breakpoints, exception filters, variable watches,
    /// stream subscription and speed, a pending pause), a CPU it stopped
    /// resumes, and the run goes on for the next client. A run held at entry
    /// stays held.
    fn detach(self: *Server) void {
        const target: ?Target = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.client_initialized = false;
            self.client_attached = false;
            self.stop_on_entry = false;
            self.terminating = false;
            self.paths = .{};
            switch (self.phase) {
                .started, .configured => {},
                else => break :blk null,
            }
            self.users += 1;
            break :blk .{ .control = self.control.?, .program = self.program.? };
        };
        self.handles.clear();
        const current = target orelse return;
        defer self.release();
        const Job = struct {
            server: *Server,

            fn run(job: *@This(), control: *Control) void {
                const server = job.server;
                server.mutex.lockUncancelable(server.io);
                defer server.mutex.unlock(server.io);
                for (server.breakpoints.items) |*point| point.deinit(server.gpa);
                server.breakpoints.clearRetainingCapacity();
                _ = server.installBreakpoints(control);
                server.data_breakpoints.clearRetainingCapacity();
                control.clearWatches();
                control.setExceptions(.empty);
                if (server.sampler) |sampler| for (0..live_watch.slot_count) |slot| {
                    const watch = sampler.remove(slot) orelse continue;
                    if (watch.mode == .trigger) control.clearSampleBreakpoint(watch.trigger_pc);
                };
                _ = control.halt_requested.swap(false, .acq_rel);
            }
        };
        var job: Job = .{ .server = self };
        current.inspect(&job);
        const hub = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :blk self.hub;
        };
        if (hub) |stream| stream.dropClient();
        current.control.setAttended(false);
    }

    // Target access (DAP thread).

    /// The run of the session, while it exists.
    const Target = struct {
        control: *Control,
        program: *const Program,

        /// Runs `Job.run(job, control)` with exclusive access to the CPU and
        /// memory (see `Control.exclusive`).
        fn inspect(target: Target, job: anytype) void {
            target.control.exclusive(job, @TypeOf(job.*).run);
        }
    };

    /// The run, held until `release` (the run is not torn down meanwhile).
    /// Null, with `request` failed, when there is none.
    fn acquire(self: *Server, request: Request) ?Target {
        const target: ?Target = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            switch (self.phase) {
                .started, .configured => {},
                else => break :blk null,
            }
            self.users += 1;
            break :blk .{ .control = self.control.?, .program = self.program.? };
        };
        return target orelse {
            self.fail(request, "no program running");
            return null;
        };
    }

    fn release(self: *Server) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.users -= 1;
        self.changed.broadcast(self.io);
    }

    /// Typed arguments of `request`; null, with `request` failed, when they
    /// do not parse.
    fn argumentsOf(self: *Server, request: Request, comptime T: type, arena: std.mem.Allocator) ?T {
        return request.parseArguments(T, arena) catch {
            self.fail(request, "invalid arguments");
            return null;
        };
    }

    /// Address of a memory or instruction reference; null, with `request`
    /// failed, when it names nothing.
    fn resolve(self: *Server, request: Request, target: Target, text: []const u8) ?program_mod.Reference {
        return target.program.resolve(text) orelse {
            self.fail(request, "unknown address or symbol");
            return null;
        };
    }

    // Run control (DAP thread).

    fn pause(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        // Already stopped: nothing to do.
        target.control.requestHalt();
        self.respond(request, null);
    }

    const RunCommand = enum { resume_run, step_instruction, next_instruction, next_line, step_in_line, step_out };

    /// `next` / `stepIn` asked with the `instruction` granularity.
    fn byInstruction(request: Request) bool {
        var buffer: [256]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        const arguments = request.parseArguments(struct { granularity: ?[]const u8 = null }, fixed.allocator()) catch return false;
        const granularity = arguments.granularity orelse return false;
        return std.mem.eql(u8, granularity, "instruction");
    }

    /// `continue` and steps: answered first, the `stopped` event follows.
    fn runCommand(self: *Server, request: Request, kind: RunCommand) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        // Only this thread sends commands: a stopped CPU stays stopped until
        // `send` below.
        if (!target.control.isStopped()) return self.fail(request, "the program is running");
        const Job = struct {
            server: *Server,
            program: *const Program,
            kind: RunCommand,
            command: control_mod.Command = .step,

            fn run(job: *@This(), control: *Control) void {
                job.command = switch (job.kind) {
                    .resume_run => .resume_run,
                    .step_instruction => .step,
                    .next_instruction => if (control.stepOverTarget()) |to| .{ .run_to = to } else .step,
                    .step_out => .{ .run_to = stepping.stepOutTarget(job.program, control) },
                    .next_line, .step_in_line => blk: {
                        // The CPU is stopped and only this thread sends
                        // commands: the previous step is over.
                        const line_step = &job.server.line_step;
                        line_step.* = .init(job.program, if (job.kind == .next_line) .over else .into, control.cpu);
                        break :blk .{ .step_with = line_step.stepper() };
                    },
                };
            }
        };
        var job: Job = .{ .server = self, .program = target.program, .kind = kind };
        target.inspect(&job);
        if (kind == .resume_run) self.respond(request, .{ .allThreadsContinued = true }) else self.respond(request, null);
        self.handles.clear();
        _ = target.control.send(job.command);
    }

    // Breakpoints (DAP thread).

    /// DAP `Breakpoint`.
    const BreakpointResult = struct {
        id: ?u32 = null,
        verified: bool,
        message: ?[]const u8 = null,
        source: ?sources.Source = null,
        line: ?u32 = null,
        instructionReference: ?[]const u8 = null,
    };

    /// Options common to every kind of breakpoint.
    const BreakpointOptions = struct {
        condition: ?[]const u8 = null,
        hitCondition: ?[]const u8 = null,
        logMessage: ?[]const u8 = null,
    };

    /// New breakpoint at `addresses` (copied) with `options`; null, with
    /// `result` unverified, when the options are invalid.
    fn newBreakpoint(self: *Server, kind: Breakpoint.Kind, addresses: []const u32, options: BreakpointOptions, result: *BreakpointResult) error{OutOfMemory}!?Breakpoint {
        const hit_condition: ?HitCondition = if (options.hitCondition) |text| blk: {
            if (std.mem.trim(u8, text, " ").len == 0) break :blk null;
            break :blk HitCondition.parse(text) orelse {
                result.verified = false;
                result.message = "invalid hit condition: expected N, >= N, > N, == N, < N, <= N or % N";
                return null;
            };
        } else null;
        const gpa = self.gpa;
        const owned = try gpa.dupe(u32, addresses);
        errdefer gpa.free(owned);
        const condition = if (nonEmpty(options.condition)) |text| try gpa.dupe(u8, text) else null;
        errdefer if (condition) |text| gpa.free(text);
        const log_message = if (nonEmpty(options.logMessage)) |text| try gpa.dupe(u8, text) else null;
        return .{ .kind = kind, .addresses = owned, .condition = condition, .hit_condition = hit_condition, .log_message = log_message };
    }

    fn nonEmpty(text: ?[]const u8) ?[]const u8 {
        const value = text orelse return null;
        return if (std.mem.trim(u8, value, " ").len == 0) null else value;
    }

    /// Replaces the breakpoints of `kind` (of source `source` for `.source`)
    /// by `pending` (taken over, freed here), and sets them in the CPU. Fills
    /// the ids of `results` (one per pending, in order) and marks those with
    /// unmapped addresses unverified.
    fn replaceBreakpoints(self: *Server, target: Target, kind: Breakpoint.Kind, source_index: u32, pending: []Breakpoint, results: []*BreakpointResult) bool {
        const Job = struct {
            server: *Server,
            kind: Breakpoint.Kind,
            source: u32,
            pending: []Breakpoint,
            results: []*BreakpointResult,
            failed: bool = false,

            fn run(job: *@This(), control: *Control) void {
                const server = job.server;
                const gpa = server.gpa;
                server.mutex.lockUncancelable(server.io);
                defer server.mutex.unlock(server.io);
                var k: usize = 0;
                while (k < server.breakpoints.items.len) {
                    const point = &server.breakpoints.items[k];
                    if (point.kind == job.kind and (job.kind != .source or point.source == job.source)) {
                        point.deinit(gpa);
                        _ = server.breakpoints.orderedRemove(k);
                    } else k += 1;
                }
                for (job.pending, job.results) |*point, result| {
                    const mapped = for (point.addresses) |addr| {
                        _ = control.cpu.mem.peek16(@intCast(addr)) catch break false;
                    } else true;
                    if (!mapped or job.failed) {
                        result.verified = false;
                        result.message = "unmapped address";
                        point.deinit(gpa);
                        continue;
                    }
                    point.id = server.next_breakpoint_id;
                    point.source = job.source;
                    server.next_breakpoint_id += 1;
                    result.id = point.id;
                    server.breakpoints.append(gpa, point.*) catch {
                        point.deinit(gpa);
                        job.failed = true;
                    };
                }
                job.failed = !server.installBreakpoints(control) or job.failed;
            }
        };
        var job: Job = .{ .server = self, .kind = kind, .source = source_index, .pending = pending, .results = results };
        target.inspect(&job);
        return !job.failed;
    }

    /// Sets the addresses of `breakpoints` in `control`, clears the others.
    /// With `mutex` held, from a job. False when out of memory.
    fn installBreakpoints(self: *Server, control: *Control) bool {
        var wanted: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        for (self.breakpoints.items) |point| {
            for (point.addresses) |addr| wanted.put(self.gpa, addr, {}) catch {
                wanted.deinit(self.gpa);
                return false;
            };
        }
        for (self.installed.keys()) |addr| {
            if (!wanted.contains(addr)) control.clearBreakpoint(@intCast(addr));
        }
        var ok = true;
        for (wanted.keys()) |addr| control.setBreakpoint(@intCast(addr)) catch {
            ok = false;
        };
        self.installed.deinit(self.gpa);
        self.installed = wanted;
        return ok;
    }

    fn setBreakpoints(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const SourceBreakpoint = struct {
            line: u32,
            condition: ?[]const u8 = null,
            hitCondition: ?[]const u8 = null,
            logMessage: ?[]const u8 = null,
        };
        const Arguments = struct {
            source: struct { path: ?[]const u8 = null, name: ?[]const u8 = null },
            breakpoints: []const SourceBreakpoint = &.{},
        };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const path = arguments.source.path orelse return self.fail(request, "source without a path");
        const basename = if (std.mem.lastIndexOfAny(u8, path, "/\\")) |at| path[at + 1 ..] else path;
        const editor_source: sources.Source = .{ .name = arguments.source.name orelse basename, .path = path };
        const results = arena.alloc(BreakpointResult, arguments.breakpoints.len) catch return self.fail(request, "out of memory");
        const build_path = self.paths.toBuild(arena, path) catch return self.fail(request, "out of memory");
        const source_index = target.program.findSource(build_path);

        var pending: std.ArrayList(Breakpoint) = .empty;
        var pending_results: std.ArrayList(*BreakpointResult) = .empty;
        for (arguments.breakpoints, results) |point, *result| {
            result.* = .{ .verified = true, .source = editor_source, .line = point.line };
            const index = source_index orelse {
                result.* = .{ .verified = false, .source = editor_source, .line = point.line, .message = "no code from this file in the program" };
                continue;
            };
            const code = (target.program.lineCode(arena, index, point.line) catch return self.fail(request, "out of memory")) orelse {
                result.* = .{ .verified = false, .source = editor_source, .line = point.line, .message = "no code at or after this line" };
                continue;
            };
            result.line = code.line;
            result.instructionReference = views.formatAddress(arena, code.addresses[0]) catch return self.fail(request, "out of memory");
            const options: BreakpointOptions = .{ .condition = point.condition, .hitCondition = point.hitCondition, .logMessage = point.logMessage };
            const breakpoint = (self.newBreakpoint(.source, code.addresses, options, result) catch return self.fail(request, "out of memory")) orelse continue;
            pending.append(arena, breakpoint) catch return self.fail(request, "out of memory");
            pending_results.append(arena, result) catch return self.fail(request, "out of memory");
        }
        // A file the program does not know has no breakpoint to replace.
        if (source_index) |index| {
            if (!self.replaceBreakpoints(target, .source, index, pending.items, pending_results.items)) return self.fail(request, "out of memory");
        }
        self.respond(request, .{ .breakpoints = results });
    }

    fn setFunctionBreakpoints(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const FunctionBreakpoint = struct {
            name: []const u8,
            condition: ?[]const u8 = null,
            hitCondition: ?[]const u8 = null,
        };
        const arguments = self.argumentsOf(request, struct { breakpoints: []const FunctionBreakpoint }, arena) orelse return;
        const results = arena.alloc(BreakpointResult, arguments.breakpoints.len) catch return self.fail(request, "out of memory");
        var pending: std.ArrayList(Breakpoint) = .empty;
        var pending_results: std.ArrayList(*BreakpointResult) = .empty;
        for (arguments.breakpoints, results) |point, *result| {
            const addr = target.program.functionBreakpointByName(std.mem.trim(u8, point.name, " ")) orelse {
                result.* = .{ .verified = false, .message = "no such function" };
                continue;
            };
            result.* = .{
                .verified = true,
                .instructionReference = views.formatAddress(arena, addr) catch return self.fail(request, "out of memory"),
            };
            if (target.program.locate(addr)) |location| {
                result.source = sources.sourceOf(arena, target.program, self.paths, location.source) catch return self.fail(request, "out of memory");
                result.line = location.line;
            }
            const options: BreakpointOptions = .{ .condition = point.condition, .hitCondition = point.hitCondition };
            const breakpoint = (self.newBreakpoint(.function, &.{addr}, options, result) catch return self.fail(request, "out of memory")) orelse continue;
            pending.append(arena, breakpoint) catch return self.fail(request, "out of memory");
            pending_results.append(arena, result) catch return self.fail(request, "out of memory");
        }
        if (!self.replaceBreakpoints(target, .function, 0, pending.items, pending_results.items)) return self.fail(request, "out of memory");
        self.respond(request, .{ .breakpoints = results });
    }

    fn setInstructionBreakpoints(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const InstructionBreakpoint = struct {
            instructionReference: []const u8,
            offset: i64 = 0,
            condition: ?[]const u8 = null,
            hitCondition: ?[]const u8 = null,
        };
        const arguments = self.argumentsOf(request, struct { breakpoints: []const InstructionBreakpoint }, arena) orelse return;
        const results = arena.alloc(BreakpointResult, arguments.breakpoints.len) catch return self.fail(request, "out of memory");
        var pending: std.ArrayList(Breakpoint) = .empty;
        var pending_results: std.ArrayList(*BreakpointResult) = .empty;
        for (arguments.breakpoints, results) |point, *result| {
            const base = target.program.resolve(point.instructionReference) orelse {
                result.* = .{ .verified = false, .message = "unknown address or symbol" };
                continue;
            };
            // Offsets count words, as addresses do.
            const addr: u32 = @truncate(@as(u64, @bitCast(@as(i64, base.addr) +% point.offset)) & 0x3F_FFFF);
            result.* = .{ .verified = true, .instructionReference = views.formatAddress(arena, addr) catch return self.fail(request, "out of memory") };
            const options: BreakpointOptions = .{ .condition = point.condition, .hitCondition = point.hitCondition };
            const breakpoint = (self.newBreakpoint(.instruction, &.{addr}, options, result) catch return self.fail(request, "out of memory")) orelse continue;
            pending.append(arena, breakpoint) catch return self.fail(request, "out of memory");
            pending_results.append(arena, result) catch return self.fail(request, "out of memory");
        }
        if (!self.replaceBreakpoints(target, .instruction, 0, pending.items, pending_results.items)) return self.fail(request, "out of memory");
        self.respond(request, .{ .breakpoints = results });
    }

    fn setExceptionBreakpoints(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const arguments = self.argumentsOf(request, struct { filters: []const []const u8 }, arena) orelse return;
        var exceptions: points.Exceptions = .empty;
        const results = arena.alloc(BreakpointResult, arguments.filters.len) catch return self.fail(request, "out of memory");
        for (arguments.filters, results) |name, *result| {
            for (exception_filters) |filter| {
                if (!std.mem.eql(u8, filter.filter, name)) continue;
                exceptions.insert(filter.exception);
                result.* = .{ .verified = true };
                break;
            } else result.* = .{ .verified = false, .message = "unknown exception filter" };
        }
        const Job = struct {
            exceptions: points.Exceptions,
            fn run(job: *@This(), control: *Control) void {
                control.setExceptions(job.exceptions);
            }
        };
        var job: Job = .{ .exceptions = exceptions };
        target.inspect(&job);
        self.respond(request, .{ .breakpoints = results });
    }

    /// Emulation thread, on a user breakpoint hit: whether it stops.
    /// Conditions and hit counts are applied; log points print their message
    /// and do not stop. A condition that does not evaluate stops, with a
    /// message.
    fn breakpointStops(ctx: *anyopaque, control: *Control, pc: u22) bool {
        const self: *Server = @ptrCast(@alignCast(ctx));
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const program = self.program orelse return true;
        const frame: expression.Frame = .innermost(program, control.cpu, arena);
        self.hit_addr = pc;
        self.hit_len = 0;
        var stops = false;
        for (self.breakpoints.items) |*point| {
            if (std.mem.indexOfScalar(u32, point.addresses, pc) == null) continue;
            if (point.condition) |condition| {
                const holds = expression.holds(&frame, condition) catch |err| blk: {
                    self.sendEvent("output", .{
                        .category = "console",
                        .output = std.fmt.allocPrint(arena, "breakpoint {d}: condition `{s}`: {s}\n", .{ point.id, condition, expression.errorText(err) }) catch "",
                    });
                    break :blk true;
                };
                if (!holds) continue;
            }
            point.hits +|= 1;
            if (point.hit_condition) |hit_condition| if (!hit_condition.matches(point.hits)) continue;
            if (point.log_message) |message| {
                var text: std.Io.Writer.Allocating = .init(arena);
                expression.interpolate(&text.writer, message, &frame) catch {};
                text.writer.writeByte('\n') catch {};
                self.sendEvent("output", .{ .category = "console", .output = text.written() });
                continue;
            }
            if (!stops) self.hit_kind = point.kind;
            stops = true;
            if (self.hit_len < max_hit_ids) {
                self.hit_ids[self.hit_len] = point.id;
                self.hit_len += 1;
            }
        }
        return stops;
    }

    // Sources (DAP thread).

    fn source(self: *Server, request: Request) void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { source: ?struct { path: ?[]const u8 = null } = null };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const path = (arguments.source orelse return self.fail(request, "source not available")).path orelse
            return self.fail(request, "source not available");
        const content = Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_source_bytes)) catch blk: {
            const build_path = self.paths.toBuild(arena, path) catch return self.fail(request, "out of memory");
            break :blk Io.Dir.cwd().readFileAlloc(self.io, build_path, arena, .limited(max_source_bytes)) catch
                return self.fail(request, "source not available");
        };
        self.respond(request, .{ .content = content });
    }

    const max_source_bytes = 16 << 20;

    fn loadedSources(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const list = arena.alloc(sources.Source, target.program.sources.len) catch return self.fail(request, "out of memory");
        for (list, 0..) |*item, index| item.* = sources.sourceOf(arena, target.program, self.paths, @intCast(index)) catch return self.fail(request, "out of memory");
        self.respond(request, .{ .sources = list });
    }

    fn dataBreakpointInfo(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct {
            name: []const u8,
            variablesReference: ?u32 = null,
            asAddress: bool = false,
            bytes: ?u32 = null,
        };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const Body = struct {
            dataId: ?[]const u8,
            description: []const u8,
            accessTypes: ?[]const []const u8 = null,
            canPersist: bool = false,
        };
        if (arguments.variablesReference != null) return self.respond(request, Body{ .dataId = null, .description = "registers cannot be watched" });
        const reference = target.program.resolve(arguments.name) orelse
            return self.respond(request, Body{ .dataId = null, .description = "unknown address or symbol" });
        const words: u32 = if (arguments.bytes) |bytes| @max(1, (bytes + 1) / 2) else reference.words orelse 1;
        const addr = reference.addr & 0x3F_FFFF;
        self.respond(request, Body{
            .dataId = std.fmt.allocPrint(arena, "0x{x:0>6}/{d}", .{ addr, words }) catch return self.fail(request, "out of memory"),
            .description = std.fmt.allocPrint(arena, "{s} ({d} word{s} at 0x{x:0>6})", .{ arguments.name, words, if (words == 1) "" else "s", addr }) catch return self.fail(request, "out of memory"),
            .accessTypes = &.{ "read", "write", "readWrite" },
        });
    }

    fn setDataBreakpoints(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct {
            breakpoints: []const struct { dataId: []const u8, accessType: ?[]const u8 = null },
        };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const Result = struct { id: ?u32 = null, verified: bool, message: ?[]const u8 = null };
        const results = arena.alloc(Result, arguments.breakpoints.len) catch return self.fail(request, "out of memory");
        var watches: std.ArrayList(points.Watch) = .empty;
        for (arguments.breakpoints, results) |point, *result| {
            const watch = parseDataId(point.dataId, point.accessType orelse "write") orelse {
                result.* = .{ .verified = false, .message = "invalid data breakpoint" };
                continue;
            };
            watches.append(arena, watch) catch return self.fail(request, "out of memory");
            result.* = .{ .verified = true };
        }

        const Job = struct {
            watches: []const points.Watch,
            failed: bool = false,

            fn run(job: *@This(), control: *Control) void {
                control.clearWatches();
                for (job.watches) |watch| _ = control.addWatch(watch) catch {
                    control.clearWatches();
                    job.failed = true;
                    return;
                };
            }
        };
        var job: Job = .{ .watches = watches.items };
        // Ids handed out before the CPU may hit the new watches.
        self.mutex.lockUncancelable(self.io);
        self.data_breakpoints.clearRetainingCapacity();
        var k: usize = 0;
        for (results) |*result| {
            if (!result.verified) continue;
            result.id = self.next_breakpoint_id;
            self.next_breakpoint_id += 1;
            self.data_breakpoints.append(self.gpa, .{ .watch = watches.items[k], .id = result.id.? }) catch {};
            k += 1;
        }
        self.mutex.unlock(self.io);
        target.inspect(&job);
        if (job.failed) return self.fail(request, "out of memory");
        self.respond(request, .{ .breakpoints = results });
    }

    /// `0x<addr>/<words>` (`dataBreakpointInfo`) and a DAP access type.
    fn parseDataId(data_id: []const u8, access_type: []const u8) ?points.Watch {
        const slash = std.mem.indexOfScalar(u8, data_id, '/') orelse return null;
        const addr = program_mod.parseNumber(data_id[0..slash]) orelse return null;
        const words = std.fmt.parseInt(u23, data_id[slash + 1 ..], 10) catch return null;
        if (words == 0 or addr > 0x3F_FFFF) return null;
        const access: points.Access = if (std.mem.eql(u8, access_type, "read"))
            .read
        else if (std.mem.eql(u8, access_type, "write"))
            .write
        else if (std.mem.eql(u8, access_type, "readWrite"))
            .any
        else
            return null;
        return .{ .start = @intCast(addr), .len = words, .access = access };
    }

    // Views (DAP thread).

    fn readMemory(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { memoryReference: []const u8, offset: i64 = 0, count: u32 };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const reference = self.resolve(request, target, arguments.memoryReference) orelse return;
        const first_byte = @as(i64, reference.addr) * 2 + arguments.offset;
        if (first_byte < 0) return self.fail(request, "address out of range");
        const Job = struct {
            arena: std.mem.Allocator,
            first_byte: u64,
            count: u32,
            body: ?views.ReadMemoryBody = null,

            fn run(job: *@This(), control: *Control) void {
                job.body = views.readMemory(job.arena, control.cpu.mem, job.first_byte, job.count) catch null;
            }
        };
        var job: Job = .{ .arena = arena, .first_byte = @intCast(first_byte), .count = @min(arguments.count, views.max_transfer_bytes) };
        target.inspect(&job);
        self.respond(request, job.body orelse return self.fail(request, "out of memory"));
    }

    fn writeMemory(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { memoryReference: []const u8, offset: i64 = 0, data: []const u8, allowPartial: bool = false };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const reference = self.resolve(request, target, arguments.memoryReference) orelse return;
        const first_byte = @as(i64, reference.addr) * 2 + arguments.offset;
        if (first_byte < 0) return self.fail(request, "address out of range");
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(arguments.data) catch return self.fail(request, "invalid base64 data");
        if (size > views.max_transfer_bytes) return self.fail(request, "too much data");
        const bytes = arena.alloc(u8, size) catch return self.fail(request, "out of memory");
        decoder.decode(bytes, arguments.data) catch return self.fail(request, "invalid base64 data");
        const Job = struct {
            first_byte: u64,
            bytes: []const u8,
            all_or_nothing: bool,
            written: usize = 0,

            fn run(job: *@This(), control: *Control) void {
                const mem = control.cpu.mem;
                if (job.all_or_nothing) {
                    // Nothing written unless every word is mapped.
                    var byte = job.first_byte;
                    while (byte < job.first_byte + job.bytes.len) : (byte += 1) {
                        if (byte >> 1 > 0x3F_FFFF) return;
                        _ = mem.peek16(@intCast(byte >> 1)) catch return;
                    }
                }
                job.written = views.writeMemory(mem, job.first_byte, job.bytes);
            }
        };
        var job: Job = .{ .first_byte = @intCast(first_byte), .bytes = bytes, .all_or_nothing = !arguments.allowPartial };
        target.inspect(&job);
        if (job.written < bytes.len and !arguments.allowPartial) return self.fail(request, "unmapped memory");
        self.respond(request, .{ .bytesWritten = job.written });
    }

    fn disassemble(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { memoryReference: []const u8, offset: i64 = 0, instructionOffset: i64 = 0, instructionCount: u32 };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const reference = self.resolve(request, target, arguments.memoryReference) orelse return;
        // Offsets count bytes: two per word.
        const base = @as(i64, reference.addr) + @divFloor(arguments.offset, 2);
        if (base < 0 or base > 0x3F_FFFF) return self.fail(request, "address out of range");
        const Job = struct {
            arena: std.mem.Allocator,
            program: *const Program,
            base: u22,
            instruction_offset: i64,
            count: u32,
            instructions: ?[]const views.Instruction = null,

            fn run(job: *@This(), control: *Control) void {
                job.instructions = views.disassemble(job.arena, control.cpu.mem, job.program, job.base, job.instruction_offset, job.count) catch null;
            }
        };
        var job: Job = .{
            .arena = arena,
            .program = target.program,
            .base = @intCast(base),
            .instruction_offset = arguments.instructionOffset,
            .count = @min(arguments.instructionCount, max_instructions),
        };
        target.inspect(&job);
        const decoded = job.instructions orelse return self.fail(request, "out of memory");
        const located = arena.dupe(views.Instruction, decoded) catch return self.fail(request, "out of memory");
        views.locate(arena, target.program, self.paths, located) catch return self.fail(request, "out of memory");
        self.respond(request, .{ .instructions = located });
    }

    /// `breakpointLocations`: the lines of `source` from `line` to `endLine` that have code.
    fn breakpointLocations(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { source: struct { path: ?[]const u8 = null } = .{}, line: u32 = 1, endLine: ?u32 = null };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const path = arguments.source.path orelse return self.fail(request, "source without a path");
        const build_path = self.paths.toBuild(arena, path) catch return self.fail(request, "out of memory");
        const index = target.program.findSource(build_path) orelse return self.respond(request, .{ .breakpoints = &[_]struct { line: u32 }{} });
        const lines = target.program.codeLines(arena, index) catch return self.fail(request, "out of memory");
        const last = arguments.endLine orelse std.math.maxInt(u32);
        var list: std.ArrayList(struct { line: u32 }) = .empty;
        for (lines) |line| {
            if (line >= arguments.line and line <= last) list.append(arena, .{ .line = line }) catch return self.fail(request, "out of memory");
        }
        self.respond(request, .{ .breakpoints = list.items });
    }

    /// Custom request `c2k/info`: what the image holds, `{hasLines, hasVariables}`. An image without debug
    /// information (a hex file) answers with both false.
    fn imageInfo(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        self.respond(request, .{ .hasLines = target.program.hasLines(), .hasVariables = target.program.hasVariables() });
    }

    /// Custom request `c2k/locate` (`name` of a function, or `address` as hex text): the source position,
    /// `{source, line}`, or a failure when the program has no such function or no line information there.
    fn locateSymbol(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { name: ?[]const u8 = null, address: ?[]const u8 = null };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const address: u32 = if (arguments.address) |text| blk: {
            const digits = if (std.mem.startsWith(u8, text, "0x")) text[2..] else text;
            break :blk std.fmt.parseInt(u32, digits, 16) catch return self.fail(request, "invalid address");
        } else if (arguments.name) |name| blk: {
            const function = target.program.findFunction(name) orelse return self.fail(request, "unknown function");
            break :blk function.low_pc;
        } else return self.fail(request, "expected name or address");
        const where = target.program.locate(address) orelse return self.fail(request, "no line information");
        const source_of = sources.sourceOf(arena, target.program, self.paths, where.source) catch return self.fail(request, "out of memory");
        self.respond(request, .{ .source = source_of, .line = where.line });
    }

    /// Largest `disassemble` answer.
    const max_instructions = 4096;

    /// Custom request `c2k/controlFlowHistory` (`count` newest entries, all
    /// by default): the taken branches, calls, returns and interrupt entries
    /// kept by `--history`, oldest first, empty when it is off. Each entry
    /// holds `cycle`, `kind` (branch, call, return, interrupt, iret),
    /// `source` and `target` as `0x......` text, and the function names of
    /// both when known.
    /// Sample stream of the run, held (`users`) until `release`.
    fn acquireWatch(self: *Server, request: Request) ?*watch_stream.Hub {
        const hub: ?*watch_stream.Hub = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            switch (self.phase) {
                .started, .configured => {},
                else => break :blk null,
            }
            const hub = self.hub orelse break :blk null;
            self.users += 1;
            break :blk hub;
        };
        return hub orelse {
            self.fail(request, "no sample stream: no run, or none exposed");
            return null;
        };
    }

    /// The run exposes `inputs` to `c2k/inputs/*` requests until `ended`.
    pub fn attachInputs(self: *Server, inputs: *ui_inputs.Inputs) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.pin_inputs = inputs;
    }

    fn acquireInputs(self: *Server, request: Request) ?*ui_inputs.Inputs {
        const inputs: ?*ui_inputs.Inputs = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            switch (self.phase) {
                .started, .configured => {},
                else => break :blk null,
            }
            const inputs = self.pin_inputs orelse break :blk null;
            self.users += 1;
            break :blk inputs;
        };
        return inputs orelse {
            self.fail(request, "no inputs: no run, or none exposed");
            return null;
        };
    }

    /// Custom request `c2k/inputs/list`: every GPIO and analog input of the
    /// board. Each has `name` (`gpio.GPIO8`, `analog.A2`), `kind` (`gpio`,
    /// `analog`), `owner` (`ui`: settable; `lockstep`, `board`: read-only),
    /// `unit` (null, volts, without a scale), `min`, `max` and `value` (last
    /// value set for the pins the UI drives); and `components`: the LEDs,
    /// buttons and 7-segment displays of the board file (`kind`, `label`,
    /// `pins`, `activeLow`).
    fn inputsList(self: *Server, request: Request) void {
        const inputs = self.acquireInputs(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var list: std.ArrayList(ui_inputs.Description) = .empty;
        inputs.describe(arena, &list) catch return self.fail(request, "out of memory");
        const Component = struct { kind: []const u8, label: []const u8, pins: []const []const u8, activeLow: bool };
        const components = arena.alloc(Component, inputs.wiring.components.len) catch return self.fail(request, "out of memory");
        for (components, inputs.wiring.components) |*out, component| out.* = .{
            .kind = @tagName(component.kind),
            .label = component.label,
            .pins = component.pins,
            .activeLow = component.active_low,
        };
        self.respond(request, .{ .inputs = list.items, .components = components });
    }

    /// Custom request `c2k/inputs/set`: `name` and `value` (0 or 1 for a GPIO
    /// pin, the quantity of the pin for an analog one). Refused for a pin
    /// another source owns. Applied at the next run slice.
    fn inputsSet(self: *Server, request: Request) void {
        const inputs = self.acquireInputs(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const Arguments = struct { name: []const u8, value: f64 };
        const arguments = self.argumentsOf(request, Arguments, arena_state.allocator()) orelse return;
        inputs.set(arguments.name, arguments.value) catch |err| return self.fail(request, switch (err) {
            error.UnknownInput => "unknown input (c2k/inputs/list names them)",
            error.NotDrivenByUi => "the pin has another source: the UI file hands a pin to the UI",
            error.OutOfRange => "value outside the range of the pin",
        });
        self.respond(request, .{});
    }

    /// The run answers `c2k/ui/config` from `loaded` (UI file data, outlives the run).
    pub fn attachUiConfig(self: *Server, loaded: *const ui_file.Loaded) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.ui_start = loaded;
    }

    /// Custom request `c2k/ui/config`: what the UI file says the UI opens on:
    /// `preloadedSignals` (`signal` label to plot, optional `label` to show) and `view` (panel name to
    /// shown). Both empty without a UI file. Panel names are not checked here.
    fn uiConfig(self: *Server, request: Request) void {
        const loaded: ?*const ui_file.Loaded = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :blk self.ui_start;
        };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var view: std.json.ArrayHashMap(bool) = .{};
        if (loaded) |found| for (found.view) |entry| {
            view.map.put(arena, entry.name, entry.shown) catch return self.fail(request, "out of memory");
        };
        self.respond(request, .{
            .preloadedSignals = if (loaded) |found| found.preloaded_signals else &[_]ui_file.PreloadedSignal{},
            .view = view,
        });
    }

    /// The run answers `c2k/system/graph` from `graph` (outlives the run).
    pub fn attachSystemGraph(self: *Server, graph: *const system_graph.Graph) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.system = graph;
    }

    /// Custom request `c2k/system/graph`: what the board file and the UI file declare around the device:
    /// `chip` (`name`, `facts`), `connectors` (`key`, `label`, `kind`, `facts`), `nodes` (`kind`, `title`,
    /// `facts`) and `wires` (`node`, `connector`: indexes, `direction` seen from the device). A fact is
    /// `key` and `value` text. Fails when the run has no board.
    fn systemGraph(self: *Server, request: Request) void {
        const graph: ?*const system_graph.Graph = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :blk self.system;
        };
        const found = graph orelse return self.fail(request, "no system graph: no board file");
        self.respond(request, .{
            .chip = .{ .name = found.chip_name, .facts = found.chip_facts },
            .connectors = found.connectors,
            .nodes = found.nodes,
            .wires = found.wires,
        });
    }

    /// The run exposes the CAN buses of the UI to `c2k/can/*` requests until
    /// `ended`. `wiring` outlives the run (board file data).
    pub fn attachCan(self: *Server, can_ui: *ui_can.Ui, wiring: ui_can.Wiring) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.can_ui = can_ui;
        self.can_wiring = wiring;
    }

    fn acquireCan(self: *Server, request: Request) ?*ui_can.Ui {
        const can_ui: ?*ui_can.Ui = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            switch (self.phase) {
                .started, .configured => {},
                else => break :blk null,
            }
            const found = self.can_ui orelse break :blk null;
            self.users += 1;
            break :blk found;
        };
        return can_ui orelse {
            self.fail(request, "no CAN buses: no run, none listed in the UI file, or a lockstep run");
            return null;
        };
    }

    /// Custom request `c2k/can/list`: the buses of the UI, in the order the
    /// frame records number them. Each has `name` and `messages` from the
    /// signal database (empty without one): `id`, `extended`, `name`,
    /// `length`, `intervalMs` and `signals` (`name`, `start`, `length`,
    /// `bigEndian`, `kind` (`unsigned`, `signed`, `float32`, `float64`),
    /// `factor`, `offset`, `unit`, `min`, `max`, `labels` of `value`, `name`).
    fn canList(self: *Server, request: Request) void {
        const can_ui = self.acquireCan(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const SignalJson = struct { name: []const u8, start: u16, length: u8, bigEndian: bool, kind: []const u8, factor: f64, offset: f64, unit: []const u8, min: ?f64, max: ?f64, labels: []const can_kcd.Label };
        const MessageJson = struct { id: u32, extended: bool, name: []const u8, length: u8, intervalMs: u32, signals: []const SignalJson };
        const BusJson = struct { name: []const u8, messages: []const MessageJson };
        const buses = arena.alloc(BusJson, can_ui.buses.items.len) catch return self.fail(request, "out of memory");
        for (buses, can_ui.buses.items) |*out, entry| {
            out.* = .{ .name = entry.name, .messages = &.{} };
            const database = self.can_wiring.database orelse continue;
            const bus = database.busFor(entry.name) orelse continue;
            const messages = arena.alloc(MessageJson, bus.messages.len) catch return self.fail(request, "out of memory");
            for (messages, bus.messages) |*message_out, message| {
                const signals = arena.alloc(SignalJson, message.signals.len) catch return self.fail(request, "out of memory");
                for (signals, message.signals) |*signal_out, signal| signal_out.* = .{
                    .name = signal.name,
                    .start = signal.start,
                    .length = signal.length,
                    .bigEndian = signal.big_endian,
                    .kind = @tagName(signal.kind),
                    .factor = signal.factor,
                    .offset = signal.offset,
                    .unit = signal.unit,
                    .min = signal.min,
                    .max = signal.max,
                    .labels = signal.labels,
                };
                message_out.* = .{ .id = message.id, .extended = message.extended, .name = message.name, .length = message.length, .intervalMs = message.interval_ms, .signals = signals };
            }
            out.messages = messages;
        }
        self.respond(request, .{ .buses = buses });
    }

    /// Custom request `c2k/can/frames`: the frames numbered `since` and above
    /// (0 from the start), at most `limit` (default 512). Answers `frames`
    /// (`seq`, `timePs`, `bus` (index of `c2k/can/list`), `id`, `extended`,
    /// `remote`, `fd`, `dlc`, `data` (hex), `direction` (`tx`: sent by the
    /// device, `rx`: by another node), `acked`), `next` (the `since` of the
    /// following request) and `lost` (frames the emulator no longer held).
    fn canFrames(self: *Server, request: Request) void {
        const can_ui = self.acquireCan(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { since: u64 = 0, limit: u32 = 512 };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        var records: std.ArrayList(ui_can.Record) = .empty;
        const batch = can_ui.log.read(arena, arguments.since, @min(arguments.limit, 4096), &records) catch return self.fail(request, "out of memory");
        const FrameJson = struct { seq: u64, timePs: u64, bus: u8, id: u32, extended: bool, remote: bool, fd: bool, dlc: u8, data: []const u8, direction: []const u8, acked: bool };
        const frames = arena.alloc(FrameJson, records.items.len) catch return self.fail(request, "out of memory");
        for (frames, records.items) |*out, record| {
            const payload = record.frame.payload();
            const hex = arena.alloc(u8, payload.len * 2) catch return self.fail(request, "out of memory");
            for (payload, 0..) |byte, index| _ = std.fmt.bufPrint(hex[index * 2 ..][0..2], "{x:0>2}", .{byte}) catch unreachable;
            out.* = .{
                .seq = record.seq,
                .timePs = record.ps,
                .bus = record.bus,
                .id = record.frame.id,
                .extended = record.frame.extended,
                .remote = record.frame.remote,
                .fd = record.frame.fd,
                .dlc = record.frame.dlc,
                .data = hex,
                .direction = @tagName(record.direction),
                .acked = record.acked,
            };
        }
        self.respond(request, .{ .frames = frames, .next = batch.next, .lost = batch.lost });
    }

    /// Custom request `c2k/can/send`: `bus` (name from `c2k/can/list`), `id`,
    /// optional `extended`, `fd`, `remote` and `data` (hex, up to 8 bytes, 64 for FD).
    /// The frame is sent by a node of the UI at the next run slice, and
    /// again until some node acknowledges it.
    fn canSend(self: *Server, request: Request) void {
        const can_ui = self.acquireCan(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const Arguments = struct { bus: []const u8, id: u32, extended: bool = false, fd: bool = false, remote: bool = false, data: []const u8 = "" };
        const arguments = self.argumentsOf(request, Arguments, arena_state.allocator()) orelse return;
        if (arguments.id > (if (arguments.extended) @as(u32, 0x1FFF_FFFF) else 0x7FF)) return self.fail(request, "identifier out of range");
        if (arguments.data.len % 2 != 0) return self.fail(request, "data: odd number of hex digits");
        const length = arguments.data.len / 2;
        if (length > (if (arguments.fd) @as(usize, 64) else 8)) return self.fail(request, "data: too long for the frame format");
        var frame: ui_can.Frame = .{ .id = @intCast(arguments.id), .extended = arguments.extended, .fd = arguments.fd, .remote = arguments.remote };
        for (0..length) |index| {
            frame.data[index] = std.fmt.parseInt(u8, arguments.data[index * 2 ..][0..2], 16) catch return self.fail(request, "data: not hex digits");
        }
        frame.dlc = if (arguments.fd) (ui_can.Frame.fdDlc(length) orelse return self.fail(request, "data: too long")) else @intCast(length);
        can_ui.send(arguments.bus, frame) catch |err| return self.fail(request, switch (err) {
            error.UnknownBus => "unknown bus (c2k/can/list names them)",
            error.QueueFull => "too many frames waiting: the bus does not take them (nobody acknowledges?)",
        });
        self.respond(request, .{});
    }

    /// The run exposes `hub` to `c2k/watch/*` requests until `ended`.
    pub fn attachWatch(self: *Server, hub: *watch_stream.Hub, sampler: *live_watch.Sampler) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.hub = hub;
        self.sampler = sampler;
    }

    /// `expression`: a global variable, a member or a constant index of one
    /// (see `debugger/live_resolve.zig`). `mode`: `boundary` (read between
    /// run slices, the default) or `trigger`, with `at`: the address, symbol
    /// or `symbol+n` where execution takes the sample. The watch publishes on
    /// signal `watch.<slot>`, subscribed for the client unless `subscribe` is
    /// false. Answers the signal id and how to decode the raw words: `words`
    /// (word 0 in the low bits) and `kind`.
    fn watchVariable(self: *Server, request: Request) void {
        const hub = self.acquireWatch(request) orelse return;
        defer self.release();
        const target = self.acquire(request) orelse return;
        defer self.release();
        const sampler = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :blk self.sampler orelse return self.fail(request, "no variable sampling in this run");
        };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { expression: []const u8, mode: []const u8 = "boundary", at: ?[]const u8 = null, subscribe: bool = true };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const mode = std.meta.stringToEnum(live_watch.Mode, arguments.mode) orelse return self.fail(request, "mode: expected boundary or trigger");
        if (mode == .trigger and arguments.at == null) return self.fail(request, "trigger mode needs `at`");
        const Job = struct {
            program: *const Program,
            sampler: *live_watch.Sampler,
            arena: std.mem.Allocator,
            arguments: Arguments,
            mode: live_watch.Mode,
            slot: usize = 0,
            resolved: live_resolve.Resolved = undefined,
            failure: ?[]const u8 = null,

            fn run(job: *@This(), control: *Control) void {
                const frame: expression.Frame = .innermost(job.program, control.cpu, job.arena);
                job.resolved = live_resolve.resolve(&frame, job.arguments.expression) catch |err| {
                    job.failure = live_resolve.errorText(err);
                    return;
                };
                var trigger_pc: u32 = 0;
                if (job.mode == .trigger) {
                    const reference = job.program.resolve(job.arguments.at.?) orelse {
                        job.failure = "`at`: unknown address or symbol";
                        return;
                    };
                    trigger_pc = reference.addr;
                    if (trigger_pc >= std.math.maxInt(u22)) {
                        job.failure = "`at`: not a code address";
                        return;
                    }
                }
                job.slot = job.sampler.add(.{ .address = job.resolved.address, .words = job.resolved.words, .mode = job.mode, .trigger_pc = @intCast(trigger_pc) }) orelse {
                    job.failure = "no free watch slot";
                    return;
                };
                if (job.mode == .trigger) control.setSampleBreakpoint(@intCast(trigger_pc)) catch {
                    _ = job.sampler.remove(job.slot);
                    job.failure = "out of memory";
                };
            }
        };
        var job: Job = .{ .program = target.program, .sampler = sampler, .arena = arena, .arguments = arguments, .mode = mode };
        target.inspect(&job);
        if (job.failure) |message| return self.fail(request, message);
        const signal = sampler.signalOf(job.slot);
        if (arguments.subscribe) {
            const signal_name = hub.signals[signal];
            const pattern = std.fmt.allocPrint(arena, "{s}.{s}", .{ signal_name.scope, signal_name.name }) catch return self.fail(request, "out of memory");
            _ = hub.subscribe(&.{pattern});
        }
        self.respond(request, .{
            .slot = job.slot,
            .signal = signal,
            .address = job.resolved.address,
            .words = job.resolved.words,
            .kind = @tagName(job.resolved.kind),
            .type = job.resolved.type_name,
        });
    }

    /// `slot`: from the answer of `c2k/watch/variable`.
    fn watchRemoveVariable(self: *Server, request: Request) void {
        const hub = self.acquireWatch(request) orelse return;
        defer self.release();
        const target = self.acquire(request) orelse return;
        defer self.release();
        const sampler = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :blk self.sampler orelse return self.fail(request, "no variable sampling in this run");
        };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const Arguments = struct { slot: u32 };
        const arguments = self.argumentsOf(request, Arguments, arena_state.allocator()) orelse return;
        if (arguments.slot >= live_watch.slot_count) return self.fail(request, "no such slot");
        const Job = struct {
            sampler: *live_watch.Sampler,
            slot: usize,
            found: bool = false,

            fn run(job: *@This(), control: *Control) void {
                const watch = job.sampler.remove(job.slot) orelse return;
                job.found = true;
                if (watch.mode == .trigger and !job.sampler.triggersAt(watch.trigger_pc)) control.clearSampleBreakpoint(watch.trigger_pc);
            }
        };
        var job: Job = .{ .sampler = sampler, .slot = arguments.slot };
        target.inspect(&job);
        if (!job.found) return self.fail(request, "slot not in use");
        const signal_name = hub.signals[sampler.signalOf(job.slot)];
        const pattern = std.fmt.allocPrint(arena_state.allocator(), "{s}.{s}", .{ signal_name.scope, signal_name.name }) catch return self.fail(request, "out of memory");
        _ = hub.unsubscribe(&.{pattern});
        self.respond(request, .{});
    }

    /// `endpoint`: `tcp:<port>` (0 for a free one, the default) or `unix:<path>`.
    /// Answers where the client connects the stream.
    fn watchOpen(self: *Server, request: Request) void {
        const hub = self.acquireWatch(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { endpoint: []const u8 = "tcp:0" };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const endpoint = watch_stream.Endpoint.parse(arguments.endpoint) orelse return self.fail(request, "invalid endpoint: expected tcp:<port> or unix:<path>");
        const bound = hub.open(endpoint) catch |err| {
            const message = std.fmt.allocPrint(arena, "cannot listen: {t}", .{err}) catch "cannot listen";
            return self.fail(request, message);
        };
        switch (bound) {
            .tcp => |port| self.respond(request, .{ .kind = "tcp", .port = port, .path = @as(?[]const u8, null) }),
            .unix => |path| self.respond(request, .{ .kind = "unix", .port = @as(?u16, null), .path = path }),
        }
    }

    fn watchSources(self: *Server, request: Request) void {
        const hub = self.acquireWatch(request) orelse return;
        defer self.release();
        const Source = struct { id: usize, scope: []const u8, name: []const u8, width: u8, kind: []const u8, signed: bool, initial: u64, unit: ?[]const u8, scale: f64 };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const sources_list = arena.alloc(Source, hub.signals.len) catch return self.fail(request, "out of memory");
        for (hub.signals, sources_list, 0..) |signal, *slot, id| {
            slot.* = .{ .id = id, .scope = signal.scope, .name = signal.name, .width = signal.width, .kind = @tagName(signal.kind), .signed = signal.signed, .initial = signal.initial, .unit = signal.unit, .scale = signal.scale };
        }
        self.respond(request, .{ .signals = sources_list, .version = watch_stream.version });
    }

    /// `patterns`: signal globs as `--vcd_signals` (`gpio.GPIO1*`).
    fn watchSubscribe(self: *Server, request: Request, add: bool) void {
        const hub = self.acquireWatch(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { patterns: []const []const u8 = &.{} };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const matched = if (add) hub.subscribe(arguments.patterns) else hub.unsubscribe(arguments.patterns);
        self.respond(request, .{ .matched = matched });
    }

    /// `factor`: emulated time per wall-clock time, 0 as fast as possible.
    fn watchSpeed(self: *Server, request: Request) void {
        const hub = self.acquireWatch(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const Arguments = struct { factor: ?f64 = null };
        const arguments = self.argumentsOf(request, Arguments, arena_state.allocator()) orelse return;
        if (arguments.factor) |factor| {
            if (!(factor >= 0)) return self.fail(request, "factor must be 0 (maximum) or positive");
            hub.setSpeed(factor) catch return self.fail(request, "the run mode sets the speed (real-time or lockstep run)");
        }
        self.respond(request, .{ .factor = hub.speedNow(), .adjustable = !hub.speed_fixed });
    }

    fn watchFigures(self: *Server, request: Request) void {
        const hub = self.acquireWatch(request) orelse return;
        defer self.release();
        const figures = hub.figuresNow();
        // Control's mutex is taken before the server's (`onStop`): not nested.
        const control = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :blk self.control;
        };
        const state: []const u8 = if (control) |c| blk: {
            c.mutex.lockUncancelable(self.io);
            defer c.mutex.unlock(self.io);
            break :blk @tagName(c.state);
        } else "ended";
        self.respond(request, .{
            .emulatedPs = figures.emulated_ps,
            .cycles = figures.cycles,
            .sysclkHz = figures.sysclk_hz,
            .wallRatio = figures.wall_ratio,
            .lagPs = figures.lag_ps,
            .droppedSamples = figures.dropped,
            .subscribed = figures.subscribed,
            .clientConnected = figures.connected,
            .state = state,
        });
    }

    fn controlFlowHistory(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { count: u32 = std.math.maxInt(u32) };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const Entry = struct { cycle: u64, kind: []const u8, source: []const u8, target: []const u8, sourceName: ?[]const u8 = null, targetName: ?[]const u8 = null };
        const Job = struct {
            arena: std.mem.Allocator,
            program: *const Program,
            count: u32,
            entries: ?[]const Entry = null,

            fn name(job: *@This(), address: u22) ?[]const u8 {
                var text: std.Io.Writer.Allocating = .init(job.arena);
                const found = job.program.writeName(&text.writer, address) catch return null;
                return if (found) text.written() else null;
            }

            fn run(job: *@This(), control: *Control) void {
                const ring = control.cpu.history orelse {
                    job.entries = &.{};
                    return;
                };
                const shown = @min(job.count, ring.len());
                const entries = job.arena.alloc(Entry, shown) catch return;
                for (entries, ring.len() - shown..) |*slot, index| {
                    const entry = ring.at(index);
                    slot.* = .{
                        .cycle = entry.cycle,
                        .kind = entry.kind.label(),
                        .source = std.fmt.allocPrint(job.arena, "0x{x:0>6}", .{entry.source}) catch return,
                        .target = std.fmt.allocPrint(job.arena, "0x{x:0>6}", .{entry.target}) catch return,
                        .sourceName = job.name(entry.source),
                        .targetName = job.name(entry.target),
                    };
                }
                job.entries = entries;
            }
        };
        var job: Job = .{ .arena = arena, .program = target.program, .count = arguments.count };
        target.inspect(&job);
        self.respond(request, .{ .entries = job.entries orelse return self.fail(request, "out of memory") });
    }

    /// The run exposes the peripheral instances of `set` to `c2k/peripherals` requests.
    pub fn attachDevice(self: *Server, set: *const device_mod.PeripheralSet) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.peripheral_set = set;
    }

    /// Custom request `c2k/peripherals`: the peripheral instances with a known register table,
    /// `{instances: [{peripheral, instance, base, registers}]}` (`base` as `0x......` word address,
    /// `registers` the count). Needs no stopped CPU.
    fn peripheralList(self: *Server, request: Request) void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const set = self.peripheral_set orelse return self.fail(request, "no device description");
        const list = register_map.groups(arena, set) catch return self.fail(request, "out of memory");
        const Item = struct { peripheral: []const u8, instance: []const u8, base: []const u8, registers: usize };
        const items = arena.alloc(Item, list.len) catch return self.fail(request, "out of memory");
        for (list, items) |group, *item| item.* = .{
            .peripheral = group.peripheral,
            .instance = group.instance,
            .base = std.fmt.allocPrint(arena, "0x{x:0>6}", .{group.base}) catch return self.fail(request, "out of memory"),
            .registers = group.registers.len,
        };
        self.respond(request, .{ .instances = items });
    }

    /// Custom request `c2k/peripheralRegisters` (`instance`): the registers of one instance with their
    /// current values, read without side effects: `{registers: [{name, address, width, value, reset,
    /// readOnly, w1c, writeOnly}]}`, address as `0x......` word address, masks and values as integers.
    fn peripheralRegisters(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { instance: []const u8 };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const set = self.peripheral_set orelse return self.fail(request, "no device description");
        const list = register_map.groups(arena, set) catch return self.fail(request, "out of memory");
        const group = register_map.find(list, arguments.instance) orelse return self.fail(request, "unknown peripheral instance");
        const Item = struct { name: []const u8, address: []const u8, width: u8, value: ?u32, reset: u32, readOnly: u32, w1c: u32, writeOnly: u32 };
        const items = arena.alloc(Item, group.registers.len) catch return self.fail(request, "out of memory");
        for (group.registers, items) |register, *item| item.* = .{
            .name = register.name,
            .address = std.fmt.allocPrint(arena, "0x{x:0>6}", .{group.base + register.offset}) catch return self.fail(request, "out of memory"),
            .width = if (register.width == .w32) 32 else 16,
            .value = null,
            .reset = register.reset,
            .readOnly = register.read_only,
            .w1c = register.w1c,
            .writeOnly = register.write_only,
        };
        const Job = struct {
            group: register_map.Group,
            items: []Item,

            fn run(job: *@This(), control: *Control) void {
                const mem = control.cpu.mem;
                for (job.group.registers, job.items) |register, *item| {
                    const address: u22 = @intCast(job.group.base + register.offset);
                    item.value = if (register.width == .w32)
                        (mem.peek32(address) catch null)
                    else if (mem.peek16(address)) |word| word else |_| null;
                }
            }
        };
        var job: Job = .{ .group = group, .items = items };
        target.inspect(&job);
        self.respond(request, .{ .registers = items });
    }

    fn stackTrace(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { startFrame: u32 = 0, levels: u32 = 0 };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const Job = struct {
            arena: std.mem.Allocator,
            program: *const Program,
            start: u32,
            levels: u32,
            body: ?views.StackTraceBody = null,

            paths: sources.PathMap,

            fn run(job: *@This(), control: *Control) void {
                job.body = views.stackTrace(job.arena, control.cpu, job.program, job.paths, job.start, job.levels) catch null;
            }
        };
        var job: Job = .{ .arena = arena, .program = target.program, .start = arguments.startFrame, .levels = arguments.levels, .paths = self.paths };
        target.inspect(&job);
        self.respond(request, job.body orelse return self.fail(request, "out of memory"));
    }

    fn scopes(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const arguments = self.argumentsOf(request, struct { frameId: u32 }, arena) orelse return;
        const Job = struct {
            inspector: dap_variables.Inspector,
            frame_id: u32,
            list: ?[]const views.Scope = null,

            fn run(job: *@This(), _: *Control) void {
                job.list = job.inspector.scopes(job.frame_id) catch null;
            }
        };
        var job: Job = .{ .inspector = self.inspectorOf(arena, target), .frame_id = arguments.frameId };
        target.inspect(&job);
        self.respond(request, .{ .scopes = job.list orelse return self.fail(request, "out of memory") });
    }

    /// Program variables of `target` (`variables.zig`), for jobs run with
    /// exclusive access to it.
    fn inspectorOf(self: *Server, arena: std.mem.Allocator, target: Target) dap_variables.Inspector {
        return .{ .arena = arena, .handles = &self.handles, .program = target.program, .cpu = target.control.cpu };
    }

    fn variables(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { variablesReference: u32, start: u32 = 0, count: u32 = 0 };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        if (views.Group.of(arguments.variablesReference)) |group| {
            const Job = struct {
                arena: std.mem.Allocator,
                group: views.Group,
                list: ?[]const views.Variable = null,

                fn run(job: *@This(), control: *Control) void {
                    job.list = views.variables(job.arena, control.cpu, job.group) catch null;
                }
            };
            var job: Job = .{ .arena = arena, .group = group };
            target.inspect(&job);
            return self.respond(request, .{ .variables = job.list orelse return self.fail(request, "out of memory") });
        }
        const entry = self.handles.get(arguments.variablesReference) orelse
            return self.respond(request, .{ .variables = &[_]views.Variable{} });
        const Job = struct {
            inspector: dap_variables.Inspector,
            entry: dap_variables.Entry,
            arguments: Arguments,
            list: ?[]const views.Variable = null,

            fn run(job: *@This(), _: *Control) void {
                job.list = job.inspector.variables(job.entry, job.arguments.start, job.arguments.count) catch null;
            }
        };
        var job: Job = .{ .inspector = self.inspectorOf(arena, target), .entry = entry, .arguments = arguments };
        target.inspect(&job);
        self.respond(request, .{ .variables = job.list orelse return self.fail(request, "out of memory") });
    }

    /// `setVariable` and `evaluate` answer.
    const ValueBody = struct {
        value: ?[]const u8 = null,
        result: ?[]const u8 = null,
        type: ?[]const u8 = null,
        variablesReference: u32 = 0,
        memoryReference: ?[]const u8 = null,
        indexedVariables: ?u32 = null,
    };

    fn setVariable(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { variablesReference: u32, name: []const u8, value: []const u8 };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        if (!target.control.isStopped()) return self.fail(request, "the program is running");
        const variable = if (views.Group.of(arguments.variablesReference)) |group| blk: {
            const Job = struct {
                arena: std.mem.Allocator,
                group: views.Group,
                arguments: Arguments,
                result: views.SetError!views.Variable = error.NotWritable,

                fn run(job: *@This(), control: *Control) void {
                    job.result = views.setVariable(job.arena, control.cpu, job.group, job.arguments.name, job.arguments.value);
                }
            };
            var job: Job = .{ .arena = arena, .group = group, .arguments = arguments };
            target.inspect(&job);
            break :blk job.result catch |err| return self.fail(request, switch (err) {
                error.ReadOnly, error.NotWritable => "read-only",
                error.OutOfRange => "value out of range",
                error.InvalidValue => "invalid value",
                error.OutOfMemory => "out of memory",
            });
        } else blk: {
            const entry = self.handles.get(arguments.variablesReference) orelse return self.fail(request, "unknown variables reference");
            const Job = struct {
                inspector: dap_variables.Inspector,
                entry: dap_variables.Entry,
                arguments: Arguments,
                result: dap_variables.Error!views.Variable = error.UnknownName,

                fn run(job: *@This(), _: *Control) void {
                    job.result = job.inspector.setVariable(job.entry, job.arguments.name, job.arguments.value);
                }
            };
            var job: Job = .{ .inspector = self.inspectorOf(arena, target), .entry = entry, .arguments = arguments };
            target.inspect(&job);
            break :blk job.result catch |err| return self.fail(request, expression.errorText(err));
        };
        self.respond(request, ValueBody{
            .value = variable.value,
            .type = variable.type,
            .variablesReference = variable.variablesReference,
            .memoryReference = variable.memoryReference,
            .indexedVariables = variable.indexedVariables,
        });
    }

    /// Watches, hovers and the debug console: one C expression, evaluated in
    /// the frame asked for.
    fn evaluate(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { expression: []const u8, frameId: ?u32 = null };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        if (!target.control.isStopped()) return self.fail(request, "the program is running");
        const Job = struct {
            inspector: dap_variables.Inspector,
            arguments: Arguments,
            result: dap_variables.Error!views.Variable = error.Unreadable,

            fn run(job: *@This(), _: *Control) void {
                job.result = job.inspector.evaluate(job.arguments.frameId, job.arguments.expression);
            }
        };
        var job: Job = .{ .inspector = self.inspectorOf(arena, target), .arguments = arguments };
        target.inspect(&job);
        const variable = job.result catch |err| return self.fail(request, expression.errorText(err));
        self.respond(request, ValueBody{
            .result = variable.value,
            .type = variable.type,
            .variablesReference = variable.variablesReference,
            .memoryReference = variable.memoryReference,
            .indexedVariables = variable.indexedVariables,
        });
    }

    /// Writes a value to the object an expression names (a watch edited in place).
    fn setExpression(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { expression: []const u8, value: []const u8, frameId: ?u32 = null };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        if (!target.control.isStopped()) return self.fail(request, "the program is running");
        const Job = struct {
            inspector: dap_variables.Inspector,
            arguments: Arguments,
            result: dap_variables.Error!views.Variable = error.Unreadable,

            fn run(job: *@This(), _: *Control) void {
                job.result = job.inspector.setExpression(job.arguments.frameId, job.arguments.expression, job.arguments.value);
            }
        };
        var job: Job = .{ .inspector = self.inspectorOf(arena, target), .arguments = arguments };
        target.inspect(&job);
        const variable = job.result catch |err| return self.fail(request, expression.errorText(err));
        self.respond(request, ValueBody{
            .value = variable.value,
            .type = variable.type,
            .variablesReference = variable.variablesReference,
            .memoryReference = variable.memoryReference,
            .indexedVariables = variable.indexedVariables,
        });
    }

    // Emulation thread.

    /// Waits for the client's `launch` / `attach`. Null when the client is
    /// gone. The request stays valid until `started` or `startFailed`.
    pub fn waitStart(self: *Server) ?Start {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) switch (self.phase) {
            .starting => return self.start.?,
            .closed => return null,
            else => self.changed.waitUncancelable(self.io, &self.mutex),
        };
    }

    /// The run could not be built: the client gets `message` and may try
    /// again.
    pub fn startFailed(self: *Server, message: []const u8) void {
        const copy = self.gpa.dupe(u8, message) catch null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.start_error) |old| self.gpa.free(old);
        self.start_error = copy;
        self.start = null;
        self.phase = .initialized;
        self.changed.broadcast(self.io);
    }

    /// The run is built, `control` attached to its CPU, `program` its debug
    /// information. The emulation thread then holds it at entry
    /// (`Control.waitResume(.entry)`) until the client is configured, except
    /// with `run_first`.
    /// `control` and `program` must stay valid until `ended`.
    pub fn started(self: *Server, control: *Control, program: *const Program) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        control.on_stop = .{ .ctx = self, .call = onStop };
        control.breakpoint_filter = .{ .ctx = self, .stops = breakpointStops };
        self.control = control;
        self.program = program;
        self.start = null;
        // Without a client to configure it, the run is not held at entry.
        self.phase = if (self.run_first) .configured else .started;
        self.changed.broadcast(self.io);
    }

    /// Paced runs: the DAP threads go to `cpus` (the host I/O cores), away
    /// from the emulation core.
    pub fn placeThreads(self: *Server, cpus: affinity.CpuSet) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.io_cpus = cpus;
    }

    /// The run is over: `exited` and `terminated` events. `control` is no
    /// longer used afterwards.
    pub fn ended(self: *Server, exit_code: u32) void {
        // Before the phase changes: a `disconnect` waiting for the end is
        // answered after these events.
        if (self.phaseNow() != .closed) {
            self.sendEvent("exited", .{ .exitCode = exit_code });
            self.sendEvent("terminated", null);
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.control) |control| {
            control.on_stop = null;
            control.breakpoint_filter = null;
        }
        self.control = null;
        self.program = null;
        self.hub = null;
        self.sampler = null;
        self.pin_inputs = null;
        self.can_ui = null;
        if (self.phase != .closed) self.phase = .ended;
        self.changed.broadcast(self.io);
        // Requests under way finish with the run over (`Control.exit`
        // runs their jobs and stops waiting).
        while (self.users != 0) self.changed.waitUncancelable(self.io, &self.mutex);
    }

    /// Called by `Control` with its mutex held.
    fn onStop(ctx: *anyopaque, control: *Control) void {
        const self: *Server = @ptrCast(@alignCast(ctx));
        const stop = control.stop.?;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.terminating) return;
        }
        var description: [48]u8 = undefined;
        var hit: [max_hit_ids]u32 = undefined;
        const body: StoppedBody = switch (stop) {
            // Reported by `configurationDone` when asked for.
            .entry => return,
            .pause => .{ .reason = "pause" },
            .step => .{ .reason = "step" },
            .breakpoint => |addr| blk: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                const hit_addr = self.hit_addr;
                self.hit_addr = null;
                // Else the end of `next` / `stepOut` (temporary breakpoint),
                // where a user breakpoint did not stop.
                if (hit_addr != addr or self.hit_len == 0) break :blk .{ .reason = "step" };
                @memcpy(hit[0..self.hit_len], self.hit_ids[0..self.hit_len]);
                break :blk .{ .reason = Breakpoint.reason(self.hit_kind), .hitBreakpointIds = hit[0..self.hit_len] };
            },
            .watchpoint => |access| blk: {
                const text = std.fmt.bufPrint(&description, "{s} at 0x{x:0>6}", .{ @tagName(access.access), access.addr }) catch unreachable;
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (access.index < self.data_breakpoints.items.len) {
                    hit[0] = self.data_breakpoints.items[access.index].id;
                    break :blk .{ .reason = "data breakpoint", .description = text, .hitBreakpointIds = hit[0..1] };
                }
                break :blk .{ .reason = "data breakpoint", .description = text };
            },
            .software_breakpoint => .{ .reason = "breakpoint", .description = "ESTOP" },
            .exception => |exception| blk: {
                const text = switch (exception) {
                    .illegal_instruction => "illegal instruction",
                    .nmi => "NMI",
                    .watchdog_reset => "watchdog reset",
                };
                break :blk .{ .reason = "exception", .description = text, .text = text };
            },
        };
        self.sendEvent("stopped", body);
    }

    const StoppedBody = struct {
        reason: []const u8,
        description: ?[]const u8 = null,
        text: ?[]const u8 = null,
        threadId: u32 = thread_id,
        allThreadsStopped: bool = true,
        hitBreakpointIds: ?[]const u32 = null,
    };

    // Any thread.

    /// Text written to it reaches the client as `output` events, one per
    /// flush (or full buffer).
    pub const OutputWriter = struct {
        server: *Server,
        /// DAP output category: `stdout`, `stderr`, `console`.
        category: []const u8,
        interface: Io.Writer,
        /// Also gets the text, flushed with each event (the terminal of a run
        /// that clients attach to now and then).
        mirror: ?*Io.Writer = null,

        pub fn init(server: *Server, category: []const u8, buffer: []u8) OutputWriter {
            return .{ .server = server, .category = category, .interface = .{
                .buffer = buffer,
                .vtable = &.{ .drain = drain },
            } };
        }

        fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
            const self: *OutputWriter = @alignCast(@fieldParentPtr("interface", w));
            self.emit(w.buffered());
            w.end = 0;
            var consumed: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| {
                self.emit(bytes);
                consumed += bytes.len;
            }
            const pattern = data[data.len - 1];
            for (0..splat) |_| {
                self.emit(pattern);
                consumed += pattern.len;
            }
            return consumed;
        }

        fn emit(self: *OutputWriter, text: []const u8) void {
            if (text.len == 0) return;
            if (self.mirror) |mirror| {
                mirror.writeAll(text) catch {};
                mirror.flush() catch {};
            }
            self.server.sendEvent("output", .{ .category = self.category, .output = text });
        }
    };

    /// Sends an event. Write failures end the session (`broken`); output to
    /// a client that is gone, or between clients, is dropped.
    pub fn sendEvent(self: *Server, event: []const u8, body: anytype) void {
        if (self.broken.load(.acquire)) return;
        var message: Io.Writer.Allocating = .init(self.gpa);
        defer message.deinit();
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        if (self.writer == null) return;
        protocol.encodeEvent(&message.writer, self.takeSeq(), event, body) catch return self.markBroken();
        self.writeLocked(message.written());
    }

    fn respond(self: *Server, request: Request, body: anytype) void {
        self.sendResponse(request, .success, body);
    }

    fn fail(self: *Server, request: Request, message: []const u8) void {
        self.sendResponse(request, .{ .failure = message }, null);
    }

    fn sendResponse(self: *Server, request: Request, outcome: protocol.Outcome, body: anytype) void {
        if (self.broken.load(.acquire)) return;
        var message: Io.Writer.Allocating = .init(self.gpa);
        defer message.deinit();
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        if (self.writer == null) return;
        protocol.encodeResponse(&message.writer, self.takeSeq(), request, outcome, body) catch return self.markBroken();
        self.writeLocked(message.written());
    }

    /// With `write_mutex` held.
    fn takeSeq(self: *Server) u32 {
        const seq = self.next_seq;
        self.next_seq += 1;
        return seq;
    }

    /// With `write_mutex` held.
    fn writeLocked(self: *Server, message: []const u8) void {
        protocol.writeMessage(self.writer.?, message) catch self.markBroken();
    }

    fn markBroken(self: *Server) void {
        self.broken.store(true, .release);
    }
};

/// Clients of a `detachable` server on a TCP port: an accept thread takes
/// them one at a time, each served on a thread of its own; one connecting
/// while another is served is turned away (its connection closed).
pub const Clients = struct {
    io: Io,
    server: *Server,
    listener: *transport.Listener,
    accept_thread: ?std.Thread = null,
    stop_requested: std.atomic.Value(bool) = .init(false),
    busy: std.atomic.Value(bool) = .init(false),
    /// Thread of the client served last (accept thread, then `stop`).
    serving_thread: ?std.Thread = null,
    /// Guards `current`.
    mutex: Io.Mutex = .init,
    /// Stream of the client being served.
    current: ?Io.net.Stream = null,

    pub fn start(self: *Clients) !void {
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    }

    fn acceptLoop(self: *Clients) void {
        while (true) {
            const stream = self.listener.accept(self.io) catch return;
            if (self.stop_requested.load(.acquire)) {
                stream.close(self.io);
                return;
            }
            if (self.busy.load(.acquire)) {
                stream.close(self.io);
                continue;
            }
            if (self.serving_thread) |thread| thread.join();
            self.serving_thread = null;
            self.busy.store(true, .release);
            self.mutex.lockUncancelable(self.io);
            self.current = stream;
            self.mutex.unlock(self.io);
            self.serving_thread = std.Thread.spawn(.{}, serveClient, .{ self, stream }) catch {
                self.mutex.lockUncancelable(self.io);
                self.current = null;
                self.mutex.unlock(self.io);
                stream.close(self.io);
                self.busy.store(false, .release);
                continue;
            };
        }
    }

    fn serveClient(self: *Clients, stream: Io.net.Stream) void {
        var connection: transport.Connection = undefined;
        connection.initTcp(self.io, stream);
        self.server.serveConnection(connection.reader(), connection.writer());
        self.mutex.lockUncancelable(self.io);
        self.current = null;
        self.mutex.unlock(self.io);
        connection.close(self.io);
        self.busy.store(false, .release);
    }

    /// The run is over: the client still connected is let go, no other one
    /// is taken.
    pub fn stop(self: *Clients) void {
        const accept_thread = self.accept_thread orelse return;
        self.accept_thread = null;
        self.stop_requested.store(true, .release);
        self.shutdownCurrent();
        // Unblocks `accept`.
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(self.listener.port()) };
        if (address.connect(self.io, .{ .mode = .stream })) |poke| poke.close(self.io) else |_| {}
        accept_thread.join();
        // A client taken while stopping.
        self.shutdownCurrent();
        if (self.serving_thread) |thread| thread.join();
        self.serving_thread = null;
    }

    fn shutdownCurrent(self: *Clients) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.current) |stream| stream.shutdown(self.io, .both) catch {};
    }
};

// Tests.

const testing = std.testing;
const memory = @import("../../memory.zig");
const cpu_mod = @import("../../cpu.zig");
const loader = @import("../../loader.zig");
const peripherals = @import("../../peripherals.zig");
const test_device = &@import("../../device/root.zig").f28p65x;

/// Scripted DAP client over TCP.
const Client = struct {
    stream: Io.net.Stream,
    in: Io.net.Stream.Reader,
    out: Io.net.Stream.Writer,
    in_buffer: [4096]u8 = undefined,
    out_buffer: [4096]u8 = undefined,
    seq: u32 = 1,
    /// Messages received, in order.
    arena: std.heap.ArenaAllocator,

    fn connect(self: *Client, port: u16) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        self.stream = try address.connect(testing.io, .{ .mode = .stream });
        self.in = .init(self.stream, testing.io, &self.in_buffer);
        self.out = .init(self.stream, testing.io, &self.out_buffer);
        self.arena = .init(testing.allocator);
    }

    fn deinit(self: *Client) void {
        self.stream.close(testing.io);
        self.arena.deinit();
    }

    fn request(self: *Client, command: []const u8, arguments: anytype) !u32 {
        const seq = self.seq;
        self.seq += 1;
        const body = try json.Stringify.valueAlloc(testing.allocator, .{
            .seq = seq,
            .type = "request",
            .command = command,
            .arguments = arguments,
        }, .{});
        defer testing.allocator.free(body);
        try protocol.writeMessage(&self.out.interface, body);
        return seq;
    }

    /// Next message.
    fn next(self: *Client) !json.ObjectMap {
        const bytes = try protocol.readMessage(&self.in.interface, self.arena.allocator());
        const value = try json.parseFromSliceLeaky(json.Value, self.arena.allocator(), bytes, .{});
        return value.object;
    }

    /// Next message, which must be the response to `seq`; skips `output`
    /// events. Returns its success.
    fn response(self: *Client, seq: u32) !json.ObjectMap {
        while (true) {
            const message = try self.next();
            if (isEvent(message, "output")) continue;
            try testing.expectEqualStrings("response", message.get("type").?.string);
            try testing.expectEqual(@as(i64, seq), message.get("request_seq").?.integer);
            return message;
        }
    }

    fn event(self: *Client, name: []const u8) !json.ObjectMap {
        while (true) {
            const message = try self.next();
            if (isEvent(message, "output") and !std.mem.eql(u8, name, "output")) continue;
            try testing.expect(isEvent(message, name));
            return message;
        }
    }

    fn isEvent(message: json.ObjectMap, name: []const u8) bool {
        return std.mem.eql(u8, message.get("type").?.string, "event") and
            std.mem.eql(u8, message.get("event").?.string, name);
    }
};

/// Programs the test emulation thread can launch.
const test_programs = [_]struct { name: []const u8, elf: []const u8 }{
    .{ .name = "led_blink.out", .elf = @embedFile("led_blink_elf") },
    .{ .name = "int_math.out", .elf = @embedFile("int_math_elf") },
};

/// Test emulation thread: runs the program of the launch request (one of
/// `test_programs`) with a debugger for its `max_cycles`.
fn testEmulation(server: *Server) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const max_cycles, const program_name, const elf_bytes, const history_len = while (true) {
        const start = server.waitStart() orelse return;
        const Arguments = struct { program: []const u8, max_cycles: u64, history: u32 = 0 };
        const arguments = start.request.parseArguments(Arguments, arena) catch {
            server.startFailed("invalid arguments");
            continue;
        };
        const found = for (test_programs) |candidate| {
            if (std.mem.eql(u8, arguments.program, candidate.name)) break candidate;
        } else {
            server.startFailed(std.fmt.allocPrint(arena, "{s}: no such file", .{arguments.program}) catch "no such file");
            continue;
        };
        break .{ arguments.max_cycles, found.name, found.elf, arguments.history };
    };
    var image = try loader.Image.parse(arena, program_name, elf_bytes, null);
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: peripherals.Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    try image.load(&mem);
    var cpu = cpu_mod.Cpu.init(&mem, try image.entryPoint(.auto, test_device.flash_entry));
    var history = try @import("../history.zig").History.init(arena, @max(history_len, 2));
    if (history_len != 0) cpu.enableHistory(&history);
    var control: Control = .init(arena, testing.io, &cpu);
    try control.attach();
    var output_buffer: [64]u8 = undefined;
    var output: Server.OutputWriter = .init(server, "stdout", &output_buffer);
    var program = try Program.init(testing.allocator, &.{&image.elf.?});
    defer program.deinit(testing.allocator);
    server.attachDevice(&test_device.peripherals);
    server.started(&control, &program);

    var running = try control.waitResume(.entry);
    while (running and cpu.cycles < max_cycles) {
        if (control.betweenSlices()) |stop| {
            running = try control.waitResume(stop);
            continue;
        }
        if (try control.runSlice(@min(cpu.cycles + 100_000, max_cycles))) |stop| running = try control.waitResume(stop);
    }
    try output.interface.print("stopped after {d} cycles\n", .{cpu.cycles});
    try output.interface.flush();
    control.exit();
    server.ended(0);
}

const Session = struct {
    listener: transport.Listener,
    server: Server,
    connection: transport.Connection,
    dap_thread: std.Thread,
    emulation_thread: std.Thread,
    emulation_result: anyerror!void = {},

    fn start(self: *Session) !u16 {
        self.listener = try .open(testing.io, 0);
        self.dap_thread = try .spawn(.{}, serveOne, .{self});
        return self.listener.port();
    }

    fn serveOne(self: *Session) void {
        const stream = self.listener.accept(testing.io) catch return;
        self.connection.initTcp(testing.io, stream);
        self.server = .init(testing.allocator, testing.io, self.connection.reader(), self.connection.writer(), .launch);
        self.emulation_thread = std.Thread.spawn(.{}, emulate, .{self}) catch return;
        self.server.serve();
        self.emulation_thread.join();
        self.connection.close(testing.io);
        self.server.deinit();
    }

    fn emulate(self: *Session) void {
        self.emulation_result = testEmulation(&self.server);
    }

    fn finish(self: *Session) !void {
        self.dap_thread.join();
        self.listener.close(testing.io);
        try self.emulation_result;
    }
};

test "scripted client: launch an example, run it to the end, exited and terminated" {
    var session: Session = undefined;
    session.emulation_result = {};
    const port = try session.start();
    var client: Client = undefined;
    try client.connect(port);
    defer client.deinit();

    const init_seq = try client.request("initialize", .{ .adapterID = "c2kemu" });
    const capabilities = try client.response(init_seq);
    try testing.expect(capabilities.get("success").?.bool);
    try testing.expect(capabilities.get("body").?.object.get("supportsConfigurationDoneRequest").?.bool);

    // A missing program is reported, and the client may launch again.
    const bad_seq = try client.request("launch", .{ .program = "missing.out", .max_cycles = 1 });
    const bad = try client.response(bad_seq);
    try testing.expect(!bad.get("success").?.bool);
    try testing.expectEqualStrings("missing.out: no such file", bad.get("message").?.string);

    const launch_seq = try client.request("launch", .{ .program = "led_blink.out", .max_cycles = 300_000 });
    try testing.expect((try client.response(launch_seq)).get("success").?.bool);
    _ = try client.event("initialized");
    const done_seq = try client.request("configurationDone", null);
    try testing.expect((try client.response(done_seq)).get("success").?.bool);

    const output = try client.event("output");
    try testing.expectEqualStrings("stopped after 300000 cycles\n", output.get("body").?.object.get("output").?.string);
    const exited = try client.event("exited");
    try testing.expectEqual(0, exited.get("body").?.object.get("exitCode").?.integer);
    _ = try client.event("terminated");
    const disconnect_seq = try client.request("disconnect", null);
    try testing.expect((try client.response(disconnect_seq)).get("success").?.bool);
    try session.finish();
}

test "scripted client: stop on entry, then disconnect ends the run" {
    var session: Session = undefined;
    session.emulation_result = {};
    const port = try session.start();
    var client: Client = undefined;
    try client.connect(port);
    defer client.deinit();

    _ = try client.response(try client.request("initialize", .{ .adapterID = "c2kemu" }));
    // `attach` does not match a server started without a program.
    try testing.expect(!(try client.response(try client.request("attach", .{ .stop_on_entry = false }))).get("success").?.bool);
    const launch_seq = try client.request("launch", .{ .program = "led_blink.out", .max_cycles = 1_000_000_000, .stop_on_entry = true });
    try testing.expect((try client.response(launch_seq)).get("success").?.bool);
    _ = try client.event("initialized");
    _ = try client.response(try client.request("configurationDone", null));
    const stopped = try client.event("stopped");
    try testing.expectEqualStrings("entry", stopped.get("body").?.object.get("reason").?.string);

    const disconnect_seq = try client.request("disconnect", .{ .terminateDebuggee = true });
    _ = try client.event("exited");
    _ = try client.event("terminated");
    try testing.expect((try client.response(disconnect_seq)).get("success").?.bool);
    try session.finish();
}

/// Body of a successful response to `seq` (empty when it has none).
fn successBody(client: *Client, seq: u32) !json.ObjectMap {
    const message = try client.response(seq);
    if (!message.get("success").?.bool) {
        std.debug.print("request failed: {s}\n", .{message.get("message").?.string});
        return error.TestUnexpectedResult;
    }
    if (message.get("body")) |body| return body.object;
    return try .init(client.arena.allocator(), &.{}, &.{});
}

test "scripted client: control-flow history shows the call to main" {
    var session: Session = undefined;
    session.emulation_result = {};
    const port = try session.start();
    var client: Client = undefined;
    try client.connect(port);
    defer client.deinit();

    _ = try successBody(&client, try client.request("initialize", .{ .adapterID = "c2kemu" }));
    _ = try successBody(&client, try client.request("launch", .{ .program = "led_blink.out", .max_cycles = 100_000_000, .history = 64 }));
    _ = try client.event("initialized");
    _ = try successBody(&client, try client.request("setInstructionBreakpoints", .{
        .breakpoints = .{.{ .instructionReference = "main" }},
    }));
    _ = try successBody(&client, try client.request("configurationDone", null));
    _ = try client.event("stopped");

    const body = try successBody(&client, try client.request("c2k/controlFlowHistory", .{ .count = 4 }));
    const entries = body.get("entries").?.array.items;
    try testing.expect(entries.len != 0 and entries.len <= 4);
    const last = entries[entries.len - 1].object;
    try testing.expectEqualStrings("call", last.get("kind").?.string);
    try testing.expectEqualStrings("main", last.get("targetName").?.string);

    const disconnect_seq = try client.request("disconnect", .{ .terminateDebuggee = true });
    _ = try client.event("exited");
    _ = try client.event("terminated");
    try testing.expect((try client.response(disconnect_seq)).get("success").?.bool);
    try session.finish();
}

test "scripted client: instruction breakpoint, registers, memory, disassembly, step, data breakpoint" {
    var session: Session = undefined;
    session.emulation_result = {};
    const port = try session.start();
    var client: Client = undefined;
    try client.connect(port);
    defer client.deinit();

    const capabilities = try successBody(&client, try client.request("initialize", .{ .adapterID = "c2kemu" }));
    try testing.expect(capabilities.get("supportsInstructionBreakpoints").?.bool);
    try testing.expect(capabilities.get("supportsDisassembleRequest").?.bool);
    _ = try successBody(&client, try client.request("launch", .{ .program = "led_blink.out", .max_cycles = 100_000_000 }));
    _ = try client.event("initialized");

    // Breakpoint on `main`, by name.
    const set = try successBody(&client, try client.request("setInstructionBreakpoints", .{
        .breakpoints = .{.{ .instructionReference = "main" }},
    }));
    const breakpoint = set.get("breakpoints").?.array.items[0].object;
    try testing.expect(breakpoint.get("verified").?.bool);
    const main_ref = breakpoint.get("instructionReference").?.string;
    _ = try successBody(&client, try client.request("configurationDone", null));
    const stopped = (try client.event("stopped")).get("body").?.object;
    try testing.expectEqualStrings("instruction breakpoint", stopped.get("reason").?.string);
    try testing.expectEqual(breakpoint.get("id").?.integer, stopped.get("hitBreakpointIds").?.array.items[0].integer);

    const threads = try successBody(&client, try client.request("threads", null));
    try testing.expectEqual(1, threads.get("threads").?.array.items.len);
    const trace = try successBody(&client, try client.request("stackTrace", .{ .threadId = 1 }));
    const top = trace.get("stackFrames").?.array.items[0].object;
    try testing.expectEqualStrings("main", top.get("name").?.string);
    try testing.expectEqualStrings(main_ref, top.get("instructionPointerReference").?.string);

    // Registers: PC on `main`.
    const scopes = try successBody(&client, try client.request("scopes", .{ .frameId = top.get("id").?.integer }));
    const scope_list = scopes.get("scopes").?.array.items;
    try testing.expectEqual(3, scope_list.len);
    const registers = scope_list[2].object;
    try testing.expectEqualStrings("Registers", registers.get("name").?.string);
    const groups = try successBody(&client, try client.request("variables", .{ .variablesReference = registers.get("variablesReference").?.integer }));
    const core_group = groups.get("variables").?.array.items[0].object;
    try testing.expectEqualStrings("Core", core_group.get("name").?.string);
    const core = try successBody(&client, try client.request("variables", .{ .variablesReference = core_group.get("variablesReference").?.integer }));
    const pc = for (core.get("variables").?.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("name").?.string, "PC")) break item.object;
    } else return error.TestUnexpectedResult;
    try testing.expectEqualStrings(main_ref, pc.get("value").?.string);

    // Code around PC: the instruction words read back as memory.
    const disassembly = try successBody(&client, try client.request("disassemble", .{
        .memoryReference = main_ref,
        .instructionOffset = -2,
        .instructionCount = 5,
    }));
    const lines = disassembly.get("instructions").?.array.items;
    try testing.expectEqual(5, lines.len);
    const at_pc = lines[2].object;
    try testing.expectEqualStrings(main_ref, at_pc.get("address").?.string);
    try testing.expectEqualStrings("main", at_pc.get("symbol").?.string);
    const memory_body = try successBody(&client, try client.request("readMemory", .{ .memoryReference = main_ref, .count = 2 }));
    try testing.expectEqualStrings(main_ref, memory_body.get("address").?.string);
    var word: [2]u8 = undefined;
    try std.base64.standard.Decoder.decode(&word, memory_body.get("data").?.string);
    var opcode: [4]u8 = undefined;
    _ = try std.fmt.bufPrint(&opcode, "{x:0>4}", .{std.mem.readInt(u16, &word, .little)});
    try testing.expect(std.mem.startsWith(u8, at_pc.get("instructionBytes").?.string, &opcode));

    // One instruction further.
    _ = try successBody(&client, try client.request("stepInstruction", .{ .threadId = 1 }));
    try testing.expectEqualStrings("step", (try client.event("stopped")).get("body").?.object.get("reason").?.string);
    const stepped = try successBody(&client, try client.request("stackTrace", .{ .threadId = 1 }));
    try testing.expectEqualStrings(
        lines[3].object.get("address").?.string,
        stepped.get("stackFrames").?.array.items[0].object.get("instructionPointerReference").?.string,
    );

    // Writes to the GPIO data registers (LED toggle).
    _ = try successBody(&client, try client.request("setInstructionBreakpoints", .{ .breakpoints = .{} }));
    const info = try successBody(&client, try client.request("dataBreakpointInfo", .{ .name = "0x7F00", .asAddress = true, .bytes = 128 }));
    const data_id = info.get("dataId").?.string;
    try testing.expectEqualStrings("0x007f00/64", data_id);
    const data_set = try successBody(&client, try client.request("setDataBreakpoints", .{
        .breakpoints = .{.{ .dataId = data_id, .accessType = "write" }},
    }));
    const data_point = data_set.get("breakpoints").?.array.items[0].object;
    try testing.expect(data_point.get("verified").?.bool);
    _ = try successBody(&client, try client.request("continue", .{ .threadId = 1 }));
    const watched = (try client.event("stopped")).get("body").?.object;
    try testing.expectEqualStrings("data breakpoint", watched.get("reason").?.string);
    try testing.expectEqual(data_point.get("id").?.integer, watched.get("hitBreakpointIds").?.array.items[0].integer);

    const disconnect_seq = try client.request("disconnect", null);
    _ = try client.event("exited");
    _ = try client.event("terminated");
    _ = try successBody(&client, disconnect_seq);
    try session.finish();
}

/// First frame of a `stackTrace` answer.
fn topFrame(client: *Client) !json.ObjectMap {
    const trace = try successBody(client, try client.request("stackTrace", .{ .threadId = 1 }));
    return trace.get("stackFrames").?.array.items[0].object;
}

/// Runs a step request and returns the top frame where it stopped.
fn stepAndLocate(client: *Client, command: []const u8) !json.ObjectMap {
    _ = try successBody(client, try client.request(command, .{ .threadId = 1 }));
    try testing.expectEqualStrings("step", (try client.event("stopped")).get("body").?.object.get("reason").?.string);
    return topFrame(client);
}

test "scripted client: source breakpoints, conditions and log points, line steps, backtrace" {
    // Build directory of `main.c`, mapped to another one for the editor.
    var image = try @import("../../elf.zig").Elf.parse(testing.allocator, @embedFile("led_blink_elf"));
    defer image.deinit(testing.allocator);
    var program = try Program.init(testing.allocator, &.{&image});
    defer program.deinit(testing.allocator);
    const build_main = program.sources[program.findSource("main.c").?];
    const build_dir = build_main[0 .. std.mem.lastIndexOfScalar(u8, build_main, '/').?];
    const local_main = "/local/led_blink/main.c";

    var session: Session = undefined;
    session.emulation_result = {};
    const port = try session.start();
    var client: Client = undefined;
    try client.connect(port);
    defer client.deinit();

    const capabilities = try successBody(&client, try client.request("initialize", .{ .adapterID = "c2kemu" }));
    try testing.expect(capabilities.get("supportsConditionalBreakpoints").?.bool);
    try testing.expect(capabilities.get("supportsFunctionBreakpoints").?.bool);
    try testing.expectEqual(3, capabilities.get("exceptionBreakpointFilters").?.array.items.len);
    var source_map: json.ObjectMap = .empty;
    try source_map.put(client.arena.allocator(), build_dir, .{ .string = "/local/led_blink" });
    _ = try successBody(&client, try client.request("launch", .{
        .program = "led_blink.out",
        .max_cycles = 100_000_000,
        .sourceMap = json.Value{ .object = source_map },
    }));
    _ = try client.event("initialized");

    // Line 20: second hit only (never). Line 21: log point. Line 22 (blank):
    // moved to line 23.
    const set = try successBody(&client, try client.request("setBreakpoints", .{
        .source = .{ .path = local_main },
        .breakpoints = .{
            .{ .line = 20, .hitCondition = "2" },
            .{ .line = 21, .logMessage = "clock {$sp > 0}" },
            .{ .line = 22 },
        },
    }));
    const placed = set.get("breakpoints").?.array.items;
    try testing.expectEqual(3, placed.len);
    for (placed) |item| try testing.expect(item.object.get("verified").?.bool);
    const line_23 = placed[2].object;
    try testing.expectEqual(23, line_23.get("line").?.integer);
    try testing.expectEqualStrings(local_main, line_23.get("source").?.object.get("path").?.string);
    const unknown_file = try successBody(&client, try client.request("setBreakpoints", .{
        .source = .{ .path = "/local/absent.c" },
        .breakpoints = .{.{ .line = 1 }},
    }));
    try testing.expect(!unknown_file.get("breakpoints").?.array.items[0].object.get("verified").?.bool);

    // `SysCtl_delay` runs during `SysCtl_setClock` (line 21), with short delays.
    const functions = try successBody(&client, try client.request("setFunctionBreakpoints", .{
        .breakpoints = .{ .{ .name = "SysCtl_delay", .condition = "$acc > 1000000" }, .{ .name = "no_such_function" } },
    }));
    const function_points = functions.get("breakpoints").?.array.items;
    try testing.expect(function_points[0].object.get("verified").?.bool);
    try testing.expect(!function_points[1].object.get("verified").?.bool);
    const exceptions = try successBody(&client, try client.request("setExceptionBreakpoints", .{ .filters = .{ "illegal_instruction", "bogus" } }));
    try testing.expect(exceptions.get("breakpoints").?.array.items[0].object.get("verified").?.bool);
    try testing.expect(!exceptions.get("breakpoints").?.array.items[1].object.get("verified").?.bool);

    _ = try successBody(&client, try client.request("configurationDone", null));
    const logged = (try client.event("output")).get("body").?.object;
    try testing.expectEqualStrings("console", logged.get("category").?.string);
    try testing.expectEqualStrings("clock 1\n", logged.get("output").?.string);
    const stopped = (try client.event("stopped")).get("body").?.object;
    try testing.expectEqualStrings("breakpoint", stopped.get("reason").?.string);
    try testing.expectEqual(line_23.get("id").?.integer, stopped.get("hitBreakpointIds").?.array.items[0].integer);

    var top = try topFrame(&client);
    try testing.expectEqualStrings("main", top.get("name").?.string);
    try testing.expectEqualStrings(local_main, top.get("source").?.object.get("path").?.string);
    try testing.expectEqual(23, top.get("line").?.integer);

    // Into `GPIO_setPadConfig` (gpio.c), past its prologue; main below it,
    // on the call.
    top = try stepAndLocate(&client, "stepIn");
    try testing.expectEqualStrings("GPIO_setPadConfig", top.get("name").?.string);
    try testing.expectEqualStrings("gpio.c", top.get("source").?.object.get("name").?.string);
    try testing.expectEqual(150, top.get("line").?.integer);
    const trace = try successBody(&client, try client.request("stackTrace", .{ .threadId = 1 }));
    const caller = trace.get("stackFrames").?.array.items[1].object;
    try testing.expectEqualStrings("main", caller.get("name").?.string);
    try testing.expectEqual(23, caller.get("line").?.integer);

    // Out, back in main after the call.
    top = try stepAndLocate(&client, "stepOut");
    try testing.expectEqualStrings("main", top.get("name").?.string);
    const after_call = top.get("line").?.integer;
    try testing.expect(after_call == 23 or after_call == 24);

    // Over the calls of lines 24 and 25, to the loop.
    if (after_call == 23) top = try stepAndLocate(&client, "next");
    try testing.expectEqual(24, top.get("line").?.integer);
    top = try stepAndLocate(&client, "next");
    try testing.expectEqual(25, top.get("line").?.integer);
    top = try stepAndLocate(&client, "next");
    try testing.expectEqualStrings("main", top.get("name").?.string);
    try testing.expectEqual(29, top.get("line").?.integer);

    // Instruction granularity: one instruction, still on line 29.
    const before = top.get("instructionPointerReference").?.string;
    _ = try successBody(&client, try client.request("stepIn", .{ .threadId = 1, .granularity = "instruction" }));
    _ = try client.event("stopped");
    top = try topFrame(&client);
    try testing.expect(!std.mem.eql(u8, before, top.get("instructionPointerReference").?.string));
    try testing.expectEqual(29, top.get("line").?.integer);

    const disconnect_seq = try client.request("disconnect", null);
    _ = try client.event("exited");
    _ = try client.event("terminated");
    _ = try successBody(&client, disconnect_seq);
    try session.finish();
}

/// Variable `name` of a `variables` answer.
fn variableNamed(client: *Client, reference: i64, name: []const u8) !json.ObjectMap {
    const body = try successBody(client, try client.request("variables", .{ .variablesReference = reference }));
    for (body.get("variables").?.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("name").?.string, name)) return item.object;
    }
    std.debug.print("no variable {s}\n", .{name});
    return error.TestUnexpectedResult;
}

/// `variablesReference` of scope `name` of frame `frame_id`.
fn scopeNamed(client: *Client, frame_id: i64, name: []const u8) !i64 {
    const body = try successBody(client, try client.request("scopes", .{ .frameId = frame_id }));
    for (body.get("scopes").?.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("name").?.string, name)) return item.object.get("variablesReference").?.integer;
    }
    return error.TestUnexpectedResult;
}

/// `result` of an `evaluate` request in the innermost frame.
fn evaluateText(client: *Client, text: []const u8, context: []const u8) ![]const u8 {
    const body = try successBody(client, try client.request("evaluate", .{ .expression = text, .frameId = 1, .context = context }));
    return body.get("result").?.string;
}

test "scripted client: locals, globals, struct members, watches, setVariable" {
    var session: Session = undefined;
    session.emulation_result = {};
    const port = try session.start();
    var client: Client = undefined;
    try client.connect(port);
    defer client.deinit();

    const capabilities = try successBody(&client, try client.request("initialize", .{ .adapterID = "c2kemu" }));
    try testing.expect(capabilities.get("supportsSetVariable").?.bool);
    try testing.expect(capabilities.get("supportsEvaluateForHovers").?.bool);
    _ = try successBody(&client, try client.request("launch", .{ .program = "int_math.out", .max_cycles = 200_000_000 }));
    _ = try client.event("initialized");
    // `SysCtl_setClock(config)`, called by `Board_init` in `main` once
    // `int_results.done` is 0xFFFFFFFF; then `SysCtl_delay` once the results
    // are ready (`int_results.done == 1`).
    _ = try successBody(&client, try client.request("setFunctionBreakpoints", .{
        .breakpoints = .{ .{ .name = "SysCtl_setClock" }, .{ .name = "SysCtl_delay", .condition = "int_results.done == 1" } },
    }));
    _ = try successBody(&client, try client.request("configurationDone", null));
    _ = try client.event("stopped");

    // At entry the parameter is in ACC; one line further, spilled to the stack.
    const config = try evaluateText(&client, "config", "watch");
    try testing.expectEqualStrings(try evaluateText(&client, "$acc", "repl"), config);
    try testing.expectEqualStrings("4294967295", try evaluateText(&client, "int_results.done", "watch"));
    var top = try stepAndLocate(&client, "next");
    try testing.expectEqualStrings("SysCtl_setClock", top.get("name").?.string);
    const locals = try scopeNamed(&client, top.get("id").?.integer, "Locals");
    const local_config = try variableNamed(&client, locals, "config");
    try testing.expectEqualStrings(config, local_config.get("value").?.string);
    try testing.expectEqualStrings("uint32_t", local_config.get("type").?.string);
    try testing.expectEqualStrings("config", local_config.get("evaluateName").?.string);
    // The caller's frame has its own scopes, without registers.
    const trace = try successBody(&client, try client.request("stackTrace", .{ .threadId = 1 }));
    const caller_id = trace.get("stackFrames").?.array.items[1].object.get("id").?.integer;
    const caller_scopes = try successBody(&client, try client.request("scopes", .{ .frameId = caller_id }));
    try testing.expectEqual(2, caller_scopes.get("scopes").?.array.items.len);

    // Second stop, results ready: the watch reads the new value.
    _ = try successBody(&client, try client.request("setFunctionBreakpoints", .{
        .breakpoints = .{.{ .name = "SysCtl_delay", .condition = "int_results.done == 1" }},
    }));
    _ = try successBody(&client, try client.request("continue", .{ .threadId = 1 }));
    try testing.expectEqualStrings("function breakpoint", (try client.event("stopped")).get("body").?.object.get("reason").?.string);
    try testing.expectEqualStrings("1", try evaluateText(&client, "int_results.done", "watch"));
    // Slots 1 and 2: `in_x[2] * 100`, `in_x[1] * in_u`.
    try testing.expectEqualStrings("300100", try evaluateText(&client, "int_results.value[1]", "hover"));
    try testing.expectEqualStrings("1", try evaluateText(&client, "int_results.value[2] == (uint32_t)(in_x[1] * (long)in_u)", "repl"));

    // Globals: an array and a structure, expanded.
    const globals = try scopeNamed(&client, 1, "Globals");
    const in_x = try variableNamed(&client, globals, "in_x");
    try testing.expectEqualStrings("{120, -45, 3001, -32768, 77, 9}", in_x.get("value").?.string);
    try testing.expectEqualStrings("-45", (try variableNamed(&client, in_x.get("variablesReference").?.integer, "[1]")).get("value").?.string);
    const results = try variableNamed(&client, globals, "int_results");
    const results_ref = results.get("variablesReference").?.integer;
    const done = try variableNamed(&client, results_ref, "done");
    try testing.expectEqualStrings("1", done.get("value").?.string);
    try testing.expectEqualStrings("int_results.done", done.get("evaluateName").?.string);
    const value_member = try variableNamed(&client, results_ref, "value");
    try testing.expectEqualStrings("300100", (try variableNamed(&client, value_member.get("variablesReference").?.integer, "[1]")).get("value").?.string);

    // setVariable writes the target: a global, a structure member.
    const set_in_u = try successBody(&client, try client.request("setVariable", .{ .variablesReference = globals, .name = "in_u", .value = "0x1234" }));
    try testing.expectEqualStrings("4660", set_in_u.get("value").?.string);
    _ = try successBody(&client, try client.request("setVariable", .{ .variablesReference = results_ref, .name = "checksum", .value = "in_u + 1" }));
    try testing.expectEqualStrings("4661", try evaluateText(&client, "int_results.checksum", "watch"));
    const address = try evaluateText(&client, "&int_results.checksum", "repl");
    const memory_body = try successBody(&client, try client.request("readMemory", .{ .memoryReference = address, .count = 4 }));
    var words: [4]u8 = undefined;
    try std.base64.standard.Decoder.decode(&words, memory_body.get("data").?.string);
    try testing.expectEqual(4661, std.mem.readInt(u32, &words, .little));
    const failed = try client.response(try client.request("evaluate", .{ .expression = "no_such_name", .frameId = 1 }));
    try testing.expect(!failed.get("success").?.bool);
    try testing.expectEqualStrings("unknown name", failed.get("message").?.string);

    const disconnect_seq = try client.request("disconnect", null);
    _ = try client.event("exited");
    _ = try client.event("terminated");
    _ = try successBody(&client, disconnect_seq);
    try session.finish();
}

test "scripted client: peripheral registers list instances and read values" {
    var session: Session = undefined;
    session.emulation_result = {};
    const port = try session.start();
    var client: Client = undefined;
    try client.connect(port);
    defer client.deinit();

    _ = try successBody(&client, try client.request("initialize", .{ .adapterID = "c2kemu" }));
    _ = try successBody(&client, try client.request("launch", .{ .program = "led_blink.out", .max_cycles = 100_000_000 }));
    _ = try client.event("initialized");
    _ = try successBody(&client, try client.request("setInstructionBreakpoints", .{
        .breakpoints = .{.{ .instructionReference = "main" }},
    }));
    _ = try successBody(&client, try client.request("configurationDone", null));
    _ = try client.event("stopped");

    const list = try successBody(&client, try client.request("c2k/peripherals", null));
    var found_timer = false;
    for (list.get("instances").?.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("instance").?.string, "TIMER0")) found_timer = true;
    }
    try testing.expect(found_timer);

    const body = try successBody(&client, try client.request("c2k/peripheralRegisters", .{ .instance = "TIMER0" }));
    var checked = false;
    for (body.get("registers").?.array.items) |item| {
        const register = item.object;
        if (!std.mem.eql(u8, register.get("name").?.string, "PRD")) continue;
        try testing.expectEqual(@as(i64, 32), register.get("width").?.integer);
        try testing.expectEqual(@as(i64, 0xFFFF_FFFF), register.get("reset").?.integer);
        try testing.expect(register.get("value").? != .null);
        checked = true;
    }
    try testing.expect(checked);
    const failure = try client.response(try client.request("c2k/peripheralRegisters", .{ .instance = "NOPE" }));
    try testing.expect(!failure.get("success").?.bool);

    const disconnect_seq = try client.request("disconnect", .{ .terminateDebuggee = true });
    _ = try client.event("exited");
    _ = try client.event("terminated");
    try testing.expect((try client.response(disconnect_seq)).get("success").?.bool);
    try session.finish();
}

/// Observable run for the tests: `led_blink` runs from the start without a
/// client; clients attach and detach through `Clients`, until one ends the
/// run (or a cycle budget, should a test fail).
const ObservedRun = struct {
    server: Server,
    listener: transport.Listener,
    clients: Clients,
    emulation_thread: std.Thread,
    emulation_result: anyerror!void = {},
    /// Cycles run so far, published after each slice.
    cycles: std.atomic.Value(u64) = .init(0),
    /// Set before the first slice is published in `cycles`.
    control: *Control = undefined,

    const max_cycles = 4_000_000_000;

    fn start(self: *ObservedRun) !u16 {
        self.* = .{
            .server = .initDetachable(testing.allocator, testing.io, true),
            .listener = try .open(testing.io, 0),
            .clients = undefined,
            .emulation_thread = undefined,
        };
        self.clients = .{ .io = testing.io, .server = &self.server, .listener = &self.listener };
        try self.clients.start();
        self.emulation_thread = try .spawn(.{}, emulate, .{self});
        return self.listener.port();
    }

    fn emulate(self: *ObservedRun) void {
        self.emulation_result = self.run();
    }

    fn run(self: *ObservedRun) !void {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var image = try loader.Image.parse(arena, "led_blink.out", @embedFile("led_blink_elf"), null);
        var mem = try memory.Memory.init(arena, test_device.regions);
        var periph: peripherals.Peripherals = .{};
        try periph.attach(&mem, arena, &test_device.peripherals);
        try image.load(&mem);
        var cpu = cpu_mod.Cpu.init(&mem, try image.entryPoint(.auto, test_device.flash_entry));
        var control: Control = .init(arena, testing.io, &cpu);
        try control.attach();
        var program = try Program.init(testing.allocator, &.{&image.elf.?});
        defer program.deinit(testing.allocator);
        self.control = &control;
        control.setAttended(false);
        self.server.started(&control, &program);
        var running = true;
        while (running and cpu.cycles < max_cycles) {
            if (control.betweenSlices()) |stop| {
                running = try control.waitResume(stop);
                continue;
            }
            if (try control.runSlice(cpu.cycles + 100_000)) |stop| running = try control.waitResume(stop);
            self.cycles.store(cpu.cycles, .release);
        }
        control.exit();
        self.server.ended(0);
    }

    /// Waits until the run is past `count` cycles.
    fn waitCycles(self: *ObservedRun, count: u64) !void {
        var attempts: u32 = 0;
        while (self.cycles.load(.acquire) <= count) : (attempts += 1) {
            if (attempts == 1000) return error.RunStuck;
            try testing.io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    /// Breakpoints set in the CPU, read between slices.
    fn breakpointCount(self: *ObservedRun) usize {
        const Job = struct {
            count: usize = 0,
            fn run(job: *@This(), control: *Control) void {
                job.count = control.breakpoints.entries.count();
            }
        };
        var job: Job = .{};
        self.control.exclusive(&job, Job.run);
        return job.count;
    }

    fn finish(self: *ObservedRun) !void {
        self.emulation_thread.join();
        self.server.closeClients();
        self.clients.stop();
        self.listener.close(testing.io);
        self.server.deinit();
        try self.emulation_result;
    }
};

test "observable run: starts without a client, a client detaches without ending it, another attaches and ends it" {
    var run: ObservedRun = undefined;
    const port = try run.start();
    // Nobody connected: the run goes on.
    try run.waitCycles(1_000_000);

    var first: Client = undefined;
    try first.connect(port);
    _ = try successBody(&first, try first.request("initialize", .{ .adapterID = "c2kemu" }));
    // A launch does not apply to the run of the command line.
    try testing.expect(!(try first.response(try first.request("launch", .{ .program = "led_blink.out" }))).get("success").?.bool);
    _ = try successBody(&first, try first.request("attach", .{ .stop_on_entry = false }));
    _ = try first.event("initialized");
    // The run is going on: nothing to release.
    _ = try successBody(&first, try first.request("configurationDone", null));

    // One client at a time: another connection is closed at once.
    var second: Client = undefined;
    try second.connect(port);
    _ = second.request("initialize", .{ .adapterID = "c2kemu" }) catch {};
    if (second.next()) |_| return error.TestUnexpectedResult else |_| {}
    second.deinit();

    // Stopped at a breakpoint where the CPU is.
    _ = try successBody(&first, try first.request("pause", .{ .threadId = thread_id }));
    try testing.expectEqualStrings("pause", (try first.event("stopped")).get("body").?.object.get("reason").?.string);
    const frame = try topFrame(&first);
    const pc = frame.get("instructionPointerReference").?.string;
    const set = try successBody(&first, try first.request("setInstructionBreakpoints", .{ .breakpoints = .{.{ .instructionReference = pc }} }));
    try testing.expect(set.get("breakpoints").?.array.items[0].object.get("verified").?.bool);
    try testing.expectEqual(1, run.breakpointCount());

    // Detach: the run resumes without the client's breakpoint, and goes on.
    _ = try successBody(&first, try first.request("disconnect", null));
    try testing.expectError(error.EndOfStream, first.next());
    first.deinit();
    const detached_at = run.cycles.load(.acquire);
    try run.waitCycles(detached_at + 1_000_000);
    try testing.expectEqual(0, run.breakpointCount());

    // Attach again, then end the run.
    var third: Client = undefined;
    try third.connect(port);
    defer third.deinit();
    _ = try successBody(&third, try third.request("initialize", .{ .adapterID = "c2kemu" }));
    _ = try successBody(&third, try third.request("attach", .{ .stop_on_entry = false }));
    _ = try third.event("initialized");
    _ = try successBody(&third, try third.request("configurationDone", null));
    _ = try successBody(&third, try third.request("pause", .{ .threadId = thread_id }));
    try testing.expectEqualStrings("pause", (try third.event("stopped")).get("body").?.object.get("reason").?.string);
    const disconnect_seq = try third.request("disconnect", .{ .terminateDebuggee = true });
    _ = try third.event("exited");
    _ = try third.event("terminated");
    _ = try successBody(&third, disconnect_seq);
    try run.finish();
    try testing.expect(run.cycles.load(.acquire) < ObservedRun.max_cycles);
}

test "observable run: a client gone without disconnect leaves a stopped run going" {
    var run: ObservedRun = undefined;
    const port = try run.start();
    var first: Client = undefined;
    try first.connect(port);
    _ = try successBody(&first, try first.request("initialize", .{ .adapterID = "c2kemu" }));
    _ = try successBody(&first, try first.request("attach", .{ .stop_on_entry = false }));
    _ = try first.event("initialized");
    _ = try successBody(&first, try first.request("configurationDone", null));
    _ = try successBody(&first, try first.request("pause", .{ .threadId = thread_id }));
    _ = try first.event("stopped");
    // Killed: the connection just closes.
    first.deinit();
    const stopped_at = run.cycles.load(.acquire);
    try run.waitCycles(stopped_at + 1_000_000);

    var second: Client = undefined;
    try second.connect(port);
    defer second.deinit();
    _ = try successBody(&second, try second.request("initialize", .{ .adapterID = "c2kemu" }));
    _ = try successBody(&second, try second.request("attach", .{ .stop_on_entry = false }));
    _ = try second.event("initialized");
    // `terminate` ends the run whatever the mode.
    const terminate_seq = try second.request("terminate", null);
    _ = try second.event("exited");
    _ = try second.event("terminated");
    _ = try successBody(&second, terminate_seq);
    try run.finish();
}
