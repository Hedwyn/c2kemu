//! Program load into emulated memory.
//!
//! Copies every loadable segment of an executable to its load address, flash
//! included, as a debugger or flash programmer would (CCS, `c2000db flash`).
//! Uninitialized (NOBITS) memory is left untouched.
//!
//! Execution then starts either at the image's own entry point, like after a
//! debugger load (RAM images such as `led_blink`) or a jump from a bootloader
//! (application linked for a flash slot), or at the device's flash entry point
//! (0x80000 on F28P65x), where a device reset lands when the boot pins select
//! "boot to flash". The boot ROM and bootloader are not run: the CPU starts from
//! its reset state, whatever they would have set up (see `Boot.app`).
//!
//! Several program images can be loaded in one run (`Image`: ELF or COFF
//! executables, Intel hex files), e.g. a bootloader and an application; images
//! writing the same addresses are reported by `findOverlaps`, the last one
//! loaded wins.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const elf_mod = @import("elf.zig");
const coff = @import("coff.zig");
const memory = @import("memory.zig");
const ihex = @import("ihex.zig");

const Elf = elf_mod.Elf;
const Memory = memory.Memory;
const Address = memory.Address;

pub const Error = error{ OddSegmentSize, AddressOutOfRange } || memory.Error;

/// Where execution starts.
pub const Boot = union(enum) {
    /// `flash` when the image programs the flash entry point, `app` otherwise.
    auto,
    /// Device reset with "boot to flash": the device's flash entry point.
    flash,
    /// The image's entry point (ELF/COFF entry, Intel hex start address), as
    /// after a debugger load or a bootloader jump. An image linked for a flash
    /// slot behind a bootloader runs without it this way, but the CPU and
    /// peripherals are in their reset state, not in the state the boot ROM and
    /// bootloader leave: the watchdog in particular is enabled and counting
    /// since the start, where a bootloader may have disabled or serviced it.
    /// Device resets restart at the same address.
    app,
    /// Given address, as `app` (images without entry point).
    address: Address,

    /// `auto`, `flash`, `app` (`elf` is accepted as an alias), or an address
    /// (decimal, or hexadecimal with `0x`).
    pub fn parse(text: []const u8) ?Boot {
        if (std.mem.eql(u8, text, "elf")) return .app;
        if (std.meta.stringToEnum(std.meta.Tag(Boot), text)) |tag| return switch (tag) {
            .auto => .auto,
            .flash => .flash,
            .app => .app,
            .address => null,
        };
        const addr = std.fmt.parseInt(Address, text, 0) catch return null;
        return if (addr < memory.address_space_words) .{ .address = addr } else null;
    }
};

/// Copies the loadable segments of `elf` (ELF or COFF) into `mem` and returns
/// its entry point (see `entryPoint` for the boot-to-flash alternative).
pub fn load(mem: *Memory, elf: *const Elf) Error!Address {
    for (elf.segments) |segment| {
        if (segment.kind != elf_mod.pt_load or segment.data.len == 0) continue;
        if (segment.data.len % 2 != 0) return error.OddSegmentSize;
        const word_count = segment.data.len / 2;
        if (@as(u64, segment.paddr) + word_count > memory.address_space_words) {
            return error.AddressOutOfRange;
        }
        for (0..word_count) |i| {
            const word = std.mem.readInt(u16, segment.data[i * 2 ..][0..2], .little);
            try mem.program16(@intCast(segment.paddr + i), word);
        }
    }
    return std.math.cast(Address, elf.entry) orelse error.AddressOutOfRange;
}

/// Address the CPU starts from for `boot`, `flash_entry` being the device's
/// flash entry point.
pub fn entryPoint(elf: *const Elf, boot: Boot, flash_entry: Address) Error!Address {
    const elf_entry = std.math.cast(Address, elf.entry) orelse return error.AddressOutOfRange;
    return switch (boot) {
        .app => elf_entry,
        .address => |addr| addr,
        .flash => flash_entry,
        .auto => if (programsAddress(elf, flash_entry)) flash_entry else elf_entry,
    };
}

/// Program image: what it writes to memory, and where it starts.
pub const Image = struct {
    /// File name, for reports.
    name: []const u8,
    /// Loadable words: executable segments at their load address, or hex data.
    blocks: []const ihex.Block,
    /// Executable entry point, or hex start address record.
    entry: ?u32,
    /// Sections and symbols, executables (ELF, COFF) only.
    elf: ?Elf,

    pub const ParseError = error{OddSegmentSize} || elf_mod.ParseError || coff.ParseError || ihex.ParseError;

    /// ELF or COFF executable when `bytes` starts with their file header,
    /// Intel hex otherwise. `bytes` must outlive the image (sections and
    /// symbols point into it).
    pub fn parse(gpa: std.mem.Allocator, name: []const u8, bytes: []const u8, diag: ?*ihex.Diagnostic) ParseError!Image {
        const executable: ?Elf = if (std.mem.startsWith(u8, bytes, "\x7fELF"))
            try Elf.parse(gpa, bytes)
        else if (coff.isCoff(bytes))
            try coff.parse(gpa, bytes)
        else
            null;
        if (executable) |parsed| {
            var elf = parsed;
            errdefer elf.deinit(gpa);
            return .{ .name = name, .blocks = try elfBlocks(gpa, &elf), .entry = elf.entry, .elf = elf };
        }
        const hex = try ihex.parse(gpa, bytes, diag);
        return .{ .name = name, .blocks = hex.blocks, .entry = hex.entry, .elf = null };
    }

    pub fn deinit(self: *Image, gpa: std.mem.Allocator) void {
        for (self.blocks) |block| gpa.free(block.words);
        gpa.free(self.blocks);
        if (self.elf) |*elf| elf.deinit(gpa);
    }

    /// Copies the image into `mem`, as `load` does.
    pub fn load(self: *const Image, mem: *Memory) Error!void {
        for (self.blocks) |block| {
            if (block.end() > memory.address_space_words) return error.AddressOutOfRange;
            for (block.words, 0..) |word, i| try mem.program16(@intCast(block.start + i), word);
        }
    }

    /// Address the CPU starts from for `boot`, `flash_entry` being the device's
    /// flash entry point; `.app` is the image's own entry point, which an Intel
    /// hex file may not have.
    pub fn entryPoint(self: *const Image, boot: Boot, flash_entry: Address) (Error || error{NoEntryPoint})!Address {
        const own_entry = self.entry orelse 0;
        if (self.entry != null and own_entry >= memory.address_space_words) return error.AddressOutOfRange;
        return switch (boot) {
            .flash => flash_entry,
            .address => |addr| addr,
            .app => if (self.entry != null) @intCast(own_entry) else error.NoEntryPoint,
            .auto => if (self.covers(flash_entry))
                flash_entry
            else if (self.entry != null)
                @intCast(own_entry)
            else
                error.NoEntryPoint,
        };
    }

    fn covers(self: *const Image, addr: Address) bool {
        for (self.blocks) |block| {
            if (block.start <= addr and addr < block.end()) return true;
        }
        return false;
    }

    fn elfBlocks(gpa: std.mem.Allocator, elf: *const Elf) (error{OddSegmentSize} || std.mem.Allocator.Error)![]const ihex.Block {
        var blocks: std.ArrayList(ihex.Block) = .empty;
        errdefer {
            for (blocks.items) |block| gpa.free(block.words);
            blocks.deinit(gpa);
        }
        for (elf.segments) |segment| {
            if (segment.kind != elf_mod.pt_load or segment.data.len == 0) continue;
            if (segment.data.len % 2 != 0) return error.OddSegmentSize;
            const words = try gpa.alloc(u16, segment.data.len / 2);
            for (words, 0..) |*word, i| word.* = std.mem.readInt(u16, segment.data[i * 2 ..][0..2], .little);
            blocks.append(gpa, .{ .start = segment.paddr, .words = words }) catch |err| {
                gpa.free(words);
                return err;
            };
        }
        return blocks.toOwnedSlice(gpa);
    }
};

/// Range written by two images, `first` < `second` (indexes in the image list).
pub const Overlap = struct {
    first: usize,
    second: usize,
    start: u32,
    /// Exclusive.
    end: u64,
};

/// Address ranges written by more than one of `images`, by address. Adjacent
/// ranges of the same two images are merged.
pub fn findOverlaps(gpa: std.mem.Allocator, images: []const Image) std.mem.Allocator.Error![]Overlap {
    const Ref = struct {
        block: ihex.Block,
        image: usize,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.block.start < b.block.start;
        }
    };
    var refs: std.ArrayList(Ref) = .empty;
    defer refs.deinit(gpa);
    for (images, 0..) |image, index| {
        for (image.blocks) |block| try refs.append(gpa, .{ .block = block, .image = index });
    }
    std.mem.sort(Ref, refs.items, {}, Ref.lessThan);
    var overlaps: std.ArrayList(Overlap) = .empty;
    errdefer overlaps.deinit(gpa);
    // Block reaching furthest so far.
    var reach_end: u64 = 0;
    var reach_image: usize = 0;
    for (refs.items) |ref| {
        const start = ref.block.start;
        if (start < reach_end and ref.image != reach_image) {
            const found: Overlap = .{
                .first = @min(ref.image, reach_image),
                .second = @max(ref.image, reach_image),
                .start = start,
                .end = @min(ref.block.end(), reach_end),
            };
            const last = if (overlaps.items.len != 0) &overlaps.items[overlaps.items.len - 1] else null;
            if (last != null and last.?.first == found.first and last.?.second == found.second and last.?.end >= found.start) {
                last.?.end = @max(last.?.end, found.end);
            } else try overlaps.append(gpa, found);
        }
        if (ref.block.end() > reach_end) {
            reach_end = ref.block.end();
            reach_image = ref.image;
        }
    }
    return overlaps.toOwnedSlice(gpa);
}

fn programsAddress(elf: *const Elf, addr: Address) bool {
    for (elf.segments) |segment| {
        if (segment.kind != elf_mod.pt_load or segment.data.len == 0) continue;
        if (segment.paddr <= addr and addr < segment.paddr + segment.data.len / 2) return true;
    }
    return false;
}

const test_device = &@import("device/root.zig").f28p65x;
const test_flash_entry = test_device.flash_entry;

test "led_blink.out loads and matches led_blink.map" {
    const testing = std.testing;
    const gpa = testing.allocator;

    var elf = try Elf.parse(gpa, @embedFile("led_blink_elf"));
    defer elf.deinit(gpa);
    var mem = try Memory.init(gpa, test_device.regions);
    defer mem.deinit(gpa);

    const entry = try load(&mem, &elf);
    try testing.expectEqual(0, entry);
    try testing.expectEqual(entry, elf.findSymbol("code_start").?.value);

    // Output sections: name, origin, length (words), from the SECTION ALLOCATION MAP.
    const sections = [_]struct { []const u8, u32, u32 }{
        .{ "codestart", 0x000000, 0x002 },
        .{ ".TI.ramfunc", 0x0001b1, 0x004 },
        .{ ".cinit", 0x0001b6, 0x010 },
        .{ ".stack", 0x000400, 0x3f8 },
        .{ ".data", 0x00a800, 0x00a },
        .{ ".const", 0x00a80a, 0x132 },
        .{ ".text", 0x00c000, 0x768 },
    };
    for (sections) |expected| {
        const name, const origin, const length = expected;
        const section = elf.findSection(name) orelse return error.TestMissingSection;
        try testing.expectEqual(origin, section.addr);
        try testing.expectEqual(length, section.sizeWords());
        // Every allocated section lands in mapped memory.
        try testing.expect(mem.regionAt(@intCast(origin)) != null);
        try testing.expect(mem.regionAt(@intCast(origin + length - 1)) != null);
    }

    // From GLOBAL SYMBOLS.
    const symbols = [_]struct { []const u8, u32 }{
        .{ "SysCtl_delay", 0x0001b1 },
        .{ "__TI_CINIT_Base", 0x0001c2 },
        .{ "__stack", 0x000400 },
        .{ "__TI_STACK_END", 0x0007f8 },
        .{ "__TI_STACK_SIZE", 0x0003f8 },
        .{ "_lock", 0x00a806 },
        .{ "SysCtl_setClock", 0x00c000 },
        .{ "main", 0x00c3f9 },
        .{ "_c_int00", 0x00c66d },
        .{ "_system_post_cinit", 0x00c767 },
    };
    for (symbols) |expected| {
        const name, const address = expected;
        const symbol = elf.findSymbol(name) orelse return error.TestMissingSymbol;
        try testing.expectEqual(address, symbol.value);
    }
    try testing.expect(elf.findSymbol("__TI_STACK_SIZE").?.isAbsolute());
    try testing.expect(elf.findSymbol("__c_args__").?.isUndefined());

    // Loaded contents match the file, word by word.
    const text = elf.findSection(".text").?;
    const text_bytes = @embedFile("led_blink_elf")[text.offset..][0..text.size_bytes];
    for (0..text.sizeWords()) |i| {
        const expected = std.mem.readInt(u16, text_bytes[i * 2 ..][0..2], .little);
        try testing.expectEqual(expected, try mem.read16(@intCast(text.addr + i)));
    }
    // NOBITS sections stay zeroed.
    try testing.expectEqual(0, try mem.read16(0xa800));
}

test "Intel hex image loads as its ELF executable" {
    const testing = std.testing;
    const gpa = testing.allocator;

    var elf_image = try Image.parse(gpa, "flash_blink.out", @embedFile("flash_blink_elf"), null);
    defer elf_image.deinit(gpa);
    var hex_image = try Image.parse(gpa, "flash_blink.hex", @embedFile("flash_blink_hex"), null);
    defer hex_image.deinit(gpa);
    try testing.expect(elf_image.elf != null and hex_image.elf == null);
    try testing.expectEqual(test_flash_entry, try hex_image.entryPoint(.auto, test_flash_entry));
    try testing.expectEqual(try elf_image.entryPoint(.auto, test_flash_entry), try hex_image.entryPoint(.auto, test_flash_entry));

    var from_elf = try Memory.init(gpa, test_device.regions);
    defer from_elf.deinit(gpa);
    var from_hex = try Memory.init(gpa, test_device.regions);
    defer from_hex.deinit(gpa);
    try elf_image.load(&from_elf);
    try hex_image.load(&from_hex);
    try testing.expectEqualSlices(u16, from_elf.words, from_hex.words);

    const images = [_]Image{ elf_image, hex_image };
    const overlaps = try findOverlaps(gpa, &images);
    defer gpa.free(overlaps);
    try testing.expect(overlaps.len != 0);
    for (overlaps) |overlap| try testing.expect(overlap.first == 0 and overlap.second == 1);
}

test "ELF and Intel hex images loaded together" {
    const testing = std.testing;
    const gpa = testing.allocator;

    // RAM image, then a flash image.
    var images = [_]Image{
        try Image.parse(gpa, "led_blink.out", @embedFile("led_blink_elf"), null),
        try Image.parse(gpa, "flash_blink.hex", @embedFile("flash_blink_hex"), null),
    };
    defer for (&images) |*image| image.deinit(gpa);
    const overlaps = try findOverlaps(gpa, &images);
    defer gpa.free(overlaps);
    try testing.expectEqual(0, overlaps.len);

    var mem = try Memory.init(gpa, test_device.regions);
    defer mem.deinit(gpa);
    for (&images) |*image| try image.load(&mem);
    // `code_start` of both: LB to their `_c_int00`.
    try testing.expectEqual(0x0040, try mem.read16(0x000000));
    try testing.expectEqual(0x0048, try mem.read16(test_flash_entry));
    try testing.expectEqual(0x0000, try images[0].entryPoint(.auto, test_flash_entry));
    try testing.expectEqual(test_flash_entry, try images[1].entryPoint(.auto, test_flash_entry));
}

test "overlapping images" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const a: [0x10]u16 = @splat(0);
    const b: [0x10]u16 = @splat(1);
    const images = [_]Image{
        .{ .name = "a", .blocks = &.{ .{ .start = 0x100, .words = &a }, .{ .start = 0x110, .words = &a } }, .entry = null, .elf = null },
        .{ .name = "b", .blocks = &.{.{ .start = 0x108, .words = &b }}, .entry = null, .elf = null },
        .{ .name = "c", .blocks = &.{.{ .start = 0x200, .words = &b }}, .entry = null, .elf = null },
    };
    const overlaps = try findOverlaps(gpa, &images);
    defer gpa.free(overlaps);
    try testing.expectEqual(1, overlaps.len);
    try testing.expectEqual(Overlap{ .first = 0, .second = 1, .start = 0x108, .end = 0x118 }, overlaps[0]);
    try testing.expectError(error.NoEntryPoint, images[0].entryPoint(.auto, test_flash_entry));
    try testing.expectEqual(test_flash_entry, try images[0].entryPoint(.flash, test_flash_entry));
}

test "COFF executable loads as an image with symbols" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const bytes = @embedFile("led_blink_coff");

    var image = try Image.parse(gpa, "led_blink.out", bytes, null);
    defer image.deinit(gpa);
    const elf = &image.elf.?;
    try testing.expectEqual(0, image.entry);
    // RAM image: starts at its entry point.
    try testing.expectEqual(0, try image.entryPoint(.auto, test_flash_entry));
    try testing.expectEqual(elf.findSymbol("_main"), elf.findSymbol("main"));

    var mem = try Memory.init(gpa, @import("device/root.zig").f280049.regions);
    defer mem.deinit(gpa);
    try image.load(&mem);
    const text = elf.findSection(".text").?;
    for (0..text.sizeWords()) |i| {
        const expected = std.mem.readInt(u16, bytes[text.offset + i * 2 ..][0..2], .little);
        try testing.expectEqual(expected, try mem.read16(@intCast(text.addr + i)));
    }
}

test "image linked for an application slot starts at its own entry" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const slot = 0x88000;

    var elf_image = try Image.parse(gpa, "flash_blink.out", @embedFile("flash_blink_slot_elf"), null);
    defer elf_image.deinit(gpa);
    try testing.expectEqual(slot, elf_image.elf.?.findSymbol("code_start").?.value);
    try testing.expectEqual(slot, try elf_image.entryPoint(.auto, test_flash_entry));
    try testing.expectEqual(slot, try elf_image.entryPoint(.app, test_flash_entry));
    try testing.expectEqual(test_flash_entry, try elf_image.entryPoint(.flash, test_flash_entry));

    // hex2000 writes no start address record: the address is given.
    var hex_image = try Image.parse(gpa, "flash_blink.hex", @embedFile("flash_blink_slot_hex"), null);
    defer hex_image.deinit(gpa);
    try testing.expectError(error.NoEntryPoint, hex_image.entryPoint(.app, test_flash_entry));
    try testing.expectEqual(slot, try hex_image.entryPoint(Boot.parse("0x88000").?, test_flash_entry));
}

test "Boot.parse" {
    const testing = std.testing;
    try testing.expectEqual(Boot.auto, Boot.parse("auto").?);
    try testing.expectEqual(Boot.flash, Boot.parse("flash").?);
    try testing.expectEqual(Boot.app, Boot.parse("app").?);
    try testing.expectEqual(Boot.app, Boot.parse("elf").?);
    try testing.expectEqual(Boot{ .address = 0x88000 }, Boot.parse("0x88000").?);
    try testing.expectEqual(Boot{ .address = 1024 }, Boot.parse("1024").?);
    try testing.expectEqual(null, Boot.parse("address"));
    try testing.expectEqual(null, Boot.parse("0x400000"));
    try testing.expectEqual(null, Boot.parse("slot"));
}
