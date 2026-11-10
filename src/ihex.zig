//! Intel hex program images, as produced by TI's `hex2000 -i --romwidth=16
//! --memwidth=16`: the format flash programmers and bootloaders take, so that
//! released firmware can run without its ELF executable.
//!
//! With 16-bit ROM and memory widths, record addresses are C28x word
//! addresses (extended linear address records give bits 31:16) and each data
//! word is stored most significant byte first. Contiguous data records are
//! merged into blocks.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

/// Consecutive words starting at a word address.
pub const Block = struct {
    start: u32,
    words: []const u16,

    /// Exclusive end address.
    pub fn end(self: Block) u64 {
        return @as(u64, self.start) + self.words.len;
    }
};

pub const Hex = struct {
    blocks: []const Block,
    /// From a start linear (05) or start segment (03) address record.
    entry: ?u32,
};

pub const ParseError = error{
    /// Not `:` followed by an even number of hex digits.
    InvalidRecord,
    /// Byte count disagrees with the record length.
    BadLength,
    BadChecksum,
    /// Data record with an odd byte count: not 16-bit words.
    OddDataLength,
    UnknownRecordType,
    /// No end of file (01) record.
    MissingEndOfFile,
} || std.mem.Allocator.Error;

/// Where a parse error was found.
pub const Diagnostic = struct {
    /// 1-based line number.
    line: usize = 0,
};

const record_data = 0x00;
const record_eof = 0x01;
const record_extended_segment = 0x02;
const record_start_segment = 0x03;
const record_extended_linear = 0x04;
const record_start_linear = 0x05;

/// Parses `text`; blocks are allocated with `gpa` (see `deinit`). Lines after
/// the end of file record are ignored.
pub fn parse(gpa: std.mem.Allocator, text: []const u8, diag: ?*Diagnostic) ParseError!Hex {
    var blocks: std.ArrayList(Block) = .empty;
    errdefer freeBlocks(gpa, blocks.items);
    // Words of the block being built, starting at `run_start`.
    var run: std.ArrayList(u16) = .empty;
    defer run.deinit(gpa);
    var run_start: u32 = 0;
    var base: u32 = 0;
    var entry: ?u32 = null;
    var line_number: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    const found_eof = while (lines.next()) |raw_line| {
        line_number += 1;
        if (diag) |d| d.line = line_number;
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var bytes_buffer: [255 + 5]u8 = undefined;
        const bytes = try decodeRecord(line, &bytes_buffer);
        const data = bytes[4 .. bytes.len - 1];
        const offset = std.mem.readInt(u16, bytes[1..3], .big);
        switch (bytes[3]) {
            record_data => {
                if (data.len % 2 != 0) return error.OddDataLength;
                const start = base +% offset;
                if (run.items.len != 0 and run_start +% @as(u32, @intCast(run.items.len)) != start) {
                    try blocks.append(gpa, .{ .start = run_start, .words = try run.toOwnedSlice(gpa) });
                }
                if (run.items.len == 0) run_start = start;
                var i: usize = 0;
                while (i < data.len) : (i += 2) try run.append(gpa, std.mem.readInt(u16, data[i..][0..2], .big));
            },
            record_eof => break true,
            record_extended_segment => base = @as(u32, try field16(data)) << 4,
            record_extended_linear => base = @as(u32, try field16(data)) << 16,
            record_start_segment, record_start_linear => {
                if (data.len != 4) return error.BadLength;
                const value = std.mem.readInt(u32, data[0..4], .big);
                entry = if (bytes[3] == record_start_linear) value else (value >> 16) * 16 + (value & 0xFFFF);
            },
            else => return error.UnknownRecordType,
        }
    } else false;
    if (!found_eof) return error.MissingEndOfFile;
    if (run.items.len != 0) try blocks.append(gpa, .{ .start = run_start, .words = try run.toOwnedSlice(gpa) });
    return .{ .blocks = try blocks.toOwnedSlice(gpa), .entry = entry };
}

pub fn deinit(hex: *Hex, gpa: std.mem.Allocator) void {
    freeBlocks(gpa, hex.blocks);
    gpa.free(hex.blocks);
}

fn freeBlocks(gpa: std.mem.Allocator, blocks: []const Block) void {
    for (blocks) |block| gpa.free(block.words);
}

/// Bytes of a record line: count, address (2), type, data, checksum.
fn decodeRecord(line: []const u8, buffer: *[255 + 5]u8) ParseError![]const u8 {
    if (line[0] != ':' or line.len < 11 or (line.len - 1) % 2 != 0) return error.InvalidRecord;
    const byte_count = (line.len - 1) / 2;
    if (byte_count > buffer.len) return error.BadLength;
    const bytes = std.fmt.hexToBytes(buffer[0..byte_count], line[1..]) catch return error.InvalidRecord;
    if (@as(usize, bytes[0]) + 5 != bytes.len) return error.BadLength;
    var sum: u8 = 0;
    for (bytes) |byte| sum +%= byte;
    if (sum != 0) return error.BadChecksum;
    return bytes;
}

fn field16(data: []const u8) ParseError!u16 {
    if (data.len != 2) return error.BadLength;
    return std.mem.readInt(u16, data[0..2], .big);
}

const testing = std.testing;

test "hex2000 records: word addresses, big-endian words, blocks merged" {
    const text =
        \\:020000040008F2
        \\:04000000004805A906
        \\:040002001122334450
        \\:0200100055AAEF
        \\:00000001FF
        \\
    ;
    var hex = try parse(testing.allocator, text, null);
    defer deinit(&hex, testing.allocator);
    try testing.expectEqual(2, hex.blocks.len);
    try testing.expectEqual(0x80000, hex.blocks[0].start);
    try testing.expectEqualSlices(u16, &.{ 0x0048, 0x05A9, 0x1122, 0x3344 }, hex.blocks[0].words);
    try testing.expectEqual(0x80010, hex.blocks[1].start);
    try testing.expectEqualSlices(u16, &.{0x55AA}, hex.blocks[1].words);
    try testing.expectEqual(null, hex.entry);
}

test "start address records" {
    var linear = try parse(testing.allocator, ":0400000500080000EF\r\n:00000001FF\r\n", null);
    defer deinit(&linear, testing.allocator);
    try testing.expectEqual(0x80000, linear.entry);
    var segment = try parse(testing.allocator, ":0400000310000002E7\n:00000001FF\n", null);
    defer deinit(&segment, testing.allocator);
    try testing.expectEqual(0x10002, segment.entry);
}

test "malformed records" {
    var diag: Diagnostic = .{};
    try testing.expectError(error.BadChecksum, parse(testing.allocator, ":0200000055AA01\n", &diag));
    try testing.expectError(error.BadChecksum, parse(testing.allocator, ":020000040008F2\n:04000000004805A907\n", &diag));
    try testing.expectEqual(2, diag.line);
    try testing.expectError(error.OddDataLength, parse(testing.allocator, ":0100000055AA\n:00000001FF\n", null));
    try testing.expectError(error.InvalidRecord, parse(testing.allocator, "0200000055AA\n", null));
    try testing.expectError(error.BadLength, parse(testing.allocator, ":0400000055AAFF\n", null));
    try testing.expectError(error.MissingEndOfFile, parse(testing.allocator, ":0200000055AAFF\n", null));
    try testing.expectError(error.UnknownRecordType, parse(testing.allocator, ":00000006FA\n:00000001FF\n", null));
}
