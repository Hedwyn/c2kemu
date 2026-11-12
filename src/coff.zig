//! Reader for TI COFF executables targeting the C28x (`.out` files linked with
//! `--abi=coffabi`).
//!
//! Projects linking COFF-only vendor libraries are built with the legacy COFF
//! ABI instead of EABI. This reader turns such an executable into the same
//! `Elf` view `elf.zig` produces (sections, loadable segments, symbols, entry
//! point), so the loader and every symbol user handle both formats alike.
//!
//! Format (TI "Common Object File Format" application report, COFF2): file
//! header, optional header (entry point), section headers, raw data, symbol
//! table, then the string table holding names longer than 8 characters.
//! Addresses are 16-bit word addresses. Sizes of allocated sections are in
//! words, those of debug (copy) sections in bytes.
//!
//! The COFF ABI prefixes C names with an underscore (`main` is `_main`). Names
//! are kept as linked, as in the linker map; `Elf.findSymbol` also matches the
//! C name.
//!
//! Parsed names and data are slices into the input buffer, which must outlive
//! the `Elf` value.
//!
//! @date: 12.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const elf_mod = @import("elf.zig");

const Elf = elf_mod.Elf;

/// File header version ID of COFF2.
pub const version_coff2: u16 = 0x00C2;
/// File header target ID of the C28x.
pub const target_c2000: u16 = 0x009D;
/// Optional header magic of an executable.
pub const aout_magic: u16 = 0x0108;

const file_header_size = 22;
const optional_header_size = 28;
const section_header_size = 48;
const symbol_size = 18;

// Section header flags.
const styp_dsect: u32 = 0x0001;
const styp_noload: u32 = 0x0002;
const styp_copy: u32 = 0x0010;
const styp_text: u32 = 0x0020;
const styp_data: u32 = 0x0040;
const styp_bss: u32 = 0x0080;

// Symbol storage classes.
const c_ext: u8 = 2;
const c_stat: u8 = 3;
const c_extref: u8 = 5;
const c_uext: u8 = 19;
const c_extlab: u8 = 21;
const c_file: u8 = 103;

// Symbol section numbers.
const n_undef: i16 = 0;
const n_abs: i16 = -1;
const n_debug: i16 = -2;

/// Derived type "function" in bits 4-5 of a symbol type.
const dt_fcn: u16 = 2;

pub const ParseError = error{
    NotCoff,
    NotC2000,
    NotExecutable,
    Truncated,
    BadStringOffset,
} || std.mem.Allocator.Error;

/// True when `bytes` starts with a C28x COFF2 file header.
pub fn isCoff(bytes: []const u8) bool {
    return bytes.len >= file_header_size and rd16(bytes, 0) == version_coff2 and rd16(bytes, 20) == target_c2000;
}

/// Parses a C28x COFF executable. Section indexes are those of the file
/// (1-based), index 0 being an empty section, as in ELF.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) ParseError!Elf {
    const fhdr = try sub(bytes, 0, file_header_size);
    if (rd16(fhdr, 0) != version_coff2) return error.NotCoff;
    if (rd16(fhdr, 20) != target_c2000) return error.NotC2000;
    const section_count = rd16(fhdr, 2);
    const symtab_offset = rd32(fhdr, 8);
    const symbol_count = rd32(fhdr, 12);
    const opthdr_size = rd16(fhdr, 16);

    if (opthdr_size < optional_header_size) return error.NotExecutable;
    const opthdr = try sub(bytes, file_header_size, opthdr_size);
    if (rd16(opthdr, 0) != aout_magic) return error.NotExecutable;
    const entry = rd32(opthdr, 16);

    // The string table follows the symbol table; its first word is its size.
    const strtab_offset = @as(u64, symtab_offset) + @as(u64, symbol_count) * symbol_size;
    const strtab: []const u8 = if (symbol_count == 0 or strtab_offset + 4 > bytes.len)
        &.{}
    else
        try sub(bytes, strtab_offset, rd32(bytes, @intCast(strtab_offset)));

    const sections = try gpa.alloc(elf_mod.Section, @as(usize, section_count) + 1);
    errdefer gpa.free(sections);
    sections[0] = .{ .name = "", .kind = 0, .flags = 0, .addr = 0, .offset = 0, .size_bytes = 0, .link = 0 };
    var segments: std.ArrayList(elf_mod.Segment) = .empty;
    errdefer segments.deinit(gpa);
    const headers_offset = file_header_size + @as(u64, opthdr_size);
    for (sections[1..], 0..) |*section, i| {
        const sh = try sub(bytes, headers_offset + i * section_header_size, section_header_size);
        // TI COFF: s_paddr holds the run address, s_vaddr the load address
        // (they differ for sections copied at boot, such as `.TI.ramfunc`).
        const run_addr = rd32(sh, 8);
        const load_addr = rd32(sh, 12);
        const size = rd32(sh, 16);
        const raw_offset = rd32(sh, 20);
        const flags = rd32(sh, 40);
        const allocated = flags & (styp_dsect | styp_noload | styp_copy) == 0;
        const bss = flags & styp_bss != 0;
        // Allocated sections are sized in words, the others in bytes.
        const size_bytes = if (allocated) size *% 2 else size;
        section.* = .{
            .name = try name(sh[0..8], strtab),
            .kind = if (bss or raw_offset == 0) elf_mod.sht_nobits else elf_mod.sht_progbits,
            .flags = (if (allocated) elf_mod.shf_alloc else 0) |
                (if (flags & styp_text != 0) elf_mod.shf_execinstr else 0) |
                (if (flags & (styp_data | styp_bss) != 0) elf_mod.shf_write else 0),
            .addr = run_addr,
            .offset = raw_offset,
            .size_bytes = size_bytes,
            .link = 0,
        };
        // COFF has no program headers: each loadable section is a segment.
        if (allocated and section.kind == elf_mod.sht_progbits and size != 0) {
            try segments.append(gpa, .{
                .kind = elf_mod.pt_load,
                .paddr = load_addr,
                .vaddr = run_addr,
                .file_size = size_bytes,
                .mem_size = size_bytes,
                .flags = 0,
                .data = try sub(bytes, raw_offset, size_bytes),
            });
        }
    }

    var symbols: std.ArrayList(elf_mod.Symbol) = .empty;
    errdefer symbols.deinit(gpa);
    var index: u64 = 0;
    while (index < symbol_count) : (index += 1) {
        const st = try sub(bytes, symtab_offset + index * symbol_size, symbol_size);
        const section_number: i16 = @bitCast(rd16(st, 12));
        const symbol_type = rd16(st, 14);
        const storage_class = st[16];
        const aux_count = st[17];
        const symbol_name = try name(st[0..8], strtab);
        index += aux_count;

        const kind: elf_mod.SymbolType = if (storage_class == c_file)
            .file
        else if (storage_class == c_stat and aux_count != 0 and section_number > 0 and section_number <= section_count and
            std.mem.eql(u8, symbol_name, sections[@intCast(section_number)].name))
            .section
        else if ((symbol_type >> 4) & 3 == dt_fcn)
            .func
        else
            .notype;
        try symbols.append(gpa, .{
            .name = symbol_name,
            .value = rd32(st, 8),
            .size = 0,
            .kind = kind,
            .binding = switch (storage_class) {
                c_ext, c_extref, c_uext, c_extlab => .global,
                else => .local,
            },
            .section_index = switch (section_number) {
                n_undef => elf_mod.shn_undef,
                n_abs, n_debug => elf_mod.shn_abs,
                else => @bitCast(section_number),
            },
        });
    }

    return .{
        .entry = entry,
        .sections = sections,
        .segments = try segments.toOwnedSlice(gpa),
        .symbols = try symbols.toOwnedSlice(gpa),
        .c_name_prefix = "_",
    };
}

/// Name field of a section header or symbol: up to 8 characters inline, or a
/// zero word followed by an offset in the string table.
fn name(field: *const [8]u8, strtab: []const u8) error{BadStringOffset}![]const u8 {
    if (rd32(field, 0) != 0) return std.mem.sliceTo(field, 0);
    const offset = rd32(field, 4);
    if (offset >= strtab.len) return error.BadStringOffset;
    return std.mem.sliceTo(strtab[offset..], 0);
}

fn sub(bytes: []const u8, offset: u64, len: u64) error{Truncated}![]const u8 {
    if (offset > bytes.len or len > bytes.len - offset) return error.Truncated;
    return bytes[@intCast(offset)..][0..@intCast(len)];
}

fn rd16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn rd32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

test "rejects non-COFF input" {
    const testing = std.testing;
    try testing.expectError(error.Truncated, parse(testing.allocator, "\xc2\x00"));
    var header: [file_header_size]u8 = @splat(0);
    try testing.expectError(error.NotCoff, parse(testing.allocator, &header));
    header[0] = 0xc2;
    try testing.expectError(error.NotC2000, parse(testing.allocator, &header));
    header[20] = 0x9d;
    try testing.expect(isCoff(&header));
    // No optional header: object file.
    try testing.expectError(error.NotExecutable, parse(testing.allocator, &header));
}

test "led_blink COFF build matches its linker map" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const bytes = @embedFile("led_blink_coff");

    var elf = try parse(gpa, bytes);
    defer elf.deinit(gpa);
    try testing.expectEqual(0, elf.entry);
    try testing.expectEqual(elf.entry, elf.findSymbol("code_start").?.value);

    // Output sections: name, origin, length (words), from the SECTION ALLOCATION MAP.
    const sections = [_]struct { []const u8, u32, u32 }{
        .{ "codestart", 0x000000, 0x002 },
        .{ ".cinit", 0x0000f6, 0x01a },
        .{ ".TI.ramfunc", 0x000110, 0x004 },
        .{ ".stack", 0x000400, 0x3f8 },
        .{ ".text", 0x008000, 0x627 },
        .{ ".econst", 0x00a800, 0x132 },
        .{ ".ebss", 0x00a932, 0x00a },
    };
    for (sections) |expected| {
        const section_name, const origin, const length = expected;
        const section = elf.findSection(section_name) orelse return error.TestMissingSection;
        try testing.expectEqual(origin, section.addr);
        try testing.expectEqual(length, section.sizeWords());
        try testing.expect(section.isAlloc());
    }
    try testing.expect(!elf.findSection(".reset").?.isAlloc());
    try testing.expect(!elf.findSection(".debug_info").?.isAlloc());
    try testing.expectEqual(elf_mod.sht_nobits, elf.findSection(".ebss").?.kind);

    // Every loadable section is a segment, BSS ones excluded.
    try testing.expectEqual(5, elf.segments.len);
    const text = elf.findSection(".text").?;
    const text_segment = for (elf.segments) |segment| {
        if (segment.paddr == text.addr) break segment;
    } else return error.TestMissingSegment;
    try testing.expectEqualSlices(u8, bytes[text.offset..][0..text.size_bytes], text_segment.data);

    // From GLOBAL SYMBOLS: names as linked, found by their C name too.
    const symbols = [_]struct { []const u8, []const u8, u32 }{
        .{ "_main", "main", 0x008351 },
        .{ "_c_int00", "c_int00", 0x0081f8 },
        .{ "_SysCtl_delay", "SysCtl_delay", 0x000110 },
        .{ "__STACK_END", "_STACK_END", 0x0007f8 },
        .{ "code_start", "code_start", 0x000000 },
    };
    for (symbols) |expected| {
        const linked_name, const c_name, const address = expected;
        const symbol = elf.findSymbol(linked_name) orelse return error.TestMissingSymbol;
        try testing.expectEqualStrings(linked_name, symbol.name);
        try testing.expectEqual(address, symbol.value);
        try testing.expectEqual(.global, symbol.binding);
        try testing.expectEqual(symbol, elf.findSymbol(c_name).?);
    }
    try testing.expect(elf.findSymbol("__STACK_SIZE").?.isAbsolute());
    try testing.expectEqual(0x3f8, elf.findSymbol("__STACK_SIZE").?.value);
    // Long name, from the string table.
    try testing.expect(elf.findSymbol("SysCtl_disableWatchdog") != null);
    try testing.expectEqual(.section, elf.findSymbol(".cinit").?.kind);
    try testing.expectEqual(null, elf.findSymbol("no_such_symbol"));
}
