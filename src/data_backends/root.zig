//! Export backends: write what the trace bus observes (pin levels, later internal
//! signals) to the outside world, in a format external tools read, such as VCD for
//! waveform viewers. Backends are independent of the device models: each one
//! subscribes to the bus and reads its ring between chunks of emulation.
//!
//! A backend is selected on the command line by a spec `<kind>:<target>`, e.g.
//! `vcd:blink.vcd` or `vcd:-` for stdout. Adding a backend means a new file, a
//! `Kind` tag and a `Backend` variant.
//!
//! @date: 02.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const Io = std.Io;
const trace = @import("../trace.zig");
pub const output = @import("output.zig");
pub const vcd = @import("vcd.zig");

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
    };

    /// Opens the target and writes the file header. Called once every signal is
    /// registered, before the bus starts.
    pub fn create(gpa: std.mem.Allocator, spec: Spec, options: Options) !Backend {
        switch (spec.kind) {
            .vcd => {
                const self = try gpa.create(Vcd);
                errdefer gpa.destroy(self);
                try self.output.open(options.io, spec.target, &self.buffer);
                errdefer self.output.close();
                self.encoder = .init(self.output.writer(), options.signals, options.vcd_signals, &self.events);
                try self.encoder.writeHeader(options.date);
                return .{ .vcd = self };
            },
        }
    }

    pub fn registration(self: Backend) trace.Registration {
        return switch (self) {
            .vcd => |b| b.encoder.registration(),
        };
    }

    /// Encodes pending events, called between run slices. Output is written
    /// whenever the buffer fills up.
    pub fn flush(self: Backend) !void {
        switch (self) {
            .vcd => |b| try b.encoder.encode(),
        }
    }

    /// Encodes pending events, closes the trace at `now_ps` and writes it all out.
    pub fn finish(self: Backend, now_ps: u64) !void {
        switch (self) {
            .vcd => |b| try b.encoder.finish(now_ps),
        }
    }

    /// Closes the output, without flushing.
    pub fn destroy(self: Backend, gpa: std.mem.Allocator) void {
        switch (self) {
            .vcd => |b| {
                b.output.close();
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
