//! ISA coverage audit of the example firmware.
//!
//! The emulator decodes and executes a subset of the C28x instruction set. This
//! tool measures which instructions and addressing modes real firmware needs
//! beyond that subset: it reads `dis2000` listings of the example images,
//! histograms opcodes and addressing modes, and checks every instruction
//! against `decode.zig` (opcode known, same mnemonic and size as `dis2000`) and
//! against the addressing modes the CPU resolves. The Markdown report on stdout
//! ends with the gap list: instruction forms and addressing modes still missing,
//! with their occurrence count and the first example using them.
//!
//! Usage: `zig build isa-audit -- <listing.dis>...` (or `make -C examples audit`).
//! The example name is the listing's file name without `.dis`.
//!
//! The listing covers every linked function, reachable or not, so counts are
//! static occurrences, not executed ones.
//!
//! @date: 04.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const decode = @import("decode");

const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Memory addressing modes `Cpu.resolve` handles (AMODE = 0), in the canonical
/// spelling of `canonicalOperand`, plus the opcode-encoded `*XARn` of
/// `LCR`/`LB *XARn` and `*(0:16bit)`. Keep in sync with `src/cpu.zig`.
const supported_modes = [_][]const u8{
    "@6bit",      "*-SP[6bit]",  "*+XARn[3bit]", "*XARn++",  "*--XARn",
    "*+XARn[AR0]", "*+XARn[AR1]", "*SP++",        "*--SP",    "*XARn",
    "*(0:16bit)", "@ARn",        "@XARn",        "@AH",      "@AL",
    "@PH",        "@PL",         "@T",           "@SP",      "@ACC",
    "@P",         "@XT",
};

const Status = enum {
    ok,
    /// `decode` returned null.
    unknown_opcode,
    /// Decoded as another instruction than `dis2000` reports.
    wrong_mnemonic,
    /// Decoded with another length than `dis2000` reports.
    wrong_size,
    /// Decoded, but uses an addressing mode the CPU does not resolve.
    unsupported_mode,

    fn label(status: Status) []const u8 {
        return switch (status) {
            .ok => "ok",
            .unknown_opcode => "unknown opcode",
            .wrong_mnemonic => "wrong mnemonic",
            .wrong_size => "wrong size",
            .unsupported_mode => "addressing mode",
        };
    }
};

/// One instruction of a listing, operands canonicalized.
const Instr = struct {
    example: []const u8,
    addr: u32,
    /// Listing text, mnemonic and operands.
    text: []const u8,
    mnemonic: []const u8,
    /// Mnemonic and operands, memory operands replaced by `loc`.
    form: []const u8,
    /// Memory operands in canonical spelling, comma-separated, or empty.
    modes: []const u8,
    status: Status,
    /// Decoder mnemonic, for `wrong_mnemonic`.
    decoded_as: []const u8 = "",
};

const Gap = struct {
    count: u32,
    first: Instr,
};

const MnemonicStats = struct {
    count: u32 = 0,
    gaps: u32 = 0,
};

const ExampleStats = struct {
    name: []const u8,
    instructions: u32 = 0,
    gaps: u32 = 0,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var out_buffer: [4096]u8 = undefined;
    var out_file_writer: Io.File.Writer = .init(.stdout(), io, &out_buffer);
    const out = &out_file_writer.interface;

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        try out.writeAll("usage: isa_audit <listing.dis>...\n");
        try out.flush();
        return error.MissingListing;
    }

    var instrs: std.ArrayList(Instr) = .empty;
    var examples: std.ArrayList(ExampleStats) = .empty;
    for (args[1..]) |path| {
        const listing = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20));
        const name = std.fs.path.stem(path);
        const first = instrs.items.len;
        try parseListing(arena, name, listing, &instrs);
        var stats: ExampleStats = .{ .name = name, .instructions = @intCast(instrs.items.len - first) };
        for (instrs.items[first..]) |instr| stats.gaps += @intFromBool(instr.status != .ok);
        try examples.append(arena, stats);
    }

    try writeReport(arena, out, examples.items, instrs.items);
    try out.flush();
}

/// Appends the instructions of the TEXT sections of `listing` to `instrs`.
fn parseListing(arena: Allocator, example: []const u8, listing: []const u8, instrs: *std.ArrayList(Instr)) !void {
    // Code words by address, then instruction start lines.
    var words: std.AutoHashMapUnmanaged(u32, u16) = .empty;
    const Start = struct { addr: u32, text: []const u8 };
    var starts: std.ArrayList(Start) = .empty;

    var in_text = false;
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "TEXT Section")) in_text = true;
        if (std.mem.startsWith(u8, line, "DATA Section")) in_text = false;
        if (!in_text) continue;
        // "<addr>   <word>   <mnemonic> <operands>" or "<addr>   <word> ||<mnemonic> ...";
        // continuation words have no mnemonic, labels have no word. The second half of a
        // parallel instruction ("MPYF32 ... || MOV32 ...") is on its own line, without
        // address nor word.
        const trimmed_line = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed_line, "||") and starts.items.len > 0) {
            const last = &starts.items[starts.items.len - 1];
            last.text = try std.mem.concat(arena, u8, &.{ last.text, " || ", try collapseSpaces(arena, trimmed_line[2..]) });
            continue;
        }
        var tokens = std.mem.tokenizeAny(u8, line, " \t");
        const addr_text = tokens.next() orelse continue;
        const word_text = tokens.next() orelse continue;
        if (addr_text.len != 8 or word_text.len != 4) continue;
        const addr = std.fmt.parseInt(u32, addr_text, 16) catch continue;
        const word = std.fmt.parseInt(u16, word_text, 16) catch continue;
        try words.put(arena, addr, word);
        const text = try collapseSpaces(arena, std.mem.trim(u8, tokens.rest(), " \t\r|"));
        if (text.len > 0) try starts.append(arena, .{ .addr = addr, .text = text });
    }

    for (starts.items, 0..) |start, idx| {
        var size: u32 = 1;
        while (words.contains(start.addr + size) and
            (idx + 1 == starts.items.len or starts.items[idx + 1].addr != start.addr + size)) size += 1;
        const w0 = words.get(start.addr).?;
        const w1 = words.get(start.addr + 1) orelse 0;
        try instrs.append(arena, try classify(arena, example, start.addr, start.text, w0, w1, size));
    }
}

fn classify(arena: Allocator, example: []const u8, addr: u32, text: []const u8, w0: u16, w1: u16, size: u32) !Instr {
    var form: std.ArrayList(u8) = .empty;
    var modes: std.ArrayList(u8) = .empty;
    var unsupported = false;
    var mnemonic: []const u8 = "";
    // Both halves of a parallel instruction ("MPYF32 ... || MOV32 ...") go into the form.
    var halves = std.mem.splitSequence(u8, text, "||");
    while (halves.next()) |half| {
        var tokens = std.mem.tokenizeAny(u8, half, " \t");
        const half_mnemonic = tokens.next() orelse continue;
        if (mnemonic.len == 0) mnemonic = half_mnemonic else try form.appendSlice(arena, " || ");
        try form.appendSlice(arena, half_mnemonic);
        const operands = std.mem.trim(u8, tokens.rest(), " \t");
        if (operands.len == 0) continue;
        var it = std.mem.splitScalar(u8, operands, ',');
        var sep: []const u8 = " ";
        while (it.next()) |raw| : (sep = ", ") {
            // Shifted operands ("*+XAR4[0] << 1", "#0x7f << 8"): the shift is part of the form.
            const trimmed = std.mem.trim(u8, raw, " \t");
            const shift = std.mem.indexOf(u8, trimmed, "<<");
            const head = std.mem.trimEnd(u8, trimmed[0 .. shift orelse trimmed.len], " \t");
            const operand = try canonicalOperand(arena, head);
            try form.appendSlice(arena, sep);
            if (operand.memory) {
                try form.appendSlice(arena, "loc");
                if (modes.items.len > 0) try modes.appendSlice(arena, ", ");
                try modes.appendSlice(arena, operand.text);
                unsupported = unsupported or !isSupportedMode(operand.text);
            } else {
                try form.appendSlice(arena, operand.text);
            }
            if (shift != null) try form.appendSlice(arena, " << s");
        }
    }

    var instr: Instr = .{
        .example = example,
        .addr = addr,
        .text = text,
        .mnemonic = mnemonic,
        .form = form.items,
        .modes = modes.items,
        .status = .ok,
    };
    if (decode.decode(w0, w1)) |decoded| {
        if (!std.mem.eql(u8, decoded.op.mnemonic(), mnemonic)) {
            instr.status = .wrong_mnemonic;
            instr.decoded_as = decoded.op.mnemonic();
        } else if (decoded.size != size) {
            instr.status = .wrong_size;
        } else if (unsupported) {
            instr.status = .unsupported_mode;
        }
    } else {
        instr.status = .unknown_opcode;
    }
    return instr;
}

const Operand = struct {
    text: []const u8,
    /// Memory (loc16/loc32) operand, as opposed to a register, immediate,
    /// branch target or condition.
    memory: bool,
};

/// Canonical spelling of one `dis2000` operand: register numbers become `n`
/// (`XAR4` -> `XARn`, `R2H` -> `RaH`), offsets and immediates their field
/// width, addresses and symbols `addr`.
fn canonicalOperand(arena: Allocator, operand: []const u8) !Operand {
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
/// `ARn`, `R2H` -> `RaH`) and numeric bracket offsets (`[3]` -> `[3bit]`).
/// Index registers (`[AR0]`, `[AR1]`) are kept: they are distinct modes.
fn canonicalRegisters(arena: Allocator, text: []const u8) ![]const u8 {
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

fn isRegisterName(name: []const u8) bool {
    const fixed = [_][]const u8{ "AH", "AL", "PH", "PL", "T", "TH", "SP", "ACC", "P", "XT", "DP" };
    for (fixed) |reg| if (std.mem.eql(u8, name, reg)) return true;
    if (name.len == 4 and std.mem.startsWith(u8, name, "XAR") and std.ascii.isDigit(name[3])) return true;
    if (name.len == 3 and std.mem.startsWith(u8, name, "AR") and std.ascii.isDigit(name[2])) return true;
    return false;
}

fn isSupportedMode(mode: []const u8) bool {
    for (supported_modes) |supported| if (std.mem.eql(u8, mode, supported)) return true;
    return false;
}

fn hasLowercase(text: []const u8) bool {
    for (text) |c| if (std.ascii.isLower(c)) return true;
    return false;
}

fn writeReport(arena: Allocator, out: *Io.Writer, examples: []const ExampleStats, instrs: []const Instr) !void {
    var mnemonics: std.StringArrayHashMapUnmanaged(MnemonicStats) = .empty;
    var modes: std.StringArrayHashMapUnmanaged(u32) = .empty;
    var gaps: std.StringArrayHashMapUnmanaged(Gap) = .empty;
    for (instrs) |instr| {
        const m = try mnemonics.getOrPutValue(arena, instr.mnemonic, .{});
        m.value_ptr.count += 1;
        m.value_ptr.gaps += @intFromBool(instr.status != .ok);
        if (instr.modes.len > 0) {
            var it = std.mem.splitSequence(u8, instr.modes, ", ");
            while (it.next()) |mode| (try modes.getOrPutValue(arena, mode, 0)).value_ptr.* += 1;
        }
        if (instr.status == .ok) continue;
        const key = try std.mem.concat(arena, u8, &.{ instr.form, "\x00", instr.modes });
        const g = try gaps.getOrPut(arena, key);
        if (g.found_existing) g.value_ptr.count += 1 else g.value_ptr.* = .{ .count = 1, .first = instr };
    }

    try out.writeAll("# ISA coverage audit\n\n## Examples\n\n| Example | Instructions | Gaps |\n|---|---:|---:|\n");
    var total_gaps: u32 = 0;
    for (examples) |e| {
        try out.print("| `{s}` | {d} | {d} |\n", .{ e.name, e.instructions, e.gaps });
        total_gaps += e.gaps;
    }
    try out.print("| **all** | {d} | {d} |\n", .{ instrs.len, total_gaps });

    const ByMnemonic = struct {
        map: *const std.StringArrayHashMapUnmanaged(MnemonicStats),
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            const va = ctx.map.values()[a];
            const vb = ctx.map.values()[b];
            if (va.count != vb.count) return va.count > vb.count;
            return std.mem.lessThan(u8, ctx.map.keys()[a], ctx.map.keys()[b]);
        }
    };
    mnemonics.sort(ByMnemonic{ .map = &mnemonics });
    try out.writeAll("\n## Opcode histogram\n\n| Mnemonic | Count | Gaps |\n|---|---:|---:|\n");
    for (mnemonics.keys(), mnemonics.values()) |name, stats| {
        try out.print("| `{s}` | {d} | {d} |\n", .{ name, stats.count, stats.gaps });
    }

    const ByCount = struct {
        map: *const std.StringArrayHashMapUnmanaged(u32),
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            const va = ctx.map.values()[a];
            const vb = ctx.map.values()[b];
            if (va != vb) return va > vb;
            return std.mem.lessThan(u8, ctx.map.keys()[a], ctx.map.keys()[b]);
        }
    };
    modes.sort(ByCount{ .map = &modes });
    try out.writeAll("\n## Addressing-mode histogram\n\n| Mode | Count | Supported |\n|---|---:|---|\n");
    for (modes.keys(), modes.values()) |mode, count| {
        try out.print("| `{s}` | {d} | {s} |\n", .{ mode, count, if (isSupportedMode(mode)) "yes" else "**no**" });
    }

    const ByGap = struct {
        map: *const std.StringArrayHashMapUnmanaged(Gap),
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            const va = ctx.map.values()[a];
            const vb = ctx.map.values()[b];
            const ma = va.first.mnemonic;
            const mb = vb.first.mnemonic;
            if (!std.mem.eql(u8, ma, mb)) return std.mem.lessThan(u8, ma, mb);
            if (va.count != vb.count) return va.count > vb.count;
            return std.mem.lessThan(u8, ctx.map.keys()[a], ctx.map.keys()[b]);
        }
    };
    gaps.sort(ByGap{ .map = &gaps });
    try out.print("\n## Gap list\n\n{d} instruction forms, {d} occurrences.\n\n", .{ gaps.count(), total_gaps });
    try out.writeAll("| Instruction | Addressing mode | Count | First example | Reason |\n|---|---|---:|---|---|\n");
    for (gaps.values()) |gap| {
        const first = gap.first;
        try out.print("| `{s}` | {s}{s}{s} | {d} | `{s}` 0x{x:0>6} `{s}` | {s}", .{
            try escapeCell(arena, first.form),
            if (first.modes.len > 0) "`" else "",
            if (first.modes.len > 0) first.modes else "-",
            if (first.modes.len > 0) "`" else "",
            gap.count,
            first.example,
            first.addr,
            try escapeCell(arena, first.text),
            first.status.label(),
        });
        if (first.status == .wrong_mnemonic) try out.print(" (decoded as `{s}`)", .{first.decoded_as});
        try out.writeAll(" |\n");
    }
}

/// Listing text with runs of blanks reduced to one space (`dis2000` pads mnemonics to a column).
fn collapseSpaces(arena: Allocator, text: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r");
    while (tokens.next()) |token| {
        if (result.items.len > 0) try result.append(arena, ' ');
        try result.appendSlice(arena, token);
    }
    return result.items;
}

/// Escapes the `|` of parallel instructions, which would otherwise split a Markdown table cell.
fn escapeCell(arena: Allocator, text: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, arena, text, "|", "\\|");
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

test "classification against the decoder" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ok = try classify(arena, "x", 0, "MOVL         ACC, *-SP[4]", 0x0644, 0, 1);
    try t.expectEqual(Status.ok, ok.status);
    try t.expectEqualStrings("MOVL ACC, loc", ok.form);
    try t.expectEqualStrings("*-SP[6bit]", ok.modes);
    // MOV ACC,*+XAR4[0]<<1
    const shifted = try classify(arena, "x", 0, "MOV ACC, *+XAR4[0] << 1", 0x5603, 0x01C4, 2);
    try t.expectEqual(Status.ok, shifted.status);
    try t.expectEqualStrings("MOV ACC, loc << s", shifted.form);
    try t.expectEqualStrings("*+XARn[3bit]", shifted.modes);
    // MOVL ACC,*AR6%++ (circular addressing, loc byte 0b10_111_110 is not resolved by the CPU).
    try t.expectEqual(Status.unsupported_mode, (try classify(arena, "x", 0, "MOVL ACC, *AR6%++", 0x06BE, 0, 1)).status);
    try t.expectEqual(Status.unknown_opcode, (try classify(arena, "x", 0, "SBRK #1", 0xFD01, 0, 1)).status);
    const parallel = try classify(arena, "x", 0, "MPYF32 R5H, R0H, R4H || MOV32 R3H, *+XAR4[4]", 0xE308, 0x2BE4, 2);
    try t.expectEqualStrings("MPYF32", parallel.mnemonic);
    try t.expectEqualStrings("MPYF32 RaH, RaH, RaH || MOV32 RaH, loc", parallel.form);
    try t.expectEqualStrings("*+XARn[3bit]", parallel.modes);
    try t.expectEqual(Status.wrong_size, (try classify(arena, "x", 0, "LRETR", 0x0006, 0, 2)).status);
}
