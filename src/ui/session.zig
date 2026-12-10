//! Link between the UI and an emulator run. The UI either starts `c2kemu` with
//! a debug port (`--dap`) or attaches to one already listening (an observable
//! run, `c2kemu --observable`, found in the run registry, or any debug port).
//! Stopping an attached run only detaches from it: the run goes on, and the UI
//! may attach again. Control goes over DAP; the sample stream of
//! the watch protocol is read on its own connection. Network I/O runs on
//! background threads, so the render loop never blocks; the UI reads a
//! `Snapshot` once per frame and is woken (`wake`) when something changed.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const json = std.json;
const emu = @import("c2kemu");
const protocol = emu.dap.protocol;
const transport = emu.dap.transport;
const watch_client = emu.data_backends.watch_client;
const watch_data = @import("watch_data.zig");
const console_log = @import("console_log.zig");

pub const RunState = enum {
    /// No run.
    idle,
    connecting,
    /// Stopped at a breakpoint, a step, the entry point or a pause.
    held,
    running,
    /// The run is over, the link is closed.
    ended,
    failed,
};

/// Figures of `c2k/watch/figures`.
pub const Figures = struct {
    emulated_ps: u64 = 0,
    cycles: u64 = 0,
    sysclk_hz: u64 = 0,
    /// Wall time per emulated time over the last quarter second.
    wall_ratio: f64 = 0,
    /// Paced runs: how far the emulation is behind the wall clock.
    lag_ps: u64 = 0,
    dropped_samples: u64 = 0,
    subscribed: u32 = 0,
};

pub const StopReason = enum { other, entry, step, breakpoint, data_breakpoint, pause, exception };

pub const Snapshot = struct {
    state: RunState = .idle,
    figures: Figures = .{},
    /// Emulated time reached by the last batch of the sample stream.
    stream_end_ps: u64 = 0,
    stream_samples: u64 = 0,
    stream_gaps: u64 = 0,
    signal_count: u32 = 0,
    /// Stops reported by the run so far: values read at a stop are outdated when it changes.
    stops: u32 = 0,
    /// Why the last stop happened.
    stop_reason: StopReason = .other,
    /// Description of the last stop (`illegal instruction`, `NMI`, `write at 0x...`), empty when none.
    stop_description: [96]u8 = undefined,
    stop_description_len: u8 = 0,
    /// False when the run mode sets the speed (paced, lockstep).
    speed_adjustable: bool = true,
    /// Text of the last failure or notice.
    message: [192]u8 = undefined,
    message_len: u8 = 0,
    /// The UI detached from a run that goes on (*Stop* on an attached run).
    detached: bool = false,
    /// Incremented at every change, for the UI to redraw.
    generation: u64 = 0,

    pub fn stopDescription(self: *const Snapshot) []const u8 {
        return self.stop_description[0..self.stop_description_len];
    }

    pub fn text(self: *const Snapshot) []const u8 {
        return self.message[0..self.message_len];
    }
};

fn stopReasonOf(body: ?json.Value) StopReason {
    const object = if (body) |value| (if (value == .object) value.object else return .other) else return .other;
    const reason = stringOf(object.get("reason")) orelse return .other;
    const names = .{
        .{ "entry", StopReason.entry },
        .{ "step", StopReason.step },
        .{ "breakpoint", StopReason.breakpoint },
        .{ "function breakpoint", StopReason.breakpoint },
        .{ "instruction breakpoint", StopReason.breakpoint },
        .{ "data breakpoint", StopReason.data_breakpoint },
        .{ "pause", StopReason.pause },
        .{ "exception", StopReason.exception },
    };
    inline for (names) |pair| if (std.mem.eql(u8, reason, pair[0])) return pair[1];
    return .other;
}

pub const Origin = union(enum) {
    /// Starts the emulator on an image, with an optional board file.
    spawn: struct { image: []const u8, board: ?[]const u8 = null },
    /// Attaches to a debug port of a running emulator.
    attach: u16,
};

/// Result of a request made with `call` or `watchVariable`.
pub const Answer = struct {
    /// The tag the request was made with.
    tag: u32,
    ok: bool,
    /// Variable watches: the source the emulator sampled the expression into.
    source: u16 = 0,
    /// Failure: message of the emulator. Success: the `body` of the response, as JSON.
    text: []u8,
};

/// Request waiting for its response.
const Pending = struct {
    tag: u32,
    /// Variable watch: label of the source made for it (the text asked for).
    label: ?[]u8 = null,
};

/// Tag bit of the requests of the source view.
pub const source_tag: u32 = 0x8000_0000;
/// Tag bit of the requests of the debugger panels (memory grid...); bits 26-28 tell which panel.
pub const debug_tag: u32 = 0x4000_0000;

/// Debugger panels that make requests of their own, each with its own answers.
pub const DebugPanel = enum(u3) { memory, console, peripherals, inputs, can, info, system };

/// A tag for a request of `panel`; `counter` makes it unique among the panel's requests.
pub fn debugTag(panel: DebugPanel, counter: u32) u32 {
    return debug_tag | (@as(u32, @intFromEnum(panel)) << 26) | (counter & 0x03ff_ffff);
}

/// Panels that share the answers of the emulator.
pub const TagClass = union(enum) {
    watch,
    source,
    debug: DebugPanel,
};

fn tagClass(tag: u32) TagClass {
    if (tag & source_tag != 0) return .source;
    if (tag & debug_tag != 0) return .{ .debug = @enumFromInt((tag >> 26) & 7) };
    return .watch;
}

/// Entries of the control-flow history kept by an emulator the UI starts.
const history_entries = "1024";

pub const Command = enum { run, pause, step_over, step_in, step_out, step_instruction, stop };

pub const Session = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// Called from background threads after a change; wakes the render loop.
    wake: *const fn () void,
    mutex: Io.Mutex = .init,
    snapshot_state: Snapshot = .{},
    write_mutex: Io.Mutex = .init,
    /// Console lines (emulator output, typed expressions). Guarded by `log_mutex`.
    log: console_log.Log,
    log_mutex: Io.Mutex = .init,
    connection: ?*transport.Connection = null,
    sequence: u32 = 1,
    spawned: bool = false,
    child: ?std.process.Child = null,
    dap_thread: ?std.Thread = null,
    stream_socket: ?net.Stream = null,
    shutting_down: std.atomic.Value(bool) = .init(false),
    /// One more figures request after a stop.
    poll_once: std.atomic.Value(bool) = .init(false),
    origin_image: []u8 = &.{},
    origin_board: []u8 = &.{},
    origin_port: u16 = 0,
    origin_spawn: bool = false,
    /// *Stop* on an attached run: the link ends, the run does not.
    detaching: std.atomic.Value(bool) = .init(false),
    /// Sources of the run and history of the subscribed ones, for the plots.
    data: watch_data.Data,
    /// A stop was reported and its time is not recorded yet (the next figures answer has it).
    stop_pending: std.atomic.Value(bool) = .init(false),
    /// Requests waiting for a response, by sequence number. Guarded by `write_mutex`.
    pending: std.AutoHashMapUnmanaged(u32, Pending) = .empty,
    /// Responses of tracked requests, taken by the UI with `takeAnswers`. Guarded by `mutex`.
    answers: std.ArrayList(Answer) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: Io, wake: *const fn () void) Session {
        return .{ .gpa = gpa, .io = io, .wake = wake, .data = .init(gpa, io), .log = .init(gpa) };
    }

    pub fn deinit(self: *Session) void {
        self.close();
        self.data.deinit();
        self.log.deinit();
        self.clearPending();
        self.pending.deinit(self.gpa);
        self.answers.deinit(self.gpa);
    }

    fn clearPending(self: *Session) void {
        self.write_mutex.lockUncancelable(self.io);
        var iterator = self.pending.valueIterator();
        while (iterator.next()) |entry| if (entry.label) |label| self.gpa.free(label);
        self.pending.clearRetainingCapacity();
        self.write_mutex.unlock(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.answers.items) |answer| self.gpa.free(answer.text);
        self.answers.clearRetainingCapacity();
    }

    /// Sends a DAP request whose response is handed back by `takeAnswers` under `tag`.
    pub fn call(self: *Session, name: []const u8, arguments: anytype, tag: u32) void {
        if (!self.active()) return;
        self.sendWith(name, arguments, .{ .tag = tag });
    }

    /// Moves the answers of `class` received since the last call to `out` (appended). The caller frees each
    /// `text` with `freeAnswer`. Panels share the answers: the tag tells which class a request belongs to.
    pub fn takeAnswers(self: *Session, out: *std.ArrayList(Answer), class: TagClass) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var kept: usize = 0;
        for (self.answers.items) |answer| {
            if (std.meta.eql(tagClass(answer.tag), class)) {
                out.append(self.gpa, answer) catch self.gpa.free(answer.text);
            } else {
                self.answers.items[kept] = answer;
                kept += 1;
            }
        }
        self.answers.shrinkRetainingCapacity(kept);
    }

    pub fn freeAnswer(self: *Session, answer: Answer) void {
        self.gpa.free(answer.text);
    }

    /// Follows a source: the emulator streams it and its history is kept. Subscribed before the run advanced,
    /// the value of the sources list is its first sample.
    pub fn subscribe(self: *Session, id: u16) void {
        if (!self.active()) return;
        var name_buffer: [256]u8 = undefined;
        // Held at the entry point: the value of the sources list is the signal's value from time 0.
        const held_snapshot = self.snapshot();
        const held_at_start = held_snapshot.state == .held and held_snapshot.figures.emulated_ps == 0;
        self.data.lock();
        defer self.data.unlock();
        if (id >= self.data.sources.items.len or self.data.isSubscribed(id)) return;
        const pattern = self.data.sources.items[id].qualifiedName(&name_buffer);
        self.data.subscribe(id, held_at_start) catch return;
        self.send("c2k/watch/subscribe", .{ .patterns = [_][]const u8{pattern} });
    }

    pub fn unsubscribe(self: *Session, id: u16) void {
        var name_buffer: [256]u8 = undefined;
        self.data.lock();
        defer self.data.unlock();
        if (id >= self.data.sources.items.len or !self.data.isSubscribed(id)) return;
        const pattern = self.data.sources.items[id].qualifiedName(&name_buffer);
        self.data.unsubscribe(id);
        if (self.active()) self.send("c2k/watch/unsubscribe", .{ .patterns = [_][]const u8{pattern} });
    }

    /// Watches a firmware variable (a global, members and constant indexes), at slice boundaries or, written
    /// `expression@address`, each time execution reaches the address; it joins the sources when the emulator
    /// answers. The text is the label of the source. The answer (the source, or why the emulator refused) is
    /// handed back under `tag`.
    pub fn watchVariable(self: *Session, text: []const u8, tag: u32) void {
        if (!self.active() or text.len == 0) return;
        // `expression@symbol`: sampled each time execution reaches the symbol (`current_a@controlIsrEnd`).
        const split = std.mem.indexOfScalar(u8, text, '@');
        const expression = std.mem.trim(u8, if (split) |at| text[0..at] else text, " ");
        const trigger = if (split) |at| std.mem.trim(u8, text[at + 1 ..], " ") else "";
        if (expression.len == 0) return;
        const copy = self.gpa.dupe(u8, text) catch return;
        if (trigger.len > 0 and !std.mem.eql(u8, trigger, "boundary")) {
            self.sendWith("c2k/watch/variable", .{ .expression = expression, .mode = "trigger", .at = trigger }, .{ .tag = tag, .label = copy });
        } else {
            self.sendWith("c2k/watch/variable", .{ .expression = expression, .mode = "boundary" }, .{ .tag = tag, .label = copy });
        }
    }

    pub fn snapshot(self: *Session) Snapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.snapshot_state;
    }

    /// True while a run is being started or followed.
    pub fn active(self: *Session) bool {
        return switch (self.snapshot().state) {
            .connecting, .held, .running => true,
            .idle, .ended, .failed => false,
        };
    }

    pub fn start(self: *Session, origin: Origin) !void {
        self.close();
        self.shutting_down.store(false, .release);
        self.detaching.store(false, .release);
        self.sequence = 1;
        self.freeOrigin();
        switch (origin) {
            .spawn => |spawn| {
                self.origin_image = try self.gpa.dupe(u8, spawn.image);
                self.origin_board = try self.gpa.dupe(u8, spawn.board orelse "");
                self.origin_spawn = true;
            },
            .attach => |port| {
                self.origin_port = port;
                self.origin_spawn = false;
            },
        }
        self.data.lock();
        self.data.clear();
        self.data.unlock();
        {
            self.log_mutex.lockUncancelable(self.io);
            defer self.log_mutex.unlock(self.io);
            self.log.clear();
        }
        self.clearPending();
        self.mutex.lockUncancelable(self.io);
        const generation = self.snapshot_state.generation;
        self.snapshot_state = .{ .state = .connecting, .generation = generation + 1 };
        self.mutex.unlock(self.io);
        self.dap_thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Ends the run (a spawned emulator is stopped) and joins the threads.
    pub fn close(self: *Session) void {
        self.shutting_down.store(true, .release);
        if (self.connection) |connection| shutdown(connection, self.io);
        if (self.dap_thread) |thread| thread.join();
        self.dap_thread = null;
        if (self.child) |*child| {
            child.kill(self.io);
            self.child = null;
        }
        self.freeOrigin();
    }

    fn freeOrigin(self: *Session) void {
        self.gpa.free(self.origin_image);
        self.gpa.free(self.origin_board);
        self.origin_image = &.{};
        self.origin_board = &.{};
    }

    pub fn command(self: *Session, which: Command) void {
        if (!self.active()) return;
        const thread = .{ .threadId = 1 };
        switch (which) {
            .run => {
                self.send("continue", thread);
                self.setState(.running);
            },
            .pause => self.send("pause", thread),
            .step_over => self.send("next", thread),
            .step_in => self.send("stepIn", thread),
            .step_out => self.send("stepOut", thread),
            .step_instruction => self.send("stepIn", .{ .threadId = 1, .granularity = "instruction" }),
            // A run the UI started ends; one it attached to goes on without it.
            .stop => {
                if (!self.spawned) self.detaching.store(true, .release);
                self.send("disconnect", .{ .terminateDebuggee = self.spawned });
            },
        }
    }

    /// Emulated time per wall-clock time, 0 for as fast as possible.
    pub fn setSpeed(self: *Session, factor: f64) void {
        if (self.active()) self.send("c2k/watch/speed", .{ .factor = factor });
    }

    fn setState(self: *Session, state: RunState) void {
        self.mutex.lockUncancelable(self.io);
        self.snapshot_state.state = state;
        self.snapshot_state.generation += 1;
        self.mutex.unlock(self.io);
        self.wake();
    }

    fn fail(self: *Session, comptime format: []const u8, args: anytype) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const written = std.fmt.bufPrint(&self.snapshot_state.message, format, args) catch &self.snapshot_state.message;
        self.snapshot_state.message_len = @intCast(written.len);
        self.snapshot_state.state = .failed;
        self.snapshot_state.generation += 1;
        self.wake();
    }

    fn send(self: *Session, name: []const u8, arguments: anytype) void {
        self.sendWith(name, arguments, null);
    }

    /// Sends a request; with `pending`, its response is kept for the UI instead of being dropped.
    fn sendWith(self: *Session, name: []const u8, arguments: anytype, pending: ?Pending) void {
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        const connection = self.connection orelse {
            if (pending) |entry| if (entry.label) |label| self.gpa.free(label);
            return;
        };
        const seq = self.sequence;
        self.sequence += 1;
        if (pending) |entry| self.pending.put(self.gpa, seq, entry) catch {
            if (entry.label) |label| self.gpa.free(label);
            return;
        };
        const body = json.Stringify.valueAlloc(self.gpa, .{
            .seq = seq,
            .type = "request",
            .command = name,
            .arguments = arguments,
        }, .{}) catch return self.dropPending(seq);
        defer self.gpa.free(body);
        protocol.writeMessage(connection.writer(), body) catch self.dropPending(seq);
    }

    /// With `write_mutex` held: the request of `seq` was not sent.
    fn dropPending(self: *Session, seq: u32) void {
        if (self.pending.fetchRemove(seq)) |entry| if (entry.value.label) |label| self.gpa.free(label);
    }

    /// Sends a request and returns its sequence number.
    fn request(self: *Session, name: []const u8, arguments: anytype) u32 {
        const seq = blk: {
            self.write_mutex.lockUncancelable(self.io);
            defer self.write_mutex.unlock(self.io);
            break :blk self.sequence;
        };
        self.send(name, arguments);
        return seq;
    }

    // Threads.

    fn run(self: *Session) void {
        self.runLink() catch |err| {
            if (self.detaching.load(.acquire) or err == error.Refused) {
                // The emulator closes the link once it answered `disconnect`;
                // a refusal is already reported.
            } else if (!self.shutting_down.load(.acquire)) self.fail("connection lost: {t}", .{err});
        };
        if (self.snapshot().state == .failed) return;
        if (self.detaching.load(.acquire)) {
            self.mutex.lockUncancelable(self.io);
            self.snapshot_state.detached = true;
            const note = "detached: the run goes on (Attach... to follow it again)";
            @memcpy(self.snapshot_state.message[0..note.len], note);
            self.snapshot_state.message_len = note.len;
            self.mutex.unlock(self.io);
        }
        self.setState(.ended);
    }

    fn runLink(self: *Session) !void {
        var port: u16 = self.origin_port;
        if (self.origin_spawn) {
            port = try freePort(self.io);
            try self.spawnEmulator(port);
        }
        self.spawned = self.origin_spawn;
        var connection: transport.Connection = undefined;
        const stream = try self.connectRetry(port);
        connection.initTcp(self.io, stream);
        self.write_mutex.lockUncancelable(self.io);
        self.connection = &connection;
        self.write_mutex.unlock(self.io);
        defer {
            self.write_mutex.lockUncancelable(self.io);
            self.connection = null;
            self.write_mutex.unlock(self.io);
            connection.close(self.io);
        }

        var stream_thread: ?std.Thread = null;
        var ticker: ?std.Thread = null;
        defer {
            self.shutting_down.store(true, .release);
            self.mutex.lockUncancelable(self.io);
            if (self.stream_socket) |socket| socket.shutdown(self.io, .both) catch {};
            self.mutex.unlock(self.io);
            if (stream_thread) |thread| thread.join();
            if (ticker) |thread| thread.join();
        }

        _ = self.expectResponse(&connection, self.request("initialize", .{ .adapterID = "c2kemu" })) catch |err| switch (err) {
            // An emulator serves one client at a time and closes the others.
            error.EndOfStream, error.ReadFailed => {
                self.fail("the run refused the connection: another client is attached to it", .{});
                return error.Refused;
            },
            else => return err,
        };
        _ = try self.expectResponse(&connection, self.request("attach", .{ .stop_on_entry = self.origin_spawn }));
        const opened = try self.expectResponse(&connection, self.request("c2k/watch/open", .{ .endpoint = "tcp:0" }));
        defer self.gpa.free(opened);
        const stream_port: u16 = blk: {
            const parsed = try json.parseFromSlice(json.Value, self.gpa, opened, .{});
            defer parsed.deinit();
            const body = parsed.value.object.get("body") orelse return error.BadResponse;
            break :blk @intCast(intOf(body.object.get("port")) orelse return error.BadResponse);
        };
        const sources = try self.expectResponse(&connection, self.request("c2k/watch/sources", null));
        defer self.gpa.free(sources);
        if (json.parseFromSlice(json.Value, self.gpa, sources, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value.object.get("body")) |body| if (body.object.get("signals")) |signals| {
                self.data.lock();
                for (signals.array.items) |item| {
                    if (item != .object) continue;
                    const width: u8 = @intCast(@min(unsignedOf(item.object.get("width")), 64));
                    const real = std.mem.eql(u8, stringOf(item.object.get("kind")) orelse "", "real");
                    const signed = if (item.object.get("signed")) |flag| flag == .bool and flag.bool else false;
                    self.data.addSource(
                        stringOf(item.object.get("scope")) orelse "",
                        stringOf(item.object.get("name")) orelse "",
                        width,
                        !real and width == 1,
                        if (signed) .{ .signed = 64 } else .unsigned,
                        unsignedOf(item.object.get("initial")),
                    ) catch continue;
                    if (stringOf(item.object.get("unit"))) |unit| {
                        const scale: f64 = switch (item.object.get("scale") orelse .null) {
                            .float => |value| value,
                            .integer => |value| @floatFromInt(value),
                            else => 1,
                        };
                        self.data.setUnit(unit, scale);
                    }
                }
                const count = self.data.sources.items.len;
                self.data.unlock();
                self.mutex.lockUncancelable(self.io);
                self.snapshot_state.signal_count = @intCast(count);
                self.mutex.unlock(self.io);
            };
        } else |_| {}
        const speed = try self.expectResponse(&connection, self.request("c2k/watch/speed", .{ .factor = @as(?f64, null) }));
        defer self.gpa.free(speed);
        if (json.parseFromSlice(json.Value, self.gpa, speed, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value.object.get("body")) |body| if (body.object.get("adjustable")) |adjustable| {
                self.mutex.lockUncancelable(self.io);
                self.snapshot_state.speed_adjustable = adjustable == .bool and adjustable.bool;
                self.mutex.unlock(self.io);
            };
        } else |_| {}
        stream_thread = try std.Thread.spawn(.{}, streamLoop, .{ self, stream_port });
        // A spawned run waits for the user at its entry point; an attached one is already going.
        self.setState(if (self.origin_spawn) .held else .running);
        _ = try self.expectResponse(&connection, self.request("configurationDone", null));
        ticker = try std.Thread.spawn(.{}, tickLoop, .{self});
        self.poll_once.store(true, .release);

        while (!self.shutting_down.load(.acquire)) {
            const bytes = protocol.readMessage(connection.reader(), self.gpa) catch |err| switch (err) {
                error.EndOfStream => return,
                else => return err,
            };
            defer self.gpa.free(bytes);
            self.dispatch(bytes);
        }
    }

    /// Reads messages until the response to `seq`, dispatching the events and other responses met;
    /// returns its text.
    /// A failed response is an error with its message kept.
    fn expectResponse(self: *Session, connection: *transport.Connection, seq: u32) ![]u8 {
        while (true) {
            const bytes = try protocol.readMessage(connection.reader(), self.gpa);
            const parsed = json.parseFromSlice(json.Value, self.gpa, bytes, .{}) catch {
                self.gpa.free(bytes);
                continue;
            };
            defer parsed.deinit();
            const object = parsed.value.object;
            const kind = stringOf(object.get("type")) orelse "";
            if (!std.mem.eql(u8, kind, "response")) {
                self.dispatch(bytes);
                self.gpa.free(bytes);
                continue;
            }
            // Panels send their requests as soon as the state is set, which
            // can be before the handshake ends: their responses go to them.
            if ((intOf(object.get("request_seq")) orelse -1) != seq) {
                self.dispatch(bytes);
                self.gpa.free(bytes);
                continue;
            }
            const success = if (object.get("success")) |value| value == .bool and value.bool else false;
            if (!success) {
                defer self.gpa.free(bytes);
                self.fail("{s}: {s}", .{ stringOf(object.get("command")) orelse "request", stringOf(object.get("message")) orelse "failed" });
                return error.RequestFailed;
            }
            return bytes;
        }
    }

    fn dispatch(self: *Session, bytes: []const u8) void {
        const parsed = json.parseFromSlice(json.Value, self.gpa, bytes, .{}) catch return;
        defer parsed.deinit();
        const object = parsed.value.object;
        const kind = stringOf(object.get("type")) orelse return;
        if (std.mem.eql(u8, kind, "event")) {
            const name = stringOf(object.get("event")) orelse return;
            if (std.mem.eql(u8, name, "stopped")) {
                self.stop_pending.store(true, .release);
                self.mutex.lockUncancelable(self.io);
                self.snapshot_state.stops +%= 1;
                self.snapshot_state.stop_reason = stopReasonOf(object.get("body"));
                const described = if (object.get("body")) |body| (if (body == .object) stringOf(body.object.get("description")) else null) else null;
                const description = described orelse "";
                const size = @min(description.len, self.snapshot_state.stop_description.len);
                @memcpy(self.snapshot_state.stop_description[0..size], description[0..size]);
                self.snapshot_state.stop_description_len = @intCast(size);
                self.mutex.unlock(self.io);
                self.setState(.held);
                self.poll_once.store(true, .release);
            } else if (std.mem.eql(u8, name, "output")) {
                const body = object.get("body") orelse return;
                if (body != .object) return;
                const text = stringOf(body.object.get("output")) orelse return;
                const category_name = stringOf(body.object.get("category")) orelse "console";
                const category: console_log.Category = if (std.mem.eql(u8, category_name, "stdout")) .stdout else if (std.mem.eql(u8, category_name, "stderr")) .stderr else .console;
                self.logLines(category, text);
            } else if (std.mem.eql(u8, name, "continued")) {
                self.setState(.running);
            } else if (std.mem.eql(u8, name, "exited") or std.mem.eql(u8, name, "terminated")) {
                self.poll_once.store(true, .release);
                self.setState(.ended);
            }
        } else if (std.mem.eql(u8, kind, "response")) {
            if (self.takePending(intOf(object.get("request_seq")))) |pending| return self.finish(pending, object);
            const name = stringOf(object.get("command")) orelse return;
            const body = object.get("body") orelse return;
            if (body != .object) return;
            if (std.mem.eql(u8, name, "c2k/watch/figures")) {
                self.mutex.lockUncancelable(self.io);
                self.snapshot_state.figures = .{
                    .emulated_ps = unsignedOf(body.object.get("emulatedPs")),
                    .cycles = unsignedOf(body.object.get("cycles")),
                    .sysclk_hz = unsignedOf(body.object.get("sysclkHz")),
                    .wall_ratio = floatOf(body.object.get("wallRatio")),
                    .lag_ps = unsignedOf(body.object.get("lagPs")),
                    .dropped_samples = unsignedOf(body.object.get("droppedSamples")),
                    .subscribed = @intCast(unsignedOf(body.object.get("subscribed"))),
                };
                self.snapshot_state.generation += 1;
                const emulated_ps = self.snapshot_state.figures.emulated_ps;
                self.mutex.unlock(self.io);
                if (self.stop_pending.swap(false, .acq_rel)) {
                    self.data.lock();
                    self.data.addStop(emulated_ps);
                    self.data.unlock();
                }
                self.wake();
            } else if (std.mem.eql(u8, name, "c2k/watch/speed")) {
                if (body.object.get("adjustable")) |adjustable| {
                    self.mutex.lockUncancelable(self.io);
                    self.snapshot_state.speed_adjustable = adjustable == .bool and adjustable.bool;
                    self.mutex.unlock(self.io);
                }
            }
        }
    }

    /// Appends `text` to the console log (any thread).
    pub fn logLines(self: *Session, category: console_log.Category, text: []const u8) void {
        {
            self.log_mutex.lockUncancelable(self.io);
            defer self.log_mutex.unlock(self.io);
            self.log.add(category, text);
        }
        self.wake();
    }

    fn takePending(self: *Session, seq: ?i64) ?Pending {
        const key: u32 = std.math.cast(u32, seq orelse return null) orelse return null;
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        return if (self.pending.fetchRemove(key)) |entry| entry.value else null;
    }

    /// Response to a tracked request: hands the outcome to the UI.
    fn finish(self: *Session, pending: Pending, object: json.ObjectMap) void {
        defer if (pending.label) |label| self.gpa.free(label);
        const success = if (object.get("success")) |value| value == .bool and value.bool else false;
        var answer: Answer = .{ .tag = pending.tag, .ok = success, .text = &.{} };
        if (!success) {
            answer.text = self.gpa.dupe(u8, stringOf(object.get("message")) orelse "failed") catch return;
        } else {
            const body = object.get("body");
            if (pending.label) |label| if (body != null and body.? == .object) {
                answer.source = self.variableAnswered(body.?.object, label) orelse {
                    answer.ok = false;
                    answer.text = self.gpa.dupe(u8, "not a sampled value") catch return;
                    return self.pushAnswer(answer);
                };
            };
            answer.text = if (body) |value|
                json.Stringify.valueAlloc(self.gpa, value, .{}) catch return
            else
                self.gpa.dupe(u8, "{}") catch return;
        }
        self.pushAnswer(answer);
    }

    fn pushAnswer(self: *Session, answer: Answer) void {
        self.mutex.lockUncancelable(self.io);
        self.answers.append(self.gpa, answer) catch self.gpa.free(answer.text);
        self.snapshot_state.generation += 1;
        self.mutex.unlock(self.io);
        self.wake();
    }

    /// The emulator resolved a variable watch: its signal joins the sources, read as the variable's type.
    fn variableAnswered(self: *Session, body: json.ObjectMap, label: []const u8) ?u16 {
        const id: u16 = @intCast(@min(unsignedOf(body.get("signal")), std.math.maxInt(u16)));
        const words: u8 = @intCast(@min(unsignedOf(body.get("words")), 4));
        const kind = stringOf(body.get("kind")) orelse "unsigned";
        const decode: watch_data.Decode = if (std.mem.eql(u8, kind, "signed") or std.mem.eql(u8, kind, "enumeration"))
            .{ .signed = @max(words, 1) * 16 }
        else if (std.mem.eql(u8, kind, "float"))
            (if (words >= 4) .float64 else .float32)
        else
            .unsigned;
        self.data.lock();
        defer self.data.unlock();
        self.data.describe(id, label, decode, std.mem.eql(u8, kind, "boolean")) catch return null;
        self.data.subscribe(id, false) catch return null;
        self.wake();
        return id;
    }

    /// Asks for the run figures while the run goes on, and once after each stop.
    fn tickLoop(self: *Session) void {
        while (!self.shutting_down.load(.acquire)) {
            self.io.sleep(.fromMilliseconds(100), .awake) catch return;
            const running = self.snapshot().state == .running;
            if (running or self.poll_once.swap(false, .acq_rel)) self.send("c2k/watch/figures", null);
        }
    }

    fn streamLoop(self: *Session, port: u16) void {
        self.streamRead(port) catch |err| {
            if (!self.shutting_down.load(.acquire)) self.fail("sample stream: {t}", .{err});
        };
    }

    fn streamRead(self: *Session, port: u16) !void {
        const stream = try self.connectRetry(port);
        self.mutex.lockUncancelable(self.io);
        self.stream_socket = stream;
        self.mutex.unlock(self.io);
        defer {
            // Cleared before the close: `runLink` shuts the socket down under the same lock.
            self.mutex.lockUncancelable(self.io);
            self.stream_socket = null;
            self.mutex.unlock(self.io);
            stream.close(self.io);
        }
        // The link may have been closed while connecting: nobody would shut this socket down.
        if (self.shutting_down.load(.acquire)) return;
        var buffer: [16 << 10]u8 = undefined;
        var reader = stream.reader(self.io, &buffer);
        var client: watch_client.Client = .init(self.gpa, &reader.interface);
        defer client.deinit();
        var next_seq: ?u32 = null;
        var previous_end_ps: u64 = 0;
        while (true) {
            const frame = client.next() catch |err| switch (err) {
                error.EndOfStream => return,
                else => return err,
            };
            switch (frame) {
                .hello => {},
                .samples => |samples| {
                    const lost = if (next_seq) |expected| samples.seq != expected else false;
                    self.data.lock();
                    if (lost) self.data.gap(previous_end_ps);
                    var index: usize = 0;
                    while (index < samples.count) : (index += 1) {
                        const record = samples.at(index);
                        self.data.record(record.signal, record.time_ps, record.value);
                    }
                    if (samples.count != 0) self.data.version += 1;
                    self.data.end_ps = samples.end_ps;
                    self.data.unlock();
                    previous_end_ps = samples.end_ps;
                    self.mutex.lockUncancelable(self.io);
                    // Heartbeat batches of a held run carry nothing new: they must not wake the UI.
                    const changed = samples.end_ps != self.snapshot_state.stream_end_ps or samples.count != 0;
                    self.snapshot_state.stream_end_ps = samples.end_ps;
                    self.snapshot_state.stream_samples += samples.count;
                    if (next_seq) |expected| {
                        if (samples.seq != expected) self.snapshot_state.stream_gaps += samples.seq -% expected;
                    }
                    if (changed) self.snapshot_state.generation += 1;
                    self.mutex.unlock(self.io);
                    next_seq = samples.seq +% 1;
                    if (changed) self.wake();
                },
            }
        }
    }

    // Process and sockets.

    fn connectRetry(self: *Session, port: u16) !net.Stream {
        const address: net.IpAddress = .{ .ip4 = .loopback(port) };
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            if (self.shutting_down.load(.acquire)) return error.Canceled;
            if (address.connect(self.io, .{ .mode = .stream })) |stream| return stream else |err| {
                if (attempt >= 100) return err;
            }
            try self.io.sleep(.fromMilliseconds(50), .awake);
        }
    }

    fn spawnEmulator(self: *Session, port: u16) !void {
        var directory_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const directory_len = try std.process.executableDirPath(self.io, &directory_buffer);
        const executable = try std.fs.path.join(self.gpa, &.{ directory_buffer[0..directory_len], "c2kemu" });
        defer self.gpa.free(executable);
        var port_text: [8]u8 = undefined;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        try argv.appendSlice(self.gpa, &.{ executable, self.origin_image });
        if (self.origin_board.len != 0) try argv.appendSlice(self.gpa, &.{ "--board", self.origin_board });
        // Control-flow history for the history panel.
        try argv.appendSlice(self.gpa, &.{ "--history", history_entries });
        try argv.appendSlice(self.gpa, &.{ "--dap", try std.fmt.bufPrint(&port_text, "{d}", .{port}) });
        self.child = try std.process.spawn(self.io, .{ .argv = argv.items, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    }
};

fn freePort(io: Io) !u16 {
    var listener = try transport.Listener.open(io, 0);
    defer listener.close(io);
    return listener.port();
}

fn shutdown(connection: *transport.Connection, io: Io) void {
    switch (connection.kind) {
        .tcp => |*tcp| tcp.stream.shutdown(io, .both) catch {},
        .stdio => {},
    }
}

fn stringOf(value: ?json.Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn intOf(value: ?json.Value) ?i64 {
    const v = value orelse return null;
    return if (v == .integer) v.integer else null;
}

fn unsignedOf(value: ?json.Value) u64 {
    const v = intOf(value) orelse return 0;
    return if (v < 0) 0 else @intCast(v);
}

fn floatOf(value: ?json.Value) f64 {
    const v = value orelse return 0;
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => 0,
    };
}
