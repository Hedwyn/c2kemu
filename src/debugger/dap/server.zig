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
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const json = std.json;
const protocol = @import("protocol.zig");
const control_mod = @import("../control.zig");

const Control = control_mod.Control;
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
    stop_on_entry: bool = false,
    /// The client ends the run: the stop it takes for that is not reported.
    terminating: bool = false,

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
    }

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
        }
        return true;
    }

    const Command = enum { initialize, launch, attach, configurationDone, terminate, disconnect };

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
            break :blk .{ self.control, self.stop_on_entry };
        };
        const target = control orelse return self.fail(request, "no run held at entry");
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
            break :blk self.control.?;
        };
        target.requestHalt();
        while (target.waitStopped() == .stopped) {
            if (target.send(.terminate)) break;
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.phase == .started or self.phase == .configured) self.changed.waitUncancelable(self.io, &self.mutex);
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

    /// The run is built, `control` attached to its CPU. The emulation thread
    /// then holds it at entry (`Control.waitResume(.entry)`) until the
    /// client is configured. `control` must stay valid until `ended`.
    pub fn started(self: *Server, control: *Control) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        control.on_stop = .{ .ctx = self, .call = onStop };
        self.control = control;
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
        if (self.phase != .closed) self.phase = .ended;
        self.changed.broadcast(self.io);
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
        const body: StoppedBody = switch (stop) {
            // Reported by `configurationDone` when asked for.
            .entry => return,
            .pause => .{ .reason = "pause" },
            .step => .{ .reason = "step" },
            .breakpoint => .{ .reason = "breakpoint" },
            .watchpoint => .{ .reason = "data breakpoint" },
            .software_breakpoint => .{ .reason = "breakpoint", .description = "ESTOP" },
        };
        self.sendEvent("stopped", body);
    }

    const StoppedBody = struct {
        reason: []const u8,
        description: ?[]const u8 = null,
        threadId: u32 = thread_id,
        allThreadsStopped: bool = true,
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
    server.started(&control);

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
