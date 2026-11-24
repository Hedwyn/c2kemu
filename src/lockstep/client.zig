//! Master side of the lockstep protocol: connects to an emulator, then grants
//! it time and exchanges inputs and outputs. Used by the tests and by masters
//! written in Zig; other languages implement the frames of
//! `docs/reference/lockstep.md`.
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const protocol = @import("protocol.zig");
const session = @import("session.zig");

pub const Link = session.Link;

pub const Error = error{
    /// The emulator closed the connection.
    Disconnected,
    /// The emulator refused the session or ended it with an `error` frame: see
    /// `Client.rejectionText`.
    Rejected,
    /// A name is not in the binding lists.
    UnboundName,
    /// The emulator sent a frame this client does not understand.
    MalformedFrame,
    UnsupportedVersion,
    OutOfMemory,
};

/// What the emulator reported for one grant.
pub const Outcome = struct {
    /// Time the device reached, at or after the grant.
    reached_ps: u64,
    /// Changes of the outputs up to `reached_ps`, valid until the next call.
    events: []const protocol.OutputEvent,
    /// Frames that ended on the bound CAN buses up to `reached_ps`, valid
    /// until the next call.
    can_frames: []const protocol.CanEvent = &.{},
    /// Set when the run ended: the stop reason of the emulator (`cpu.stop_reason`).
    end_reason: ?u8,
};

pub const Client = struct {
    gpa: std.mem.Allocator,
    link: Link,
    arena: std.heap.ArenaAllocator,
    inputs: []const protocol.InputBinding = &.{},
    outputs: []const protocol.OutputBinding = &.{},
    can_buses: []const []const u8 = &.{},
    /// Text of the last `error` frame.
    rejection: [512]u8 = undefined,
    rejection_len: usize = 0,
    send_buffer: std.ArrayList(u8) = .empty,
    receive_buffer: std.ArrayList(u8) = .empty,
    events: std.ArrayList(protocol.OutputEvent) = .empty,
    can_events: std.ArrayList(protocol.CanEvent) = .empty,

    /// Sends `hello` and reads the bindings.
    pub fn init(gpa: std.mem.Allocator, link: Link) Error!Client {
        var self: Client = .{ .gpa = gpa, .link = link, .arena = .init(gpa) };
        errdefer self.deinit();
        try protocol.encodeHello(gpa, &self.send_buffer);
        try self.send();
        const frame = try self.receive();
        switch (frame.type) {
            .bindings => {},
            .@"error" => return self.reject(frame.payload),
            else => return error.MalformedFrame,
        }
        const bindings = protocol.decodeBindings(self.arena.allocator(), frame.payload) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsupportedVersion => return error.UnsupportedVersion,
            else => return error.MalformedFrame,
        };
        self.inputs = bindings.inputs;
        self.outputs = bindings.outputs;
        self.can_buses = bindings.can_buses;
        return self;
    }

    pub fn deinit(self: *Client) void {
        self.arena.deinit();
        self.send_buffer.deinit(self.gpa);
        self.receive_buffer.deinit(self.gpa);
        self.events.deinit(self.gpa);
        self.can_events.deinit(self.gpa);
    }

    pub fn rejectionText(self: *const Client) []const u8 {
        return self.rejection[0..self.rejection_len];
    }

    /// Index of the input bound as `name` (`analog.A2`).
    pub fn input(self: *const Client, name: []const u8) Error!u16 {
        for (self.inputs, 0..) |binding, index| {
            if (std.mem.eql(u8, binding.name, name)) return @intCast(index);
        }
        return error.UnboundName;
    }

    /// Index of the output bound as `name` (`epwm1.A`).
    pub fn output(self: *const Client, name: []const u8) Error!u16 {
        for (self.outputs, 0..) |binding, index| {
            if (std.mem.eql(u8, binding.name, name)) return @intCast(index);
        }
        return error.UnboundName;
    }

    /// Index of the CAN bus bound as `name` (`MCANA`).
    pub fn canBus(self: *const Client, name: []const u8) Error!u16 {
        for (self.can_buses, 0..) |bus, index| {
            if (std.mem.eql(u8, bus, name)) return @intCast(index);
        }
        return error.UnboundName;
    }

    /// Grants the device time up to `to_ps` with `changes` applied from their
    /// stamps, and waits for what it reached.
    pub fn advance(self: *Client, to_ps: u64, changes: []const protocol.InputChange) Error!Outcome {
        return self.advanceWithCan(to_ps, changes, &.{});
    }

    /// As `advance`, with CAN frames sent on the bound buses from their stamps.
    pub fn advanceWithCan(self: *Client, to_ps: u64, changes: []const protocol.InputChange, can_frames: []const protocol.CanEvent) Error!Outcome {
        try protocol.encodeAdvance(self.gpa, &self.send_buffer, to_ps, changes, can_frames);
        try self.send();
        return self.outcome();
    }

    /// Sends bytes as they are, to test how the emulator takes a broken frame.
    pub fn sendRaw(self: *Client, bytes: []const u8) Error!void {
        self.link.vtable.write(self.link.ptr, bytes) catch return error.Disconnected;
    }

    /// Reads the answer to a grant.
    pub fn outcome(self: *Client) Error!Outcome {
        const frame = try self.receive();
        switch (frame.type) {
            .reached, .end => {},
            .@"error" => return self.reject(frame.payload),
            else => return error.MalformedFrame,
        }
        const decoded = protocol.decodeOutcome(self.gpa, frame.type, frame.payload, &self.events, &self.can_events) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.MalformedFrame,
        };
        return .{ .reached_ps = decoded.reached_ps, .events = decoded.events, .can_frames = decoded.can_frames, .end_reason = decoded.end_reason };
    }

    /// Ends the run from the master side.
    pub fn bye(self: *Client) void {
        protocol.encodeBye(self.gpa, &self.send_buffer) catch return;
        self.send() catch {};
    }

    fn reject(self: *Client, payload: []const u8) Error {
        const decoded = protocol.decodeError(payload) catch return error.MalformedFrame;
        const length = @min(decoded.message.len, self.rejection.len);
        @memcpy(self.rejection[0..length], decoded.message[0..length]);
        self.rejection_len = length;
        return error.Rejected;
    }

    const Frame = struct { type: protocol.Type, payload: []const u8 };

    fn receive(self: *Client) Error!Frame {
        var header: [protocol.header_bytes]u8 = undefined;
        try self.readAll(&header);
        const length = std.mem.readInt(u32, &header, .little);
        if (length < 1 or length > protocol.max_frame_bytes) return error.MalformedFrame;
        try self.receive_buffer.resize(self.gpa, length);
        try self.readAll(self.receive_buffer.items);
        return .{ .type = @enumFromInt(self.receive_buffer.items[0]), .payload = self.receive_buffer.items[1..] };
    }

    fn readAll(self: *Client, buffer: []u8) Error!void {
        var done: usize = 0;
        while (done < buffer.len) {
            done += self.link.vtable.read(self.link.ptr, buffer[done..], null) catch return error.Disconnected;
        }
    }

    fn send(self: *Client) Error!void {
        self.link.vtable.write(self.link.ptr, self.send_buffer.items) catch return error.Disconnected;
    }
};

const transport = @import("transport.zig");
const testing = std.testing;

const Served = struct {
    err: ?session.GrantError = null,
    grants: u64 = 0,
};

/// Emulator stand-in: grants end exactly where asked, no CPU behind.
fn serve(listener: *transport.Listener, io: std.Io, timeout_ns: ?u64, served: *Served) void {
    const stream = listener.accept(io) catch return;
    var stream_link: transport.StreamLink = undefined;
    stream_link.init(io, stream);
    defer stream_link.close();
    var inputs: session.GpioInput = .{ .gpa = testing.allocator };
    defer inputs.edges.deinit(testing.allocator);
    const slots = [_]session.InputSlot{.{ .name = "gpio.GPIO8", .driver = .{ .gpio = &inputs } }};
    var session_state = session.Session.init(testing.allocator, stream_link.link(), .{ .inputs = &slots }, timeout_ns) catch return;
    defer session_state.deinit();
    session_state.handshake() catch |err| {
        served.err = err;
        return;
    };
    var reached: u64 = 0;
    while (true) {
        session_state.exchange(reached) catch |err| {
            served.err = err;
            return;
        };
        reached = session_state.grant_end_ps;
        served.grants = session_state.grants;
    }
}

fn roundTrip(endpoint: transport.Endpoint) !void {
    const io = testing.io;
    var listener: transport.Listener = try .open(io, endpoint);
    defer listener.close(io);
    const target: transport.Endpoint = switch (endpoint) {
        .tcp => .{ .tcp = listener.port() },
        .unix => endpoint,
    };
    var served: Served = .{};
    const thread = try std.Thread.spawn(.{}, serve, .{ &listener, io, null, &served });
    var stream_link: transport.StreamLink = undefined;
    stream_link.init(io, try transport.connect(io, target));
    var client: Client = try .init(testing.allocator, stream_link.link());
    defer client.deinit();
    try testing.expectEqual(@as(u16, 0), try client.input("gpio.GPIO8"));
    try testing.expectError(error.UnboundName, client.input("gpio.GPIO9"));
    var reached: u64 = 0;
    for (1..4) |step| {
        const outcome = try client.advance(step * 1_000, &.{.{ .input = 0, .stamp_ps = reached, .value = @intCast(step % 2) }});
        try testing.expectEqual(@as(u64, step * 1_000), outcome.reached_ps - 0);
        reached = outcome.reached_ps;
    }
    // A stamp in the past: refused with the reason, then the connection ends.
    try testing.expectError(error.Rejected, client.advance(9_000, &.{.{ .input = 0, .stamp_ps = 1, .value = 1 }}));
    try testing.expect(std.mem.indexOf(u8, client.rejectionText(), "before the current time") != null);
    stream_link.close();
    thread.join();
    try testing.expectEqual(error.Protocol, served.err.?);
}

test "lockstep over TCP" {
    try roundTrip(.{ .tcp = 0 });
}

test "lockstep over a Unix socket" {
    try roundTrip(.{ .unix = "c2k_lockstep_test.sock" });
}

test "lockstep over a socket: bye, disconnect and grant timeout end the session without a hang" {
    const io = testing.io;
    const Case = enum { bye, disconnect, timeout };
    for ([_]Case{ .bye, .disconnect, .timeout }) |case| {
        var listener: transport.Listener = try .open(io, .{ .tcp = 0 });
        defer listener.close(io);
        var served: Served = .{};
        const thread = try std.Thread.spawn(.{}, serve, .{ &listener, io, if (case == .timeout) @as(?u64, 100_000_000) else null, &served });
        var stream_link: transport.StreamLink = undefined;
        stream_link.init(io, try transport.connect(io, .{ .tcp = listener.port() }));
        var client: Client = try .init(testing.allocator, stream_link.link());
        defer client.deinit();
        _ = try client.advance(1_000, &.{});
        switch (case) {
            .bye => {
                client.bye();
                thread.join();
                try testing.expectEqual(error.Disconnected, served.err.?);
            },
            .disconnect => {
                stream_link.close();
                thread.join();
                try testing.expectEqual(error.Disconnected, served.err.?);
            },
            .timeout => {
                // The master stays silent.
                thread.join();
                try testing.expectEqual(error.GrantTimeout, served.err.?);
                stream_link.close();
            },
        }
    }
}

test "lockstep over a socket: a malformed frame is answered with an error" {
    const io = testing.io;
    var listener: transport.Listener = try .open(io, .{ .tcp = 0 });
    defer listener.close(io);
    var served: Served = .{};
    const thread = try std.Thread.spawn(.{}, serve, .{ &listener, io, null, &served });
    var stream_link: transport.StreamLink = undefined;
    stream_link.init(io, try transport.connect(io, .{ .tcp = listener.port() }));
    var client: Client = try .init(testing.allocator, stream_link.link());
    defer client.deinit();
    // Length claims 1 MiB more than the limit.
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, protocol.max_frame_bytes + 1, .little);
    try client.sendRaw(&header);
    try testing.expectError(error.Rejected, client.outcome());
    try testing.expect(std.mem.indexOf(u8, client.rejectionText(), "out of range") != null);
    stream_link.close();
    thread.join();
    try testing.expectEqual(error.Protocol, served.err.?);
}
