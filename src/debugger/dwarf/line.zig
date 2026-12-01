//! DWARF `.debug_line` reader: maps code addresses to source locations and back.
//!
//! TI's linker (v22.6.1, the one behind the example `.out` files) writes DWARF 4
//! line programs. Versions 2 to 4 are accepted; DWARF 5 changes the header layout
//! and is rejected.
//!
//! The C28x is word-addressed and TI records `min_inst_length = 1`, so line rows
//! hold word addresses, the same unit as `Elf` symbol values. A function's symbol
//! value is the address of its opening row (checked by the tests against
//! `led_blink.out`).
//!
//! Each compilation unit of the section is decoded into rows; all units are merged
//! into one address-sorted table. Source files with an absolute path are shared
//! between units by directory and name; relative ones are relative to the
//! compilation directory of their unit (`.debug_info`), so each unit keeps its
//! own (`SourceFile.unit_offset`).
//!
//! @date: 13.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const ParseError = error{
    Truncated,
    /// 64-bit DWARF format (unit length escape `0xffffffff`).
    Unsupported64BitFormat,
    UnsupportedVersion,
    /// Several operations per instruction (VLIW); the C28x never produces them.
    UnsupportedMaxOps,
    BadHeader,
    BadFileIndex,
} || std.mem.Allocator.Error;

pub const SourceFile = struct {
    /// Include directory as written in the line program. Empty for the
    /// compilation directory (directory index 0).
    dir: []const u8,
    /// File name as written in the line program; may be absolute.
    name: []const u8,
    /// Offset in `.debug_line` of the unit that defined the file: its
    /// compilation directory (`DW_AT_stmt_list` of the unit in `.debug_info`)
    /// completes relative paths.
    unit_offset: u32,

    pub fn isRelative(self: SourceFile) bool {
        return !isAbsolute(self.name) and !isAbsolute(self.dir);
    }
};

/// Unix (`/src`) or Windows (`C:\src`, `\\host`) absolute path.
pub fn isAbsolute(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '/' or path[0] == '\\') return true;
    return path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/');
}

pub const Row = struct {
    /// Word address.
    address: u32,
    /// Index into `LineTable.files`.
    file: u32,
    line: u32,
    /// 0 when the compiler gave no column.
    column: u32,
    is_stmt: bool,
    /// Marks the first address past a sequence; carries no location itself.
    end_sequence: bool,
};

pub const Location = struct {
    file: u32,
    line: u32,
    column: u32,
    is_stmt: bool,
};

pub const LineTable = struct {
    files: []SourceFile,
    /// Sorted by address. At equal addresses, end-of-sequence rows come first, so
    /// a sequence starting where another one ends takes precedence.
    rows: []Row,

    /// `section` is the raw `.debug_line` contents. The returned table borrows
    /// file names and directories from it, so `section` must outlive the table.
    pub fn parse(gpa: std.mem.Allocator, section: []const u8) ParseError!LineTable {
        var files: std.ArrayList(SourceFile) = .empty;
        errdefer files.deinit(gpa);
        var rows: std.ArrayList(Row) = .empty;
        errdefer rows.deinit(gpa);

        var reader: Reader = .{ .bytes = section, .pos = 0 };
        while (reader.pos < section.len) {
            try parseUnit(gpa, &reader, &files, &rows);
        }
        std.mem.sort(Row, rows.items, {}, rowLessThan);
        return .{
            .files = try files.toOwnedSlice(gpa),
            .rows = try rows.toOwnedSlice(gpa),
        };
    }

    pub fn deinit(self: *LineTable, gpa: std.mem.Allocator) void {
        gpa.free(self.files);
        gpa.free(self.rows);
        self.* = undefined;
    }

    /// Source location of the instruction at word address `address`, or null when
    /// no sequence covers it.
    pub fn locate(self: LineTable, address: u32) ?Location {
        // Count of rows at or before `address`; the last of them covers it.
        var low: usize = 0;
        var high: usize = self.rows.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.rows[middle].address <= address) low = middle + 1 else high = middle;
        }
        if (low == 0) return null;
        const row = self.rows[low - 1];
        if (row.end_sequence) return null;
        return .{ .file = row.file, .line = row.line, .column = row.column, .is_stmt = row.is_stmt };
    }

    /// Word addresses of every statement row for `line` of file `file`, in
    /// ascending order. Caller frees the slice.
    pub fn addressesOf(self: LineTable, gpa: std.mem.Allocator, file: u32, line: u32) std.mem.Allocator.Error![]u32 {
        var addresses: std.ArrayList(u32) = .empty;
        errdefer addresses.deinit(gpa);
        for (self.rows) |row| {
            if (row.end_sequence or !row.is_stmt or row.file != file or row.line != line) continue;
            try addresses.append(gpa, row.address);
        }
        return addresses.toOwnedSlice(gpa);
    }

    /// Index of the first file whose name matches `path`: either the file name
    /// itself, or `dir/name` for a file with a directory. Matching is done on
    /// whole path components, either way: `main.c` matches `/src/main.c`, and
    /// `/src/main.c` matches `main.c`.
    pub fn fileIndex(self: LineTable, path: []const u8) ?u32 {
        for (self.files, 0..) |file, index| {
            if (endsWithComponent(path, file.name) or endsWithComponent(file.name, path)) return @intCast(index);
            if (file.dir.len != 0 and path.len == file.dir.len + 1 + file.name.len and
                std.mem.startsWith(u8, path, file.dir) and path[file.dir.len] == '/' and
                std.mem.endsWith(u8, path, file.name)) return @intCast(index);
        }
        return null;
    }

    /// Word addresses where `line` of file `file` starts: statement rows not
    /// preceded by a row of the same line (a line split in several rows by
    /// column changes starts once). Ascending; caller frees the slice.
    pub fn lineStarts(self: LineTable, gpa: std.mem.Allocator, file: u32, line: u32) std.mem.Allocator.Error![]u32 {
        var addresses: std.ArrayList(u32) = .empty;
        errdefer addresses.deinit(gpa);
        for (self.rows, 0..) |row, index| {
            if (row.end_sequence or !row.is_stmt or row.file != file or row.line != line) continue;
            if (index > 0) {
                const previous = self.rows[index - 1];
                if (!previous.end_sequence and previous.file == file and previous.line == line) continue;
            }
            try addresses.append(gpa, row.address);
        }
        return addresses.toOwnedSlice(gpa);
    }

    /// Lines of file `file` that have code, ascending, appended to `out` (one pass).
    pub fn codeLines(self: LineTable, gpa: std.mem.Allocator, file: u32, out: *std.ArrayList(u32)) std.mem.Allocator.Error!void {
        const first = out.items.len;
        for (self.rows) |row| {
            if (row.end_sequence or !row.is_stmt or row.file != file) continue;
            try out.append(gpa, row.line);
        }
        std.mem.sort(u32, out.items[first..], {}, std.sort.asc(u32));
        // Unique.
        var kept = first;
        for (out.items[first..]) |line| {
            if (kept > first and out.items[kept - 1] == line) continue;
            out.items[kept] = line;
            kept += 1;
        }
        out.shrinkRetainingCapacity(kept);
    }

    /// Smallest line at or after `line` of file `file` that has code, null
    /// when none does.
    pub fn nextLineWithCode(self: LineTable, file: u32, line: u32) ?u32 {
        var best: ?u32 = null;
        for (self.rows) |row| {
            if (row.end_sequence or !row.is_stmt or row.file != file or row.line < line) continue;
            if (best == null or row.line < best.?) best = row.line;
        }
        return best;
    }

    /// Code of the source line at `address`: the consecutive rows of the same
    /// file and line around it, as `[low, high)`. Null when no sequence covers
    /// it.
    pub fn blockAt(self: LineTable, address: u32) ?Block {
        var low: usize = 0;
        var high: usize = self.rows.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.rows[middle].address <= address) low = middle + 1 else high = middle;
        }
        if (low == 0) return null;
        const at = low - 1;
        const row = self.rows[at];
        if (row.end_sequence) return null;
        var first = at;
        while (first > 0) {
            const previous = self.rows[first - 1];
            if (previous.end_sequence or previous.file != row.file or previous.line != row.line) break;
            first -= 1;
        }
        var last = at + 1;
        while (last < self.rows.len and !self.rows[last].end_sequence and
            self.rows[last].file == row.file and self.rows[last].line == row.line) last += 1;
        const end = if (last < self.rows.len) self.rows[last].address else address + 1;
        return .{
            .low = self.rows[first].address,
            .high = @max(end, address + 1),
            .file = row.file,
            .line = row.line,
            .starts_line = row.is_stmt and self.rows[first].address == address,
        };
    }
};

/// Code of one source line (`LineTable.blockAt`).
pub const Block = struct {
    low: u32,
    high: u32,
    file: u32,
    line: u32,
    /// The line starts at the address looked up (a statement row of the line,
    /// first of the block, is there).
    starts_line: bool,

    pub fn contains(self: Block, address: u32) bool {
        return address >= self.low and address < self.high;
    }
};

fn endsWithComponent(path: []const u8, name: []const u8) bool {
    if (!std.mem.endsWith(u8, path, name)) return false;
    return path.len == name.len or path[path.len - name.len - 1] == '/';
}

fn rowLessThan(_: void, lhs: Row, rhs: Row) bool {
    if (lhs.address != rhs.address) return lhs.address < rhs.address;
    return lhs.end_sequence and !rhs.end_sequence;
}

pub const Reader = struct {
    bytes: []const u8,
    pos: usize,

    pub fn take(self: *Reader, len: usize) ParseError![]const u8 {
        if (len > self.bytes.len - self.pos) return error.Truncated;
        defer self.pos += len;
        return self.bytes[self.pos..][0..len];
    }

    pub fn byte(self: *Reader) ParseError!u8 {
        return (try self.take(1))[0];
    }

    pub fn u16le(self: *Reader) ParseError!u16 {
        return std.mem.readInt(u16, (try self.take(2))[0..2], .little);
    }

    pub fn u32le(self: *Reader) ParseError!u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }

    pub fn uleb(self: *Reader) ParseError!u64 {
        var result: u64 = 0;
        var shift: u32 = 0;
        while (true) {
            const current = try self.byte();
            if (shift < 64) result |= @as(u64, current & 0x7f) << @as(u6, @intCast(shift));
            shift += 7;
            if (current & 0x80 == 0) return result;
        }
    }

    pub fn sleb(self: *Reader) ParseError!i64 {
        var result: u64 = 0;
        var shift: u32 = 0;
        while (true) {
            const current = try self.byte();
            if (shift < 64) result |= @as(u64, current & 0x7f) << @as(u6, @intCast(shift));
            shift += 7;
            if (current & 0x80 == 0) {
                if (shift < 64 and current & 0x40 != 0) result |= ~@as(u64, 0) << @as(u6, @intCast(shift));
                return @bitCast(result);
            }
        }
    }

    pub fn cstring(self: *Reader) ParseError![]const u8 {
        const rest = self.bytes[self.pos..];
        const len = std.mem.indexOfScalar(u8, rest, 0) orelse return error.Truncated;
        self.pos += len + 1;
        return rest[0..len];
    }
};

/// Registers in the line state machine (DWARF 4 section 6.2.2).
const State = struct {
    address: u32 = 0,
    /// 1-based index into the unit's file list.
    file: u64 = 1,
    line: i64 = 1,
    column: u64 = 0,
    is_stmt: bool,
};

/// Header fields the program needs, read once per unit.
const Program = struct {
    min_inst_length: u8,
    default_is_stmt: bool,
    line_base: i8,
    line_range: u8,
    opcode_base: u8,
    /// Operand count of standard opcodes `1..opcode_base-1`, indexed by `opcode - 1`.
    standard_lengths: []const u8,
};

fn parseUnit(
    gpa: std.mem.Allocator,
    reader: *Reader,
    files: *std.ArrayList(SourceFile),
    rows: *std.ArrayList(Row),
) ParseError!void {
    const unit_offset: u32 = @intCast(reader.pos);
    const unit_length = try reader.u32le();
    if (unit_length == 0xffff_ffff) return error.Unsupported64BitFormat;
    if (unit_length > reader.bytes.len - reader.pos) return error.Truncated;
    const unit_end = reader.pos + unit_length;
    var unit: Reader = .{ .bytes = reader.bytes[0..unit_end], .pos = reader.pos };
    defer reader.pos = unit_end;

    const version = try unit.u16le();
    if (version < 2 or version > 4) return error.UnsupportedVersion;
    const header_length = try unit.u32le();
    if (header_length > unit_end - unit.pos) return error.BadHeader;
    const program_start = unit.pos + header_length;

    const min_inst_length = try unit.byte();
    if (version >= 4) {
        const max_ops_per_inst = try unit.byte();
        if (max_ops_per_inst != 1) return error.UnsupportedMaxOps;
    }
    const default_is_stmt = (try unit.byte()) != 0;
    const line_base: i8 = @bitCast(try unit.byte());
    const line_range = try unit.byte();
    const opcode_base = try unit.byte();
    if (line_range == 0 or opcode_base == 0) return error.BadHeader;
    const program: Program = .{
        .min_inst_length = min_inst_length,
        .default_is_stmt = default_is_stmt,
        .line_base = line_base,
        .line_range = line_range,
        .opcode_base = opcode_base,
        .standard_lengths = try unit.take(opcode_base - 1),
    };

    var directories: std.ArrayList([]const u8) = .empty;
    defer directories.deinit(gpa);
    while (true) {
        const directory = try unit.cstring();
        if (directory.len == 0) break;
        try directories.append(gpa, directory);
    }

    // File number `n` of the program (1-based) is `unit_files[n - 1]`, an index
    // into the merged `files` list.
    var unit_files: std.ArrayList(u32) = .empty;
    defer unit_files.deinit(gpa);
    while (true) {
        const name = try unit.cstring();
        if (name.len == 0) break;
        const directory_index = try unit.uleb();
        _ = try unit.uleb(); // modification time
        _ = try unit.uleb(); // length
        try defineFile(gpa, files, &unit_files, directories.items, name, directory_index, unit_offset);
    }

    unit.pos = program_start;
    try runProgram(gpa, &unit, program, files, &unit_files, directories.items, unit_offset, rows);
}

fn defineFile(
    gpa: std.mem.Allocator,
    files: *std.ArrayList(SourceFile),
    unit_files: *std.ArrayList(u32),
    directories: []const []const u8,
    name: []const u8,
    directory_index: u64,
    unit_offset: u32,
) ParseError!void {
    const directory: []const u8 = if (directory_index == 0)
        ""
    else if (directory_index - 1 < directories.len)
        directories[@intCast(directory_index - 1)]
    else
        return error.BadHeader;

    const file: SourceFile = .{ .dir = directory, .name = name, .unit_offset = unit_offset };
    for (files.items, 0..) |known, index| {
        if (!std.mem.eql(u8, known.dir, directory) or !std.mem.eql(u8, known.name, name)) continue;
        if (file.isRelative() and known.unit_offset != unit_offset) continue;
        try unit_files.append(gpa, @intCast(index));
        return;
    }
    try files.append(gpa, file);
    try unit_files.append(gpa, @intCast(files.items.len - 1));
}

fn runProgram(
    gpa: std.mem.Allocator,
    program_reader: *Reader,
    program: Program,
    files: *std.ArrayList(SourceFile),
    unit_files: *std.ArrayList(u32),
    directories: []const []const u8,
    unit_offset: u32,
    rows: *std.ArrayList(Row),
) ParseError!void {
    const min_inst: u32 = program.min_inst_length;
    const line_range: u32 = program.line_range;
    var state: State = .{ .is_stmt = program.default_is_stmt };

    while (program_reader.pos < program_reader.bytes.len) {
        const opcode = try program_reader.byte();
        if (opcode >= program.opcode_base) {
            // Special opcode: advances address and line, then emits a row.
            const adjusted: u32 = opcode - program.opcode_base;
            state.address +%= (adjusted / line_range) *% min_inst;
            state.line += @as(i64, program.line_base) + @as(i64, adjusted % line_range);
            try emitRow(gpa, rows, unit_files.items, state, false);
            continue;
        }
        switch (opcode) {
            0 => {
                const length = std.math.cast(usize, try program_reader.uleb()) orelse return error.Truncated;
                const body = try program_reader.take(length);
                if (body.len == 0) continue;
                const operands = body[1..];
                switch (body[0]) {
                    1 => { // DW_LNE_end_sequence
                        try emitRow(gpa, rows, unit_files.items, state, true);
                        state = .{ .is_stmt = program.default_is_stmt };
                    },
                    2 => { // DW_LNE_set_address: little-endian target address
                        if (operands.len > 8) return error.BadHeader;
                        var address: u64 = 0;
                        for (operands, 0..) |operand_byte, index| {
                            address |= @as(u64, operand_byte) << @as(u6, @intCast(index * 8));
                        }
                        state.address = @truncate(address);
                    },
                    3 => { // DW_LNE_define_file
                        var operand_reader: Reader = .{ .bytes = operands, .pos = 0 };
                        const name = try operand_reader.cstring();
                        const directory_index = try operand_reader.uleb();
                        try defineFile(gpa, files, unit_files, directories, name, directory_index, unit_offset);
                    },
                    else => {}, // DW_LNE_set_discriminator and vendor extensions carry no location data
                }
            },
            1 => try emitRow(gpa, rows, unit_files.items, state, false), // DW_LNS_copy
            2 => state.address +%= @as(u32, @truncate(try program_reader.uleb())) *% min_inst, // DW_LNS_advance_pc
            3 => state.line += try program_reader.sleb(), // DW_LNS_advance_line
            4 => state.file = try program_reader.uleb(), // DW_LNS_set_file
            5 => state.column = try program_reader.uleb(), // DW_LNS_set_column
            6 => state.is_stmt = !state.is_stmt, // DW_LNS_negate_stmt
            7, 10, 11 => {}, // basic block, prologue end, epilogue begin
            8 => { // DW_LNS_const_add_pc: address advance of special opcode 255
                const adjusted: u32 = 255 - program.opcode_base;
                state.address +%= (adjusted / line_range) *% min_inst;
            },
            9 => state.address +%= try program_reader.u16le(), // DW_LNS_fixed_advance_pc: not scaled
            12 => _ = try program_reader.uleb(), // DW_LNS_set_isa
            else => {
                // Unknown standard opcode: skip the operands the header declares.
                var operand: usize = 0;
                while (operand < program.standard_lengths[opcode - 1]) : (operand += 1) {
                    _ = try program_reader.uleb();
                }
            },
        }
    }
}

fn emitRow(
    gpa: std.mem.Allocator,
    rows: *std.ArrayList(Row),
    unit_files: []const u32,
    state: State,
    end_sequence: bool,
) ParseError!void {
    // An end-of-sequence row carries no location, so a unit without a file table may emit one.
    const file: u32 = if (state.file >= 1 and state.file <= unit_files.len)
        unit_files[@intCast(state.file - 1)]
    else if (end_sequence)
        0
    else
        return error.BadFileIndex;
    const line = std.math.cast(u32, state.line) orelse return error.BadHeader;
    const column = std.math.cast(u32, state.column) orelse return error.BadHeader;
    try rows.append(gpa, .{
        .address = state.address,
        .file = file,
        .line = line,
        .column = column,
        .is_stmt = state.is_stmt,
        .end_sequence = end_sequence,
    });
}

const testing = std.testing;
const elf = @import("../../elf.zig");

test "led_blink line table: function addresses map to their opening lines" {
    const gpa = testing.allocator;
    var image = try elf.Elf.parse(gpa, @embedFile("led_blink_elf"));
    defer image.deinit(gpa);
    const debug_line = image.findSection(".debug_line") orelse return error.MissingSection;
    var table = try LineTable.parse(gpa, debug_line.data);
    defer table.deinit(gpa);

    // `main` opens at line 19 of main.c (`{` of `void main(void)`).
    const main_address = image.findSymbol("main").?.value;
    const main_file = table.fileIndex("main.c") orelse return error.MissingFile;
    const main_location = table.locate(main_address).?;
    try testing.expectEqual(main_file, main_location.file);
    try testing.expectEqual(@as(u32, 19), main_location.line);
    try testing.expect(main_location.is_stmt);

    // `GPIO_togglePin` is a static inline function from gpio.h, first body line 530.
    const toggle_address = image.findSymbol("GPIO_togglePin").?.value;
    const gpio_file = table.fileIndex("gpio.h") orelse return error.MissingFile;
    const toggle_location = table.locate(toggle_address).?;
    try testing.expectEqual(gpio_file, toggle_location.file);
    try testing.expectEqual(@as(u32, 530), toggle_location.line);
}

test "led_blink line table: lines map back to their addresses" {
    const gpa = testing.allocator;
    var image = try elf.Elf.parse(gpa, @embedFile("led_blink_elf"));
    defer image.deinit(gpa);
    const debug_line = image.findSection(".debug_line") orelse return error.MissingSection;
    var table = try LineTable.parse(gpa, debug_line.data);
    defer table.deinit(gpa);

    const main_address = image.findSymbol("main").?.value;
    const main_file = table.fileIndex("main.c") orelse return error.MissingFile;
    const addresses = try table.addressesOf(gpa, main_file, 19);
    defer gpa.free(addresses);
    try testing.expect(std.mem.indexOfScalar(u32, addresses, main_address) != null);

    // Every address reported for a line locates back to that line.
    for (addresses) |address| {
        const location = table.locate(address).?;
        try testing.expectEqual(main_file, location.file);
        try testing.expectEqual(@as(u32, 19), location.line);
    }
}

test "led_blink line table: file list keeps names and directories" {
    const gpa = testing.allocator;
    var image = try elf.Elf.parse(gpa, @embedFile("led_blink_elf"));
    defer image.deinit(gpa);
    const debug_line = image.findSection(".debug_line") orelse return error.MissingSection;
    var table = try LineTable.parse(gpa, debug_line.data);
    defer table.deinit(gpa);

    const main_file = table.fileIndex("main.c") orelse return error.MissingFile;
    try testing.expectEqualStrings("main.c", table.files[main_file].name);
    try testing.expect(table.fileIndex("gpio.h") != null);
    try testing.expectEqual(@as(?u32, null), table.fileIndex("absent.c"));
    // Addresses past the last sequence are not covered by any row.
    try testing.expectEqual(@as(?Location, null), table.locate(0xFFFF));
}

test "led_blink line table: line blocks, line starts and the next line with code" {
    const gpa = testing.allocator;
    var image = try elf.Elf.parse(gpa, @embedFile("led_blink_elf"));
    defer image.deinit(gpa);
    const debug_line = image.findSection(".debug_line") orelse return error.MissingSection;
    var table = try LineTable.parse(gpa, debug_line.data);
    defer table.deinit(gpa);
    const main_file = table.fileIndex("main.c") orelse return error.MissingFile;

    // `SysCtl_setClock(SYSCLK_CFG);` (line 21) runs up to the first word of line 23.
    const starts = try table.lineStarts(gpa, main_file, 21);
    defer gpa.free(starts);
    try testing.expectEqual(1, starts.len);
    const call_line = table.blockAt(starts[0]).?;
    try testing.expect(call_line.starts_line);
    try testing.expectEqual(21, call_line.line);
    const next_starts = try table.lineStarts(gpa, main_file, 23);
    defer gpa.free(next_starts);
    try testing.expectEqual(next_starts[0], call_line.high);
    const inside = table.blockAt(starts[0] + 1).?;
    try testing.expect(!inside.starts_line);
    try testing.expectEqual(call_line.low, inside.low);

    // Line 22 is empty: breakpoints there move to line 23.
    try testing.expectEqual(23, table.nextLineWithCode(main_file, 22));
    try testing.expectEqual(null, table.nextLineWithCode(main_file, 1000));
    // The file of a file table entry with a full path is found by its name.
    try testing.expect(table.fileIndex("/somewhere/else/main.c") != null);
    try testing.expect(isAbsolute("/src/a.c") and isAbsolute("C:\\src\\a.c") and !isAbsolute("a.c"));
}

test "rejects unsupported DWARF versions" {
    const bytes = [_]u8{ 6, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectError(error.UnsupportedVersion, LineTable.parse(testing.allocator, &bytes));
}

test "rejects truncated units" {
    const bytes = [_]u8{ 0x40, 0, 0, 0, 4, 0 };
    try testing.expectError(error.Truncated, LineTable.parse(testing.allocator, &bytes));
}
