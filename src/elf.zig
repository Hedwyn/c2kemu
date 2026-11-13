//! Reader for TI EABI ELF executables targeting the C28x (`.out` files from the
//! TI C2000 linker).
//!
//! The C28x is word-addressable: section, segment and symbol addresses are 16-bit
//! word addresses, while sizes and file offsets are in bytes. Loadable data is
//! stored as little-endian 16-bit words.
//!
//! Parsed names and data are slices into the input buffer, which must outlive the
//! `Elf` value.
//!
//! `Elf` is also the view `coff.zig` builds from COFF executables, so the
//! loader and symbol users handle both formats alike.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const em_ti_c2000: u16 = 141;

pub const sht_progbits: u32 = 1;
pub const sht_symtab: u32 = 2;
pub const sht_nobits: u32 = 8;

pub const shf_write: u32 = 0x1;
pub const shf_alloc: u32 = 0x2;
pub const shf_execinstr: u32 = 0x4;

pub const pt_load: u32 = 1;

pub const shn_undef: u16 = 0;
pub const shn_abs: u16 = 0xFFF1;

pub const SymbolType = enum(u4) { notype = 0, object = 1, func = 2, section = 3, file = 4, _ };
pub const SymbolBinding = enum(u4) { local = 0, global = 1, weak = 2, _ };

pub const Section = struct {
    name: []const u8,
    kind: u32,
    flags: u32,
    /// Word address.
    addr: u32,
    offset: u32,
    size_bytes: u32,
    link: u32,
    /// Section contents, a slice of the input buffer. Empty for NOBITS sections
    /// and for COFF sections, which the COFF reader does not fill.
    data: []const u8 = &.{},

    pub fn sizeWords(self: Section) u32 {
        return self.size_bytes / 2;
    }

    pub fn isAlloc(self: Section) bool {
        return self.flags & shf_alloc != 0;
    }
};

pub const Segment = struct {
    kind: u32,
    /// Load address (word address).
    paddr: u32,
    /// Run address (word address).
    vaddr: u32,
    file_size: u32,
    mem_size: u32,
    flags: u32,
    data: []const u8,
};

pub const Symbol = struct {
    name: []const u8,
    /// Word address, or raw value for absolute symbols.
    value: u32,
    size: u32,
    kind: SymbolType,
    binding: SymbolBinding,
    section_index: u16,

    pub fn isAbsolute(self: Symbol) bool {
        return self.section_index == shn_abs;
    }

    pub fn isUndefined(self: Symbol) bool {
        return self.section_index == shn_undef;
    }
};

pub const ParseError = error{
    NotElf,
    NotElf32,
    NotLittleEndian,
    NotC2000,
    Truncated,
    BadStringOffset,
} || std.mem.Allocator.Error;

pub const Elf = struct {
    /// Entry point (word address).
    entry: u32,
    sections: []Section,
    segments: []Segment,
    symbols: []Symbol,
    /// Prefix the ABI adds to C names in the symbol table: `_` for COFF,
    /// none for EABI.
    c_name_prefix: []const u8 = "",

    pub fn parse(gpa: std.mem.Allocator, bytes: []const u8) ParseError!Elf {
        const ehdr = try sub(bytes, 0, 52);
        if (!std.mem.eql(u8, ehdr[0..4], "\x7fELF")) return error.NotElf;
        if (ehdr[4] != 1) return error.NotElf32;
        if (ehdr[5] != 1) return error.NotLittleEndian;
        if (rd16(ehdr, 18) != em_ti_c2000) return error.NotC2000;

        const entry = rd32(ehdr, 24);
        const phoff = rd32(ehdr, 28);
        const shoff = rd32(ehdr, 32);
        const phentsize = rd16(ehdr, 42);
        const phnum = rd16(ehdr, 44);
        const shentsize = rd16(ehdr, 46);
        const shnum = rd16(ehdr, 48);
        const shstrndx = rd16(ehdr, 50);

        const sections = try gpa.alloc(Section, shnum);
        errdefer gpa.free(sections);
        const name_offsets = try gpa.alloc(u32, shnum);
        defer gpa.free(name_offsets);
        for (sections, name_offsets, 0..) |*section, *name_offset, i| {
            const sh = try sub(bytes, shoff + @as(u64, i) * shentsize, 40);
            name_offset.* = rd32(sh, 0);
            section.* = .{
                .name = "",
                .kind = rd32(sh, 4),
                .flags = rd32(sh, 8),
                .addr = rd32(sh, 12),
                .offset = rd32(sh, 16),
                .size_bytes = rd32(sh, 20),
                .link = rd32(sh, 24),
            };
        }
        if (shstrndx < shnum) {
            const shstrtab = try sectionData(bytes, sections[shstrndx]);
            for (sections, name_offsets) |*section, name_offset| {
                section.name = try string(shstrtab, name_offset);
            }
        }
        for (sections) |*section| section.data = try sectionData(bytes, section.*);

        const segments = try gpa.alloc(Segment, phnum);
        errdefer gpa.free(segments);
        for (segments, 0..) |*segment, i| {
            const ph = try sub(bytes, phoff + @as(u64, i) * phentsize, 32);
            const offset = rd32(ph, 4);
            const file_size = rd32(ph, 16);
            segment.* = .{
                .kind = rd32(ph, 0),
                .vaddr = rd32(ph, 8),
                .paddr = rd32(ph, 12),
                .file_size = file_size,
                .mem_size = rd32(ph, 20),
                .flags = rd32(ph, 24),
                .data = try sub(bytes, offset, file_size),
            };
        }

        var symbols: std.ArrayList(Symbol) = .empty;
        errdefer symbols.deinit(gpa);
        for (sections) |symtab| {
            if (symtab.kind != sht_symtab) continue;
            if (symtab.link >= sections.len) return error.Truncated;
            const strtab = try sectionData(bytes, sections[symtab.link]);
            const data = try sectionData(bytes, symtab);
            const count = data.len / 16;
            // Entry 0 is the reserved null symbol.
            for (1..count) |i| {
                const st = data[i * 16 ..][0..16];
                const info = st[12];
                try symbols.append(gpa, .{
                    .name = try string(strtab, rd32(st, 0)),
                    .value = rd32(st, 4),
                    .size = rd32(st, 8),
                    .kind = @enumFromInt(@as(u4, @truncate(info))),
                    .binding = @enumFromInt(@as(u4, @truncate(info >> 4))),
                    .section_index = rd16(st, 14),
                });
            }
        }

        return .{
            .entry = entry,
            .sections = sections,
            .segments = segments,
            .symbols = try symbols.toOwnedSlice(gpa),
        };
    }

    pub fn deinit(self: *Elf, gpa: std.mem.Allocator) void {
        gpa.free(self.sections);
        gpa.free(self.segments);
        gpa.free(self.symbols);
        self.* = undefined;
    }

    pub fn findSection(self: *const Elf, name: []const u8) ?*const Section {
        for (self.sections) |*section| {
            if (std.mem.eql(u8, section.name, name)) return section;
        }
        return null;
    }

    /// Symbol named `name` as linked, else the C symbol `name` (`main` is
    /// `_main` in a COFF executable). Global and weak symbols take precedence
    /// over local ones of the same name.
    pub fn findSymbol(self: *const Elf, name: []const u8) ?*const Symbol {
        return self.findLinkedSymbol("", name) orelse
            if (self.c_name_prefix.len != 0) self.findLinkedSymbol(self.c_name_prefix, name) else null;
    }

    /// Symbol named `prefix` ++ `name`.
    fn findLinkedSymbol(self: *const Elf, prefix: []const u8, name: []const u8) ?*const Symbol {
        var local: ?*const Symbol = null;
        for (self.symbols) |*symbol| {
            if (symbol.name.len != prefix.len + name.len or !std.mem.startsWith(u8, symbol.name, prefix) or
                !std.mem.endsWith(u8, symbol.name, name)) continue;
            if (symbol.binding != .local) return symbol;
            if (local == null) local = symbol;
        }
        return local;
    }
};

fn sub(bytes: []const u8, offset: u64, len: u64) error{Truncated}![]const u8 {
    if (offset > bytes.len or len > bytes.len - offset) return error.Truncated;
    return bytes[@intCast(offset)..][0..@intCast(len)];
}

fn sectionData(bytes: []const u8, section: Section) error{Truncated}![]const u8 {
    if (section.kind == sht_nobits) return &.{};
    return sub(bytes, section.offset, section.size_bytes);
}

fn string(strtab: []const u8, offset: u32) error{BadStringOffset}![]const u8 {
    if (offset >= strtab.len) {
        return if (offset == 0) "" else error.BadStringOffset;
    }
    return std.mem.sliceTo(strtab[offset..], 0);
}

fn rd16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn rd32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

test "rejects non-ELF input" {
    try std.testing.expectError(error.Truncated, Elf.parse(std.testing.allocator, "\x7fELF"));
    const zeros: [64]u8 = @splat(0);
    try std.testing.expectError(error.NotElf, Elf.parse(std.testing.allocator, &zeros));
}
