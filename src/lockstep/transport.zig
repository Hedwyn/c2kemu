//! Socket transports of the lockstep session: TCP on the loopback interface
//! and Unix domain sockets, both serving one master. They provide the `Link`
//! the session reads and writes frames through.
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const session = @import("session.zig");

pub const Link = session.Link;

/// Where the emulator waits for its master (`--lockstep`).
pub const Endpoint = union(enum) {
    /// TCP port on the loopback interface, 0 for a free one.
    tcp: u16,
    /// Path of a Unix domain socket, created by the emulator.
    unix: []const u8,

    /// `<port>`, `tcp:<port>` or `unix:<path>`.
    pub fn parse(text: []const u8) ?Endpoint {
        if (std.mem.startsWith(u8, text, "unix:")) {
            const path = text["unix:".len..];
            return if (path.len == 0 or path.len > net.UnixAddress.max_len) null else .{ .unix = path };
        }
        const number = if (std.mem.startsWith(u8, text, "tcp:")) text["tcp:".len..] else text;
        return .{ .tcp = std.fmt.parseInt(u16, number, 10) catch return null };
    }
};

/// Waits for the master.
pub const Listener = struct {
    server: net.Server,
    endpoint: Endpoint,

    pub fn open(io: Io, endpoint: Endpoint) !Listener {
        switch (endpoint) {
            .tcp => |number| {
                const address: net.IpAddress = .{ .ip4 = .loopback(number) };
                return .{ .server = try address.listen(io, .{ .reuse_address = true }), .endpoint = endpoint };
            },
            .unix => |path| {
                const address = try net.UnixAddress.init(path);
                // A socket file left by an earlier run.
                Io.Dir.cwd().deleteFile(io, path) catch {};
                return .{ .server = try address.listen(io, .{}), .endpoint = endpoint };
            },
        }
    }

    /// TCP port listened on.
    pub fn port(self: *const Listener) u16 {
        return self.server.socket.address.getPort();
    }

    /// Waits for the master to connect.
    pub fn accept(self: *Listener, io: Io) !net.Stream {
        return self.server.accept(io);
    }

    pub fn close(self: *Listener, io: Io) void {
        self.server.deinit(io);
        switch (self.endpoint) {
            .unix => |path| Io.Dir.cwd().deleteFile(io, path) catch {},
            .tcp => {},
        }
    }
};

/// Connects to an emulator listening on `endpoint` (`tcp` on the loopback
/// interface).
pub fn connect(io: Io, endpoint: Endpoint) !net.Stream {
    switch (endpoint) {
        .tcp => |number| {
            const address: net.IpAddress = .{ .ip4 = .loopback(number) };
            return address.connect(io, .{ .mode = .stream });
        },
        .unix => |path| {
            const address = try net.UnixAddress.init(path);
            return address.connect(io);
        },
    }
}

/// Link over a connected stream. Must not move once `link` is used.
pub const StreamLink = struct {
    io: Io,
    stream: net.Stream,
    writer: net.Stream.Writer,
    write_buffer: [4096]u8 = undefined,

    /// Takes ownership of `stream`.
    pub fn init(self: *StreamLink, io: Io, stream: net.Stream) void {
        self.* = .{ .io = io, .stream = stream, .writer = undefined };
        self.writer = .init(stream, io, &self.write_buffer);
    }

    pub fn close(self: *StreamLink) void {
        self.stream.close(self.io);
    }

    pub fn link(self: *StreamLink) Link {
        return .{ .ptr = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ptr: *anyopaque, buffer: []u8, timeout_ns: ?u64) Link.Error!usize {
        const self: *StreamLink = @ptrCast(@alignCast(ptr));
        var data: [1][]u8 = .{buffer};
        const timeout: Io.Timeout = if (timeout_ns) |ns| .{ .duration = .{
            .raw = .fromNanoseconds(@intCast(@min(ns, std.math.maxInt(i64)))),
            .clock = .awake,
        } } else .none;
        const result = self.io.operateTimeout(.{ .net_read = .{
            .socket_handle = self.stream.socket.handle,
            .data = &data,
        } }, timeout) catch |err| return switch (err) {
            error.Timeout => error.Timeout,
            else => error.Failed,
        };
        const received = result.net_read catch |err| return switch (err) {
            error.ConnectionResetByPeer, error.SocketUnconnected => error.Closed,
            else => error.Failed,
        };
        if (received.data_len == 0) return error.Closed;
        return received.data_len;
    }

    fn write(ptr: *anyopaque, bytes: []const u8) Link.Error!void {
        const self: *StreamLink = @ptrCast(@alignCast(ptr));
        self.writer.interface.writeAll(bytes) catch return error.Closed;
        self.writer.interface.flush() catch return error.Closed;
    }
};

test "endpoint" {
    try std.testing.expectEqual(Endpoint{ .tcp = 4711 }, Endpoint.parse("4711").?);
    try std.testing.expectEqual(Endpoint{ .tcp = 0 }, Endpoint.parse("tcp:0").?);
    try std.testing.expectEqualStrings("/tmp/x.sock", Endpoint.parse("unix:/tmp/x.sock").?.unix);
    try std.testing.expectEqual(null, Endpoint.parse("unix:"));
    try std.testing.expectEqual(null, Endpoint.parse("tcp:x"));
    try std.testing.expectEqual(null, Endpoint.parse("70000"));
}
