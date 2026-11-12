//! Shared `dis2000` listing text handling for the ISA tools (`isa_audit`, `isa_sweep`).
//!
//! Operand spellings are reduced to a canonical form (register numbers, offsets and
//! immediates replaced by their kind), so that occurrences of one instruction form or
//! addressing mode can be counted together, and checked against the addressing modes
//! the CPU resolves.
//!
//! @date: 12.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Memory addressing modes `Cpu.resolve` handles (AMODE = 0), in the canonical
/// spelling of `canonicalOperand`, plus the opcode-encoded `*XARn` of
/// `LCR`/`LB *XARn` and `*(0:16bit)`. Keep in sync with `src/cpu.zig`.
pub const supported_modes = [_][]const u8{
    "@6bit",      "*-SP[6bit]",  "*+XARn[3bit]", "*XARn++",  "*--XARn",
    "*+XARn[AR0]", "*+XARn[AR1]", "*SP++",        "*--SP",    "*XARn",
    "*(0:16bit)", "@ARn",        "@XARn",        "@AH",      "@AL",
    "@PH",        "@PL",         "@T",           "@SP",      "@ACC",
    "@P",         "@XT",
};

pub const Operand = struct {
    text: []const u8,
    /// Memory (loc16/loc32) operand, as opposed to a register, immediate,
    /// branch target or condition.
    memory: bool,
};

/// Canonical spelling of one `dis2000` operand: register numbers become `n`
/// (`XAR4` -> `XARn`, `R2H` -> `RaH`), offsets and immediates their field
/// width, addresses and symbols `addr`.
pub fn canonicalOperand(arena: Allocator, operand: []const u8) !Operand {
    if (operand.len == 0) return .{ .text = operand, .memory = false };
    if (operand[0] == '#') return .{ .text = "#imm", .memory = false };
    if (std.mem.startsWith(u8, operand, "*(0:")) return .{ .text = "*(0:16bit)", .memory = true };
    if (std.mem.startsWith(u8, operand, "*-SP[")) return .{ .text = "*-SP[6bit]", .memory = true };
    if (operand[0] == '*') return .{ .text = try canonicalRegisters(arena, operand), .memory = true };
    if (operand[0] == '@') {
        const name = operand[1..];
        if (isRegisterName(name)) {
            return .{ .text = try std.mem.concat(arena, u8, &.{ "@", try canonicalRegisters(arena, name) }), .memory = true };
        }
        return .{ .text = "@6bit", .memory = true };
    }
    if (std.ascii.isDigit(operand[0]) or operand[0] == '-' or operand[0] == '$' or operand[0] == '_' or
        hasLowercase(operand))
    {
        return .{ .text = "addr", .memory = false };
    }
    return .{ .text = try canonicalRegisters(arena, operand), .memory = false };
}

/// Replaces register numbers outside brackets (`XAR4` -> `XARn`, `AR3` ->
/// `ARn`, `ARP5` -> `ARPn`, `R2H` -> `RaH`) and numeric bracket offsets (`[3]` -> `[3bit]`).
/// Index registers (`[AR0]`, `[AR1]`) are kept: they are distinct modes.
pub fn canonicalRegisters(arena: Allocator, text: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '[') {
            const end = std.mem.indexOfScalarPos(u8, text, i, ']') orelse text.len - 1;
            const inner = text[i + 1 .. end];
            const numeric = inner.len > 0 and for (inner) |d| {
                if (!std.ascii.isDigit(d)) break false;
            } else true;
            try result.appendSlice(arena, if (numeric) "[3bit]" else text[i .. end + 1]);
            i = end + 1;
            continue;
        }
        const at_word_start = i == 0 or !std.ascii.isAlphanumeric(text[i - 1]);
        if (at_word_start and std.mem.startsWith(u8, text[i..], "XAR") and i + 3 < text.len and std.ascii.isDigit(text[i + 3])) {
            try result.appendSlice(arena, "XARn");
            i += 4;
        } else if (at_word_start and std.mem.startsWith(u8, text[i..], "ARP") and i + 3 < text.len and std.ascii.isDigit(text[i + 3])) {
            try result.appendSlice(arena, "ARPn");
            i += 4;
        } else if (at_word_start and std.mem.startsWith(u8, text[i..], "AR") and i + 2 < text.len and std.ascii.isDigit(text[i + 2])) {
            try result.appendSlice(arena, "ARn");
            i += 3;
        } else if (at_word_start and c == 'R' and i + 2 < text.len and std.ascii.isDigit(text[i + 1]) and
            (text[i + 2] == 'H' or text[i + 2] == 'L'))
        {
            try result.appendSlice(arena, if (text[i + 2] == 'H') "RaH" else "RaL");
            i += 3;
        } else {
            try result.append(arena, c);
            i += 1;
        }
    }
    return result.items;
}

pub fn isRegisterName(name: []const u8) bool {
    const fixed = [_][]const u8{ "AH", "AL", "PH", "PL", "T", "TH", "SP", "ACC", "P", "XT", "DP" };
    for (fixed) |reg| if (std.mem.eql(u8, name, reg)) return true;
    if (name.len == 4 and std.mem.startsWith(u8, name, "XAR") and std.ascii.isDigit(name[3])) return true;
    if (name.len == 3 and std.mem.startsWith(u8, name, "AR") and std.ascii.isDigit(name[2])) return true;
    return false;
}

pub fn isSupportedMode(mode: []const u8) bool {
    for (supported_modes) |supported| if (std.mem.eql(u8, mode, supported)) return true;
    return false;
}

pub fn hasLowercase(text: []const u8) bool {
    for (text) |c| if (std.ascii.isLower(c)) return true;
    return false;
}

/// Listing text with runs of blanks reduced to one space (`dis2000` pads mnemonics to a column).
pub fn collapseSpaces(arena: Allocator, text: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r");
    while (tokens.next()) |token| {
        if (result.items.len > 0) try result.append(arena, ' ');
        try result.appendSlice(arena, token);
    }
    return result.items;
}

test "canonical operands" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "*-SP[16]", "*-SP[6bit]", true },
        .{ "*+XAR4[3]", "*+XARn[3bit]", true },
        .{ "*+XAR4[AR0]", "*+XARn[AR0]", true },
        .{ "*XAR7++", "*XARn++", true },
        .{ "*AR6%++", "*ARn%++", true },
        .{ "*ARP5", "*ARPn", true },
        .{ "*(0:0x7029)", "*(0:16bit)", true },
        .{ "@0x1a", "@6bit", true },
        .{ "@AL", "@AL", true },
        .{ "@XAR5", "@XARn", true },
        .{ "#-129", "#imm", false },
        .{ "XAR7--", "XARn--", false },
        .{ "R2H", "RaH", false },
        .{ "0x00c756", "addr", false },
        .{ "$C$L1", "addr", false },
        .{ "NEQ", "NEQ", false },
    };
    for (cases) |case| {
        const operand = try canonicalOperand(arena, case[0]);
        try t.expectEqualStrings(case[1], operand.text);
        try t.expectEqual(case[2], operand.memory);
    }
}
