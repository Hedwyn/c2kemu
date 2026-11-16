//! Byte streams carrying DAP messages between the client (editor) and the
//! emulator: the emulator's standard input / output (the editor starts
//! `c2kemu --dap stdio`), or one TCP connection accepted on a local port (the
//! editor connects to a running `c2kemu --dap <port>`).
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const net = Io.net;

/// `--dap` value.
pub const Spec = union(enum) {
    stdio,
    /// TCP port on the loopback interface.
    tcp: u16,

    /// `stdio` or a port number.
    pub fn parse(text: []const u8) ?Spec {
        if (std.mem.eql(u8, text, "stdio")) return .stdio;
        const port = std.fmt.parseInt(u16, text, 10) catch return null;
        return .{ .tcp = port };
    }
};

/// TCP listener waiting for the client.
pub const Listener = struct {
    server: net.Server,

    /// Listens on 127.0.0.1:`port` (0: a free port, see `port`).
    pub fn open(io: Io, local_port: u16) net.IpAddress.ListenError!Listener {
        const address: net.IpAddress = .{ .ip4 = .loopback(local_port) };
        return .{ .server = try address.listen(io, .{ .reuse_address = true }) };
    }

    pub fn port(self: *const Listener) u16 {
        return self.server.socket.address.getPort();
    }

    /// Waits for the client.
    pub fn accept(self: *Listener, io: Io) net.Server.AcceptError!net.Stream {
        return self.server.accept(io);
    }

    pub fn close(self: *Listener, io: Io) void {
        self.server.deinit(io);
    }
};

/// Reader and writer of a connection. Must not move once `reader` / `writer`
/// are used.
pub const Connection = struct {
    kind: union(enum) {
        stdio: struct { in: Io.File.Reader, out: Io.File.Writer },
        tcp: struct { stream: net.Stream, in: net.Stream.Reader, out: net.Stream.Writer },
    },
    in_buffer: [4096]u8 = undefined,
    out_buffer: [4096]u8 = undefined,

    pub fn initStdio(self: *Connection, io: Io) void {
        self.kind = .{ .stdio = undefined };
        self.kind.stdio.in = .init(.stdin(), io, &self.in_buffer);
        self.kind.stdio.out = .initStreaming(.stdout(), io, &self.out_buffer);
    }

    /// Takes ownership of `stream`.
    pub fn initTcp(self: *Connection, io: Io, stream: net.Stream) void {
        self.kind = .{ .tcp = .{ .stream = stream, .in = undefined, .out = undefined } };
        self.kind.tcp.in = .init(stream, io, &self.in_buffer);
        self.kind.tcp.out = .init(stream, io, &self.out_buffer);
    }

    pub fn reader(self: *Connection) *Io.Reader {
        return switch (self.kind) {
            .stdio => |*s| &s.in.interface,
            .tcp => |*t| &t.in.interface,
        };
    }

    pub fn writer(self: *Connection) *Io.Writer {
        return switch (self.kind) {
            .stdio => |*s| &s.out.interface,
            .tcp => |*t| &t.out.interface,
        };
    }

    pub fn close(self: *Connection, io: Io) void {
        switch (self.kind) {
            .stdio => {},
            .tcp => |*t| t.stream.close(io),
        }
    }
};

test "spec" {
    try std.testing.expectEqual(Spec.stdio, Spec.parse("stdio").?);
    try std.testing.expectEqual(Spec{ .tcp = 4711 }, Spec.parse("4711").?);
    try std.testing.expectEqual(null, Spec.parse("x"));
    try std.testing.expectEqual(null, Spec.parse("70000"));
}
