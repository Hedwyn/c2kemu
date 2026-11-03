//! Byte-stream transports shared by export backends: where an encoded trace goes
//! (a file, or stdout so that it can be piped into a viewer). Backends only see a
//! `std.Io.Writer`; the format and the destination are chosen independently.
//!
//! Output is buffered and written when the buffer is full or on `flush`. Nothing
//! is ever rewritten once written (no seeking), so pipes behave like files.
//!
//! @date: 02.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const Io = std.Io;

pub const Target = union(enum) {
    /// Path to a file, created or truncated. A named pipe works too.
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
    file_writer: Io.File.Writer,

    pub fn open(self: *Output, io: Io, target: Target, buffer: []u8) !void {
        const file, const owned = switch (target) {
            .file => |path| .{ try Io.Dir.cwd().createFile(io, path, .{}), true },
            .stdout => .{ Io.File.stdout(), false },
        };
        self.* = .{ .io = io, .file = file, .owned = owned, .file_writer = .init(file, io, buffer) };
    }

    pub fn writer(self: *Output) *Io.Writer {
        return &self.file_writer.interface;
    }

    pub fn flush(self: *Output) Io.Writer.Error!void {
        try self.file_writer.interface.flush();
    }

    /// Closes the file, without flushing.
    pub fn close(self: *Output) void {
        if (self.owned) self.file.close(self.io);
    }
};

test "target parsing" {
    try std.testing.expectEqual(Target.stdout, Target.parse("-"));
    try std.testing.expectEqualStrings("out.vcd", Target.parse("out.vcd").file);
}
