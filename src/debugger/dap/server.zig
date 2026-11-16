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
//! `disconnect`. One client per server.
//!
//! Debugging is at the instruction level: one thread (CPU1), pause, continue
//! and steps by instruction (`next` steps over calls, `stepOut` runs to the
//! return address in RPC), instruction and data breakpoints, registers as
//! variables, memory, disassembly and the call stack (`views.zig`). Memory
//! and instruction references are word addresses or symbol names
//! (`program.zig`).
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const json = std.json;
const protocol = @import("protocol.zig");
const views = @import("views.zig");
const control_mod = @import("../control.zig");
const points = @import("../points.zig");
const program_mod = @import("../program.zig");

const Control = control_mod.Control;
const Program = program_mod.Program;
const Request = protocol.Request;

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
    writer: *Io.Writer,
    mode: Mode,

    /// Guards `writer` and `next_seq`.
    write_mutex: Io.Mutex = .init,
    next_seq: u32 = 1,
    /// A write to the client failed: the session is over.
    broken: std.atomic.Value(bool) = .init(false),

    /// Guards the fields below.
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    phase: Phase = .new,
    /// Pending `launch` / `attach`, while `phase` is `.starting`.
    start: ?Start = null,
    /// Why the last start failed (allocated with `gpa`).
    start_error: ?[]u8 = null,
    control: ?*Control = null,
    /// Debug information of the run, with `control`.
    program: ?*const Program = null,
    /// DAP-thread handlers holding `control` (`acquire`): `ended` waits for
    /// them before the run goes away.
    users: u32 = 0,
    stop_on_entry: bool = false,
    /// The client ends the run: the stop it takes for that is not reported.
    terminating: bool = false,
    /// Breakpoints of the client, in request order (data breakpoints: in
    /// `Control.watches` order).
    instruction_breakpoints: std.ArrayList(InstructionBreakpoint) = .empty,
    data_breakpoints: std.ArrayList(DataBreakpoint) = .empty,
    next_breakpoint_id: u32 = 1,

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
        return .{ .gpa = gpa, .io = io, .reader = reader, .writer = writer, .mode = mode };
    }

    pub fn deinit(self: *Server) void {
        if (self.start_error) |message| self.gpa.free(message);
        self.instruction_breakpoints.deinit(self.gpa);
        self.data_breakpoints.deinit(self.gpa);
    }

    const InstructionBreakpoint = struct { addr: u32, id: u32 };
    const DataBreakpoint = struct { watch: points.Watch, id: u32 };

    // DAP thread.

    /// Answers requests until the client disconnects or its stream ends. A
    /// run still going on is ended first.
    pub fn serve(self: *Server) void {
        defer self.close();
        while (!self.broken.load(.acquire)) {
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

    fn close(self: *Server) void {
        self.endRun();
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
        if (command != .initialize and command != .disconnect and self.phaseNow() == .new) {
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
                self.endRun();
                self.respond(request, null);
                return false;
            },
            .threads => self.respond(request, .{ .threads = &[_]struct { id: u32, name: []const u8 }{.{ .id = thread_id, .name = "CPU1" }} }),
            .pause => self.pause(request),
            .@"continue" => self.runCommand(request, .resume_run),
            .stepInstruction, .stepIn => self.runCommand(request, .step),
            .next => self.runCommand(request, .step_over),
            .stepOut => self.runCommand(request, .step_out),
            .setInstructionBreakpoints => self.setInstructionBreakpoints(request),
            .dataBreakpointInfo => self.dataBreakpointInfo(request),
            .setDataBreakpoints => self.setDataBreakpoints(request),
            .readMemory => self.readMemory(request),
            .writeMemory => self.writeMemory(request),
            .disassemble => self.disassemble(request),
            .stackTrace => self.stackTrace(request),
            .scopes => self.scopes(request),
            .variables => self.variables(request),
            .setVariable => self.setVariable(request),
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
        setInstructionBreakpoints,
        dataBreakpointInfo,
        setDataBreakpoints,
        readMemory,
        writeMemory,
        disassemble,
        stackTrace,
        scopes,
        variables,
        setVariable,
    };

    fn phaseNow(self: *Server) Phase {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.phase;
    }

    fn initialize(self: *Server, request: Request) void {
        const first = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.phase != .new) break :blk false;
            self.phase = .initialized;
            break :blk true;
        };
        if (!first) return self.fail(request, "already initialized");
        self.respond(request, .{
            .supportsConfigurationDoneRequest = true,
            .supportsTerminateRequest = true,
            .supportsInstructionBreakpoints = true,
            .supportsDataBreakpoints = true,
            .supportsDataBreakpointBytes = true,
            .supportsReadMemoryRequest = true,
            .supportsWriteMemoryRequest = true,
            .supportsDisassembleRequest = true,
            .supportsSetVariable = true,
            .supportsSteppingGranularity = true,
        });
    }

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
        const ok = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.phase != .initialized) break :blk false;
            self.phase = .starting;
            self.start = .{ .request = request };
            self.stop_on_entry = arguments.stop_on_entry;
            self.changed.broadcast(self.io);
            while (self.phase == .starting) self.changed.waitUncancelable(self.io, &self.mutex);
            break :blk true;
        };
        if (!ok) return self.fail(request, "the run is already started");
        switch (self.phaseNow()) {
            .started => {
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

    fn configurationDone(self: *Server, request: Request) void {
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

    const RunCommand = enum { resume_run, step, step_over, step_out };

    /// `continue` and steps: answered first, the `stopped` event follows.
    fn runCommand(self: *Server, request: Request, kind: RunCommand) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        // Only this thread sends commands: a stopped CPU stays stopped until
        // `send` below.
        if (!target.control.isStopped()) return self.fail(request, "the program is running");
        const Job = struct {
            kind: RunCommand,
            command: control_mod.Command = .step,

            fn run(job: *@This(), control: *Control) void {
                job.command = switch (job.kind) {
                    .resume_run => .resume_run,
                    .step => .step,
                    .step_over => if (control.stepOverTarget()) |to| .{ .run_to = to } else .step,
                    .step_out => .{ .run_to = control.stepOutTarget() },
                };
            }
        };
        var job: Job = .{ .kind = kind };
        target.inspect(&job);
        if (kind == .resume_run) self.respond(request, .{ .allThreadsContinued = true }) else self.respond(request, null);
        _ = target.control.send(job.command);
    }

    // Breakpoints (DAP thread).

    fn setInstructionBreakpoints(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct {
            breakpoints: []const struct { instructionReference: []const u8, offset: i64 = 0 },
        };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;

        const Result = struct { id: ?u32 = null, verified: bool, instructionReference: ?[]const u8 = null, message: ?[]const u8 = null };
        const results = arena.alloc(Result, arguments.breakpoints.len) catch return self.fail(request, "out of memory");
        var addresses: std.ArrayList(u32) = .empty;
        for (arguments.breakpoints, results) |point, *result| {
            const base = target.program.resolve(point.instructionReference) orelse {
                result.* = .{ .verified = false, .message = "unknown address or symbol" };
                continue;
            };
            // Offsets count words, as addresses do.
            const addr: u32 = @truncate(@as(u64, @bitCast(@as(i64, base.addr) +% point.offset)) & 0x3F_FFFF);
            addresses.append(arena, addr) catch return self.fail(request, "out of memory");
            result.* = .{ .verified = true, .instructionReference = views.formatAddress(arena, addr) catch return self.fail(request, "out of memory") };
        }

        const Job = struct {
            server: *Server,
            addresses: []const u32,
            mapped: []bool,
            failed: bool = false,

            fn run(job: *@This(), control: *Control) void {
                const server = job.server;
                for (server.instruction_breakpoints.items) |point| control.clearBreakpoint(@intCast(point.addr));
                for (job.addresses, job.mapped) |addr, *mapped| {
                    mapped.* = if (control.cpu.mem.peek16(@intCast(addr))) |_| true else |_| false;
                    if (!mapped.*) continue;
                    control.setBreakpoint(@intCast(addr)) catch {
                        job.failed = true;
                        return;
                    };
                }
            }
        };
        var job: Job = .{
            .server = self,
            .addresses = addresses.items,
            .mapped = arena.alloc(bool, addresses.items.len) catch return self.fail(request, "out of memory"),
        };
        target.inspect(&job);
        if (job.failed) return self.fail(request, "out of memory");

        self.mutex.lockUncancelable(self.io);
        self.instruction_breakpoints.clearRetainingCapacity();
        var k: usize = 0;
        for (results) |*result| {
            if (!result.verified) continue;
            defer k += 1;
            if (!job.mapped[k]) {
                result.* = .{ .verified = false, .instructionReference = result.instructionReference, .message = "unmapped address" };
                continue;
            }
            result.id = self.next_breakpoint_id;
            self.next_breakpoint_id += 1;
            self.instruction_breakpoints.append(self.gpa, .{ .addr = job.addresses[k], .id = result.id.? }) catch {};
        }
        self.mutex.unlock(self.io);
        self.respond(request, .{ .breakpoints = results });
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
        self.respond(request, .{ .instructions = job.instructions orelse return self.fail(request, "out of memory") });
    }

    /// Largest `disassemble` answer.
    const max_instructions = 4096;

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

            fn run(job: *@This(), control: *Control) void {
                job.body = views.stackTrace(job.arena, control.cpu, job.program, job.start, job.levels) catch null;
            }
        };
        var job: Job = .{ .arena = arena, .program = target.program, .start = arguments.startFrame, .levels = arguments.levels };
        target.inspect(&job);
        self.respond(request, job.body orelse return self.fail(request, "out of memory"));
    }

    fn scopes(self: *Server, request: Request) void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arguments = self.argumentsOf(request, struct { frameId: u32 }, arena_state.allocator()) orelse return;
        const list: []const views.Scope = if (arguments.frameId == 1) &views.scopes else &.{};
        self.respond(request, .{ .scopes = list });
    }

    fn variables(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const arguments = self.argumentsOf(request, struct { variablesReference: u32 }, arena) orelse return;
        const group = views.Group.of(arguments.variablesReference) orelse return self.respond(request, .{ .variables = &[_]views.Variable{} });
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
        self.respond(request, .{ .variables = job.list orelse return self.fail(request, "out of memory") });
    }

    fn setVariable(self: *Server, request: Request) void {
        const target = self.acquire(request) orelse return;
        defer self.release();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Arguments = struct { variablesReference: u32, name: []const u8, value: []const u8 };
        const arguments = self.argumentsOf(request, Arguments, arena) orelse return;
        const group = views.Group.of(arguments.variablesReference) orelse return self.fail(request, "not a register");
        if (!target.control.isStopped()) return self.fail(request, "the program is running");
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
        const variable = job.result catch |err| return self.fail(request, switch (err) {
            error.ReadOnly, error.NotWritable => "read-only",
            error.OutOfRange => "value out of range",
            error.InvalidValue => "invalid value",
            error.OutOfMemory => "out of memory",
        });
        self.respond(request, .{
            .value = variable.value,
            .type = variable.type,
            .variablesReference = variable.variablesReference,
            .memoryReference = variable.memoryReference,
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
    /// (`Control.waitResume(.entry)`) until the client is configured.
    /// `control` and `program` must stay valid until `ended`.
    pub fn started(self: *Server, control: *Control, program: *const Program) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        control.on_stop = .{ .ctx = self, .call = onStop };
        self.control = control;
        self.program = program;
        self.start = null;
        self.phase = .started;
        self.changed.broadcast(self.io);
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
        if (self.control) |control| control.on_stop = null;
        self.control = null;
        self.program = null;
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
        var hit: [1]u32 = undefined;
        const body: StoppedBody = switch (stop) {
            // Reported by `configurationDone` when asked for.
            .entry => return,
            .pause => .{ .reason = "pause" },
            .step => .{ .reason = "step" },
            .breakpoint => |addr| blk: {
                // The end of `next` / `stepOut` (temporary breakpoint).
                const owners = control.breakpoints.entries.get(addr) orelse break :blk .{ .reason = "step" };
                if (!owners.user) break :blk .{ .reason = "step" };
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                for (self.instruction_breakpoints.items) |point| {
                    if (point.addr == addr) {
                        hit[0] = point.id;
                        break :blk .{ .reason = "instruction breakpoint", .hitBreakpointIds = &hit };
                    }
                }
                break :blk .{ .reason = "breakpoint" };
            },
            .watchpoint => |access| blk: {
                const text = std.fmt.bufPrint(&description, "{s} at 0x{x:0>6}", .{ @tagName(access.access), access.addr }) catch unreachable;
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (access.index < self.data_breakpoints.items.len) {
                    hit[0] = self.data_breakpoints.items[access.index].id;
                    break :blk .{ .reason = "data breakpoint", .description = text, .hitBreakpointIds = &hit };
                }
                break :blk .{ .reason = "data breakpoint", .description = text };
            },
            .software_breakpoint => .{ .reason = "breakpoint", .description = "ESTOP" },
        };
        self.sendEvent("stopped", body);
    }

    const StoppedBody = struct {
        reason: []const u8,
        description: ?[]const u8 = null,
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
            self.server.sendEvent("output", .{ .category = self.category, .output = text });
        }
    };

    /// Sends an event. Write failures end the session (`broken`); output to
    /// a client that is gone is dropped.
    pub fn sendEvent(self: *Server, event: []const u8, body: anytype) void {
        if (self.broken.load(.acquire)) return;
        var message: Io.Writer.Allocating = .init(self.gpa);
        defer message.deinit();
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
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
        protocol.writeMessage(self.writer, message) catch self.markBroken();
    }

    fn markBroken(self: *Server) void {
        self.broken.store(true, .release);
    }
};

// Tests.

const testing = std.testing;
const transport = @import("transport.zig");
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

/// Test emulation thread: runs `led_blink` with a debugger for the
/// `max_cycles` of the launch request.
fn testEmulation(server: *Server) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const max_cycles = while (true) {
        const start = server.waitStart() orelse return;
        const Arguments = struct { program: []const u8, max_cycles: u64 };
        const arguments = start.request.parseArguments(Arguments, arena) catch {
            server.startFailed("invalid arguments");
            continue;
        };
        if (!std.mem.eql(u8, arguments.program, "led_blink.out")) {
            server.startFailed("led_blink.out: no such file");
            continue;
        }
        break arguments.max_cycles;
    };
    var image = try loader.Image.parse(arena, "led_blink.out", @embedFile("led_blink_elf"), null);
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: peripherals.Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    try image.load(&mem);
    var cpu = cpu_mod.Cpu.init(&mem, try image.entryPoint(.auto, test_device.flash_entry));
    var control: Control = .init(arena, testing.io, &cpu);
    try control.attach();
    var output_buffer: [64]u8 = undefined;
    var output: Server.OutputWriter = .init(server, "stdout", &output_buffer);
    var program = try Program.init(testing.allocator, &.{&image.elf.?});
    defer program.deinit(testing.allocator);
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
    try testing.expectEqualStrings("led_blink.out: no such file", bad.get("message").?.string);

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
    try testing.expect(!(try client.response(try client.request("attach", null))).get("success").?.bool);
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
    const core_ref = scopes.get("scopes").?.array.items[0].object.get("variablesReference").?.integer;
    const core = try successBody(&client, try client.request("variables", .{ .variablesReference = core_ref }));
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
