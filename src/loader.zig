//! Program load into emulated memory.
//!
//! Copies every loadable segment of an executable to its load address, flash
//! included, as a debugger or flash programmer would (CCS, `c2000db flash`).
//! Uninitialized (NOBITS) memory is left untouched.
//!
//! Execution then starts either at the ELF entry point, like after a debugger
//! load (RAM images such as `led_blink`), or at the flash entry point 0x80000,
//! where a device reset lands when the boot pins select "boot to flash". The boot
//! ROM itself is not run: the CPU starts from its reset state.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const elf_mod = @import("elf.zig");
const memory = @import("memory.zig");

const Elf = elf_mod.Elf;
const Memory = memory.Memory;
const Address = memory.Address;

pub const Error = error{ OddSegmentSize, AddressOutOfRange } || memory.Error;

/// Start of flash bank 0, branched to by the boot ROM in "boot to flash" mode.
pub const flash_entry: Address = 0x080000;

/// Where execution starts.
pub const Boot = enum {
    /// `flash` when the image programs the flash entry point, `elf` otherwise.
    auto,
    /// Device reset with "boot to flash": `flash_entry`.
    flash,
    /// Debugger load: the ELF entry point.
    elf,
};

/// Copies the loadable segments of `elf` into `mem` and returns the ELF entry
/// point (see `entryPoint` for the boot-to-flash alternative).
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

/// Address the CPU starts from for `boot`.
pub fn entryPoint(elf: *const Elf, boot: Boot) Error!Address {
    const elf_entry = std.math.cast(Address, elf.entry) orelse return error.AddressOutOfRange;
    return switch (boot) {
        .elf => elf_entry,
        .flash => flash_entry,
        .auto => if (programsFlashEntry(elf)) flash_entry else elf_entry,
    };
}

fn programsFlashEntry(elf: *const Elf) bool {
    for (elf.segments) |segment| {
        if (segment.kind != elf_mod.pt_load or segment.data.len == 0) continue;
        if (segment.paddr <= flash_entry and flash_entry < segment.paddr + segment.data.len / 2) return true;
    }
    return false;
}

test "led_blink.out loads and matches led_blink.map" {
    const testing = std.testing;
    const gpa = testing.allocator;

    var elf = try Elf.parse(gpa, @embedFile("led_blink_elf"));
    defer elf.deinit(gpa);
    var mem = try Memory.init(gpa, &memory.f28p65x_cpu1);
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
