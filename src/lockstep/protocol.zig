//! Wire format of the lockstep session: framed binary messages exchanged
//! between the emulator and the master that owns emulated time.
//!
//! A frame is `u32 length` (type byte and payload, little endian, at most
//! `max_frame_bytes`), `u8 type`, payload. Integers are little endian. The
//! layout of every message is documented in `docs/reference/lockstep.md`.
//!
//! This module only encodes and decodes frames held in memory; moving them
//! over a connection is the job of the session (`session.zig`) and the
//! transports (`transport.zig`).
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

/// Protocol version exchanged in the handshake.
pub const version: u16 = 1;

/// Largest accepted frame (type byte and payload).
pub const max_frame_bytes: u32 = 1 << 20;

pub const header_bytes = 4;

pub const Type = enum(u8) {
    /// Master to emulator: protocol version.
    hello = 1,
    /// Emulator to master: protocol version and binding lists.
    bindings = 2,
    /// Master to emulator: run until a time, with inputs.
    advance = 3,
    /// Emulator to master: time reached, outputs.
    reached = 4,
    /// Emulator to master: the run is over (stop reason, last outputs).
    end = 5,
    /// Emulator to master: the session is rejected, text of the reason.
    @"error" = 6,
    /// Master to emulator: the master ends the run.
    bye = 7,
    _,
};

/// Reasons of an `error` frame.
pub const ErrorCode = enum(u16) {
    malformed_frame = 1,
    unsupported_version = 2,
    unexpected_frame = 3,
    unknown_input = 4,
    stamp_in_past = 5,
    stamp_order = 6,
    bad_value = 7,
};

/// What an input binding drives.
pub const InputKind = enum(u8) {
    /// Pin level, value 0 or 1.
    gpio = 0,
    /// Pin voltage in microvolts.
    analog = 1,
};

/// What an output binding reports.
pub const OutputKind = enum(u8) {
    /// Logic level or bit vector: every change is reported.
    wire = 0,
    /// Analog quantity: the last value of the interval is reported.
    real = 1,
};

pub const InputBinding = struct {
    kind: InputKind,
    /// `gpio.GPIO8`, `analog.A2`.
    name: []const u8,
};

pub const OutputBinding = struct {
    kind: OutputKind,
    /// Bit width of the signal.
    width: u8,
    /// Name of the traced signal (`epwm1.A`).
    name: []const u8,
};

/// Change of an input, from `stamp_ps` on.
pub const InputChange = struct {
    /// Index in the input binding list.
    input: u16,
    stamp_ps: u64,
    /// 0 or 1 for a pin level, microvolts for a pin voltage.
    value: i64,
    /// Analog only: slope in microvolts per second, holding from `stamp_ps`
    /// to the end of the grant.
    slope_uv_per_s: ?i64 = null,
};

/// Change of an output, at exactly `ps`.
pub const OutputEvent = struct {
    /// Index in the output binding list.
    output: u16,
    ps: u64,
    /// Trace value of the signal.
    value: u64,
};

pub const input_change_bytes = 2 + 1 + 8 + 8 + 8;
pub const output_event_bytes = 2 + 8 + 8;

pub const DecodeError = error{MalformedFrame};

/// Sequential reader of a payload.
pub const Cursor = struct {
    bytes: []const u8,
    position: usize = 0,

    pub fn take(self: *Cursor, count: usize) DecodeError![]const u8 {
        if (self.bytes.len - self.position < count) return error.MalformedFrame;
        defer self.position += count;
        return self.bytes[self.position..][0..count];
    }

    pub fn int(self: *Cursor, comptime T: type) DecodeError!T {
        const bytes = try self.take(@sizeOf(T));
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
    }

    /// The payload must be consumed entirely.
    pub fn finish(self: *const Cursor) DecodeError!void {
        if (self.position != self.bytes.len) return error.MalformedFrame;
    }
};

/// Appends a frame of `frame_type` whose payload `fill` writes.
pub const Builder = struct {
    list: *std.ArrayList(u8),
    gpa: std.mem.Allocator,

    /// Starts a frame in `list`, which is cleared.
    pub fn start(gpa: std.mem.Allocator, list: *std.ArrayList(u8), frame_type: Type) !Builder {
        list.clearRetainingCapacity();
        try list.appendNTimes(gpa, 0, header_bytes);
        try list.append(gpa, @intFromEnum(frame_type));
        return .{ .list = list, .gpa = gpa };
    }

    pub fn int(self: Builder, comptime T: type, value: T) !void {
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, value, .little);
        try self.list.appendSlice(self.gpa, &bytes);
    }

    pub fn text(self: Builder, value: []const u8) !void {
        try self.int(u16, @intCast(value.len));
        try self.list.appendSlice(self.gpa, value);
    }

    /// Writes the length; the frame is `list.items`.
    pub fn finish(self: Builder) void {
        const length: u32 = @intCast(self.list.items.len - header_bytes);
        std.mem.writeInt(u32, self.list.items[0..4], length, .little);
    }
};

pub fn encodeHello(gpa: std.mem.Allocator, list: *std.ArrayList(u8)) !void {
    const builder: Builder = try .start(gpa, list, .hello);
    try builder.int(u16, version);
    builder.finish();
}

pub fn encodeBye(gpa: std.mem.Allocator, list: *std.ArrayList(u8)) !void {
    const builder: Builder = try .start(gpa, list, .bye);
    builder.finish();
}

pub fn encodeBindings(gpa: std.mem.Allocator, list: *std.ArrayList(u8), inputs: []const InputBinding, outputs: []const OutputBinding) !void {
    const builder: Builder = try .start(gpa, list, .bindings);
    try builder.int(u16, version);
    try builder.int(u16, @intCast(inputs.len));
    for (inputs) |input| {
        try builder.int(u8, @intFromEnum(input.kind));
        try builder.text(input.name);
    }
    try builder.int(u16, @intCast(outputs.len));
    for (outputs) |output| {
        try builder.int(u8, @intFromEnum(output.kind));
        try builder.int(u8, output.width);
        try builder.text(output.name);
    }
    builder.finish();
}

pub fn encodeAdvance(gpa: std.mem.Allocator, list: *std.ArrayList(u8), to_ps: u64, changes: []const InputChange) !void {
    const builder: Builder = try .start(gpa, list, .advance);
    try builder.int(u64, to_ps);
    try builder.int(u32, @intCast(changes.len));
    for (changes) |change| {
        try builder.int(u16, change.input);
        try builder.int(u8, @intFromBool(change.slope_uv_per_s != null));
        try builder.int(u64, change.stamp_ps);
        try builder.int(i64, change.value);
        try builder.int(i64, change.slope_uv_per_s orelse 0);
    }
    builder.finish();
}

pub fn encodeReached(gpa: std.mem.Allocator, list: *std.ArrayList(u8), reached_ps: u64, events: []const OutputEvent) !void {
    const builder: Builder = try .start(gpa, list, .reached);
    try builder.int(u64, reached_ps);
    try builder.int(u32, @intCast(events.len));
    for (events) |event| try putEvent(builder, event);
    builder.finish();
}

pub fn encodeEnd(gpa: std.mem.Allocator, list: *std.ArrayList(u8), reason: u8, reached_ps: u64, events: []const OutputEvent) !void {
    const builder: Builder = try .start(gpa, list, .end);
    try builder.int(u8, reason);
    try builder.int(u64, reached_ps);
    try builder.int(u32, @intCast(events.len));
    for (events) |event| try putEvent(builder, event);
    builder.finish();
}

pub fn encodeError(gpa: std.mem.Allocator, list: *std.ArrayList(u8), code: ErrorCode, message: []const u8) !void {
    const builder: Builder = try .start(gpa, list, .@"error");
    try builder.int(u16, @intFromEnum(code));
    try builder.text(message[0..@min(message.len, 512)]);
    builder.finish();
}

fn putEvent(builder: Builder, event: OutputEvent) !void {
    try builder.int(u16, event.output);
    try builder.int(u64, event.ps);
    try builder.int(u64, event.value);
}

pub fn decodeHello(payload: []const u8) DecodeError!u16 {
    var cursor: Cursor = .{ .bytes = payload };
    const peer_version = try cursor.int(u16);
    try cursor.finish();
    return peer_version;
}

/// Decoded `advance`: the changes point into `changes`.
pub const Advance = struct {
    to_ps: u64,
    changes: []InputChange,
};

/// Decodes into `changes`, which `advance` replaces the content of.
pub fn decodeAdvance(gpa: std.mem.Allocator, payload: []const u8, changes: *std.ArrayList(InputChange)) !Advance {
    var cursor: Cursor = .{ .bytes = payload };
    const to_ps = try cursor.int(u64);
    const count = try cursor.int(u32);
    // The count must fit the payload: no allocation sized by a bad count.
    if (@as(u64, count) * input_change_bytes != payload.len - cursor.position) return error.MalformedFrame;
    changes.clearRetainingCapacity();
    try changes.ensureTotalCapacity(gpa, count);
    for (0..count) |_| {
        const input = try cursor.int(u16);
        const flags = try cursor.int(u8);
        if (flags > 1) return error.MalformedFrame;
        const stamp_ps = try cursor.int(u64);
        const value = try cursor.int(i64);
        const slope = try cursor.int(i64);
        changes.appendAssumeCapacity(.{
            .input = input,
            .stamp_ps = stamp_ps,
            .value = value,
            .slope_uv_per_s = if (flags == 1) slope else null,
        });
    }
    try cursor.finish();
    return .{ .to_ps = to_ps, .changes = changes.items };
}

/// Decoded `reached` or `end`.
pub const Outcome = struct {
    /// Stop reason of an `end` frame, null for `reached`.
    end_reason: ?u8,
    reached_ps: u64,
    events: []OutputEvent,
};

pub fn decodeOutcome(gpa: std.mem.Allocator, frame_type: Type, payload: []const u8, events: *std.ArrayList(OutputEvent)) !Outcome {
    var cursor: Cursor = .{ .bytes = payload };
    const end_reason: ?u8 = if (frame_type == .end) try cursor.int(u8) else null;
    const reached_ps = try cursor.int(u64);
    const count = try cursor.int(u32);
    if (@as(u64, count) * output_event_bytes != payload.len - cursor.position) return error.MalformedFrame;
    events.clearRetainingCapacity();
    try events.ensureTotalCapacity(gpa, count);
    for (0..count) |_| events.appendAssumeCapacity(.{
        .output = try cursor.int(u16),
        .ps = try cursor.int(u64),
        .value = try cursor.int(u64),
    });
    try cursor.finish();
    return .{ .end_reason = end_reason, .reached_ps = reached_ps, .events = events.items };
}

/// Decoded `bindings`, owned by the arena given to `decodeBindings`.
pub const Bindings = struct {
    inputs: []InputBinding,
    outputs: []OutputBinding,
};

pub fn decodeBindings(arena: std.mem.Allocator, payload: []const u8) !Bindings {
    var cursor: Cursor = .{ .bytes = payload };
    const peer_version = try cursor.int(u16);
    if (peer_version != version) return error.UnsupportedVersion;
    const input_count = try cursor.int(u16);
    const inputs = try arena.alloc(InputBinding, input_count);
    for (inputs) |*input| {
        const kind = std.enums.fromInt(InputKind, try cursor.int(u8)) orelse return error.MalformedFrame;
        const length = try cursor.int(u16);
        input.* = .{ .kind = kind, .name = try arena.dupe(u8, try cursor.take(length)) };
    }
    const output_count = try cursor.int(u16);
    const outputs = try arena.alloc(OutputBinding, output_count);
    for (outputs) |*output| {
        const kind = std.enums.fromInt(OutputKind, try cursor.int(u8)) orelse return error.MalformedFrame;
        const width = try cursor.int(u8);
        const length = try cursor.int(u16);
        output.* = .{ .kind = kind, .width = width, .name = try arena.dupe(u8, try cursor.take(length)) };
    }
    try cursor.finish();
    return .{ .inputs = inputs, .outputs = outputs };
}

/// Decoded `error` frame text (code, message).
pub fn decodeError(payload: []const u8) DecodeError!struct { code: u16, message: []const u8 } {
    var cursor: Cursor = .{ .bytes = payload };
    const code = try cursor.int(u16);
    const length = try cursor.int(u16);
    const message = try cursor.take(length);
    try cursor.finish();
    return .{ .code = code, .message = message };
}

const testing = std.testing;

test "advance round trip" {
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(testing.allocator);
    const changes = [_]InputChange{
        .{ .input = 1, .stamp_ps = 10, .value = -5 },
        .{ .input = 0, .stamp_ps = 20, .value = 3_300_000, .slope_uv_per_s = -1_000 },
    };
    try encodeAdvance(testing.allocator, &frame, 1_000_000, &changes);
    try testing.expectEqual(frame.items.len - header_bytes, std.mem.readInt(u32, frame.items[0..4], .little));
    try testing.expectEqual(@intFromEnum(Type.advance), frame.items[4]);
    var decoded: std.ArrayList(InputChange) = .empty;
    defer decoded.deinit(testing.allocator);
    const advance = try decodeAdvance(testing.allocator, frame.items[5..], &decoded);
    try testing.expectEqual(@as(u64, 1_000_000), advance.to_ps);
    try testing.expectEqualSlices(InputChange, &changes, advance.changes);
}

test "advance with a count that does not fit the payload" {
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(testing.allocator);
    try encodeAdvance(testing.allocator, &frame, 1, &.{.{ .input = 0, .stamp_ps = 0, .value = 1 }});
    var decoded: std.ArrayList(InputChange) = .empty;
    defer decoded.deinit(testing.allocator);
    // Count claims 2 changes, the payload holds 1.
    std.mem.writeInt(u32, frame.items[5 + 8 ..][0..4], 2, .little);
    try testing.expectError(error.MalformedFrame, decodeAdvance(testing.allocator, frame.items[5..], &decoded));
    // Huge count: rejected before any allocation.
    std.mem.writeInt(u32, frame.items[5 + 8 ..][0..4], std.math.maxInt(u32), .little);
    try testing.expectError(error.MalformedFrame, decodeAdvance(testing.allocator, frame.items[5..], &decoded));
    // Truncated.
    try testing.expectError(error.MalformedFrame, decodeAdvance(testing.allocator, frame.items[5..10], &decoded));
}

test "bindings round trip" {
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(testing.allocator);
    try encodeBindings(testing.allocator, &frame, &.{
        .{ .kind = .gpio, .name = "gpio.GPIO8" },
        .{ .kind = .analog, .name = "analog.A2" },
    }, &.{.{ .kind = .wire, .width = 1, .name = "epwm1.A" }});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const decoded = try decodeBindings(arena.allocator(), frame.items[5..]);
    try testing.expectEqual(@as(usize, 2), decoded.inputs.len);
    try testing.expectEqualStrings("analog.A2", decoded.inputs[1].name);
    try testing.expectEqual(InputKind.analog, decoded.inputs[1].kind);
    try testing.expectEqualStrings("epwm1.A", decoded.outputs[0].name);
}

test "outcome round trip" {
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(testing.allocator);
    const events = [_]OutputEvent{.{ .output = 3, .ps = 77, .value = 1 }};
    try encodeEnd(testing.allocator, &frame, 5, 99, &events);
    var decoded: std.ArrayList(OutputEvent) = .empty;
    defer decoded.deinit(testing.allocator);
    const outcome = try decodeOutcome(testing.allocator, .end, frame.items[5..], &decoded);
    try testing.expectEqual(@as(?u8, 5), outcome.end_reason);
    try testing.expectEqual(@as(u64, 99), outcome.reached_ps);
    try testing.expectEqualSlices(OutputEvent, &events, outcome.events);
}

test "hello rejects trailing bytes" {
    try testing.expectEqual(version, try decodeHello(&.{ 1, 0 }));
    try testing.expectError(error.MalformedFrame, decodeHello(&.{ 1, 0, 0 }));
    try testing.expectError(error.MalformedFrame, decodeHello(&.{1}));
}
