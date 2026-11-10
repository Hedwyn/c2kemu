//! Byte-stream transports shared by export backends: where an encoded trace goes
//! (a file, or stdout / a named pipe so that it can be read live by a viewer).
//! Backends only see a `std.Io.Writer`; the format and the destination are chosen
//! independently.
//!
//! Output is buffered and written when the buffer is full or on `flush`. Nothing
//! is ever rewritten once written (no seeking), so pipes behave like files.
//! Anything but a regular file is a stream: backends flush it periodically, and a
//! reader closing it shows up as `readerGone`. In runs paced to real time, the
//! writes are made by a background thread (`spool`).
//!
//! @date: 02.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const util = @import("../util/root.zig");

/// Bytes in flight to a spooled output: tens of milliseconds of a busy live
/// export.
const spool_ring_len = 1 << 20;

pub const Target = union(enum) {
    /// Path to a file, created or truncated. A named pipe works too: opening it
    /// waits for a reader.
    file: []const u8,
    stdout,

    /// `-` is stdout, anything else a file path.
    pub fn parse(text: []const u8) Target {
        return if (std.mem.eql(u8, text, "-")) .stdout else .{ .file = text };
    }
};

/// Buffered writer to a `Target`. Must not move once opened: `writer` points
/// into it.
pub const Output = struct {
    io: Io,
    file: Io.File,
    /// Files opened by `open` are closed by `close`, stdout is left open.
    owned: bool,
    /// Not a regular file: a pipe, a terminal, a socket.
    streaming: bool,
    file_writer: Io.File.Writer,
    /// Set by `spool`: writes go through it.
    spooled: ?*util.Spool = null,

    pub fn open(self: *Output, io: Io, target: Target, buffer: []u8) !void {
        const file, const owned = switch (target) {
            .file => |path| .{ try Io.Dir.cwd().createFile(io, path, .{}), true },
            .stdout => .{ Io.File.stdout(), false },
        };
        const streaming = if (file.stat(io)) |stat| stat.kind != .file else |_| true;
        self.* = .{
            .io = io,
            .file = file,
            .owned = owned,
            .streaming = streaming,
            .file_writer = if (streaming) .initStreaming(file, io, buffer) else .init(file, io, buffer),
        };
    }

    /// Writes go through `thread` from now on, while it runs. Called before
    /// `writer`.
    pub fn spool(self: *Output, gpa: std.mem.Allocator, thread: *util.SpoolThread) !void {
        const spooled = try gpa.create(util.Spool);
        errdefer gpa.destroy(spooled);
        const buffer = try gpa.alloc(u8, 4096);
        errdefer gpa.free(buffer);
        const ring = try gpa.alloc(u8, spool_ring_len);
        errdefer gpa.free(ring);
        spooled.* = .init(&self.file_writer.interface, buffer, ring);
        try thread.add(gpa, spooled);
        self.spooled = spooled;
    }

    pub fn writer(self: *Output) *Io.Writer {
        if (self.spooled) |spooled| return &spooled.interface;
        return &self.file_writer.interface;
    }

    pub fn flush(self: *Output) Io.Writer.Error!void {
        try self.writer().flush();
    }

    /// Whether the last write failed because nothing reads the stream anymore.
    pub fn readerGone(self: *const Output) bool {
        // The file writer belongs to the spool thread until it fails.
        if (self.spooled) |spooled| if (!spooled.failure()) return false;
        const err = self.file_writer.err orelse return false;
        return err == error.BrokenPipe;
    }

    /// Closes the file, without flushing.
    pub fn close(self: *Output, gpa: std.mem.Allocator) void {
        if (self.owned) self.file.close(self.io);
        if (self.spooled) |spooled| {
            gpa.free(spooled.interface.buffer);
            gpa.free(spooled.ring.buffer);
            gpa.destroy(spooled);
        }
    }
};

test "target parsing" {
    try std.testing.expectEqual(Target.stdout, Target.parse("-"));
    try std.testing.expectEqualStrings("out.vcd", Target.parse("out.vcd").file);
}
