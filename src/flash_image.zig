//! Flash image file: flash and OTP content kept across emulator runs, so that
//! what firmware programs (parameters, a firmware update written by a
//! bootloader) is still there on the next run, as on a device.
//!
//! The file is restored before program images are loaded, and saved at the end
//! of the run. Format: the magic `C2KFLASH`, then one record per flash or OTP
//! region of the memory map: start word address (u32), length in words (u32),
//! then the words, all little-endian.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const memory = @import("memory.zig");

const Memory = memory.Memory;

pub const magic = "C2KFLASH";

pub const RestoreError = error{
    NotFlashImage,
    Truncated,
    /// A record does not fit in one flash or OTP region of the memory map.
    NotFlash,
};

/// Flash and OTP content of `mem`, in the file format.
pub fn encode(gpa: std.mem.Allocator, mem: *const Memory) std.mem.Allocator.Error![]u8 {
    var size: usize = magic.len;
    for (mem.regions) |region| {
        if (persisted(region.kind)) size += 8 + @as(usize, region.len) * 2;
    }
    const bytes = try gpa.alloc(u8, size);
    @memcpy(bytes[0..magic.len], magic);
    var pos: usize = magic.len;
    for (mem.regions) |region| {
        if (!persisted(region.kind)) continue;
        std.mem.writeInt(u32, bytes[pos..][0..4], region.start, .little);
        std.mem.writeInt(u32, bytes[pos + 4 ..][0..4], region.len, .little);
        pos += 8;
        for (mem.words[region.start..region.end()]) |word| {
            std.mem.writeInt(u16, bytes[pos..][0..2], word, .little);
            pos += 2;
        }
    }
    return bytes;
}

/// Writes the content of a flash image file into `mem`. Records are checked
/// before any is written.
pub fn restore(mem: *Memory, bytes: []const u8) RestoreError!void {
    if (!std.mem.startsWith(u8, bytes, magic)) return error.NotFlashImage;
    try check(mem, bytes);
    var it: RecordIterator = .{ .bytes = bytes };
    while (it.next() catch unreachable) |record| {
        for (0..record.len) |i| {
            const word = std.mem.readInt(u16, record.data[i * 2 ..][0..2], .little);
            mem.program16(@intCast(record.start + i), word) catch unreachable;
        }
    }
}

fn check(mem: *const Memory, bytes: []const u8) RestoreError!void {
    var it: RecordIterator = .{ .bytes = bytes };
    while (try it.next()) |record| {
        if (record.len == 0) continue;
        if (record.start >= memory.address_space_words) return error.NotFlash;
        const region = mem.regionAt(@intCast(record.start)) orelse return error.NotFlash;
        if (!persisted(region.kind) or @as(u64, record.start) + record.len > region.end()) return error.NotFlash;
    }
}

fn persisted(kind: memory.RegionKind) bool {
    return kind == .flash or kind == .otp;
}

const Record = struct {
    start: u32,
    len: u32,
    data: []const u8,
};

const RecordIterator = struct {
    bytes: []const u8,
    pos: usize = magic.len,

    fn next(self: *RecordIterator) RestoreError!?Record {
        if (self.pos == self.bytes.len) return null;
        if (self.bytes.len - self.pos < 8) return error.Truncated;
        const start = std.mem.readInt(u32, self.bytes[self.pos..][0..4], .little);
        const len = std.mem.readInt(u32, self.bytes[self.pos + 4 ..][0..4], .little);
        self.pos += 8;
        if ((self.bytes.len - self.pos) / 2 < len) return error.Truncated;
        const data = self.bytes[self.pos..][0 .. @as(usize, len) * 2];
        self.pos += data.len;
        return .{ .start = start, .len = len, .data = data };
    }
};

const testing = std.testing;

const test_device = &@import("device/root.zig").f28p65x;

test "flash and OTP content survive an encode/restore round trip, RAM does not" {
    const gpa = testing.allocator;
    var mem = try Memory.init(gpa, test_device.regions);
    defer mem.deinit(gpa);
    try mem.program16(0x080000, 0x1234);
    try mem.program16(0x11FFFF, 0x5678);
    try mem.program16(0x078000, 0x9ABC);
    try mem.write16(0x00C000, 0xDEF0);
    const bytes = try encode(gpa, &mem);
    defer gpa.free(bytes);

    var restored = try Memory.init(gpa, test_device.regions);
    defer restored.deinit(gpa);
    try restore(&restored, bytes);
    try testing.expectEqual(0x1234, try restored.read16(0x080000));
    try testing.expectEqual(0x5678, try restored.read16(0x11FFFF));
    try testing.expectEqual(0x9ABC, try restored.read16(0x078000));
    try testing.expectEqual(0, try restored.read16(0x00C000));
}

test "invalid flash image files" {
    const gpa = testing.allocator;
    var mem = try Memory.init(gpa, test_device.regions);
    defer mem.deinit(gpa);
    try testing.expectError(error.NotFlashImage, restore(&mem, ":00000001FF\n"));
    try testing.expectError(error.Truncated, restore(&mem, magic ++ "\x00\x00\x08\x00"));
    try testing.expectError(error.Truncated, restore(&mem, magic ++ "\x00\x00\x08\x00\x02\x00\x00\x00\x34\x12"));
    // RAM, and a record running past the end of bank 0.
    try testing.expectError(error.NotFlash, restore(&mem, magic ++ "\x00\xC0\x00\x00\x01\x00\x00\x00\x34\x12"));
    try testing.expectError(error.NotFlash, restore(&mem, magic ++ "\xFF\xFF\x09\x00\x02\x00\x00\x00\x34\x12\x78\x56"));
    // Nothing written by a rejected file.
    try testing.expectError(error.NotFlash, restore(&mem, magic ++ "\x00\x00\x08\x00\x01\x00\x00\x00\x34\x12" ++ "\x00\xC0\x00\x00\x01\x00\x00\x00\x34\x12"));
    try testing.expectEqual(0xFFFF, try mem.read16(0x080000));
    try restore(&mem, magic ++ "\x00\x00\x08\x00\x01\x00\x00\x00\x34\x12");
    try testing.expectEqual(0x1234, try mem.read16(0x080000));
}

test "flash programmed by flash_program is there in a second run, along with an Intel hex image" {
    const loader = @import("loader.zig");
    const hooks = @import("hooks.zig");
    const flash_api = @import("flash_api.zig");
    const Peripherals = @import("peripherals.zig").Peripherals;
    const Cpu = @import("cpu.zig").Cpu;
    const TimeBase = @import("timebase.zig").TimeBase;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sector: memory.Address = 0xC0000;
    const block_words = 32;

    // First run: flash_program erases sector 0 of bank 2 and programs its first block.
    const saved = saved: {
        var image = try loader.Image.parse(arena, "flash_program.out", @embedFile("flash_program_elf"), null);
        var mem = try Memory.init(arena, test_device.regions);
        var periph: Peripherals = .{};
        try periph.attach(&mem, arena, &test_device.peripherals);
        try image.load(&mem);
        var cpu = Cpu.init(&mem, try image.entryPoint(.auto, test_device.flash_entry));
        cpu.reset_controller = &periph.reset_controller;
        var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
        periph.clocks.time_base = &time;
        var model: flash_api.Model = .{ .geometry = test_device.flash, .clocks = &periph.clocks, .semaphore = periph.flashSemaphore() };
        var table: hooks.Table = .{};
        const specs = model.specs();
        try table.addSymbols(arena, &image.elf.?, &specs);
        cpu.attachHooks(&table);
        const result: memory.Address = @intCast(image.elf.?.findSymbol("flash_result").?.value);
        const step_done = 7;
        while (try mem.read16(result) != step_done) {
            try testing.expectEqual(.none, try cpu.run(cpu.cycles + 1_000_000));
            try testing.expect(cpu.cycles < 50_000_000);
        }
        break :saved try encode(arena, &mem);
    };

    // Second run: flash image, then another program image.
    var mem = try Memory.init(arena, test_device.regions);
    try restore(&mem, saved);
    var image = try loader.Image.parse(arena, "flash_blink.hex", @embedFile("flash_blink_hex"), null);
    try image.load(&mem);
    for (0..0x400) |k| {
        const expected: u16 = if (k < block_words) 0xA500 | @as(u16, @intCast(k)) else 0xFFFF;
        try testing.expectEqual(expected, try mem.read16(sector + @as(memory.Address, @intCast(k))));
    }
    try testing.expectEqual(image.blocks[0].words[0], try mem.read16(@intCast(image.blocks[0].start)));
}
