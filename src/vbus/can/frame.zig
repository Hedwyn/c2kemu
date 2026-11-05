//! CAN frames as the virtual CAN bus carries them, with what the bus needs to
//! place them in time: their duration on the wire and their arbitration
//! priority.
//!
//! Classic frames are timed bit-exactly, stuff bits included (they depend on
//! the frame content through the CRC). FD frames are carried with their flags
//! and timed without dynamic stuff bits, the data phase at the data bit rate
//! when the frame switches bit rate.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");

pub const Frame = struct {
    /// 11-bit identifier for standard frames, 29-bit for extended frames.
    id: u29,
    extended: bool = false,
    /// Remote transmission request (classic frames only).
    remote: bool = false,
    /// CAN FD format.
    fd: bool = false,
    /// FD: data phase at the data bit rate.
    bit_rate_switch: bool = false,
    /// FD: transmitter error passive.
    error_state_indicator: bool = false,
    /// Data length code. Classic data frames carry `min(dlc, 8)` bytes, remote
    /// frames none, FD frames up to 64 (`fd_lengths`).
    dlc: u4 = 0,
    data: [64]u8 = @splat(0),

    pub const fd_lengths = [16]u7{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 12, 16, 20, 24, 32, 48, 64 };

    /// Classic data frame carrying `bytes` (at most 8).
    pub fn classic(id: u29, extended: bool, bytes: []const u8) Frame {
        std.debug.assert(bytes.len <= 8);
        var frame: Frame = .{ .id = id, .extended = extended, .dlc = @intCast(bytes.len) };
        @memcpy(frame.data[0..bytes.len], bytes);
        return frame;
    }

    /// Number of data bytes carried.
    pub fn len(self: *const Frame) u7 {
        if (self.fd) return fd_lengths[self.dlc];
        if (self.remote) return 0;
        return @min(self.dlc, 8);
    }

    pub fn payload(self: *const Frame) []const u8 {
        return self.data[0..self.len()];
    }

    /// Smallest DLC carrying `byte_count` bytes in an FD frame, null above 64.
    pub fn fdDlc(byte_count: usize) ?u4 {
        for (fd_lengths, 0..) |length, dlc| {
            if (length >= byte_count) return @intCast(dlc);
        }
        return null;
    }

    pub fn eql(a: *const Frame, b: *const Frame) bool {
        return a.id == b.id and a.extended == b.extended and a.remote == b.remote and a.fd == b.fd and
            a.bit_rate_switch == b.bit_rate_switch and a.error_state_indicator == b.error_state_indicator and
            a.dlc == b.dlc and std.mem.eql(u8, a.payload(), b.payload());
    }

    /// Arbitration priority: the arbitration field as sent on the wire, a lower
    /// value wins (dominant bits are 0). A standard frame wins over an extended
    /// frame with the same base identifier, a data frame over a remote frame
    /// with the same identifier.
    pub fn arbitrationKey(self: *const Frame) u32 {
        // FD frames send RRS (dominant) where classic frames send RTR.
        const rtr: u32 = @intFromBool(self.remote and !self.fd);
        if (!self.extended) {
            const base: u32 = @as(u11, @truncate(self.id));
            return base << 21 | rtr << 20;
        }
        const base: u32 = @as(u11, @truncate(self.id >> 18));
        const low: u32 = @as(u18, @truncate(self.id));
        // Base ID, SRR and IDE (recessive), low 18 bits, RTR.
        return base << 21 | 1 << 20 | 1 << 19 | low << 1 | rtr;
    }
};

/// Bit counts of a frame on the wire, stuff bits included.
pub const Bits = struct {
    /// Bits at the nominal bit rate.
    nominal: u32,
    /// FD data phase bits sent at the data bit rate, 0 without bit rate switch.
    data: u32 = 0,
};

/// Bits of `frame` from its start of frame to the end of its end of frame,
/// intermission excluded.
pub fn frameBits(frame: *const Frame) Bits {
    if (frame.fd) return fdFrameBits(frame);
    var stream: Stuffer = .{};
    stream.push(0, 1); // SOF
    if (frame.extended) {
        stream.push(frame.id >> 18, 11);
        stream.push(0b11, 2); // SRR, IDE
        stream.push(frame.id, 18);
        stream.push(@intFromBool(frame.remote), 1);
        stream.push(0b00, 2); // r1, r0
    } else {
        stream.push(frame.id, 11);
        stream.push(@intFromBool(frame.remote), 1);
        stream.push(0b00, 2); // IDE, r0
    }
    stream.push(frame.dlc, 4);
    for (frame.payload()) |byte| stream.push(byte, 8);
    stream.pushCrc();
    // CRC delimiter, ACK slot, ACK delimiter, EOF: not stuffed.
    return .{ .nominal = stream.count + 1 + 1 + 1 + 7 };
}

/// Bits from the ACK slot (included) to the end of the frame: what an
/// unacknowledged transmission does not send.
pub const bits_after_ack_slot = 1 + 7;

/// Error flag and error delimiter sent by a transmitter detecting an ACK error.
pub const error_frame_bits = 6 + 8;

/// Intermission between frames.
pub const intermission_bits = 3;

fn fdFrameBits(frame: *const Frame) Bits {
    // SOF, identifier, (SRR, IDE, low identifier,) RRS, IDE/r1, FDF, res, BRS.
    const arbitration: u32 = if (frame.extended) 1 + 11 + 2 + 18 + 1 + 1 + 1 + 1 else 1 + 11 + 1 + 1 + 1 + 1 + 1;
    const byte_count = frame.len();
    const crc_bits: u32 = if (byte_count <= 16) 17 else 21;
    // ESI, DLC, data, stuff count (4 bits) with its fixed stuff bits, CRC with
    // a fixed stuff bit every 4 bits, CRC delimiter.
    const data_phase: u32 = 1 + 4 + 8 * @as(u32, byte_count) + 4 + 1 + crc_bits + (crc_bits + 3) / 4 + 1;
    // ACK slot, ACK delimiter, EOF.
    const tail = 1 + 1 + 7;
    if (frame.bit_rate_switch) return .{ .nominal = arbitration + tail, .data = data_phase };
    return .{ .nominal = arbitration + data_phase + tail };
}

/// Counts bits with stuffing (a complementary bit after 5 identical bits) and
/// computes the CRC-15 of the unstuffed bits.
const Stuffer = struct {
    count: u32 = 0,
    crc: u15 = 0,
    run_bit: u1 = 0,
    run_length: u32 = 0,

    fn push(self: *Stuffer, value: u32, width: u5) void {
        var i: u5 = width;
        while (i > 0) {
            i -= 1;
            const bit: u1 = @truncate(value >> i);
            const feedback = bit ^ @as(u1, @truncate(self.crc >> 14));
            self.crc <<= 1;
            if (feedback == 1) self.crc ^= 0x4599;
            self.emit(bit);
        }
    }

    fn pushCrc(self: *Stuffer) void {
        const crc = self.crc;
        var i: u4 = 15;
        while (i > 0) {
            i -= 1;
            self.emit(@truncate(crc >> i));
        }
    }

    fn emit(self: *Stuffer, bit: u1) void {
        self.count += 1;
        if (self.run_length != 0 and bit == self.run_bit) {
            self.run_length += 1;
        } else {
            self.run_bit = bit;
            self.run_length = 1;
        }
        if (self.run_length == 5) {
            // The stuff bit starts the next run.
            self.count += 1;
            self.run_bit = ~bit;
            self.run_length = 1;
        }
    }
};

const testing = std.testing;

test "classic frame bit counts, stuff bits included" {
    // Reference values from an independent implementation. Without stuff bits:
    // 44 + 8n (standard), 64 + 8n (extended).
    try testing.expectEqual(Bits{ .nominal = 50 }, frameBits(&.classic(0x000, false, &.{})));
    try testing.expectEqual(Bits{ .nominal = 116 }, frameBits(&.classic(0x123, false, &.{ 1, 2, 3, 4, 5, 6, 7, 8 })));
    try testing.expectEqual(Bits{ .nominal = 123 }, frameBits(&.classic(0x7FF, false, &@as([8]u8, @splat(0xFF)))));
    try testing.expectEqual(Bits{ .nominal = 99 }, frameBits(&.classic(0x1ABCDE12, true, &.{ 0xDE, 0xAD, 0xBE, 0xEF })));
    var remote: Frame = .{ .id = 0x123, .remote = true, .dlc = 8 };
    try testing.expectEqual(Bits{ .nominal = 45 }, frameBits(&remote));
    // Payload bytes beyond the DLC are not sent.
    remote.data[0] = 0xFF;
    try testing.expectEqual(Bits{ .nominal = 45 }, frameBits(&remote));
}

test "FD frame bit counts" {
    var frame: Frame = .{ .id = 0x123, .fd = true, .dlc = Frame.fdDlc(12).? };
    try testing.expectEqual(9, frame.dlc);
    try testing.expectEqual(12, frame.len());
    // 17 arbitration + (1 + 4 + 96 + 5 + 17 + 5 + 1) data + 9 tail.
    try testing.expectEqual(Bits{ .nominal = 155 }, frameBits(&frame));
    frame.bit_rate_switch = true;
    try testing.expectEqual(Bits{ .nominal = 26, .data = 129 }, frameBits(&frame));
    try testing.expectEqual(null, Frame.fdDlc(65));
}

test "arbitration priority" {
    const standard: Frame = .{ .id = 0x100 };
    const standard_remote: Frame = .{ .id = 0x100, .remote = true };
    const extended_same_base: Frame = .{ .id = 0x100 << 18, .extended = true };
    const lower: Frame = .{ .id = 0x0FF };
    const extended_lower_base: Frame = .{ .id = 0x0FF << 18 | 0x3FFFF, .extended = true };
    try testing.expect(lower.arbitrationKey() < standard.arbitrationKey());
    try testing.expect(standard.arbitrationKey() < standard_remote.arbitrationKey());
    try testing.expect(standard_remote.arbitrationKey() < extended_same_base.arbitrationKey());
    try testing.expect(extended_lower_base.arbitrationKey() < standard.arbitrationKey());
}
