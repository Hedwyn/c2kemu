//! Word encoding and addresses of the memory grid: decoding of the
//! `readMemory` data, encoding of `writeMemory` data, address text. Kept apart
//! from the panel so it is unit tested.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const words_per_row = 8;
pub const max_rows = 64;

/// Words of the base64 `data` of a `readMemory` answer, little-endian as the emulator sends bytes.
/// Returns how many whole words were decoded into `out`.
pub fn decodeWords(data: []const u8, out: []u16) usize {
    var bytes: [max_rows * words_per_row * 2]u8 = undefined;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(data) catch return 0;
    if (size > bytes.len) return 0;
    decoder.decode(bytes[0..size], data) catch return 0;
    const count = @min(size / 2, out.len);
    for (out[0..count], 0..) |*word, index| word.* = @as(u16, bytes[index * 2 + 1]) << 8 | bytes[index * 2];
    return count;
}

/// Base64 of `word` as two little-endian bytes (`writeMemory` data).
pub fn encodeWord(word: u16, out: *[4]u8) []const u8 {
    const bytes = [2]u8{ @truncate(word), @truncate(word >> 8) };
    return std.base64.standard.Encoder.encode(out, &bytes);
}

/// `0x......` of a word address (`readMemory` reference).
pub fn formatReference(buffer: []u8, address: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "0x{x:0>6}", .{address & 0x3F_FFFF}) catch "";
}

pub fn parseReference(text: []const u8) ?u32 {
    const digits = if (std.mem.startsWith(u8, text, "0x")) text[2..] else text;
    return std.fmt.parseInt(u32, digits, 16) catch null;
}

const testing = std.testing;

test "decodeWords reads little-endian words" {
    var words: [4]u16 = undefined;
    // bytes 34 12 78 56 -> words 0x1234 0x5678
    try testing.expectEqual(2, decodeWords("NBJ4Vg==", &words));
    try testing.expectEqual(0x1234, words[0]);
    try testing.expectEqual(0x5678, words[1]);
    try testing.expectEqual(0, decodeWords("!!", &words));
}

test "encodeWord round-trips through decodeWords" {
    var data: [4]u8 = undefined;
    var words: [1]u16 = undefined;
    const text = encodeWord(0xBEEF, &data);
    try testing.expectEqual(1, decodeWords(text, &words));
    try testing.expectEqual(0xBEEF, words[0]);
}

test "parseReference accepts hex with or without prefix" {
    try testing.expectEqual(0x8000, parseReference("0x008000").?);
    try testing.expectEqual(0x8000, parseReference("8000").?);
    try testing.expect(parseReference("main") == null);
}
