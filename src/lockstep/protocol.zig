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
const can_frame = @import("../vbus/can/frame.zig");

/// Protocol version exchanged in the handshake. Version 2 adds CAN frames.
pub const version: u16 = 2;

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
/// Smallest CAN frame record (no data bytes), and the largest.
pub const can_event_min_bytes = 2 + 8 + 4 + 1 + 1 + 1;
pub const can_event_max_bytes = can_event_min_bytes + 64;

/// CAN frame exchanged with the master on a bound bus: sent by the master
/// from `ps` on (`advance`), or ended on the bus at `ps` (`reached`, `end`).
pub const CanEvent = struct {
    /// Index in the CAN bus binding list.
    bus: u16,
    ps: u64,
    frame: can_frame.Frame,
};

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

pub fn encodeBindings(gpa: std.mem.Allocator, list: *std.ArrayList(u8), inputs: []const InputBinding, outputs: []const OutputBinding, can_buses: []const []const u8) !void {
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
    try builder.int(u16, @intCast(can_buses.len));
    for (can_buses) |name| try builder.text(name);
    builder.finish();
}

pub fn encodeAdvance(gpa: std.mem.Allocator, list: *std.ArrayList(u8), to_ps: u64, changes: []const InputChange, can_frames: []const CanEvent) !void {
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
    try putCanEvents(builder, can_frames);
    builder.finish();
}

pub fn encodeReached(gpa: std.mem.Allocator, list: *std.ArrayList(u8), reached_ps: u64, events: []const OutputEvent, can_frames: []const CanEvent) !void {
    const builder: Builder = try .start(gpa, list, .reached);
    try builder.int(u64, reached_ps);
    try builder.int(u32, @intCast(events.len));
    for (events) |event| try putEvent(builder, event);
    try putCanEvents(builder, can_frames);
    builder.finish();
}

pub fn encodeEnd(gpa: std.mem.Allocator, list: *std.ArrayList(u8), reason: u8, reached_ps: u64, events: []const OutputEvent, can_frames: []const CanEvent) !void {
    const builder: Builder = try .start(gpa, list, .end);
    try builder.int(u8, reason);
    try builder.int(u64, reached_ps);
    try builder.int(u32, @intCast(events.len));
    for (events) |event| try putEvent(builder, event);
    try putCanEvents(builder, can_frames);
    builder.finish();
}

pub fn encodeError(gpa: std.mem.Allocator, list: *std.ArrayList(u8), code: ErrorCode, message: []const u8) !void {
    const builder: Builder = try .start(gpa, list, .@"error");
    try builder.int(u16, @intFromEnum(code));
    try builder.text(message[0..@min(message.len, 512)]);
    builder.finish();
}

/// Flags byte of a CAN frame: bit 0 extended, 1 remote, 2 FD, 3 bit rate
/// switch, 4 error state indicator.
fn canFlags(frame: *const can_frame.Frame) u8 {
    return @as(u8, @intFromBool(frame.extended)) | @as(u8, @intFromBool(frame.remote)) << 1 |
        @as(u8, @intFromBool(frame.fd)) << 2 | @as(u8, @intFromBool(frame.bit_rate_switch)) << 3 |
        @as(u8, @intFromBool(frame.error_state_indicator)) << 4;
}

fn putCanEvents(builder: Builder, events: []const CanEvent) !void {
    try builder.int(u32, @intCast(events.len));
    for (events) |event| {
        try builder.int(u16, event.bus);
        try builder.int(u64, event.ps);
        try builder.int(u32, event.frame.id);
        try builder.int(u8, canFlags(&event.frame));
        try builder.int(u8, event.frame.dlc);
        const payload = event.frame.payload();
        try builder.int(u8, @intCast(payload.len));
        try builder.list.appendSlice(builder.gpa, payload);
    }
}

/// Reads the CAN section at the cursor into `events`, which it replaces the
/// content of.
fn takeCanEvents(gpa: std.mem.Allocator, cursor: *Cursor, events: *std.ArrayList(CanEvent)) !void {
    const count = try cursor.int(u32);
    // The count must fit the rest of the payload: no allocation sized by a bad count.
    if (@as(u64, count) * can_event_min_bytes > cursor.bytes.len - cursor.position) return error.MalformedFrame;
    events.clearRetainingCapacity();
    try events.ensureTotalCapacity(gpa, count);
    for (0..count) |_| {
        const bus = try cursor.int(u16);
        const ps = try cursor.int(u64);
        const id = try cursor.int(u32);
        const flags = try cursor.int(u8);
        const dlc = try cursor.int(u8);
        const length = try cursor.int(u8);
        if (id > std.math.maxInt(u29) or flags > 0x1F or dlc > 15 or length > 64) return error.MalformedFrame;
        var frame: can_frame.Frame = .{
            .id = @intCast(id),
            .extended = flags & 1 != 0,
            .remote = flags & 2 != 0,
            .fd = flags & 4 != 0,
            .bit_rate_switch = flags & 8 != 0,
            .error_state_indicator = flags & 16 != 0,
            .dlc = @intCast(dlc),
        };
        // The data length is implied by the DLC and the format: it must agree.
        if (frame.len() != length) return error.MalformedFrame;
        @memcpy(frame.data[0..length], try cursor.take(length));
        events.appendAssumeCapacity(.{ .bus = bus, .ps = ps, .frame = frame });
    }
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
    can_frames: []CanEvent,
};

/// Decodes into `changes` and `can_frames`, which it replaces the content of.
pub fn decodeAdvance(gpa: std.mem.Allocator, payload: []const u8, changes: *std.ArrayList(InputChange), can_frames: *std.ArrayList(CanEvent)) !Advance {
    var cursor: Cursor = .{ .bytes = payload };
    const to_ps = try cursor.int(u64);
    const count = try cursor.int(u32);
    // The count must fit the payload: no allocation sized by a bad count.
    if (@as(u64, count) * input_change_bytes > payload.len - cursor.position) return error.MalformedFrame;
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
    try takeCanEvents(gpa, &cursor, can_frames);
    try cursor.finish();
    return .{ .to_ps = to_ps, .changes = changes.items, .can_frames = can_frames.items };
}

/// Decoded `reached` or `end`.
pub const Outcome = struct {
    /// Stop reason of an `end` frame, null for `reached`.
    end_reason: ?u8,
    reached_ps: u64,
    events: []OutputEvent,
    can_frames: []CanEvent,
};

pub fn decodeOutcome(gpa: std.mem.Allocator, frame_type: Type, payload: []const u8, events: *std.ArrayList(OutputEvent), can_frames: *std.ArrayList(CanEvent)) !Outcome {
    var cursor: Cursor = .{ .bytes = payload };
    const end_reason: ?u8 = if (frame_type == .end) try cursor.int(u8) else null;
    const reached_ps = try cursor.int(u64);
    const count = try cursor.int(u32);
    if (@as(u64, count) * output_event_bytes > payload.len - cursor.position) return error.MalformedFrame;
    events.clearRetainingCapacity();
    try events.ensureTotalCapacity(gpa, count);
    for (0..count) |_| events.appendAssumeCapacity(.{
        .output = try cursor.int(u16),
        .ps = try cursor.int(u64),
        .value = try cursor.int(u64),
    });
    try takeCanEvents(gpa, &cursor, can_frames);
    try cursor.finish();
    return .{ .end_reason = end_reason, .reached_ps = reached_ps, .events = events.items, .can_frames = can_frames.items };
}

/// Decoded `bindings`, owned by the arena given to `decodeBindings`.
pub const Bindings = struct {
    inputs: []InputBinding,
    outputs: []OutputBinding,
    /// Names of the CAN buses the master exchanges frames on (`MCANA`).
    can_buses: [][]const u8,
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
    const can_count = try cursor.int(u16);
    const can_buses = try arena.alloc([]const u8, can_count);
    for (can_buses) |*name| {
        const length = try cursor.int(u16);
        name.* = try arena.dupe(u8, try cursor.take(length));
    }
    try cursor.finish();
    return .{ .inputs = inputs, .outputs = outputs, .can_buses = can_buses };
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
    const can_events = [_]CanEvent{
        .{ .bus = 0, .ps = 500, .frame = .classic(0x123, false, &.{ 1, 2 }) },
        .{ .bus = 1, .ps = 900, .frame = .{ .id = 0x1FF, .extended = true, .fd = true, .bit_rate_switch = true, .dlc = 9 } },
    };
    try encodeAdvance(testing.allocator, &frame, 1_000_000, &changes, &can_events);
    try testing.expectEqual(frame.items.len - header_bytes, std.mem.readInt(u32, frame.items[0..4], .little));
    try testing.expectEqual(@intFromEnum(Type.advance), frame.items[4]);
    var decoded: std.ArrayList(InputChange) = .empty;
    defer decoded.deinit(testing.allocator);
    var decoded_can: std.ArrayList(CanEvent) = .empty;
    defer decoded_can.deinit(testing.allocator);
    const advance = try decodeAdvance(testing.allocator, frame.items[5..], &decoded, &decoded_can);
    try testing.expectEqual(@as(u64, 1_000_000), advance.to_ps);
    try testing.expectEqualSlices(InputChange, &changes, advance.changes);
    try testing.expectEqual(2, advance.can_frames.len);
    try testing.expectEqual(1, advance.can_frames[1].bus);
    try testing.expectEqual(900, advance.can_frames[1].ps);
    try testing.expect(advance.can_frames[0].frame.eql(&can_events[0].frame));
    try testing.expect(advance.can_frames[1].frame.eql(&can_events[1].frame));
}

test "CAN frames: inconsistent records are rejected" {
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(testing.allocator);
    var decoded: std.ArrayList(InputChange) = .empty;
    defer decoded.deinit(testing.allocator);
    var decoded_can: std.ArrayList(CanEvent) = .empty;
    defer decoded_can.deinit(testing.allocator);
    try encodeAdvance(testing.allocator, &frame, 1, &.{}, &.{.{ .bus = 0, .ps = 1, .frame = .classic(0x10, false, &.{ 1, 2 }) }});
    // Layout after the type byte: to_ps, change count, can count, bus, ps, id, flags, dlc, length.
    const payload_start = 5;
    const flags_at = payload_start + 8 + 4 + 4 + 2 + 8 + 4;
    // Length does not follow from the DLC.
    frame.items[flags_at + 2] = 3;
    try testing.expectError(error.MalformedFrame, decodeAdvance(testing.allocator, frame.items[5..], &decoded, &decoded_can));
    frame.items[flags_at + 2] = 2;
    // Flags out of range.
    frame.items[flags_at] = 0x80;
    try testing.expectError(error.MalformedFrame, decodeAdvance(testing.allocator, frame.items[5..], &decoded, &decoded_can));
    frame.items[flags_at] = 0;
    // A count that does not fit the payload.
    std.mem.writeInt(u32, frame.items[payload_start + 12 ..][0..4], std.math.maxInt(u32), .little);
    try testing.expectError(error.MalformedFrame, decodeAdvance(testing.allocator, frame.items[5..], &decoded, &decoded_can));
}

test "advance with a count that does not fit the payload" {
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(testing.allocator);
    try encodeAdvance(testing.allocator, &frame, 1, &.{.{ .input = 0, .stamp_ps = 0, .value = 1 }}, &.{});
    var decoded: std.ArrayList(InputChange) = .empty;
    defer decoded.deinit(testing.allocator);
    var decoded_can: std.ArrayList(CanEvent) = .empty;
    defer decoded_can.deinit(testing.allocator);
    // Count claims 2 changes, the payload holds 1.
    std.mem.writeInt(u32, frame.items[5 + 8 ..][0..4], 2, .little);
    try testing.expectError(error.MalformedFrame, decodeAdvance(testing.allocator, frame.items[5..], &decoded, &decoded_can));
    // Huge count: rejected before any allocation.
    std.mem.writeInt(u32, frame.items[5 + 8 ..][0..4], std.math.maxInt(u32), .little);
    try testing.expectError(error.MalformedFrame, decodeAdvance(testing.allocator, frame.items[5..], &decoded, &decoded_can));
    // Truncated.
    try testing.expectError(error.MalformedFrame, decodeAdvance(testing.allocator, frame.items[5..10], &decoded, &decoded_can));
}

test "bindings round trip" {
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(testing.allocator);
    try encodeBindings(testing.allocator, &frame, &.{
        .{ .kind = .gpio, .name = "gpio.GPIO8" },
        .{ .kind = .analog, .name = "analog.A2" },
    }, &.{.{ .kind = .wire, .width = 1, .name = "epwm1.A" }}, &.{ "MCANA", "CANA" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const decoded = try decodeBindings(arena.allocator(), frame.items[5..]);
    try testing.expectEqual(@as(usize, 2), decoded.inputs.len);
    try testing.expectEqualStrings("analog.A2", decoded.inputs[1].name);
    try testing.expectEqual(InputKind.analog, decoded.inputs[1].kind);
    try testing.expectEqualStrings("epwm1.A", decoded.outputs[0].name);
    try testing.expectEqual(2, decoded.can_buses.len);
    try testing.expectEqualStrings("CANA", decoded.can_buses[1]);
}

test "outcome round trip" {
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(testing.allocator);
    const events = [_]OutputEvent{.{ .output = 3, .ps = 77, .value = 1 }};
    const can_events = [_]CanEvent{.{ .bus = 0, .ps = 98, .frame = .classic(0x7FF, false, &.{0xAA}) }};
    try encodeEnd(testing.allocator, &frame, 5, 99, &events, &can_events);
    var decoded: std.ArrayList(OutputEvent) = .empty;
    defer decoded.deinit(testing.allocator);
    var decoded_can: std.ArrayList(CanEvent) = .empty;
    defer decoded_can.deinit(testing.allocator);
    const outcome = try decodeOutcome(testing.allocator, .end, frame.items[5..], &decoded, &decoded_can);
    try testing.expectEqual(1, outcome.can_frames.len);
    try testing.expect(outcome.can_frames[0].frame.eql(&can_events[0].frame));
    try testing.expectEqual(@as(?u8, 5), outcome.end_reason);
    try testing.expectEqual(@as(u64, 99), outcome.reached_ps);
    try testing.expectEqualSlices(OutputEvent, &events, outcome.events);
}

test "hello rejects trailing bytes" {
    try testing.expectEqual(version, try decodeHello(&.{ 2, 0 }));
    try testing.expectError(error.MalformedFrame, decodeHello(&.{ 2, 0, 0 }));
    try testing.expectError(error.MalformedFrame, decodeHello(&.{1}));
}
