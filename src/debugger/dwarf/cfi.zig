//! DWARF call frame information (`.debug_frame`): for a code address, where the
//! canonical frame address (CFA) is and where the caller's registers were saved.
//! The unwinder uses it to walk the call stack without frame pointers.
//!
//! The TI C28x compiler emits DWARF 4 CIE/FDE records in 32-bit format. CFA rules
//! are `SP + offset` (register 20) and the return address column is 26 (RPC). The
//! unit is the 16-bit word: `code_alignment_factor` and `data_alignment_factor`
//! are 1. Expression-based rules (`DW_CFA_*_expression`) are not emitted by the
//! compiler and are rejected. `.eh_frame` is not supported: C2000 images do not
//! carry it.
//!
//! @date: 13.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const elf = @import("../../elf.zig");
const line = @import("line.zig");

const Reader = line.Reader;

pub const ParseError = line.ParseError || error{
    /// FDE refers to a missing CIE, or a CIE pointer outside the section.
    BadReference,
    /// 64-bit DWARF, or an address size other than 4.
    UnsupportedFormat,
};

pub const EvalError = ParseError || error{
    /// `DW_CFA_*_expression` and friends.
    UnsupportedInstruction,
    /// `restore_state` without a matching `remember_state`, or too deep.
    BadState,
    /// Register number above `max_registers`.
    BadRegister,
};

/// DWARF number of the stack pointer register (SP) on the C28x.
pub const sp_register = 20;
/// DWARF number of the return address column (RPC).
pub const rpc_register = 26;
/// Highest register number tracked, plus one.
pub const max_registers = 128;
const max_state_depth = 8;

pub const Rule = union(enum) {
    /// Not described: the caller's value is the callee's (callee-saved by
    /// default when the CIE says nothing).
    unspecified,
    undefined,
    same_value,
    /// Saved at `CFA + offset` (word units).
    offset: i64,
    /// Value is `CFA + offset`.
    value_offset: i64,
    /// Saved in another register.
    register: u16,
};

/// Unwind rules in effect at one code address.
pub const Row = struct {
    cfa_register: u16 = sp_register,
    cfa_offset: i64 = 0,
    rules: [max_registers]Rule = @splat(.unspecified),
};

const Cie = struct {
    code_alignment: u64,
    data_alignment: i64,
    return_column: u64,
    instructions: []const u8,
};

pub const Fde = struct {
    low_pc: u32,
    /// First word address past the covered range.
    high_pc: u32,
    cie: u32,
    instructions: []const u8,
};

pub const Cfi = struct {
    cies: []Cie,
    /// Sorted by `low_pc`.
    fdes: []Fde,

    pub fn fromElf(gpa: std.mem.Allocator, image: *const elf.Elf) ParseError!Cfi {
        const section = image.findSection(".debug_frame") orelse return .{ .cies = &.{}, .fdes = &.{} };
        return parse(gpa, section.data);
    }

    /// `section` is the raw `.debug_frame` content, which must outlive the `Cfi`.
    pub fn parse(gpa: std.mem.Allocator, section: []const u8) ParseError!Cfi {
        var cies: std.ArrayList(Cie) = .empty;
        errdefer cies.deinit(gpa);
        var fdes: std.ArrayList(Fde) = .empty;
        errdefer fdes.deinit(gpa);
        // Section offset of each CIE, parallel to `cies`.
        var cie_offsets: std.ArrayList(u32) = .empty;
        defer cie_offsets.deinit(gpa);

        var reader: Reader = .{ .bytes = section, .pos = 0 };
        while (reader.pos < section.len) {
            const start = reader.pos;
            const length = try reader.u32le();
            if (length == 0xffff_ffff) return error.UnsupportedFormat;
            if (length == 0) continue;
            const body = try reader.take(length);
            var entry: Reader = .{ .bytes = body, .pos = 0 };
            const id = try entry.u32le();
            if (id == 0xffff_ffff) {
                try cies.append(gpa, try parseCie(&entry));
                try cie_offsets.append(gpa, @intCast(start));
            } else {
                // FDEs follow their CIE in practice, but look it up by offset.
                const cie_index = for (cie_offsets.items, 0..) |offset, index| {
                    if (offset == id) break index;
                } else return error.BadReference;
                const low_pc = try entry.u32le();
                const range = try entry.u32le();
                try fdes.append(gpa, .{
                    .low_pc = low_pc,
                    .high_pc = low_pc +| range,
                    .cie = @intCast(cie_index),
                    .instructions = body[entry.pos..],
                });
            }
        }
        std.mem.sort(Fde, fdes.items, {}, fdeLessThan);
        return .{ .cies = try cies.toOwnedSlice(gpa), .fdes = try fdes.toOwnedSlice(gpa) };
    }

    pub fn deinit(self: *Cfi, gpa: std.mem.Allocator) void {
        gpa.free(self.cies);
        gpa.free(self.fdes);
        self.* = undefined;
    }

    pub fn findFde(self: Cfi, address: u32) ?*const Fde {
        var low: usize = 0;
        var high: usize = self.fdes.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.fdes[middle].low_pc <= address) low = middle + 1 else high = middle;
        }
        if (low == 0) return null;
        const fde = &self.fdes[low - 1];
        return if (address < fde.high_pc) fde else null;
    }

    /// Rules in effect at `address`, null when no FDE covers it.
    pub fn rowAt(self: Cfi, address: u32) EvalError!?Row {
        const fde = self.findFde(address) orelse return null;
        const cie = self.cies[fde.cie];
        var row: Row = .{};
        var initial: Row = .{};
        var state: Machine = .{ .cie = cie, .row = &row, .initial = &initial, .location = fde.low_pc };
        _ = try state.run(cie.instructions, std.math.maxInt(u32));
        initial = row;
        state.location = fde.low_pc;
        _ = try state.run(fde.instructions, address);
        return row;
    }
};

fn fdeLessThan(_: void, a: Fde, b: Fde) bool {
    return a.low_pc < b.low_pc;
}

fn parseCie(entry: *Reader) ParseError!Cie {
    const version = try entry.byte();
    if (version != 1 and version != 3 and version != 4) return error.UnsupportedVersion;
    const augmentation = try entry.cstring();
    if (augmentation.len != 0) return error.UnsupportedFormat;
    if (version == 4) {
        const address_size = try entry.byte();
        _ = try entry.byte(); // segment selector size
        if (address_size != 4) return error.UnsupportedFormat;
    }
    const code_alignment = try entry.uleb();
    const data_alignment = try entry.sleb();
    const return_column: u64 = if (version == 1) try entry.byte() else try entry.uleb();
    return .{
        .code_alignment = code_alignment,
        .data_alignment = data_alignment,
        .return_column = return_column,
        .instructions = entry.bytes[entry.pos..],
    };
}

/// CFA program interpreter.
const Machine = struct {
    cie: Cie,
    row: *Row,
    /// Rules at the end of the CIE program, target of `DW_CFA_restore`.
    initial: *const Row,
    location: u32,
    stack: [max_state_depth]Row = undefined,
    depth: usize = 0,

    /// Runs `program` until an advance would move past `target`.
    fn run(self: *Machine, program: []const u8, target: u32) EvalError!void {
        var reader: Reader = .{ .bytes = program, .pos = 0 };
        while (reader.pos < program.len) {
            const opcode = try reader.byte();
            const high = opcode & 0xc0;
            const low = opcode & 0x3f;
            switch (high) {
                0x40 => {
                    if (!self.advance(low * self.cie.code_alignment, target)) return;
                },
                0x80 => try self.set(low, .{ .offset = @as(i64, @intCast(try reader.uleb())) * self.cie.data_alignment }),
                0xc0 => try self.restore(low),
                else => switch (opcode) {
                    0x00 => {}, // nop
                    0x01 => { // set_loc
                        const location = try reader.u32le();
                        if (location > target) return;
                        self.location = location;
                    },
                    0x02 => if (!self.advance(try reader.byte() * self.cie.code_alignment, target)) return,
                    0x03 => if (!self.advance(try reader.u16le() * self.cie.code_alignment, target)) return,
                    0x04 => if (!self.advance(try reader.u32le() * self.cie.code_alignment, target)) return,
                    0x05 => { // offset_extended
                        const register = try reader.uleb();
                        try self.set(register, .{ .offset = @as(i64, @intCast(try reader.uleb())) * self.cie.data_alignment });
                    },
                    0x06 => try self.restore(try reader.uleb()),
                    0x07 => try self.set(try reader.uleb(), .undefined),
                    0x08 => try self.set(try reader.uleb(), .same_value),
                    0x09 => { // register
                        const register = try reader.uleb();
                        const source = try reader.uleb();
                        try self.set(register, .{ .register = @intCast(source) });
                    },
                    0x0a => { // remember_state
                        if (self.depth == max_state_depth) return error.BadState;
                        self.stack[self.depth] = self.row.*;
                        self.depth += 1;
                    },
                    0x0b => { // restore_state
                        if (self.depth == 0) return error.BadState;
                        self.depth -= 1;
                        self.row.* = self.stack[self.depth];
                    },
                    0x0c => { // def_cfa
                        self.row.cfa_register = @intCast(try reader.uleb());
                        self.row.cfa_offset = @intCast(try reader.uleb());
                    },
                    0x0d => self.row.cfa_register = @intCast(try reader.uleb()),
                    0x0e => self.row.cfa_offset = @intCast(try reader.uleb()),
                    0x11 => { // offset_extended_sf
                        const register = try reader.uleb();
                        try self.set(register, .{ .offset = try reader.sleb() * self.cie.data_alignment });
                    },
                    0x12 => { // def_cfa_sf
                        self.row.cfa_register = @intCast(try reader.uleb());
                        self.row.cfa_offset = try reader.sleb() * self.cie.data_alignment;
                    },
                    0x13 => self.row.cfa_offset = try reader.sleb() * self.cie.data_alignment,
                    0x14 => { // val_offset
                        const register = try reader.uleb();
                        try self.set(register, .{ .value_offset = @as(i64, @intCast(try reader.uleb())) * self.cie.data_alignment });
                    },
                    0x15 => { // val_offset_sf
                        const register = try reader.uleb();
                        try self.set(register, .{ .value_offset = try reader.sleb() * self.cie.data_alignment });
                    },
                    else => return error.UnsupportedInstruction,
                },
            }
        }
    }

    /// False when the new location lies past `target`: the row so far applies.
    fn advance(self: *Machine, delta: u64, target: u32) bool {
        const next = @as(u64, self.location) + delta;
        if (next > target) return false;
        self.location = @intCast(next);
        return true;
    }

    fn set(self: *Machine, register: u64, rule: Rule) EvalError!void {
        if (register >= max_registers) return error.BadRegister;
        self.row.rules[register] = rule;
    }

    fn restore(self: *Machine, register: u64) EvalError!void {
        if (register >= max_registers) return error.BadRegister;
        self.row.rules[register] = self.initial.rules[register];
    }
};

const testing = std.testing;

fn loadImage(gpa: std.mem.Allocator) !elf.Elf {
    return elf.Elf.parse(gpa, @embedFile("timer_isr_elf"));
}

test "synthetic section: rules follow the advance locations" {
    // CIE v4: code/data alignment 1, return column 26, def_cfa SP+0.
    // FDE at 0x100..0x110: CFA SP-2, RPC at [CFA]; at +1 CFA SP-4, reg7 at CFA+2.
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);
    const cie_body = [_]u8{ 0xff, 0xff, 0xff, 0xff, 4, 0, 4, 0, 1, 1, 26, 0x0c, 20, 0 };
    try bytes.appendSlice(testing.allocator, &std.mem.toBytes(@as(u32, cie_body.len)));
    try bytes.appendSlice(testing.allocator, &cie_body);
    const fde_body = [_]u8{
        0, 0, 0, 0, 0x00, 0x01, 0, 0, 0x10, 0, 0, 0,
        0x13, 0x7e, // def_cfa_offset_sf -2
        0x80 | 26, 0, // offset reg26 0
        0x41, // advance 1
        0x13, 0x7c, // def_cfa_offset_sf -4
        0x80 | 7, 2, // offset reg7 2
    };
    try bytes.appendSlice(testing.allocator, &std.mem.toBytes(@as(u32, fde_body.len)));
    try bytes.appendSlice(testing.allocator, &fde_body);

    var cfi = try Cfi.parse(testing.allocator, bytes.items);
    defer cfi.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), cfi.fdes.len);

    const entry = (try cfi.rowAt(0x100)).?;
    try testing.expectEqual(@as(i64, -2), entry.cfa_offset);
    try testing.expectEqual(Rule{ .offset = 0 }, entry.rules[26]);
    try testing.expectEqual(Rule.unspecified, entry.rules[7]);

    const pushed = (try cfi.rowAt(0x101)).?;
    try testing.expectEqual(@as(i64, -4), pushed.cfa_offset);
    try testing.expectEqual(Rule{ .offset = 2 }, pushed.rules[7]);

    try testing.expectEqual(@as(?Row, null), try cfi.rowAt(0x110));
    try testing.expectEqual(@as(?Row, null), try cfi.rowAt(0xff));
}

test "timer_isr: every FDE evaluates and starts at SP-2 with RPC at the CFA" {
    const gpa = testing.allocator;
    var image = try loadImage(gpa);
    defer image.deinit(gpa);
    var cfi = try Cfi.fromElf(gpa, &image);
    defer cfi.deinit(gpa);

    try testing.expect(cfi.fdes.len != 0);
    for (cfi.fdes) |fde| {
        const row = (try cfi.rowAt(fde.low_pc)).?;
        try testing.expectEqual(@as(u16, sp_register), row.cfa_register);
        try testing.expectEqual(@as(i64, -2), row.cfa_offset);
        try testing.expectEqual(Rule{ .offset = 0 }, row.rules[rpc_register]);
        // Last instruction: still evaluable.
        _ = try cfi.rowAt(fde.high_pc - 1);
    }
}

test "rejects truncated sections" {
    try testing.expectError(error.Truncated, Cfi.parse(testing.allocator, &.{ 0x20, 0, 0, 0, 1 }));
}
