//! What the debugger knows about the programs loaded in the emulated device:
//! functions, call frame information, line tables, variables and named
//! addresses of each executable image (ELF, COFF), merged.
//!
//! The DAP server uses it to name code addresses (disassembly, branch targets,
//! stack frames), to turn names typed by the user into addresses (memory
//! references, data breakpoints), to map code to source lines and back
//! (source breakpoints, line steps) and to unwind the stack. Hex images carry
//! no symbols: a run of only hex images has an empty `Program`, and addresses
//! are then only typed as numbers.
//!
//! Source files are named by their path on the machine that built the image:
//! relative paths of the line tables are completed with the compilation
//! directory of their unit. Each file has one index (`sources`) across all
//! images.
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const elf_mod = @import("../elf.zig");
const info = @import("dwarf/info.zig");
const cfi_mod = @import("dwarf/cfi.zig");
const line_mod = @import("dwarf/line.zig");
const variables_mod = @import("dwarf/variables.zig");
const unwind = @import("unwind.zig");
const disasm = @import("../disasm.zig");

const Elf = elf_mod.Elf;
const Writer = std.Io.Writer;

/// Named address of an image's symbol table.
pub const Label = struct {
    name: []const u8,
    /// Word address.
    addr: u32,
    /// In words, 0 when unknown.
    words: u32,
    kind: elf_mod.SymbolType,
};

/// Address range named by the user: `0x9000`, `counter`, `buffer+4`.
pub const Reference = struct {
    addr: u32,
    /// Words of the named object (symbol size), null for a bare address.
    words: ?u32 = null,
};

/// Source position of a code address.
pub const SourceLine = struct {
    /// Index in `Program.sources`.
    source: u32,
    line: u32,
    /// 0 when unknown.
    column: u32,
};

/// Code of one source line around an address (`Program.lineAt`).
pub const LineBlock = struct {
    /// Word addresses `[low, high)`.
    low: u32,
    high: u32,
    source: u32,
    line: u32,
    /// The line starts at the address looked up.
    starts_line: bool,

    pub fn contains(self: LineBlock, addr: u32) bool {
        return addr >= self.low and addr < self.high;
    }
};

/// Where a source breakpoint lands (`Program.lineCode`).
pub const LineCode = struct {
    /// The line asked for, or the next one with code.
    line: u32,
    /// Word addresses where the line starts, ascending.
    addresses: []u32,
};

pub const Program = struct {
    images: []Image = &.{},
    /// Sorted by address.
    labels: []Label = &.{},
    /// Source file paths (as built), all images merged, without duplicates.
    sources: [][]const u8 = &.{},

    pub const Image = struct {
        elf: *const Elf,
        symbols: info.Symbols,
        cfi: cfi_mod.Cfi,
        /// Empty when the image has no `.debug_line`.
        lines: line_mod.LineTable,
        /// Null when the image has no (readable) `.debug_info`.
        variables: ?variables_mod.Program,
        /// Index in `Program.sources` of each file of `lines`.
        file_sources: []u32,
    };

    pub const InitError = info.ParseError || cfi_mod.ParseError;

    /// Debug information of `elfs`, which must outlive the `Program`.
    pub fn init(gpa: std.mem.Allocator, elfs: []const *const Elf) InitError!Program {
        var images: std.ArrayList(Image) = .empty;
        errdefer {
            for (images.items) |*image| deinitImage(image, gpa);
            images.deinit(gpa);
        }
        var labels: std.ArrayList(Label) = .empty;
        errdefer labels.deinit(gpa);
        var sources: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (sources.items) |path| gpa.free(path);
            sources.deinit(gpa);
        }
        for (elfs) |elf| {
            var symbols = try info.Symbols.fromElf(gpa, elf);
            errdefer symbols.deinit(gpa);
            var frames = try cfi_mod.Cfi.fromElf(gpa, elf);
            errdefer frames.deinit(gpa);
            var lines: line_mod.LineTable = if (elf.findSection(".debug_line")) |section|
                try line_mod.LineTable.parse(gpa, section.data)
            else
                .{ .files = &.{}, .rows = &.{} };
            errdefer lines.deinit(gpa);
            // Variables only serve expressions: an image without them still
            // has functions, lines and frames.
            var variables: ?variables_mod.Program = variables_mod.Program.fromElf(gpa, elf) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            errdefer if (variables) |*v| v.deinit(gpa);
            const file_sources = try gpa.alloc(u32, lines.files.len);
            errdefer gpa.free(file_sources);
            for (lines.files, file_sources) |file, *index| {
                const path = try sourcePath(gpa, file, symbols.units);
                index.* = for (sources.items, 0..) |known, k| {
                    if (std.mem.eql(u8, known, path)) {
                        gpa.free(path);
                        break @intCast(k);
                    }
                } else blk: {
                    errdefer gpa.free(path);
                    try sources.append(gpa, path);
                    break :blk @intCast(sources.items.len - 1);
                };
            }
            try images.append(gpa, .{
                .elf = elf,
                .symbols = symbols,
                .cfi = frames,
                .lines = lines,
                .variables = variables,
                .file_sources = file_sources,
            });
            for (elf.symbols) |symbol| {
                switch (symbol.kind) {
                    .func, .object, .notype => {},
                    else => continue,
                }
                if (symbol.name.len == 0 or symbol.isUndefined() or symbol.isAbsolute()) continue;
                // Assembler-local labels (`$C$L1`) are noise in listings.
                if (std.mem.startsWith(u8, symbol.name, "$")) continue;
                try labels.append(gpa, .{
                    .name = symbol.name,
                    .addr = symbol.value,
                    // TI ELF sizes: words for code, bytes for data.
                    .words = if (symbol.kind == .func) symbol.size else (symbol.size + 1) / 2,
                    .kind = symbol.kind,
                });
            }
        }
        std.mem.sort(Label, labels.items, {}, labelLessThan);
        const owned_sources = try sources.toOwnedSlice(gpa);
        errdefer gpa.free(owned_sources);
        const owned_labels = try labels.toOwnedSlice(gpa);
        errdefer gpa.free(owned_labels);
        return .{ .images = try images.toOwnedSlice(gpa), .labels = owned_labels, .sources = owned_sources };
    }

    pub fn deinit(self: *Program, gpa: std.mem.Allocator) void {
        for (self.images) |*image| deinitImage(image, gpa);
        gpa.free(self.images);
        gpa.free(self.labels);
        for (self.sources) |path| gpa.free(path);
        gpa.free(self.sources);
        self.* = undefined;
    }

    fn deinitImage(image: *Image, gpa: std.mem.Allocator) void {
        image.symbols.deinit(gpa);
        image.cfi.deinit(gpa);
        image.lines.deinit(gpa);
        if (image.variables) |*v| v.deinit(gpa);
        gpa.free(image.file_sources);
    }

    /// Image holding the function at `addr`.
    pub fn imageAt(self: Program, addr: u32) ?*const Image {
        for (self.images) |*image| {
            if (image.symbols.functionAt(addr) != null) return image;
        }
        return null;
    }

    pub fn functionAt(self: Program, addr: u32) ?*const info.Function {
        const image = self.imageAt(addr) orelse return null;
        return image.symbols.functionAt(addr);
    }

    /// Label named `name`, with or without the C name prefix of COFF images
    /// (`main` finds `_main`).
    pub fn find(self: Program, name: []const u8) ?Label {
        for (self.labels) |label| {
            if (std.mem.eql(u8, label.name, name)) return label;
        }
        for (self.images) |image| {
            const prefix = image.elf.c_name_prefix;
            if (prefix.len == 0) continue;
            for (self.labels) |label| {
                if (std.mem.startsWith(u8, label.name, prefix) and std.mem.eql(u8, label.name[prefix.len..], name)) return label;
            }
        }
        return null;
    }

    /// Address typed by the user: a number (`0x9000`, `36864`), a label, or
    /// either followed by `+n` / `-n`.
    pub fn resolve(self: Program, text: []const u8) ?Reference {
        const trimmed = std.mem.trim(u8, text, " ");
        const split = std.mem.lastIndexOfAny(u8, trimmed, "+-") orelse trimmed.len;
        // A leading sign is not an offset.
        const at = if (split == 0) trimmed.len else split;
        var base: Reference = baseOf(self, std.mem.trim(u8, trimmed[0..at], " ")) orelse return null;
        if (at == trimmed.len) return base;
        const offset = parseNumber(std.mem.trim(u8, trimmed[at + 1 ..], " ")) orelse return null;
        base.addr = if (trimmed[at] == '+') base.addr +% offset else base.addr -% offset;
        base.words = null;
        return base;
    }

    fn baseOf(self: Program, text: []const u8) ?Reference {
        if (parseNumber(text)) |addr| return .{ .addr = addr };
        const label = self.find(text) orelse return null;
        return .{ .addr = label.addr, .words = if (label.words != 0) label.words else null };
    }

    /// Writes the name of code address `addr`: its function (`main`,
    /// `main+0x12`), else a label at that exact address. False when it has
    /// none.
    pub fn writeName(self: Program, w: *Writer, addr: u32) Writer.Error!bool {
        if (self.functionAt(addr)) |function| {
            try w.writeAll(function.name);
            if (addr != function.low_pc) try w.print("+0x{x}", .{addr - function.low_pc});
            return true;
        }
        const label = self.labelAt(addr) orelse return false;
        try w.writeAll(label.name);
        return true;
    }

    /// Label at exactly `addr`; functions first.
    pub fn labelAt(self: Program, addr: u32) ?Label {
        var low: usize = 0;
        var high: usize = self.labels.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.labels[middle].addr < addr) low = middle + 1 else high = middle;
        }
        var found: ?Label = null;
        while (low < self.labels.len and self.labels[low].addr == addr) : (low += 1) {
            const label = self.labels[low];
            if (found == null or (label.kind == .func and found.?.kind != .func)) found = label;
        }
        return found;
    }

    /// True when an image carries line information.
    pub fn hasLines(self: Program) bool {
        for (self.images) |image| if (image.lines.rows.len != 0) return true;
        return false;
    }

    /// True when an image carries readable variable information.
    pub fn hasVariables(self: Program) bool {
        for (self.images) |image| if (image.variables != null) return true;
        return false;
    }

    // Source lines.

    /// Source position of the instruction at `addr`.
    pub fn locate(self: Program, addr: u32) ?SourceLine {
        for (self.images) |image| {
            const location = image.lines.locate(addr) orelse continue;
            return .{ .source = image.file_sources[location.file], .line = location.line, .column = location.column };
        }
        return null;
    }

    /// Code of the source line of the instruction at `addr`.
    pub fn lineAt(self: Program, addr: u32) ?LineBlock {
        for (self.images) |image| {
            const block = image.lines.blockAt(addr) orelse continue;
            return .{
                .low = block.low,
                .high = block.high,
                .source = image.file_sources[block.file],
                .line = block.line,
                .starts_line = block.starts_line,
            };
        }
        return null;
    }

    /// Source whose path matches `path` best: the same path, else the one
    /// sharing the most trailing path components with it (the file name at
    /// least). Builds done elsewhere then still match by their relative
    /// layout (`src/main.c`).
    pub fn findSource(self: Program, path: []const u8) ?u32 {
        var best: ?u32 = null;
        var best_shared: usize = 0;
        for (self.sources, 0..) |source, index| {
            if (std.mem.eql(u8, source, path)) return @intCast(index);
            const shared = sharedTrailingComponents(source, path);
            if (shared > best_shared) {
                best = @intCast(index);
                best_shared = shared;
            }
        }
        return best;
    }

    /// Lines of `source` that have code, ascending. Caller frees.
    pub fn codeLines(self: Program, gpa: std.mem.Allocator, source: u32) std.mem.Allocator.Error![]u32 {
        var lines: std.ArrayList(u32) = .empty;
        errdefer lines.deinit(gpa);
        for (self.images) |image| {
            for (image.file_sources, 0..) |file_source, file| {
                if (file_source != source) continue;
                try image.lines.codeLines(gpa, @intCast(file), &lines);
            }
        }
        std.mem.sort(u32, lines.items, {}, std.sort.asc(u32));
        var kept: usize = 0;
        for (lines.items) |line| {
            if (kept > 0 and lines.items[kept - 1] == line) continue;
            lines.items[kept] = line;
            kept += 1;
        }
        lines.shrinkRetainingCapacity(kept);
        return lines.toOwnedSlice(gpa);
    }

    /// Where a breakpoint on `line` of `source` lands: the line itself, or the
    /// next line with code when it has none (blank line, comment). Null when
    /// no line from `line` on has code. Caller frees `addresses`.
    pub fn lineCode(self: Program, gpa: std.mem.Allocator, source: u32, line: u32) std.mem.Allocator.Error!?LineCode {
        var target: ?u32 = null;
        for (self.images) |image| {
            for (image.file_sources, 0..) |file_source, file| {
                if (file_source != source) continue;
                const found = image.lines.nextLineWithCode(@intCast(file), line) orelse continue;
                if (target == null or found < target.?) target = found;
            }
        }
        const chosen = target orelse return null;
        var addresses: std.ArrayList(u32) = .empty;
        errdefer addresses.deinit(gpa);
        for (self.images) |image| {
            for (image.file_sources, 0..) |file_source, file| {
                if (file_source != source) continue;
                const starts = try image.lines.lineStarts(gpa, @intCast(file), chosen);
                defer gpa.free(starts);
                try addresses.appendSlice(gpa, starts);
            }
        }
        std.mem.sort(u32, addresses.items, {}, std.sort.asc(u32));
        return .{ .line = chosen, .addresses = try addresses.toOwnedSlice(gpa) };
    }

    /// Function named `name` (COFF `_` prefix optional).
    pub fn findFunction(self: Program, name: []const u8) ?*const info.Function {
        for (self.images) |*image| {
            if (image.symbols.findByName(name)) |function| return function;
        }
        const label = self.find(name) orelse return null;
        if (label.kind != .func) return null;
        return self.functionAt(label.addr);
    }

    /// Where a breakpoint on the function named `name` stops: see
    /// `functionBreakpoint`; the entry of a function the debug information
    /// leaves out (assembly) but the symbol table has.
    pub fn functionBreakpointByName(self: Program, name: []const u8) ?u32 {
        if (self.findFunction(name)) |function| return self.functionBreakpoint(function);
        const label = self.find(name) orelse return null;
        return if (label.kind == .func) label.addr else null;
    }

    /// Where a breakpoint on `function` stops: past its prologue when the line
    /// table tells where that ends, else its first instruction.
    pub fn functionBreakpoint(self: Program, function: *const info.Function) u32 {
        const image = self.imageAt(function.low_pc) orelse return function.low_pc;
        return function.breakpointAddress(image.lines);
    }

    /// Unwinder for a stack whose innermost frame is at `pc`, reading memory
    /// through `read_word`. Null when no image has the function at `pc`.
    pub fn unwinder(self: Program, pc: u32, memory_context: *anyopaque, read_word: *const fn (context: *anyopaque, address: u32) ?u16) ?unwind.Unwinder {
        const image = self.imageAt(pc) orelse return null;
        return .{ .symbols = &image.symbols, .cfi = &image.cfi, .memory_context = memory_context, .read_word = read_word };
    }

    /// Canonical frame address of the frame running at `pc` with stack pointer
    /// `sp`: constant while the function runs, higher for deeper frames (the
    /// stack grows upward). Without call frame information, the function is
    /// taken as just entered (return address below SP).
    pub fn frameAddress(self: Program, pc: u32, sp: u16) i64 {
        if (self.imageAt(pc)) |image| {
            if (image.cfi.rowAt(pc) catch null) |row| {
                if (row.cfa_register == cfi_mod.sp_register) return @as(i64, sp) + row.cfa_offset;
            }
        }
        return @as(i64, sp) - 2;
    }

    pub fn symbolizer(self: *const Program) disasm.Symbolizer {
        return .{ .ctx = self, .name = symbolizerName };
    }

    fn symbolizerName(ctx: *const anyopaque, w: *Writer, addr: u32) Writer.Error!bool {
        const self: *const Program = @ptrCast(@alignCast(ctx));
        return self.writeName(w, addr);
    }
};

/// Path of `file` on the machine that built it: relative paths start from the
/// compilation directory of the unit that named the file.
fn sourcePath(gpa: std.mem.Allocator, file: line_mod.SourceFile, units: []const info.Unit) std.mem.Allocator.Error![]u8 {
    if (line_mod.isAbsolute(file.name)) return gpa.dupe(u8, file.name);
    const comp_dir: []const u8 = if (file.isRelative()) for (units) |unit| {
        if (unit.line_offset == file.unit_offset) break unit.comp_dir orelse "";
    } else "" else "";
    var path: std.ArrayList(u8) = .empty;
    errdefer path.deinit(gpa);
    for ([_][]const u8{ comp_dir, file.dir }) |part| {
        if (part.len == 0) continue;
        try path.appendSlice(gpa, part);
        if (part[part.len - 1] != '/' and part[part.len - 1] != '\\') try path.append(gpa, '/');
    }
    try path.appendSlice(gpa, file.name);
    return path.toOwnedSlice(gpa);
}

/// Number of trailing path components `a` and `b` share (`/` or `\\`
/// separated).
pub fn sharedTrailingComponents(a: []const u8, b: []const u8) usize {
    var shared: usize = 0;
    var a_end = a.len;
    var b_end = b.len;
    while (a_end > 0 and b_end > 0) {
        const a_start = if (std.mem.lastIndexOfAny(u8, a[0..a_end], "/\\")) |at| at + 1 else 0;
        const b_start = if (std.mem.lastIndexOfAny(u8, b[0..b_end], "/\\")) |at| at + 1 else 0;
        const a_part = a[a_start..a_end];
        if (a_part.len == 0 or !std.mem.eql(u8, a_part, b[b_start..b_end])) break;
        shared += 1;
        if (a_start == 0 or b_start == 0) break;
        a_end = a_start - 1;
        b_end = b_start - 1;
    }
    return shared;
}

fn labelLessThan(_: void, lhs: Label, rhs: Label) bool {
    return lhs.addr < rhs.addr;
}

/// `0x`-prefixed hex or decimal.
pub fn parseNumber(text: []const u8) ?u32 {
    if (text.len == 0) return null;
    if (std.ascii.startsWithIgnoreCase(text, "0x")) return std.fmt.parseInt(u32, text[2..], 16) catch null;
    return std.fmt.parseInt(u32, text, 10) catch null;
}

// Tests.

const testing = std.testing;

test "names and references from the ELF symbol table" {
    var image = try Elf.parse(testing.allocator, @embedFile("led_blink_elf"));
    defer image.deinit(testing.allocator);
    var program = try Program.init(testing.allocator, &.{&image});
    defer program.deinit(testing.allocator);

    const main_label = program.find("main").?;
    try testing.expectEqual(elf_mod.SymbolType.func, main_label.kind);
    try testing.expectEqual(main_label.addr, program.resolve("main").?.addr);
    try testing.expectEqual(main_label.addr + 4, program.resolve("main + 0x4").?.addr);
    try testing.expectEqual(null, program.resolve("main+4").?.words);
    try testing.expectEqual(0x9000, program.resolve("0x9000").?.addr);
    try testing.expectEqual(36864, program.resolve("36864").?.addr);
    try testing.expectEqual(null, program.resolve("no_such_symbol"));

    var buffer: [64]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try testing.expect(try program.writeName(&w, main_label.addr + 2));
    try testing.expectEqualStrings("main+0x2", w.buffered());
    try testing.expect(!try program.writeName(&w, 0x3F_FFF0));
}

test "source lines: paths completed with the compilation directory, lines to code and back" {
    var image = try Elf.parse(testing.allocator, @embedFile("led_blink_elf"));
    defer image.deinit(testing.allocator);
    var program = try Program.init(testing.allocator, &.{&image});
    defer program.deinit(testing.allocator);

    // `main.c` is relative in the line table: the compilation directory
    // completes it.
    const main_c = program.findSource("main.c").?;
    try testing.expect(std.mem.endsWith(u8, program.sources[main_c], "/examples/led_blink/main.c"));
    try testing.expect(line_mod.isAbsolute(program.sources[main_c]));
    // Same file, built elsewhere.
    try testing.expectEqual(main_c, program.findSource("/elsewhere/led_blink/main.c"));
    try testing.expectEqual(null, program.findSource("absent.c"));

    // Line 22 is blank: line 23 is used instead.
    const code = (try program.lineCode(testing.allocator, main_c, 22)).?;
    defer testing.allocator.free(code.addresses);
    try testing.expectEqual(23, code.line);
    try testing.expectEqual(1, code.addresses.len);
    const location = program.locate(code.addresses[0]).?;
    try testing.expectEqual(main_c, location.source);
    try testing.expectEqual(23, location.line);
    const block = program.lineAt(code.addresses[0] + 1).?;
    try testing.expect(!block.starts_line);
    try testing.expectEqual(code.addresses[0], block.low);

    // `main` stops past its opening brace, on line 20.
    const main_function = program.findFunction("main").?;
    try testing.expectEqual(20, program.locate(program.functionBreakpoint(main_function)).?.line);
    // Assembly: in the symbol table only.
    try testing.expectEqual(program.find("SysCtl_delay").?.addr, program.functionBreakpointByName("SysCtl_delay").?);

    try testing.expectEqual(2, sharedTrailingComponents("/a/b/c.c", "/x/b/c.c"));
    try testing.expectEqual(0, sharedTrailingComponents("/a/b/c.c", "/a/b/d.c"));
}

test "an empty program resolves numbers only" {
    const program: Program = .{};
    try testing.expectEqual(0x8000, program.resolve("0x8000").?.addr);
    try testing.expectEqual(null, program.resolve("main"));
    try testing.expect(!program.hasLines());
    try testing.expect(!program.hasVariables());
}

test "an image with debug information reports lines and variables" {
    var image = try Elf.parse(testing.allocator, @embedFile("led_blink_elf"));
    defer image.deinit(testing.allocator);
    var program = try Program.init(testing.allocator, &.{&image});
    defer program.deinit(testing.allocator);
    try testing.expect(program.hasLines());
    try testing.expect(program.hasVariables());
}
