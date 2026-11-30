//! Export backends: write what the trace bus observes (pin levels, later internal
//! signals) to the outside world, in a format external tools read, such as VCD for
//! waveform viewers. Backends are independent of the device models: each one
//! subscribes to the bus and reads its ring between chunks of emulation.
//!
//! Streamed targets (stdout, a named pipe) are written out every `flush_ms` of
//! wall-clock time so that a viewer follows the run live. A reader closing the
//! stream disables its backend only; emulation goes on.
//!
//! A backend is selected on the command line by a spec `<kind>:<target>`, e.g.
//! `vcd:blink.vcd` or `vcd:-` for stdout. Adding a backend means a new file, a
//! `Kind` tag and a `Backend` variant.
//!
//! @date: 02.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const trace = @import("../trace.zig");
const util = @import("../util/root.zig");
pub const output = @import("output.zig");
pub const vcd = @import("vcd.zig");
pub const watch = @import("watch.zig");
pub const watch_client = @import("watch_client.zig");

pub const Kind = enum { vcd };

pub const Spec = struct {
    kind: Kind,
    target: output.Target,

    pub const ParseError = error{ MissingTarget, UnknownBackend };

    /// `<kind>:<target>`, target as in `output.Target.parse`.
    pub fn parse(text: []const u8) ParseError!Spec {
        const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.MissingTarget;
        const kind = std.meta.stringToEnum(Kind, text[0..colon]) orelse return error.UnknownBackend;
        const target = text[colon + 1 ..];
        if (target.len == 0) return error.MissingTarget;
        return .{ .kind = kind, .target = .parse(target) };
    }
};

/// Settings shared by every backend of a run.
pub const Options = struct {
    io: Io,
    /// Bus signal list, complete: backends declare their signals up front.
    signals: []const trace.Signal,
    /// Signals exported to VCD (`trace.matches` patterns), null for all.
    vcd_signals: ?[]const []const u8 = null,
    /// Creation date written in file headers, free text.
    date: []const u8,
    /// Wall-clock time between writes to streamed targets. Plain files are
    /// written when their buffer fills.
    flush_ms: u32 = 50,
    /// Writes made by this thread while it runs, null: by the caller.
    spool_thread: ?*util.SpoolThread = null,
};

/// Splits a comma-separated pattern list, e.g. `gpio.GPIO1*,GPIO31`.
pub fn parsePatterns(gpa: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var patterns: std.ArrayList([]const u8) = .empty;
    errdefer patterns.deinit(gpa);
    var it = std.mem.tokenizeScalar(u8, text, ',');
    while (it.next()) |pattern| try patterns.append(gpa, pattern);
    return patterns.toOwnedSlice(gpa);
}

/// A running export. Heap-allocated: the bus keeps pointers into it.
pub const Backend = union(Kind) {
    vcd: *Vcd,

    const Vcd = struct {
        output: output.Output,
        buffer: [64 << 10]u8,
        /// Room for well over a run slice's worth of pin changes.
        events: [4096]trace.Event,
        encoder: vcd.Encoder,
        /// Null for plain files.
        flush_interval: ?Io.Duration,
        last_flush: Io.Timestamp,
        state: State = .open,

        const State = enum {
            open,
            /// Seen by a drain during a run slice, reported by the next `flush`.
            reader_gone,
            /// Nothing is written anymore, events are dropped as they come.
            closed,
        };

        fn write(self: *Vcd, now_ps: u64) !void {
            try self.encoder.encode();
            const interval = self.flush_interval orelse return;
            const io = self.output.io;
            const now = Io.Clock.awake.now(io);
            if (self.last_flush.durationTo(now).nanoseconds < interval.nanoseconds) return;
            // Also when idle: the timestamp alone moves the viewer forward.
            try self.encoder.advance(now_ps);
            try self.output.flush();
            self.last_flush = now;
        }

        /// Whether `err` means the reader left, in which case writing stops.
        fn readerLeft(self: *Vcd, err: anyerror) bool {
            if (err != error.WriteFailed or !self.output.readerGone()) return false;
            self.state = .reader_gone;
            self.encoder.discard();
            return true;
        }

        fn drainFn(ctx: *anyopaque, _: *trace.Ring) anyerror!void {
            const self: *Vcd = @ptrCast(@alignCast(ctx));
            if (self.state != .open) return self.encoder.discard();
            self.encoder.encode() catch |err| if (!self.readerLeft(err)) return err;
        }
    };

    /// Opens the target and writes the file header. Called once every signal is
    /// registered, before the bus starts.
    pub fn create(gpa: std.mem.Allocator, spec: Spec, options: Options) !Backend {
        switch (spec.kind) {
            .vcd => {
                const self = try gpa.create(Vcd);
                errdefer gpa.destroy(self);
                try self.output.open(options.io, spec.target, &self.buffer);
                errdefer self.output.close(gpa);
                if (options.spool_thread) |thread| try self.output.spool(gpa, thread);
                self.encoder = .init(self.output.writer(), options.signals, options.vcd_signals, &self.events);
                self.flush_interval = if (self.output.streaming) .fromMilliseconds(options.flush_ms) else null;
                self.last_flush = Io.Clock.awake.now(options.io);
                self.state = .open;
                try self.encoder.writeHeader(options.date);
                return .{ .vcd = self };
            },
        }
    }

    pub fn registration(self: Backend) trace.Registration {
        return switch (self) {
            .vcd => |b| blk: {
                var reg = b.encoder.registration();
                reg.drain_handler = .{ .ctx = b, .func = Vcd.drainFn };
                break :blk reg;
            },
        };
    }

    /// Encodes pending events, called between run slices with the emulated time.
    /// Output is written whenever the buffer fills up and, for streams, every
    /// `flush_ms`. Returns `error.ReaderGone`, once, when the reader of a stream
    /// has left: the backend then stays idle.
    pub fn flush(self: Backend, now_ps: u64) !void {
        switch (self) {
            .vcd => |b| switch (b.state) {
                .closed => b.encoder.discard(),
                .reader_gone => {
                    b.encoder.discard();
                    b.state = .closed;
                    return error.ReaderGone;
                },
                .open => b.write(now_ps) catch |err| {
                    if (!b.readerLeft(err)) return err;
                    b.state = .closed;
                    return error.ReaderGone;
                },
            },
        }
    }

    /// Encodes pending events, closes the trace at `now_ps` and writes it all out.
    /// Nothing to do once the reader has left.
    pub fn finish(self: Backend, now_ps: u64) !void {
        switch (self) {
            .vcd => |b| {
                if (b.state != .open) return;
                b.encoder.finish(now_ps) catch |err| if (!b.readerLeft(err)) return err;
            },
        }
    }

    /// Closes the output, without flushing.
    pub fn destroy(self: Backend, gpa: std.mem.Allocator) void {
        switch (self) {
            .vcd => |b| {
                b.output.close(gpa);
                gpa.destroy(b);
            },
        }
    }
};

test {
    std.testing.refAllDecls(@This());
}

test "spec parsing" {
    const t = std.testing;
    const spec: Spec = try .parse("vcd:out.vcd");
    try t.expectEqual(Kind.vcd, spec.kind);
    try t.expectEqualStrings("out.vcd", spec.target.file);
    try t.expectEqual(output.Target.stdout, (try Spec.parse("vcd:-")).target);
    try t.expectError(error.UnknownBackend, Spec.parse("fst:out.fst"));
    try t.expectError(error.MissingTarget, Spec.parse("vcd"));
    try t.expectError(error.MissingTarget, Spec.parse("vcd:"));
}

test "pattern list" {
    const patterns = try parsePatterns(std.testing.allocator, "gpio.GPIO1*,,GPIO31");
    defer std.testing.allocator.free(patterns);
    try std.testing.expectEqual(2, patterns.len);
    try std.testing.expectEqualStrings("GPIO31", patterns[1]);
}
