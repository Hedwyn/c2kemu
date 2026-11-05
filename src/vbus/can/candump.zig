//! candump log format (can-utils), the text format of CAN traffic on the
//! virtual CAN bus: written by the log tap, read by scripted nodes, and
//! exchangeable with Linux tools (`candump -l`, `canplayer`, `log2asc`).
//!
//! One frame per line, `(<seconds>.<microseconds>) <interface> <frame>`:
//! * `123#11223344`: standard data frame (3 hex digits), `1ABCDE12#...`
//!   extended (8 hex digits), `123#1122334455667788_C` classic DLC above 8;
//! * `123#R`, `123#R4`: remote frame, with its DLC when not 0;
//! * `123##1<data>`: FD frame, flags digit (1 bit rate switch, 2 error state
//!   indicator).
//!
//! Timestamps written by the emulator are emulated time since the start of the
//! run.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const Io = std.Io;
const Frame = @import("frame.zig").Frame;
const timebase = @import("../../timebase.zig");

/// One log line.
pub const Record = struct {
    /// Timestamp, in picoseconds. Wider than emulated times: captures are
    /// stamped with the wall clock since 1970.
    ps: u128,
    /// Interface name, slice of the parsed line.
    interface: []const u8,
    frame: Frame,
};

pub const ParseError = error{ InvalidTimestamp, InvalidLine, InvalidFrame };

/// Writes one log line, timestamp truncated to the microsecond.
pub fn writeRecord(writer: *Io.Writer, ps: u64, interface: []const u8, frame: *const Frame) Io.Writer.Error!void {
    const us = ps / 1_000_000;
    try writer.print("({d:0>10}.{d:0>6}) {s} ", .{ us / 1_000_000, us % 1_000_000, interface });
    try writeFrame(writer, frame);
    try writer.writeByte('\n');
}

/// Writes a frame in candump text format (`123#11223344`).
pub fn writeFrame(writer: *Io.Writer, frame: *const Frame) Io.Writer.Error!void {
    if (frame.extended) {
        try writer.print("{X:0>8}#", .{frame.id});
    } else {
        try writer.print("{X:0>3}#", .{frame.id});
    }
    if (frame.fd) {
        const flags = @as(u4, @intFromBool(frame.bit_rate_switch)) | @as(u4, @intFromBool(frame.error_state_indicator)) << 1;
        try writer.print("#{X}", .{flags});
    } else if (frame.remote) {
        try writer.writeByte('R');
        if (frame.dlc != 0) try writer.print("{X}", .{frame.dlc});
        return;
    }
    for (frame.payload()) |byte| try writer.print("{X:0>2}", .{byte});
    if (!frame.fd and frame.dlc > 8) try writer.print("_{X}", .{frame.dlc});
}

/// Parses a log line. Null for blank lines, `#` comments and error frames
/// (identifier with the error flag, 0x20000000).
pub fn parseRecord(line: []const u8) ParseError!?Record {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0 or trimmed[0] == '#') return null;
    var tokens = std.mem.tokenizeAny(u8, trimmed, " \t");
    const stamp = tokens.next().?;
    const interface = tokens.next() orelse return error.InvalidLine;
    const text = tokens.next() orelse return error.InvalidLine;
    // Further tokens (direction flags of recent can-utils) are ignored.
    if (stamp.len < 2 or stamp[0] != '(' or stamp[stamp.len - 1] != ')') return error.InvalidTimestamp;
    const ps = try parseTimestamp(stamp[1 .. stamp.len - 1]);
    const frame = parseFrame(text) catch |err| switch (err) {
        error.ErrorFrame => return null,
        else => |e| return e,
    };
    return .{ .ps = ps, .interface = interface, .frame = frame };
}

/// Parses a frame in candump text format.
pub fn parseFrame(text: []const u8) (ParseError || error{ErrorFrame})!Frame {
    const hash = std.mem.indexOfScalar(u8, text, '#') orelse return error.InvalidFrame;
    const id_text = text[0..hash];
    const raw_id = std.fmt.parseInt(u32, id_text, 16) catch return error.InvalidFrame;
    var frame: Frame = switch (id_text.len) {
        3 => .{ .id = std.math.cast(u11, raw_id) orelse return error.InvalidFrame },
        8 => .{
            .id = std.math.cast(u29, raw_id) orelse
                return if (raw_id & 0x2000_0000 != 0) error.ErrorFrame else error.InvalidFrame,
            .extended = true,
        },
        else => return error.InvalidFrame,
    };
    var rest = text[hash + 1 ..];
    if (rest.len > 0 and rest[0] == '#') {
        if (rest.len < 2) return error.InvalidFrame;
        const flags = std.fmt.charToDigit(rest[1], 16) catch return error.InvalidFrame;
        frame.fd = true;
        frame.bit_rate_switch = flags & 1 != 0;
        frame.error_state_indicator = flags & 2 != 0;
        const byte_count = try parseData(rest[2..], &frame.data);
        frame.dlc = Frame.fdDlc(byte_count) orelse return error.InvalidFrame;
        if (Frame.fd_lengths[frame.dlc] != byte_count) return error.InvalidFrame;
        return frame;
    }
    if (rest.len > 0 and (rest[0] == 'R' or rest[0] == 'r')) {
        frame.remote = true;
        if (rest.len == 1) return frame;
        if (rest.len != 2) return error.InvalidFrame;
        const dlc = std.fmt.charToDigit(rest[1], 16) catch return error.InvalidFrame;
        if (dlc > 8) return error.InvalidFrame;
        frame.dlc = @intCast(dlc);
        return frame;
    }
    var classic_dlc: ?u4 = null;
    if (std.mem.indexOfScalar(u8, rest, '_')) |underscore| {
        if (underscore + 2 != rest.len) return error.InvalidFrame;
        const dlc = std.fmt.charToDigit(rest[underscore + 1], 16) catch return error.InvalidFrame;
        if (dlc <= 8) return error.InvalidFrame;
        classic_dlc = @intCast(dlc);
        rest = rest[0..underscore];
    }
    const byte_count = try parseData(rest, frame.data[0..8]);
    if (classic_dlc != null and byte_count != 8) return error.InvalidFrame;
    frame.dlc = classic_dlc orelse @intCast(byte_count);
    return frame;
}

/// Hex byte pairs, optionally separated by dots.
fn parseData(text: []const u8, out: []u8) ParseError!usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '.') {
            i += 1;
            continue;
        }
        if (i + 2 > text.len or count == out.len) return error.InvalidFrame;
        out[count] = std.fmt.parseInt(u8, text[i .. i + 2], 16) catch return error.InvalidFrame;
        count += 1;
        i += 2;
    }
    return count;
}

/// `<seconds>.<fraction>`, fraction up to the picosecond.
fn parseTimestamp(text: []const u8) ParseError!u128 {
    const dot = std.mem.indexOfScalar(u8, text, '.') orelse text.len;
    const seconds = std.fmt.parseInt(u64, text[0..dot], 10) catch return error.InvalidTimestamp;
    var fraction_ps: u64 = 0;
    if (dot < text.len) {
        const digits = text[dot + 1 ..];
        if (digits.len == 0 or digits.len > 12) return error.InvalidTimestamp;
        const fraction = std.fmt.parseInt(u64, digits, 10) catch return error.InvalidTimestamp;
        fraction_ps = fraction * std.math.pow(u64, 10, 12 - digits.len);
    }
    return @as(u128, seconds) * timebase.ps_per_s + fraction_ps;
}

const testing = std.testing;

fn expectRoundTrip(text: []const u8, expected: Frame) !void {
    const frame = try parseFrame(text);
    try testing.expect(frame.eql(&expected));
    var buffer: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    try writeFrame(&writer, &frame);
    try testing.expectEqualStrings(text, writer.buffered());
}

test "frame text round trip" {
    try expectRoundTrip("123#DEADBEEF", .classic(0x123, false, &.{ 0xDE, 0xAD, 0xBE, 0xEF }));
    try expectRoundTrip("1ABCDE12#", .classic(0x1ABCDE12, true, &.{}));
    try expectRoundTrip("00000005#0102", .classic(0x5, true, &.{ 1, 2 }));
    try expectRoundTrip("7FF#R", .{ .id = 0x7FF, .remote = true });
    try expectRoundTrip("010#R4", .{ .id = 0x10, .remote = true, .dlc = 4 });
    var long_dlc: Frame = .classic(0x100, false, &@as([8]u8, @splat(0x11)));
    long_dlc.dlc = 0xC;
    try expectRoundTrip("100#1111111111111111_C", long_dlc);
    var fd: Frame = .{ .id = 0x321, .fd = true, .bit_rate_switch = true, .dlc = 9 };
    @memset(fd.data[0..12], 0xAB);
    try expectRoundTrip("321##1ABABABABABABABABABABABAB", fd);

    try testing.expect((try parseFrame("123#DE.AD")).eql(&.classic(0x123, false, &.{ 0xDE, 0xAD })));
    try testing.expectError(error.InvalidFrame, parseFrame("1234#00"));
    try testing.expectError(error.InvalidFrame, parseFrame("800#00"));
    try testing.expectError(error.InvalidFrame, parseFrame("123#001122334455667788"));
    try testing.expectError(error.InvalidFrame, parseFrame("123#0"));
    try testing.expectError(error.InvalidFrame, parseFrame("123##1000000000000000000"));
    try testing.expectError(error.ErrorFrame, parseFrame("20000080#0000000000000000"));
}

test "log lines" {
    var buffer: [256]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    try writeRecord(&writer, 1_234_567_891_234, "MCANA", &.classic(0x044, false, &.{ 0x2A, 0x36 }));
    try testing.expectEqualStrings("(0000000001.234567) MCANA 044#2A36\n", writer.buffered());

    const record = (try parseRecord("(1436509052.249713) vcan0 044#2A366C2BBA")).?;
    try testing.expectEqual(1436509052_249713_000000, record.ps);
    try testing.expectEqualStrings("vcan0", record.interface);
    try testing.expect(record.frame.eql(&.classic(0x044, false, &.{ 0x2A, 0x36, 0x6C, 0x2B, 0xBA })));
    try testing.expectEqual(500_000_000_000, (try parseRecord("(0.5) can0 123# R")).?.ps);
    try testing.expectEqual(null, try parseRecord("  "));
    try testing.expectEqual(null, try parseRecord("# comment"));
    try testing.expectEqual(null, try parseRecord("(1.0) can0 20000004#0004000000000000"));
    try testing.expectError(error.InvalidTimestamp, parseRecord("1.0 can0 123#"));
    try testing.expectError(error.InvalidLine, parseRecord("(1.0) can0"));
}
