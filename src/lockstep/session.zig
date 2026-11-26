//! Lockstep session: the exchange between the run loop and the master that
//! owns emulated time.
//!
//! The master repeatedly grants "run until `t`" (`advance`), with the input
//! changes the device must see from their time stamps on, and gets back the
//! time actually reached and what the device drove meanwhile (`reached`). The
//! run loop asks for each grant with `exchange` and stops the CPU slices at
//! the grant end; between grants nothing here depends on the host clock, so
//! the same inputs and grants give the same run.
//!
//! The session reads and writes frames through a `Link`, a byte stream with an
//! optional read timeout: it has no socket knowledge. Transports provide the
//! link (`transport.zig`), tests provide scripted ones.
//!
//! Outputs are traced signals watched through a `pin_tap.Dispatcher`; inputs
//! are the drivers of a `Wiring`, which the board file builds from its
//! `[lockstep]` section.
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const protocol = @import("protocol.zig");
const inputs_mod = @import("inputs.zig");
const can_port = @import("can_port.zig");
const pin_tap = @import("../pin_tap.zig");
const trace = @import("../trace.zig");

pub const GpioInput = inputs_mod.GpioInput;
pub const AnalogInput = inputs_mod.AnalogInput;
pub const CanPort = can_port.CanPort;

/// Byte stream to the master.
pub const Link = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const Error = error{
        /// The peer closed the connection.
        Closed,
        /// Nothing arrived within the timeout.
        Timeout,
        Failed,
    };

    pub const VTable = struct {
        /// Reads at least one byte into `buffer`, waiting at most
        /// `timeout_ns` (null: for ever). Returns how many bytes were read.
        read: *const fn (ptr: *anyopaque, buffer: []u8, timeout_ns: ?u64) Error!usize,
        /// Writes all of `bytes`.
        write: *const fn (ptr: *anyopaque, bytes: []const u8) Error!void,
    };

    fn readAll(self: Link, buffer: []u8, timeout_ns: ?u64) Error!void {
        var done: usize = 0;
        while (done < buffer.len) done += try self.vtable.read(self.ptr, buffer[done..], timeout_ns);
    }
};

/// An input of the master: a pin of the device and the driver that stimulates it.
pub const InputSlot = struct {
    /// Binding name: `gpio.GPIO8`, `analog.A2`.
    name: []const u8,
    driver: union(enum) {
        gpio: *GpioInput,
        analog: *AnalogInput,
    },
};

/// What the master can drive and watch, from the board file.
pub const Wiring = struct {
    inputs: []const InputSlot = &.{},
    /// Names of the traced signals watched (`epwm1.A`).
    outputs: []const []const u8 = &.{},
    /// CAN buses the master exchanges frames on.
    can: []const *CanPort = &.{},

    pub fn isEmpty(self: Wiring) bool {
        return self.inputs.len == 0 and self.outputs.len == 0 and self.can.len == 0;
    }
};

/// Why a grant could not be had.
pub const GrantError = error{
    /// The master closed the connection, or sent `bye`.
    Disconnected,
    /// No grant within the timeout.
    GrantTimeout,
    /// The master broke the protocol: `Session.failure` says how, and the
    /// master was told.
    Protocol,
    OutOfMemory,
};

/// Protocol violation, kept for the log of the run.
pub const Failure = struct {
    code: protocol.ErrorCode,
    message: [160]u8 = undefined,
    message_len: usize = 0,

    pub fn text(self: *const Failure) []const u8 {
        return self.message[0..self.message_len];
    }
};

pub const Session = struct {
    gpa: std.mem.Allocator,
    link: Link,
    wiring: Wiring,
    /// Longest wait for a grant, null for none.
    timeout_ns: ?u64,
    dispatcher: pin_tap.Dispatcher = .{},
    output_taps: []OutputTap = &.{},
    output_kinds: []protocol.OutputBinding = &.{},
    /// Changes seen, not reported yet.
    pending: std.ArrayList(protocol.OutputEvent) = .empty,
    /// Time of the last exchange: the master's inputs may not be older.
    reached_ps: u64 = 0,
    /// End of the current grant.
    grant_end_ps: u64 = 0,
    /// A grant was handed out, so a reply is due.
    granted: bool = false,
    /// Grants received.
    grants: u64 = 0,
    /// Exchanges the run asked for before the end of the grant (a conversion
    /// of a bound analog input was about to start), and those that came after
    /// the sampling instant.
    sample_stops: u64 = 0,
    late_sample_stops: u64 = 0,
    failure: ?Failure = null,
    /// A change of an output could not be stored.
    overflow: bool = false,
    /// Name of the output `connect` could not find.
    unknown_output: []const u8 = "",
    send_buffer: std.ArrayList(u8) = .empty,
    receive_buffer: std.ArrayList(u8) = .empty,
    changes: std.ArrayList(protocol.InputChange) = .empty,
    events: std.ArrayList(protocol.OutputEvent) = .empty,
    /// CAN frames of the grant (master's) and of the report (device side).
    can_in: std.ArrayList(protocol.CanEvent) = .empty,
    can_out: std.ArrayList(protocol.CanEvent) = .empty,
    /// Per CAN bus: stamp of its last frame.
    can_stamps: []u64 = &.{},
    scratch_can_stamps: []u64 = &.{},
    /// Per input: stamp of its last change, checked by the order of stamps.
    last_stamps: []u64 = &.{},
    scratch_stamps: []u64 = &.{},
    seen: []bool = &.{},

    const OutputTap = struct {
        session: *Session,
        index: u16,

        fn onChange(ptr: *anyopaque, now: pin_tap.Time, name: [:0]const u8, value: u64) void {
            _ = name;
            const tap: *OutputTap = @ptrCast(@alignCast(ptr));
            tap.session.pending.append(tap.session.gpa, .{ .output = tap.index, .ps = now.ps, .value = value }) catch {
                // A change lost would break determinism silently: the master
                // is told at the next exchange.
                tap.session.overflow = true;
            };
        }
    };

    pub fn init(gpa: std.mem.Allocator, link: Link, wiring: Wiring, timeout_ns: ?u64) !Session {
        const last_stamps = try gpa.alloc(u64, wiring.inputs.len);
        errdefer gpa.free(last_stamps);
        const scratch_stamps = try gpa.alloc(u64, wiring.inputs.len);
        errdefer gpa.free(scratch_stamps);
        const seen = try gpa.alloc(bool, wiring.outputs.len);
        errdefer gpa.free(seen);
        const can_stamps = try gpa.alloc(u64, wiring.can.len);
        errdefer gpa.free(can_stamps);
        const scratch_can_stamps = try gpa.alloc(u64, wiring.can.len);
        @memset(last_stamps, 0);
        @memset(can_stamps, 0);
        return .{
            .gpa = gpa,
            .link = link,
            .wiring = wiring,
            .timeout_ns = timeout_ns,
            .last_stamps = last_stamps,
            .scratch_stamps = scratch_stamps,
            .seen = seen,
            .can_stamps = can_stamps,
            .scratch_can_stamps = scratch_can_stamps,
        };
    }

    pub fn deinit(self: *Session) void {
        for (self.dispatcher.entries.items) |entry| self.gpa.free(entry.name);
        self.dispatcher.deinit(self.gpa);
        self.dispatcher.entries.deinit(self.gpa);
        self.gpa.free(self.output_taps);
        for (self.output_kinds) |kind| self.gpa.free(kind.name);
        self.gpa.free(self.output_kinds);
        self.pending.deinit(self.gpa);
        self.send_buffer.deinit(self.gpa);
        self.receive_buffer.deinit(self.gpa);
        self.changes.deinit(self.gpa);
        self.events.deinit(self.gpa);
        self.can_in.deinit(self.gpa);
        self.can_out.deinit(self.gpa);
        self.gpa.free(self.can_stamps);
        self.gpa.free(self.scratch_can_stamps);
        self.gpa.free(self.last_stamps);
        self.gpa.free(self.scratch_stamps);
        self.gpa.free(self.seen);
    }

    /// Subscribes to the output signals on `bus`, which must have them
    /// registered and not have begun. `error.UnknownSignal` names the signal
    /// in `unknown_output`. The session must not move afterwards.
    pub fn connect(self: *Session, bus: *trace.Bus) !void {
        self.output_taps = try self.gpa.alloc(OutputTap, self.wiring.outputs.len);
        var kinds: std.ArrayList(protocol.OutputBinding) = .empty;
        errdefer {
            for (kinds.items) |kind| self.gpa.free(kind.name);
            kinds.deinit(self.gpa);
        }
        for (self.wiring.outputs, self.output_taps, 0..) |name, *tap, index| {
            const dot = std.mem.indexOfScalar(u8, name, '.') orelse {
                self.unknown_output = name;
                return error.UnknownSignal;
            };
            const scope = name[0..dot];
            const signal_name = name[dot + 1 ..];
            const signal = for (bus.signals.items) |signal| {
                if (std.mem.eql(u8, signal.scope, scope) and std.mem.eql(u8, signal.name, signal_name)) break signal;
            } else {
                self.unknown_output = name;
                return error.UnknownSignal;
            };
            tap.* = .{ .session = self, .index = @intCast(index) };
            const binding_name = try self.gpa.dupe(u8, name);
            errdefer self.gpa.free(binding_name);
            try kinds.append(self.gpa, .{
                .kind = if (signal.kind == .real) .real else .wire,
                .width = signal.width,
                .name = binding_name,
            });
            const entry_name = try self.gpa.allocSentinel(u8, signal_name.len, 0);
            @memcpy(entry_name, signal_name);
            errdefer self.gpa.free(entry_name);
            try self.dispatcher.add(self.gpa, scope, entry_name, .{ .ptr = tap, .vtable = &.{ .on_change = OutputTap.onChange } });
        }
        self.output_kinds = try kinds.toOwnedSlice(self.gpa);
        try self.dispatcher.connect(self.gpa, bus);
    }

    /// Reads the master's `hello` and answers with the bindings. Run before
    /// the first `exchange`.
    pub fn handshake(self: *Session) GrantError!void {
        const frame = try self.receiveFrame();
        if (frame.type != .hello) return self.violation(.unexpected_frame, "expected hello, got frame type {d}", .{@intFromEnum(frame.type)});
        const peer_version = protocol.decodeHello(frame.payload) catch return self.violation(.malformed_frame, "malformed hello", .{});
        if (peer_version != protocol.version) {
            return self.violation(.unsupported_version, "protocol version {d} not supported (this emulator speaks {d})", .{ peer_version, protocol.version });
        }
        const input_bindings = try self.gpa.alloc(protocol.InputBinding, self.wiring.inputs.len);
        defer self.gpa.free(input_bindings);
        for (input_bindings, self.wiring.inputs) |*binding, slot| binding.* = .{
            .kind = switch (slot.driver) {
                .gpio => .gpio,
                .analog => .analog,
            },
            .name = slot.name,
        };
        const can_names = try self.gpa.alloc([]const u8, self.wiring.can.len);
        defer self.gpa.free(can_names);
        for (can_names, self.wiring.can) |*name, port| name.* = port.name;
        try protocol.encodeBindings(self.gpa, &self.send_buffer, input_bindings, self.output_kinds, can_names);
        try self.send();
    }

    /// Reports the time reached and the outputs since the last exchange, then
    /// waits for the next grant and applies its inputs. `reached_ps` is the
    /// current emulated time. The first call (no grant yet) reports nothing.
    pub fn exchange(self: *Session, reached_ps: u64) GrantError!void {
        self.dispatcher.flush();
        if (self.overflow) return self.violation(.malformed_frame, "out of memory collecting outputs", .{});
        self.reached_ps = reached_ps;
        if (self.granted) {
            try self.collect(reached_ps);
            try protocol.encodeReached(self.gpa, &self.send_buffer, reached_ps, self.events.items, self.can_out.items);
            try self.send();
        }
        for (self.wiring.inputs) |slot| switch (slot.driver) {
            .analog => |input| input.prune(reached_ps -| inputs_mod.retain_ps),
            .gpio => {},
        };
        const frame = try self.receiveFrame();
        switch (frame.type) {
            .bye => return error.Disconnected,
            .advance => {},
            else => return self.violation(.unexpected_frame, "expected advance, got frame type {d}", .{@intFromEnum(frame.type)}),
        }
        const advance = protocol.decodeAdvance(self.gpa, frame.payload, &self.changes, &self.can_in) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.violation(.malformed_frame, "malformed advance", .{}),
        };
        try self.validate(advance.changes);
        try self.validateCan(advance.can_frames);
        try self.apply(advance.changes, advance.to_ps);
        try self.applyCan(advance.can_frames);
        self.granted = true;
        self.grants += 1;
        self.grant_end_ps = advance.to_ps;
    }

    /// Ends the session: tells the master why the run stopped and what the
    /// device drove since the last exchange. Errors are ignored: the master
    /// may be gone.
    pub fn finish(self: *Session, reason: u8, reached_ps: u64) void {
        self.dispatcher.flush();
        self.collect(reached_ps) catch return;
        protocol.encodeEnd(self.gpa, &self.send_buffer, reason, reached_ps, self.events.items, self.can_out.items) catch return;
        self.send() catch {};
    }

    /// Tells the master a protocol violation (`failure`) ended the session.
    pub fn reject(self: *Session) void {
        const failure = self.failure orelse return;
        protocol.encodeError(self.gpa, &self.send_buffer, failure.code, failure.text()) catch return;
        self.send() catch {};
    }

    /// Fills `events` with the outputs of the pending changes up to `reached_ps`:
    /// every change of a wire, the last value of a real.
    fn collect(self: *Session, reached_ps: u64) GrantError!void {
        // Frames that ended by now are on the bus timeline once it is run up
        // to the time reached.
        self.can_out.clearRetainingCapacity();
        for (self.wiring.can, 0..) |port, index| {
            port.advance(reached_ps);
            if (port.overflow) return self.violation(.malformed_frame, "{s}: out of memory collecting CAN frames", .{port.name});
            try port.collect(@intCast(index), reached_ps, &self.can_out);
        }
        self.events.clearRetainingCapacity();
        @memset(self.seen, false);
        var index = self.pending.items.len;
        while (index > 0) {
            index -= 1;
            const event = self.pending.items[index];
            if (event.ps > reached_ps) continue;
            if (self.output_kinds[event.output].kind == .real) {
                if (self.seen[event.output]) continue;
                self.seen[event.output] = true;
            }
            try self.events.append(self.gpa, event);
        }
        std.mem.reverse(protocol.OutputEvent, self.events.items);
        // What lies beyond the time reached waits for the next reply.
        var kept: usize = 0;
        for (self.pending.items) |event| {
            if (event.ps <= reached_ps) continue;
            self.pending.items[kept] = event;
            kept += 1;
        }
        self.pending.shrinkRetainingCapacity(kept);
        const reply_bytes = protocol.header_bytes + 1 + 1 + 8 + 4 + self.events.items.len * protocol.output_event_bytes +
            4 + self.can_out.items.len * protocol.can_event_max_bytes;
        if (reply_bytes > protocol.max_frame_bytes) {
            return self.violation(.malformed_frame, "{d} output changes in one grant do not fit a frame: use shorter grants", .{self.events.items.len});
        }
    }

    /// Checks a grant's inputs before any is applied: known inputs, values,
    /// stamps not before the time reached and in order for each input.
    fn validate(self: *Session, changes: []const protocol.InputChange) GrantError!void {
        @memcpy(self.scratch_stamps, self.last_stamps);
        for (changes) |change| {
            if (change.input >= self.wiring.inputs.len) {
                return self.violation(.unknown_input, "input {d} is not bound (the board file binds {d})", .{ change.input, self.wiring.inputs.len });
            }
            const slot = self.wiring.inputs[change.input];
            if (change.stamp_ps < self.reached_ps) {
                return self.violation(.stamp_in_past, "{s}: time stamp {d} ps is before the current time {d} ps", .{ slot.name, change.stamp_ps, self.reached_ps });
            }
            if (change.stamp_ps < self.scratch_stamps[change.input]) {
                return self.violation(.stamp_order, "{s}: time stamp {d} ps is before the previous change of the input ({d} ps)", .{ slot.name, change.stamp_ps, self.scratch_stamps[change.input] });
            }
            self.scratch_stamps[change.input] = change.stamp_ps;
            switch (slot.driver) {
                .gpio => if (change.value != 0 and change.value != 1) {
                    return self.violation(.bad_value, "{s}: a pin level is 0 or 1, got {d}", .{ slot.name, change.value });
                },
                .analog => {},
            }
        }
    }

    /// Checks the CAN frames of a grant: known bus, stamps not before the
    /// time reached and in order for each bus.
    fn validateCan(self: *Session, frames: []const protocol.CanEvent) GrantError!void {
        @memcpy(self.scratch_can_stamps, self.can_stamps);
        for (frames) |event| {
            if (event.bus >= self.wiring.can.len) {
                return self.violation(.unknown_input, "CAN bus {d} is not bound (the board file binds {d})", .{ event.bus, self.wiring.can.len });
            }
            const name = self.wiring.can[event.bus].name;
            if (event.ps < self.reached_ps) {
                return self.violation(.stamp_in_past, "{s}: time stamp {d} ps is before the current time {d} ps", .{ name, event.ps, self.reached_ps });
            }
            if (event.ps < self.scratch_can_stamps[event.bus]) {
                return self.violation(.stamp_order, "{s}: time stamp {d} ps is before the previous frame of the bus ({d} ps)", .{ name, event.ps, self.scratch_can_stamps[event.bus] });
            }
            self.scratch_can_stamps[event.bus] = event.ps;
        }
    }

    fn applyCan(self: *Session, frames: []const protocol.CanEvent) GrantError!void {
        for (frames) |event| try self.wiring.can[event.bus].push(event.ps, event.frame);
        @memcpy(self.can_stamps, self.scratch_can_stamps);
    }

    fn apply(self: *Session, changes: []const protocol.InputChange, to_ps: u64) GrantError!void {
        for (self.wiring.inputs) |slot| switch (slot.driver) {
            .analog => |input| input.horizon_ps = to_ps,
            .gpio => {},
        };
        for (changes) |change| {
            switch (self.wiring.inputs[change.input].driver) {
                .gpio => |input| try input.push(change.stamp_ps, change.value == 1),
                .analog => |input| try input.push(change.stamp_ps, change.value, change.slope_uv_per_s orelse 0, to_ps),
            }
        }
        @memcpy(self.last_stamps, self.scratch_stamps);
    }

    const Frame = struct { type: protocol.Type, payload: []const u8 };

    fn receiveFrame(self: *Session) GrantError!Frame {
        var header: [protocol.header_bytes]u8 = undefined;
        try self.readAll(&header);
        const length = std.mem.readInt(u32, &header, .little);
        if (length < 1 or length > protocol.max_frame_bytes) {
            return self.violation(.malformed_frame, "frame length {d} out of range (1 to {d})", .{ length, protocol.max_frame_bytes });
        }
        try self.receive_buffer.resize(self.gpa, length);
        try self.readAll(self.receive_buffer.items);
        return .{ .type = @enumFromInt(self.receive_buffer.items[0]), .payload = self.receive_buffer.items[1..] };
    }

    fn readAll(self: *Session, buffer: []u8) GrantError!void {
        self.link.readAll(buffer, self.timeout_ns) catch |err| return switch (err) {
            error.Timeout => error.GrantTimeout,
            error.Closed, error.Failed => error.Disconnected,
        };
    }

    fn send(self: *Session) GrantError!void {
        self.link.vtable.write(self.link.ptr, self.send_buffer.items) catch return error.Disconnected;
    }

    fn violation(self: *Session, code: protocol.ErrorCode, comptime format: []const u8, args: anytype) GrantError {
        var failure: Failure = .{ .code = code };
        const text = std.fmt.bufPrint(&failure.message, format, args) catch &failure.message;
        failure.message_len = text.len;
        self.failure = failure;
        self.reject();
        return error.Protocol;
    }
};

const testing = std.testing;
const timebase = @import("../timebase.zig");
const can_bus = @import("../vbus/can/bus.zig");

/// Master stand-in: serves canned bytes, records what the session writes.
const ScriptLink = struct {
    incoming: std.ArrayList(u8) = .empty,
    position: usize = 0,
    written: std.ArrayList(u8) = .empty,
    /// What reading past the script does.
    exhausted: Link.Error = error.Closed,

    fn deinit(self: *ScriptLink) void {
        self.incoming.deinit(testing.allocator);
        self.written.deinit(testing.allocator);
    }

    fn link(self: *ScriptLink) Link {
        return .{ .ptr = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ptr: *anyopaque, buffer: []u8, _: ?u64) Link.Error!usize {
        const self: *ScriptLink = @ptrCast(@alignCast(ptr));
        if (self.position == self.incoming.items.len) return self.exhausted;
        const count = @min(buffer.len, self.incoming.items.len - self.position);
        @memcpy(buffer[0..count], self.incoming.items[self.position..][0..count]);
        self.position += count;
        return count;
    }

    fn write(ptr: *anyopaque, bytes: []const u8) Link.Error!void {
        const self: *ScriptLink = @ptrCast(@alignCast(ptr));
        self.written.appendSlice(testing.allocator, bytes) catch return error.Failed;
    }

    fn push(self: *ScriptLink, frame: []const u8) !void {
        try self.incoming.appendSlice(testing.allocator, frame);
    }

    /// The frames written, from `from`: type of each, payload copied.
    fn frameAt(self: *const ScriptLink, offset: *usize) ?struct { type: protocol.Type, payload: []const u8 } {
        if (offset.* >= self.written.items.len) return null;
        const length = std.mem.readInt(u32, self.written.items[offset.*..][0..4], .little);
        const body = self.written.items[offset.* + 4 ..][0..length];
        offset.* += 4 + length;
        return .{ .type = @enumFromInt(body[0]), .payload = body[1..] };
    }
};

const Rig = struct {
    link: ScriptLink = .{},
    cycles: u64 = 0,
    time: timebase.TimeBase = undefined,
    bus: trace.Bus = undefined,
    gpio: GpioInput = undefined,
    analog: AnalogInput = undefined,
    slots: [2]InputSlot = undefined,
    outputs: [3][]const u8 = .{ "gpio.GPIO0", "dac.DACA", "epwm1.A" },
    pin: trace.SignalId = 0,
    volts: trace.SignalId = 0,
    session: Session = undefined,
    send: std.ArrayList(u8) = .empty,
    can_ports: []const *CanPort = &.{},

    fn start(self: *Rig, timeout_ns: ?u64) !void {
        const gpa = testing.allocator;
        self.time = .init(&self.cycles, 100_000_000);
        self.bus = .init(&self.time);
        self.pin = try self.bus.register(gpa, .{ .scope = "gpio", .name = "GPIO0" });
        self.volts = try self.bus.register(gpa, .{ .scope = "dac", .name = "DACA", .width = 64, .kind = .real });
        _ = try self.bus.register(gpa, .{ .scope = "epwm1", .name = "A" });
        self.gpio = .{ .gpa = gpa };
        self.analog = .{ .gpa = gpa };
        self.slots = .{
            .{ .name = "gpio.GPIO8", .driver = .{ .gpio = &self.gpio } },
            .{ .name = "analog.A2", .driver = .{ .analog = &self.analog } },
        };
        self.session = try .init(gpa, self.link.link(), .{ .inputs = &self.slots, .outputs = &self.outputs, .can = self.can_ports }, timeout_ns);
        try self.session.connect(&self.bus);
        try self.bus.begin(gpa);
    }

    fn stop(self: *Rig) void {
        self.session.deinit();
        self.bus.deinit(testing.allocator);
        self.gpio.edges.deinit(testing.allocator);
        self.analog.points.deinit(testing.allocator);
        self.link.deinit();
        self.send.deinit(testing.allocator);
    }

    fn hello(self: *Rig) !void {
        try protocol.encodeHello(testing.allocator, &self.send);
        try self.link.push(self.send.items);
    }

    fn advance(self: *Rig, to_ps: u64, changes: []const protocol.InputChange) !void {
        try protocol.encodeAdvance(testing.allocator, &self.send, to_ps, changes, &.{});
        try self.link.push(self.send.items);
    }
};

test "lockstep session: handshake lists the bindings" {
    var rig: Rig = .{};
    try rig.start(null);
    defer rig.stop();
    try rig.hello();
    try rig.session.handshake();
    var offset: usize = 0;
    const frame = rig.link.frameAt(&offset).?;
    try testing.expectEqual(protocol.Type.bindings, frame.type);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bindings = try protocol.decodeBindings(arena.allocator(), frame.payload);
    try testing.expectEqualStrings("gpio.GPIO8", bindings.inputs[0].name);
    try testing.expectEqual(protocol.InputKind.analog, bindings.inputs[1].kind);
    try testing.expectEqual(protocol.OutputKind.real, bindings.outputs[1].kind);
    try testing.expectEqual(@as(u8, 64), bindings.outputs[1].width);
}

test "lockstep session: inputs reach the drivers, outputs come back up to the time reached" {
    var rig: Rig = .{};
    try rig.start(null);
    defer rig.stop();
    try rig.hello();
    try rig.advance(1_000, &.{
        .{ .input = 0, .stamp_ps = 0, .value = 1 },
        .{ .input = 1, .stamp_ps = 200, .value = 1_000_000, .slope_uv_per_s = 1_000_000_000_000 },
    });
    try rig.advance(2_000, &.{});
    try rig.advance(3_000, &.{});
    try rig.session.handshake();
    try rig.session.exchange(0);
    try testing.expectEqual(@as(u64, 1_000), rig.session.grant_end_ps);
    try testing.expect(rig.gpio.level(.{ .cycle = 0, .ps = 0 }));
    try testing.expectEqual(@as(i64, 1_000_300), rig.analog.microvolts(500, "A2"));
    // The device drives its outputs, a change past the time reached waits.
    rig.bus.publishAt(rig.pin, 1, 20, 200_000);
    rig.bus.publishAt(rig.volts, 5, 21, 210_000);
    rig.bus.publishAt(rig.volts, 7, 22, 220_000);
    rig.bus.publishAt(rig.pin, 0, 90, 900_000);
    try rig.session.exchange(500_000);
    try testing.expectEqual(@as(u64, 2_000), rig.session.grant_end_ps);
    var offset: usize = 0;
    _ = rig.link.frameAt(&offset).?;
    const reply = rig.link.frameAt(&offset).?;
    try testing.expectEqual(protocol.Type.reached, reply.type);
    var events: std.ArrayList(protocol.OutputEvent) = .empty;
    defer events.deinit(testing.allocator);
    var can_events: std.ArrayList(protocol.CanEvent) = .empty;
    defer can_events.deinit(testing.allocator);
    const outcome = try protocol.decodeOutcome(testing.allocator, .reached, reply.payload, &events, &can_events);
    try testing.expectEqual(@as(u64, 500_000), outcome.reached_ps);
    // The wire change, then only the last value of the real.
    try testing.expectEqualSlices(protocol.OutputEvent, &.{
        .{ .output = 0, .ps = 200_000, .value = 1 },
        .{ .output = 1, .ps = 220_000, .value = 7 },
    }, outcome.events);
    // The held change comes with the next reply.
    try rig.session.exchange(1_000_000);
    const later = rig.link.frameAt(&offset).?;
    const next = try protocol.decodeOutcome(testing.allocator, .reached, later.payload, &events, &can_events);
    try testing.expectEqualSlices(protocol.OutputEvent, &.{.{ .output = 0, .ps = 900_000, .value = 0 }}, next.events);
}

fn expectViolation(rig: *Rig, code: protocol.ErrorCode, expected: error{ Protocol, Disconnected, GrantTimeout }) !void {
    try rig.session.handshake();
    try testing.expectError(expected, rig.session.exchange(0));
    if (expected == error.Protocol) {
        try testing.expectEqual(code, rig.session.failure.?.code);
        var offset: usize = 0;
        _ = rig.link.frameAt(&offset).?;
        const frame = rig.link.frameAt(&offset).?;
        try testing.expectEqual(protocol.Type.@"error", frame.type);
        const decoded = try protocol.decodeError(frame.payload);
        try testing.expectEqual(@intFromEnum(code), decoded.code);
        try testing.expect(decoded.message.len != 0);
    }
}

test "lockstep session: faults end the session cleanly" {
    // Stamp before the current time (here: after a first grant to 1 us, a change at 0).
    {
        var rig: Rig = .{};
        try rig.start(null);
        defer rig.stop();
        try rig.hello();
        try rig.advance(1_000_000, &.{});
        try rig.advance(2_000_000, &.{.{ .input = 0, .stamp_ps = 999_999, .value = 1 }});
        try rig.session.handshake();
        try rig.session.exchange(0);
        try testing.expectError(error.Protocol, rig.session.exchange(1_000_000));
        try testing.expectEqual(protocol.ErrorCode.stamp_in_past, rig.session.failure.?.code);
        // Nothing of the rejected grant was applied.
        try testing.expect(!rig.gpio.level(.{ .cycle = 0, .ps = 5_000_000 }));
    }
    // Unknown input, stamps out of order, bad pin level.
    const bad = [_]struct { changes: []const protocol.InputChange, code: protocol.ErrorCode }{
        .{ .changes = &.{.{ .input = 2, .stamp_ps = 0, .value = 1 }}, .code = .unknown_input },
        .{ .changes = &.{ .{ .input = 0, .stamp_ps = 50, .value = 1 }, .{ .input = 0, .stamp_ps = 40, .value = 0 } }, .code = .stamp_order },
        .{ .changes = &.{.{ .input = 0, .stamp_ps = 0, .value = 2 }}, .code = .bad_value },
    };
    for (bad) |case| {
        var rig: Rig = .{};
        try rig.start(null);
        defer rig.stop();
        try rig.hello();
        try rig.advance(100, case.changes);
        try expectViolation(&rig, case.code, error.Protocol);
    }
}

test "lockstep session: malformed frames" {
    // Length 0, length too large, count not fitting the payload, truncated
    // hello, wrong first frame, unsupported version, advance before hello.
    const header = struct {
        fn of(length: u32) [4]u8 {
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, length, .little);
            return bytes;
        }
    };
    {
        var rig: Rig = .{};
        try rig.start(null);
        defer rig.stop();
        try rig.link.push(&header.of(0));
        try testing.expectError(error.Protocol, rig.session.handshake());
        try testing.expectEqual(protocol.ErrorCode.malformed_frame, rig.session.failure.?.code);
    }
    {
        var rig: Rig = .{};
        try rig.start(null);
        defer rig.stop();
        try rig.link.push(&header.of(protocol.max_frame_bytes + 1));
        try testing.expectError(error.Protocol, rig.session.handshake());
    }
    {
        var rig: Rig = .{};
        try rig.start(null);
        defer rig.stop();
        try rig.hello();
        // advance claiming 3 changes with none.
        try rig.advance(1, &.{});
        std.mem.writeInt(u32, rig.link.incoming.items[rig.link.incoming.items.len - 4 ..][0..4], 3, .little);
        try rig.session.handshake();
        try testing.expectError(error.Protocol, rig.session.exchange(0));
        try testing.expectEqual(protocol.ErrorCode.malformed_frame, rig.session.failure.?.code);
    }
    {
        var rig: Rig = .{};
        try rig.start(null);
        defer rig.stop();
        try rig.link.push(&(header.of(2) ++ [_]u8{ @intFromEnum(protocol.Type.hello), 1 }));
        try testing.expectError(error.Protocol, rig.session.handshake());
        try testing.expectEqual(protocol.ErrorCode.malformed_frame, rig.session.failure.?.code);
    }
    {
        var rig: Rig = .{};
        try rig.start(null);
        defer rig.stop();
        try rig.advance(1, &.{});
        try testing.expectError(error.Protocol, rig.session.handshake());
        try testing.expectEqual(protocol.ErrorCode.unexpected_frame, rig.session.failure.?.code);
    }
    {
        var rig: Rig = .{};
        try rig.start(null);
        defer rig.stop();
        try rig.link.push(&(header.of(3) ++ [_]u8{ @intFromEnum(protocol.Type.hello), 9, 0 }));
        try testing.expectError(error.Protocol, rig.session.handshake());
        try testing.expectEqual(protocol.ErrorCode.unsupported_version, rig.session.failure.?.code);
    }
    {
        // A reply frame where the master must send a grant.
        var rig: Rig = .{};
        try rig.start(null);
        defer rig.stop();
        try rig.hello();
        try protocol.encodeReached(testing.allocator, &rig.send, 1, &.{}, &.{});
        try rig.link.push(rig.send.items);
        try rig.session.handshake();
        try testing.expectError(error.Protocol, rig.session.exchange(0));
        try testing.expectEqual(protocol.ErrorCode.unexpected_frame, rig.session.failure.?.code);
    }
}

test "lockstep session: disconnect, bye and grant timeout" {
    {
        var rig: Rig = .{};
        try rig.start(null);
        defer rig.stop();
        try rig.hello();
        try rig.session.handshake();
        // The stream ends mid-frame, then at a frame boundary.
        try rig.link.push(&.{ 9, 0 });
        try testing.expectError(error.Disconnected, rig.session.exchange(0));
    }
    {
        var rig: Rig = .{};
        try rig.start(null);
        defer rig.stop();
        try rig.hello();
        try rig.session.handshake();
        try protocol.encodeBye(testing.allocator, &rig.send);
        try rig.link.push(rig.send.items);
        try testing.expectError(error.Disconnected, rig.session.exchange(0));
    }
    {
        var rig: Rig = .{};
        rig.link.exhausted = error.Timeout;
        try rig.start(1_000_000);
        defer rig.stop();
        try rig.hello();
        try rig.session.handshake();
        try testing.expectError(error.GrantTimeout, rig.session.exchange(0));
    }
}

test "lockstep session: an unbound output is refused" {
    var rig: Rig = .{};
    rig.outputs[2] = "epwm9.A";
    // `start` registers three signals but the wiring names a fourth.
    const gpa = testing.allocator;
    rig.time = .init(&rig.cycles, 100_000_000);
    rig.bus = .init(&rig.time);
    defer rig.bus.deinit(gpa);
    _ = try rig.bus.register(gpa, .{ .scope = "gpio", .name = "GPIO0" });
    _ = try rig.bus.register(gpa, .{ .scope = "dac", .name = "DACA" });
    var session = try Session.init(gpa, rig.link.link(), .{ .outputs = &rig.outputs }, null);
    defer session.deinit();
    try testing.expectError(error.UnknownSignal, session.connect(&rig.bus));
    try testing.expectEqualStrings("epwm9.A", session.unknown_output);
}

test "lockstep session: the end frame carries the reason and the last outputs" {
    var rig: Rig = .{};
    try rig.start(null);
    defer rig.stop();
    rig.bus.publishAt(rig.pin, 1, 5, 50_000);
    rig.session.finish(5, 60_000);
    var offset: usize = 0;
    const frame = rig.link.frameAt(&offset).?;
    try testing.expectEqual(protocol.Type.end, frame.type);
    var events: std.ArrayList(protocol.OutputEvent) = .empty;
    defer events.deinit(testing.allocator);
    var can_events: std.ArrayList(protocol.CanEvent) = .empty;
    defer can_events.deinit(testing.allocator);
    const outcome = try protocol.decodeOutcome(testing.allocator, .end, frame.payload, &events, &can_events);
    try testing.expectEqual(@as(?u8, 5), outcome.end_reason);
    try testing.expectEqual(@as(usize, 1), outcome.events.len);
}

/// Acknowledges, answers every frame with the identifier + 1 right away.
const CanDevice = struct {
    pending: ?can_bus.Frame = null,

    pub fn nextTx(self: *CanDevice) ?can_bus.TxRequest {
        return .{ .frame = &(self.pending orelse return null), .ready_ps = 0 };
    }

    pub fn onTxDone(self: *CanDevice, _: can_bus.Time, _: *const can_bus.Frame, acked: bool) void {
        if (acked) self.pending = null;
    }

    pub fn onRx(self: *CanDevice, _: can_bus.Time, frame: *const can_bus.Frame) void {
        var answer = frame.*;
        answer.id += 1;
        self.pending = answer;
    }
};

test "lockstep session: CAN frames go to the bus from their stamp, the device's come back" {
    var rig: Rig = .{};
    var can_bus_state: can_bus.Bus = .init("MCANA", .{ .bit_rate = 1_000_000 });
    defer can_bus_state.deinit(testing.allocator);
    var port: CanPort = .{ .gpa = testing.allocator, .name = "MCANA" };
    defer port.deinit();
    var device: CanDevice = .{};
    try port.attach(&can_bus_state);
    _ = try can_bus_state.attach(testing.allocator, .of(CanDevice, &device));
    const ports = [_]*CanPort{&port};
    rig.can_ports = &ports;
    try rig.start(null);
    defer rig.stop();
    try rig.hello();
    try rig.session.handshake();
    try rig.advance(50_000_000, &.{});
    try rig.session.exchange(0);
    var offset: usize = 0;
    const bindings_frame = rig.link.frameAt(&offset).?;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bindings = try protocol.decodeBindings(arena.allocator(), bindings_frame.payload);
    try testing.expectEqualStrings("MCANA", bindings.can_buses[0]);

    // Frame stamped at 100 us, grant to 1 ms: the answer ends inside it.
    rig.send.clearRetainingCapacity();
    try protocol.encodeAdvance(testing.allocator, &rig.send, 1_000_000_000, &.{}, &.{.{ .bus = 0, .ps = 100_000_000, .frame = .classic(0x100, false, &.{7}) }});
    try rig.link.push(rig.send.items);
    try rig.advance(2_000_000_000, &.{});
    try rig.session.exchange(50_000_000);
    _ = rig.link.frameAt(&offset).?;
    try rig.session.exchange(1_000_000_000);
    const reply = rig.link.frameAt(&offset).?;
    var events: std.ArrayList(protocol.OutputEvent) = .empty;
    defer events.deinit(testing.allocator);
    var frames: std.ArrayList(protocol.CanEvent) = .empty;
    defer frames.deinit(testing.allocator);
    const outcome = try protocol.decodeOutcome(testing.allocator, .reached, reply.payload, &events, &frames);
    try testing.expectEqual(1, outcome.can_frames.len);
    try testing.expectEqual(0x101, outcome.can_frames[0].frame.id);
    try testing.expect(outcome.can_frames[0].ps > 100_000_000 and outcome.can_frames[0].ps < 1_000_000_000);

    // A frame stamped before the time reached is refused.
    rig.send.clearRetainingCapacity();
    try protocol.encodeAdvance(testing.allocator, &rig.send, 3_000_000_000, &.{}, &.{.{ .bus = 0, .ps = 1, .frame = .classic(0x100, false, &.{}) }});
    try rig.link.push(rig.send.items);
    try testing.expectError(error.Protocol, rig.session.exchange(2_000_000_000));
    try testing.expectEqual(protocol.ErrorCode.stamp_in_past, rig.session.failure.?.code);
}
