//! What the debugger knows about the programs loaded in the emulated device:
//! functions, call frame information and named addresses of each executable
//! image (ELF, COFF), merged.
//!
//! The DAP server uses it to name code addresses (disassembly, branch targets,
//! stack frames), to turn names typed by the user into addresses (memory
//! references, data breakpoints) and to unwind the stack. Hex images carry no
//! symbols: a run of only hex images has an empty `Program`, and addresses are
//! then only typed as numbers.
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const elf_mod = @import("../elf.zig");
const info = @import("dwarf/info.zig");
const cfi_mod = @import("dwarf/cfi.zig");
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

pub const Program = struct {
    images: []Image = &.{},
    /// Sorted by address.
    labels: []Label = &.{},

    pub const Image = struct {
        elf: *const Elf,
        symbols: info.Symbols,
        cfi: cfi_mod.Cfi,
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
        for (elfs) |elf| {
            var symbols = try info.Symbols.fromElf(gpa, elf);
            errdefer symbols.deinit(gpa);
            var frames = try cfi_mod.Cfi.fromElf(gpa, elf);
            errdefer frames.deinit(gpa);
            try images.append(gpa, .{ .elf = elf, .symbols = symbols, .cfi = frames });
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
        return .{ .images = try images.toOwnedSlice(gpa), .labels = try labels.toOwnedSlice(gpa) };
    }

    pub fn deinit(self: *Program, gpa: std.mem.Allocator) void {
        for (self.images) |*image| deinitImage(image, gpa);
        gpa.free(self.images);
        gpa.free(self.labels);
        self.* = undefined;
    }

    fn deinitImage(image: *Image, gpa: std.mem.Allocator) void {
        image.symbols.deinit(gpa);
        image.cfi.deinit(gpa);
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

    pub fn symbolizer(self: *const Program) disasm.Symbolizer {
        return .{ .ctx = self, .name = symbolizerName };
    }

    fn symbolizerName(ctx: *const anyopaque, w: *Writer, addr: u32) Writer.Error!bool {
        const self: *const Program = @ptrCast(@alignCast(ctx));
        return self.writeName(w, addr);
    }
};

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

test "an empty program resolves numbers only" {
    const program: Program = .{};
    try testing.expectEqual(0x8000, program.resolve("0x8000").?.addr);
    try testing.expectEqual(null, program.resolve("main"));
}
