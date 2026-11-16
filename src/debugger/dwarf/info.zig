//! Function symbols for the debugger: address → enclosing function, name →
//! address range, and the address where a function breakpoint should land.
//!
//! Functions come from `.debug_info` (top-level `DW_TAG_subprogram` entries with
//! a code range, DWARF 2 to 4). Only compile units and subprograms are decoded;
//! types, variables and nested entries (inlined copies) are skipped. When the
//! image carries no DWARF, functions are rebuilt from the ELF symbol table
//! instead; those have no declaration file or line, and compiler-generated labels
//! (`$C$...`) are dropped, but assembly labels of runtime routines still show up
//! as functions of their own.
//!
//! All addresses are word addresses, as in the line table. Names borrow from the
//! section contents (or the ELF image), which must outlive the `Symbols`.
//!
//! @date: 13.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const elf = @import("../../elf.zig");
const line = @import("line.zig");

const Reader = line.Reader;

pub const ParseError = line.ParseError || error{
    /// Unknown abbreviation code, or an unterminated abbreviation table.
    BadAbbrev,
    UnsupportedForm,
    /// Abbreviation or string offset outside its section.
    BadReference,
};

pub const Source = enum { dwarf, symbol_table };

pub const Function = struct {
    name: []const u8,
    /// Word address of the first instruction.
    low_pc: u32,
    /// First word address past the function.
    high_pc: u32,
    /// Declaration file as numbered by the line program of the function's
    /// compilation unit (1-based, 0 when unknown). Not an index into
    /// `LineTable.files`, which merges all units.
    decl_file: u32,
    decl_line: u32,
    /// Index of the compilation unit in `.debug_info`; 0 for the symbol table.
    unit: u32,
    source: Source,

    pub fn contains(self: Function, address: u32) bool {
        return address >= self.low_pc and address < self.high_pc;
    }

    /// Address where a breakpoint on this function stops: the first statement
    /// row of the line table after the opening row, i.e. past the prologue.
    /// Falls back to `low_pc` when the line table has no such row inside the
    /// function.
    pub fn breakpointAddress(self: Function, table: line.LineTable) u32 {
        var low: usize = 0;
        var high: usize = table.rows.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (table.rows[middle].address <= self.low_pc) low = middle + 1 else high = middle;
        }
        for (table.rows[low..]) |row| {
            if (row.address >= self.high_pc) break;
            if (row.end_sequence or !row.is_stmt) continue;
            return row.address;
        }
        return self.low_pc;
    }
};

/// Compilation unit of `.debug_info`, as far as source paths need it.
pub const Unit = struct {
    /// Offset of the unit's line program in `.debug_line` (`DW_AT_stmt_list`).
    line_offset: ?u32 = null,
    /// Directory relative source paths of the unit start from
    /// (`DW_AT_comp_dir`).
    comp_dir: ?[]const u8 = null,
};

pub const Symbols = struct {
    /// Sorted by `low_pc`.
    functions: []Function,
    /// Indexed by `Function.unit`; empty for the symbol table.
    units: []Unit = &.{},

    /// DWARF functions of `image`, or its symbol table when it has no (or an
    /// empty) `.debug_info`.
    pub fn fromElf(gpa: std.mem.Allocator, image: *const elf.Elf) ParseError!Symbols {
        const info = image.findSection(".debug_info");
        const abbrev = image.findSection(".debug_abbrev");
        if (info != null and abbrev != null) {
            const str = if (image.findSection(".debug_str")) |section| section.data else &.{};
            const symbols = try fromDwarf(gpa, info.?.data, abbrev.?.data, str);
            if (symbols.functions.len != 0) return symbols;
            var empty = symbols;
            empty.deinit(gpa);
        }
        return fromSymbolTable(gpa, image);
    }

    /// `info`, `abbrev` and `str` are the raw `.debug_info`, `.debug_abbrev` and
    /// `.debug_str` contents.
    pub fn fromDwarf(gpa: std.mem.Allocator, info: []const u8, abbrev: []const u8, str: []const u8) ParseError!Symbols {
        var functions: std.ArrayList(Function) = .empty;
        errdefer functions.deinit(gpa);
        var units: std.ArrayList(Unit) = .empty;
        errdefer units.deinit(gpa);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();

        var reader: Reader = .{ .bytes = info, .pos = 0 };
        var unit_index: u32 = 0;
        while (reader.pos < info.len) : (unit_index += 1) {
            _ = arena.reset(.retain_capacity);
            try units.append(gpa, try parseUnit(gpa, arena.allocator(), &reader, abbrev, str, unit_index, &functions));
        }
        std.mem.sort(Function, functions.items, {}, functionLessThan);
        const sorted = try functions.toOwnedSlice(gpa);
        errdefer gpa.free(sorted);
        return .{ .functions = sorted, .units = try units.toOwnedSlice(gpa) };
    }

    /// Functions rebuilt from the `func` symbols of the ELF symbol table. A symbol
    /// extends to its size, or to the next symbol when the size is 0; it never
    /// extends past the next symbol.
    pub fn fromSymbolTable(gpa: std.mem.Allocator, image: *const elf.Elf) ParseError!Symbols {
        var candidates: std.ArrayList(elf.Symbol) = .empty;
        defer candidates.deinit(gpa);
        for (image.symbols) |symbol| {
            if (symbol.kind != .func or symbol.isUndefined() or symbol.isAbsolute()) continue;
            if (symbol.name.len == 0 or symbol.name[0] == '$') continue;
            try candidates.append(gpa, symbol);
        }
        std.mem.sort(elf.Symbol, candidates.items, {}, symbolPrecedes);

        var functions: std.ArrayList(Function) = .empty;
        errdefer functions.deinit(gpa);
        var index: usize = 0;
        while (index < candidates.items.len) : (index += 1) {
            const symbol = candidates.items[index];
            // Several symbols at one address: the first one sorted wins.
            if (index > 0 and candidates.items[index - 1].value == symbol.value) continue;
            var next_start: ?u32 = null;
            for (candidates.items[index + 1 ..]) |following| {
                if (following.value != symbol.value) {
                    next_start = following.value;
                    break;
                }
            }
            const sized_end = symbol.value +| symbol.size;
            const high_pc = if (symbol.size != 0)
                (if (next_start) |start| @min(sized_end, start) else sized_end)
            else
                next_start orelse symbol.value + 1;
            const name = if (image.c_name_prefix.len != 0 and std.mem.startsWith(u8, symbol.name, image.c_name_prefix))
                symbol.name[image.c_name_prefix.len..]
            else
                symbol.name;
            try functions.append(gpa, .{
                .name = name,
                .low_pc = symbol.value,
                .high_pc = high_pc,
                .decl_file = 0,
                .decl_line = 0,
                .unit = 0,
                .source = .symbol_table,
            });
        }
        return .{ .functions = try functions.toOwnedSlice(gpa) };
    }

    pub fn deinit(self: *Symbols, gpa: std.mem.Allocator) void {
        gpa.free(self.functions);
        gpa.free(self.units);
        self.* = undefined;
    }

    /// Function whose range contains word address `address`.
    pub fn functionAt(self: Symbols, address: u32) ?*const Function {
        var low: usize = 0;
        var high: usize = self.functions.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.functions[middle].low_pc <= address) low = middle + 1 else high = middle;
        }
        if (low == 0) return null;
        const candidate = &self.functions[low - 1];
        return if (candidate.contains(address)) candidate else null;
    }

    pub fn findByName(self: Symbols, name: []const u8) ?*const Function {
        for (self.functions) |*function| {
            if (std.mem.eql(u8, function.name, name)) return function;
        }
        return null;
    }
};

fn functionLessThan(_: void, lhs: Function, rhs: Function) bool {
    return lhs.low_pc < rhs.low_pc;
}

/// Orders by address; at one address, sized symbols before unsized ones, then
/// global before local.
fn symbolPrecedes(_: void, lhs: elf.Symbol, rhs: elf.Symbol) bool {
    if (lhs.value != rhs.value) return lhs.value < rhs.value;
    if ((lhs.size != 0) != (rhs.size != 0)) return lhs.size != 0;
    return (lhs.binding != .local) and (rhs.binding == .local);
}

const tag_compile_unit = 0x11;
const tag_subprogram = 0x2e;

const at_name = 0x03;
const at_stmt_list = 0x10;
const at_comp_dir = 0x1b;
const at_low_pc = 0x11;
const at_high_pc = 0x12;
const at_decl_file = 0x3a;
const at_decl_line = 0x3b;

const form_addr = 0x01;

pub const Attribute = struct { name: u64, form: u64 };

pub const Abbrev = struct {
    tag: u64,
    has_children: bool,
    attributes: []const Attribute,
};

pub const AbbrevTable = std.AutoHashMapUnmanaged(u64, Abbrev);

const Value = union(enum) {
    number: u64,
    text: []const u8,
    other,
};

pub fn parseAbbrevs(arena: std.mem.Allocator, section: []const u8, offset: u64) ParseError!AbbrevTable {
    if (offset > section.len) return error.BadReference;
    var reader: Reader = .{ .bytes = section, .pos = @intCast(offset) };
    var table: AbbrevTable = .empty;
    while (true) {
        const code = try reader.uleb();
        if (code == 0) return table;
        const tag = try reader.uleb();
        const has_children = (try reader.byte()) != 0;
        var attributes: std.ArrayList(Attribute) = .empty;
        while (true) {
            const name = try reader.uleb();
            const form = try reader.uleb();
            if (name == 0 and form == 0) break;
            try attributes.append(arena, .{ .name = name, .form = form });
        }
        try table.put(arena, code, .{ .tag = tag, .has_children = has_children, .attributes = attributes.items });
    }
}

fn parseUnit(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    reader: *Reader,
    abbrev_section: []const u8,
    str: []const u8,
    unit_index: u32,
    functions: *std.ArrayList(Function),
) ParseError!Unit {
    var unit_info: Unit = .{};
    const unit_length = try reader.u32le();
    if (unit_length == 0xffff_ffff) return error.Unsupported64BitFormat;
    if (unit_length > reader.bytes.len - reader.pos) return error.Truncated;
    const unit_end = reader.pos + unit_length;
    var unit: Reader = .{ .bytes = reader.bytes[0..unit_end], .pos = reader.pos };
    defer reader.pos = unit_end;

    const version = try unit.u16le();
    if (version < 2 or version > 4) return error.UnsupportedVersion;
    const abbrev_offset = try unit.u32le();
    const address_size = try unit.byte();
    const table = try parseAbbrevs(arena, abbrev_section, abbrev_offset);

    // Depth 1 holds the direct children of the unit's DIE.
    var depth: u32 = 0;
    while (unit.pos < unit_end) {
        const code = try unit.uleb();
        if (code == 0) {
            if (depth <= 1) return unit_info;
            depth -= 1;
            continue;
        }
        const abbrev = table.get(code) orelse return error.BadAbbrev;

        var name: ?[]const u8 = null;
        var low_pc: ?u64 = null;
        var high_pc: ?u64 = null;
        var high_is_address = false;
        var decl_file: u64 = 0;
        var decl_line: u64 = 0;
        for (abbrev.attributes) |attribute| {
            const value = try readForm(&unit, attribute.form, address_size, str);
            switch (attribute.name) {
                at_name => if (value == .text) {
                    name = value.text;
                },
                at_low_pc => if (value == .number) {
                    low_pc = value.number;
                },
                at_high_pc => if (value == .number) {
                    high_pc = value.number;
                    high_is_address = attribute.form == form_addr;
                },
                at_decl_file => if (value == .number) {
                    decl_file = value.number;
                },
                at_decl_line => if (value == .number) {
                    decl_line = value.number;
                },
                at_stmt_list => if (depth == 0 and value == .number) {
                    unit_info.line_offset = std.math.cast(u32, value.number);
                },
                at_comp_dir => if (depth == 0 and value == .text) {
                    unit_info.comp_dir = value.text;
                },
                else => {},
            }
        }

        if (abbrev.tag == tag_subprogram and depth == 1) {
            if (name != null and low_pc != null and high_pc != null) {
                const high = if (high_is_address) high_pc.? else low_pc.? + high_pc.?;
                if (high > low_pc.? and high <= std.math.maxInt(u32)) {
                    try functions.append(gpa, .{
                        .name = name.?,
                        .low_pc = @intCast(low_pc.?),
                        .high_pc = @intCast(high),
                        .decl_file = @truncate(decl_file),
                        .decl_line = @truncate(decl_line),
                        .unit = unit_index,
                        .source = .dwarf,
                    });
                }
            }
        }
        if (abbrev.has_children) depth += 1;
        // A unit DIE without children ends the unit.
        if (depth == 0) return unit_info;
    }
    return unit_info;
}

fn readForm(reader: *Reader, form: u64, address_size: u8, str: []const u8) ParseError!Value {
    switch (form) {
        0x01 => return .{ .number = try readUnsigned(reader, address_size) }, // addr
        0x03 => { // block2
            _ = try reader.take(try reader.u16le());
            return .other;
        },
        0x04 => { // block4
            _ = try reader.take(try reader.u32le());
            return .other;
        },
        0x05 => return .{ .number = try readUnsigned(reader, 2) }, // data2
        0x06 => return .{ .number = try readUnsigned(reader, 4) }, // data4
        0x07 => return .{ .number = try readUnsigned(reader, 8) }, // data8
        0x08 => return .{ .text = try reader.cstring() }, // string
        0x09, 0x18 => { // block, exprloc
            _ = try reader.take(@intCast(try reader.uleb()));
            return .other;
        },
        0x0a => { // block1
            _ = try reader.take(try reader.byte());
            return .other;
        },
        0x0b => return .{ .number = try readUnsigned(reader, 1) }, // data1
        0x0c => return .{ .number = try readUnsigned(reader, 1) }, // flag
        0x0d => return .{ .number = @bitCast(try reader.sleb()) }, // sdata
        0x0e => { // strp
            const offset = try reader.u32le();
            if (offset >= str.len) return error.BadReference;
            return .{ .text = std.mem.sliceTo(str[offset..], 0) };
        },
        0x0f => return .{ .number = try reader.uleb() }, // udata
        0x10 => return .{ .number = try readUnsigned(reader, 4) }, // ref_addr
        0x11 => return .{ .number = try readUnsigned(reader, 1) }, // ref1
        0x12 => return .{ .number = try readUnsigned(reader, 2) }, // ref2
        0x13 => return .{ .number = try readUnsigned(reader, 4) }, // ref4
        0x14 => return .{ .number = try readUnsigned(reader, 8) }, // ref8
        0x15 => return .{ .number = try reader.uleb() }, // ref_udata
        0x16 => return readForm(reader, try reader.uleb(), address_size, str), // indirect
        0x17 => return .{ .number = try readUnsigned(reader, 4) }, // sec_offset
        0x19 => return .{ .number = 1 }, // flag_present
        0x20 => return .{ .number = try readUnsigned(reader, 8) }, // ref_sig8
        else => return error.UnsupportedForm,
    }
}

fn readUnsigned(reader: *Reader, size: usize) ParseError!u64 {
    if (size == 0 or size > 8) return error.UnsupportedForm;
    const bytes = try reader.take(size);
    var result: u64 = 0;
    for (bytes, 0..) |byte, index| result |= @as(u64, byte) << @as(u6, @intCast(index * 8));
    return result;
}

const testing = std.testing;

fn loadImage(gpa: std.mem.Allocator) !elf.Elf {
    return elf.Elf.parse(gpa, @embedFile("led_blink_elf"));
}

test "led_blink: DWARF functions carry the range of their ELF symbol" {
    const gpa = testing.allocator;
    var image = try loadImage(gpa);
    defer image.deinit(gpa);
    var symbols = try Symbols.fromElf(gpa, &image);
    defer symbols.deinit(gpa);

    try testing.expect(symbols.functions.len != 0);
    for (symbols.functions) |function| {
        try testing.expectEqual(Source.dwarf, function.source);
        const symbol = image.findSymbol(function.name) orelse return error.MissingSymbol;
        try testing.expectEqual(elf.SymbolType.func, symbol.kind);
        try testing.expectEqual(symbol.value, function.low_pc);
        if (symbol.size != 0) try testing.expectEqual(symbol.value + symbol.size, function.high_pc);
    }

    const main = symbols.findByName("main") orelse return error.MissingFunction;
    try testing.expectEqual(@as(u32, 0xc3f9), main.low_pc);
    try testing.expectEqual(@as(u32, 0xc41a), main.high_pc);
    try testing.expectEqual(@as(u32, 18), main.decl_line);
}

test "led_blink: address lookup finds the enclosing function" {
    const gpa = testing.allocator;
    var image = try loadImage(gpa);
    defer image.deinit(gpa);
    var symbols = try Symbols.fromElf(gpa, &image);
    defer symbols.deinit(gpa);

    const main = symbols.findByName("main").?;
    try testing.expectEqual(main, symbols.functionAt(main.low_pc).?);
    try testing.expectEqual(main, symbols.functionAt(main.high_pc - 1).?);
    try testing.expectEqualStrings("__error__", symbols.functionAt(main.high_pc).?.name);
    try testing.expectEqual(@as(?*const Function, null), symbols.functionAt(0xffff_0000));
}

test "led_blink: function breakpoint lands after the prologue" {
    const gpa = testing.allocator;
    var image = try loadImage(gpa);
    defer image.deinit(gpa);
    var symbols = try Symbols.fromElf(gpa, &image);
    defer symbols.deinit(gpa);
    var table = try line.LineTable.parse(gpa, (image.findSection(".debug_line") orelse return error.MissingSection).data);
    defer table.deinit(gpa);

    for (symbols.functions) |function| {
        const address = function.breakpointAddress(table);
        try testing.expect(function.contains(address));
        const location = table.locate(address) orelse return error.MissingLocation;
        try testing.expect(location.is_stmt);
        if (address != function.low_pc) {
            try testing.expect(address > function.low_pc);
        }
    }
    const main = symbols.findByName("main").?;
    const main_address = main.breakpointAddress(table);
    try testing.expect(main_address > main.low_pc);
}

test "led_blink: symbol table fallback resolves runtime functions" {
    const gpa = testing.allocator;
    var image = try loadImage(gpa);
    defer image.deinit(gpa);
    var symbols = try Symbols.fromSymbolTable(gpa, &image);
    defer symbols.deinit(gpa);

    const main = symbols.findByName("main") orelse return error.MissingFunction;
    try testing.expectEqual(Source.symbol_table, main.source);
    try testing.expectEqual(@as(u32, 0xc3f9), main.low_pc);
    try testing.expectEqual(@as(u32, 0xc41a), main.high_pc);

    const memcpy = symbols.findByName("memcpy").?;
    try testing.expectEqual(memcpy, symbols.functionAt(memcpy.low_pc + 3).?);
    try testing.expectEqual(@as(?*const Function, null), symbols.findByName("$C$L1"));
    for (symbols.functions[1..], 0..) |function, index| {
        try testing.expect(symbols.functions[index].high_pc <= function.low_pc);
    }
}

test "rejects unsupported and truncated units" {
    const gpa = testing.allocator;
    const version_five = [_]u8{ 7, 0, 0, 0, 5, 0, 0, 0, 0, 0, 4 };
    try testing.expectError(error.UnsupportedVersion, Symbols.fromDwarf(gpa, &version_five, &.{0}, &.{}));
    const truncated = [_]u8{ 0xff, 0, 0, 0, 4, 0 };
    try testing.expectError(error.Truncated, Symbols.fromDwarf(gpa, &truncated, &.{0}, &.{}));
}
