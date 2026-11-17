//! ISA sweep: coverage of the decoder against the whole C28x encoding space.
//!
//! `isa_audit` checks the instructions some firmware happens to use; this tool
//! checks every encoding instead, to measure how much of the instruction set of
//! each supported device the emulator decodes. It writes `.word` sweeps of the
//! opcode space, assembles them with `cl2000`, disassembles them with `dis2000`
//! (the reference decoder) and compares each encoding with `decode.zig`
//! (mnemonic and size).
//!
//! The sweep runs in stages: every first word with a zero second word (first
//! words rejected that way retried with a sample of second words, then with
//! their whole `*XAR7` second-word range), then every
//! two-word opcode with a sample of second words, then a denser set
//! of second words for the opcodes whose instruction changed with the second
//! word (sub-opcodes encoded there). Encodings are grouped into instruction
//! forms (mnemonic and operand kinds, every memory operand counted as `loc`),
//! each tagged with the ISA extension it belongs to, and counted per device.
//!
//! The Markdown report on stdout gives the coverage per device and extension,
//! the addressing modes of the `loc` field the CPU resolves, the decoded forms
//! without a semantic table entry (`tools/isa_semantic_table.zig`), the forms not
//! or partly decoded, and the encodings `dis2000` rejects but `decode` accepts.
//!
//! Usage: `zig build isa-sweep [-- --cgt <dir>] [--work <dir>]`. The TI C2000
//! code generation tools default to `$HOME/ti/ti-cgt-c2000_22.6.1.LTS`
//! (`%USERPROFILE%` on Windows), as for the examples; intermediate files go to `zig-out/isa-sweep`.
//!
//! @date: 12.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const builtin = @import("builtin");
const decode = @import("decode");
const isa_text = @import("isa_text.zig");
const semantic = @import("isa_semantic");

const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Instruction set extensions, as `cl2000`/`dis2000` know them.
const Ext = enum {
    c28x,
    fpu32,
    fpu64,
    tmu0,
    tmu1,
    idiv,
    vcrc,
    /// VCU0 / VCU2 (Viterbi, complex math, Galois field): on none of the supported devices.
    vcu,

    fn label(ext: Ext) []const u8 {
        return switch (ext) {
            .c28x => "C28x",
            .fpu32 => "FPU32",
            .fpu64 => "FPU64",
            .tmu0 => "TMU0",
            .tmu1 => "TMU1",
            .idiv => "IDIV",
            .vcrc => "VCRC",
            .vcu => "VCU0/VCU2 (excluded)",
        };
    }
};

const Device = struct {
    name: []const u8,
    exts: []const Ext,
};

/// Extensions of each supported device's C28x CPU (CLA is a separate core).
const devices = [_]Device{
    .{ .name = "F28P65x", .exts = &.{ .c28x, .fpu32, .fpu64, .tmu0, .tmu1, .idiv, .vcrc } },
    .{ .name = "F28004x", .exts = &.{ .c28x, .fpu32, .tmu0, .vcrc } },
};

/// One swept encoding, as `dis2000` decodes it.
const Encoding = struct {
    w0: u16,
    w1: u16,
    /// Listing text, blanks collapsed, both halves of a parallel instruction.
    text: []const u8,
    size: u2,
};

/// Words following each swept first word in one assembly file: `w1` when the
/// stage sweeps second words, then a zero word that pads a one-word instruction.
const Stage = struct {
    name: []const u8,
    /// Words per swept encoding in the file (2: `w0, 0`; 3: `w0, w1, 0`).
    stride: u32,
    w0s: []const u16,
    w1s: []const u16,

    fn count(stage: Stage) usize {
        return stage.w0s.len * stage.w1s.len;
    }
};

const Form = struct {
    ext: Ext,
    total: u32 = 0,
    decoded: u32 = 0,
    example: Encoding,

    fn status(form: Form) Status {
        if (form.decoded == form.total) return .covered;
        if (form.decoded == 0) return .gap;
        return .partial;
    }
};

const Status = enum { covered, partial, gap };

const Totals = struct {
    forms: u32 = 0,
    covered: u32 = 0,
    partial: u32 = 0,
    mnemonics: u32 = 0,
    mnemonics_covered: u32 = 0,
    mnemonics_any: u32 = 0,

    fn add(self: *Totals, other: Totals) void {
        self.forms += other.forms;
        self.covered += other.covered;
        self.partial += other.partial;
        self.mnemonics += other.mnemonics;
        self.mnemonics_covered += other.mnemonics_covered;
        self.mnemonics_any += other.mnemonics_any;
    }
};

const Options = struct {
    cgt: []const u8,
    work: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var out_buffer: [4096]u8 = undefined;
    var out_file_writer: Io.File.Writer = .init(.stdout(), io, &out_buffer);
    const out = &out_file_writer.interface;

    const options = try parseArgs(arena, init);
    // No code generation tools on this machine: nothing to compare against, skip.
    const cl2000_path = try std.fs.path.join(arena, &.{ options.cgt, "bin", "cl2000" ++ exe_suffix });
    Io.Dir.cwd().access(io, cl2000_path, .{}) catch {
        std.log.warn("isa-sweep skipped: {s} not found (use --cgt <dir>)", .{cl2000_path});
        return;
    };
    try Io.Dir.cwd().createDirPath(io, options.work);

    // Stage 1: every first word.
    const all_w0 = try arena.alloc(u16, 1 << 16);
    for (all_w0, 0..) |*w, i| w.* = @intCast(i);
    const stage1: Stage = .{ .name = "first_word", .stride = 2, .w0s = all_w0, .w1s = &.{0} };
    const enc1 = try runStage(arena, io, options, stage1);

    // Stage 1b: first words rejected with a zero second word, retried with sampled second words. Finds the
    // two-word opcodes whose second word must name a specific operand (`*XAR7` of `MAC P,loc16,*XAR7`).
    var rejected: std.ArrayList(u16) = .empty;
    for (enc1) |e| if (isInvalid(e.text)) try rejected.append(arena, e.w0);
    const stage1b: Stage = .{ .name = "first_word_retry", .stride = 3, .w0s = rejected.items, .w1s = &retry_w1 };
    const enc1b = try runStage(arena, io, options, stage1b);

    // Their whole `*XAR7` / `*XAR7++` second-word range.
    var retried: std.ArrayList(u16) = .empty;
    for (rejected.items, 0..) |w0, i| {
        for (enc1b[i * retry_w1.len ..][0..retry_w1.len]) |e| if (!isInvalid(e.text)) {
            try retried.append(arena, w0);
            break;
        };
    }
    const stage1c: Stage = .{ .name = "xar7_second_word", .stride = 3, .w0s = retried.items, .w1s = &xar7_w1 };
    const enc1c = try runStage(arena, io, options, stage1c);

    // Stage 2: two-word opcodes, sampled second words.
    var two_word: std.ArrayList(u16) = .empty;
    for (enc1) |e| if (e.size == 2) try two_word.append(arena, e.w0);
    const stage2: Stage = .{ .name = "second_word", .stride = 3, .w0s = two_word.items, .w1s = &sample_w1 };
    const enc2 = try runStage(arena, io, options, stage2);

    // Stage 3: opcodes whose instruction depends on the second word, or with reserved bits there (some second
    // words rejected), dense second words. Compared with the zero second word of stage 1, as every sampled
    // second word may be rejected.
    var varying: std.ArrayList(u16) = .empty;
    for (two_word.items, 0..) |w0, i| {
        const group = enc2[i * sample_w1.len ..][0..sample_w1.len];
        const first = enc1[w0];
        for (group) |e| {
            if (e.size != first.size or !std.mem.eql(u8, mnemonicOf(e.text), mnemonicOf(first.text))) {
                try varying.append(arena, w0);
                break;
            }
        }
    }
    const stage3: Stage = .{ .name = "sub_opcode", .stride = 3, .w0s = varying.items, .w1s = try denseW1(arena) };
    const enc3 = try runStage(arena, io, options, stage3);

    try writeReport(arena, out, &.{ stage1, stage1b, stage1c, stage2, stage3 }, &.{ enc1, enc1b, enc1c, enc2, enc3 });
    try out.flush();
}

fn parseArgs(arena: Allocator, init: std.process.Init) !Options {
    const args = try init.minimal.args.toSlice(arena);
    const home = init.environ_map.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse "";
    var options: Options = .{
        .cgt = try std.fs.path.join(arena, &.{ home, "ti", "ti-cgt-c2000_22.6.1.LTS" }),
        .work = "zig-out/isa-sweep",
    };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (i + 1 >= args.len) return error.MissingOptionValue;
        if (std.mem.eql(u8, arg, "--cgt")) {
            options.cgt = args[i + 1];
        } else if (std.mem.eql(u8, arg, "--work")) {
            options.work = args[i + 1];
        } else return error.UnknownOption;
        i += 1;
    }
    return options;
}

/// Second words of stage 2: fixed pseudo-random values plus bit patterns.
const sample_w1 = blk: {
    var values: [29]u16 = undefined;
    var state: u32 = 0x2545F491;
    for (values[0..24]) |*v| {
        // xorshift32
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        v.* = @truncate(state >> 8);
    }
    values[24..].* = .{ 0xFFFF, 0x8000, 0x0080, 0x00FF, 0xFF00 };
    break :blk values;
};

/// Second words of stage 1b: the stage 2 sample plus `*XAR7` / `*XAR7++` in the high byte.
const retry_w1 = sample_w1 ++ [_]u16{ 0xC700, 0x8700 };

/// Second words `*XAR7, loc` and `*XAR7++, loc` (high byte 0xC7 / 0x87), every `loc`.
const xar7_w1 = blk: {
    var values: [512]u16 = undefined;
    for (0..256) |x| {
        values[x] = 0xC700 | @as(u16, x);
        values[256 + x] = 0x8700 | @as(u16, x);
    }
    break :blk values;
};

/// Second words of stage 3: every value of one byte with the other byte set to
/// a few patterns.
fn denseW1(arena: Allocator) ![]const u16 {
    const patterns = [_]u16{ 0x00, 0x01, 0x10, 0x80, 0xFF };
    var seen: std.StaticBitSet(1 << 16) = .empty;
    for (0..256) |x| for (patterns) |y| {
        seen.set(@as(u16, @intCast(x)) << 8 | y);
        seen.set(@as(u16, @intCast(x)) | y << 8);
    };
    const values = try arena.alloc(u16, seen.count());
    var it = seen.iterator(.{});
    var i: usize = 0;
    while (it.next()) |v| : (i += 1) values[i] = @intCast(v);
    return values;
}

/// Executable suffix of the code generation tools.
const exe_suffix = if (builtin.os.tag == .windows) ".exe" else "";

/// Assembles and disassembles one stage, returns its encodings in sweep order
/// (`w0s` outer, `w1s` inner).
fn runStage(arena: Allocator, io: Io, options: Options, stage: Stage) ![]Encoding {
    var source: Io.Writer.Allocating = .init(arena);
    const w = &source.writer;
    try w.writeAll("\t.sect \".text\"\n");
    for (stage.w0s) |w0| for (stage.w1s) |w1| {
        if (stage.stride == 2) {
            try w.print("\t.word 0x{x:0>4}, 0\n", .{w0});
        } else {
            try w.print("\t.word 0x{x:0>4}, 0x{x:0>4}, 0\n", .{ w0, w1 });
        }
    };

    const asm_path = try std.fmt.allocPrint(arena, "{s}/{s}.asm", .{ options.work, stage.name });
    const obj_path = try std.fmt.allocPrint(arena, "{s}/{s}.obj", .{ options.work, stage.name });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = asm_path, .data = source.written() });

    const cl2000 = try std.fs.path.join(arena, &.{ options.cgt, "bin", "cl2000" ++ exe_suffix });
    const dis2000 = try std.fs.path.join(arena, &.{ options.cgt, "bin", "dis2000" ++ exe_suffix });
    _ = try runTool(arena, io, &.{
        cl2000,              "-v28",                 "--abi=eabi", "--float_support=fpu64",
        "--tmu_support=tmu1", "--vcu_support=vcrc", "-q",         "-c",
        asm_path,            "-fe",                  obj_path,
    });
    // -i: the swept words are in a data-less section dis2000 would print as data;
    // -r: register-mode `loc` operands printed with `@`, told apart from register operands.
    const listing = try runTool(arena, io, &.{ dis2000, "-i", "-r", "-q", obj_path });
    return parseListing(arena, listing, stage);
}

fn runTool(arena: Allocator, io: Io, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(arena, io, .{ .argv = argv });
    if (!result.term.success()) {
        std.log.err("{s} failed: {s}", .{ argv[0], result.stderr });
        return error.ToolFailed;
    }
    return result.stdout;
}

/// Splits a stage listing back into encodings. Instruction lines are
/// `<addr>   <word>   <text>`; the second word of a two-word instruction has no
/// text, which gives the size; `||` lines continue the previous instruction.
fn parseListing(arena: Allocator, listing: []const u8, stage: Stage) ![]Encoding {
    const words = stage.count() * stage.stride;
    const texts = try arena.alloc(?[]const u8, words);
    @memset(texts, null);
    const present = try arena.alloc(bool, words);
    @memset(present, false);

    var last: ?usize = null;
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "||")) {
            const at = last orelse continue;
            const half = try isa_text.collapseSpaces(arena, trimmed[2..]);
            texts[at] = try std.mem.concat(arena, u8, &.{ texts[at].?, " || ", half });
            continue;
        }
        if (line.len < 15 or line[8] != ' ') continue;
        const addr = std.fmt.parseInt(usize, line[0..8], 16) catch continue;
        _ = std.fmt.parseInt(u16, line[11..15], 16) catch continue;
        if (addr >= words) return error.UnexpectedAddress;
        present[addr] = true;
        const text = try isa_text.collapseSpaces(arena, line[15..]);
        if (text.len > 0) {
            texts[addr] = text;
            last = addr;
        }
    }

    const encodings = try arena.alloc(Encoding, stage.count());
    for (encodings, 0..) |*e, i| {
        const addr = i * stage.stride;
        const text = texts[addr] orelse return error.MissingInstruction;
        if (!present[addr + 1]) return error.MissingWord;
        e.* = .{
            .w0 = stage.w0s[i / stage.w1s.len],
            .w1 = stage.w1s[i % stage.w1s.len],
            .text = text,
            .size = if (texts[addr + 1] == null) 2 else 1,
        };
    }
    return encodings;
}

fn isOneOf(text: []const u8, list: []const []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, text)) return true;
    return false;
}

fn mnemonicOf(text: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, text, " \t") orelse text.len;
    return text[0..end];
}

/// `dis2000` spelling of an encoding it does not recognise as an instruction.
fn isInvalid(text: []const u8) bool {
    return std.mem.eql(u8, mnemonicOf(text), ".word");
}

/// Flag-list operands (`SETC SXM|OVM`, `SETFLG LVF=1,...`), one form per mnemonic.
const flag_mnemonics = [_][]const u8{ "SETC", "CLRC", "SETFLG", "SAVE", "RESTORE", "MOVST0" };

const conditions = [_][]const u8{
    "NEQ", "EQ",  "GT",  "GEQ", "LT",  "LEQ", "HI",  "HIS", "LO", "LOS", "NOV", "OV",   "NTC",
    "TC",  "NBIO", "UNC", "GE",  "LE",  "TF",  "NTF", "LU",  "LV", "NLU", "NLV", "UNCF", "NC",
    "C",
};

/// Instruction form of a listing text: mnemonic and operand kinds, for both
/// halves of a parallel instruction.
fn formOf(arena: Allocator, text: []const u8) ![]const u8 {
    var form: std.ArrayList(u8) = .empty;
    var halves = std.mem.splitSequence(u8, text, "||");
    while (halves.next()) |raw_half| {
        const half = std.mem.trim(u8, raw_half, " ");
        if (form.items.len > 0) try form.appendSlice(arena, " || ");
        const mnemonic = mnemonicOf(half);
        try form.appendSlice(arena, mnemonic);
        const operands = std.mem.trim(u8, half[mnemonic.len..], " ");
        if (operands.len == 0) continue;
        if (isOneOf(mnemonic, &flag_mnemonics)) {
            try form.appendSlice(arena, " flags");
            continue;
        }
        var it = std.mem.splitScalar(u8, operands, ',');
        var sep: []const u8 = " ";
        while (it.next()) |operand| : (sep = ",") {
            try form.appendSlice(arena, sep);
            try form.appendSlice(arena, try operandKind(arena, std.mem.trim(u8, operand, " ")));
        }
    }
    return form.items;
}

fn operandKind(arena: Allocator, operand: []const u8) ![]const u8 {
    // An empty operand is a register-mode `loc` dis2000 prints without name (`MOVL P,`).
    if (operand.len == 0) return "loc";
    if (std.mem.indexOf(u8, operand, "<<")) |shift| {
        const head = std.mem.trimEnd(u8, operand[0..shift], " ");
        return std.mem.concat(arena, u8, &.{ try operandKind(arena, head), " << s" });
    }
    const c = operand[0];
    if (c == '#') return "#imm";
    if (std.mem.startsWith(u8, operand, "*(0:")) return "loc";
    if (std.mem.startsWith(u8, operand, "*(")) return "*(PA)";
    if (std.mem.eql(u8, operand, "*AL")) return "*AL";
    if (c == '*' or c == '@') return "loc";
    if (isOneOf(operand, &conditions)) return "COND";
    if (std.mem.eql(u8, operand, "AH") or std.mem.eql(u8, operand, "AL")) return "AX";
    if (std.mem.startsWith(u8, operand, "AH.") or std.mem.startsWith(u8, operand, "AL.")) {
        return std.mem.concat(arena, u8, &.{ "AX", operand[2..] });
    }
    if (std.mem.startsWith(u8, operand, "0x") or std.ascii.isDigit(c) or c == '-' or c == '$' or
        isa_text.hasLowercase(operand)) return "addr";
    // Register numbers: XAR4 -> XARn, AR1-- -> ARn--, R2H -> RnH, VR3 -> VRn, ARP5 -> ARPn.
    var kind: std.ArrayList(u8) = .empty;
    var prev_digit = false;
    for (operand) |ch| {
        if (std.ascii.isDigit(ch)) {
            if (!prev_digit) try kind.append(arena, 'n');
            prev_digit = true;
        } else {
            try kind.append(arena, ch);
            prev_digit = false;
        }
    }
    return kind.items;
}

const tmu0_mnemonics = [_][]const u8{ "SINPUF32", "COSPUF32", "ATANPUF32", "QUADF32", "DIV2PIF32", "MPY2PIF32", "DIVF32", "SQRTF32" };
const tmu1_mnemonics = [_][]const u8{ "IEXP2F32", "LOG2F32" };

/// ISA extension of an encoding, from its mnemonic and operands.
fn extensionOf(w0: u16, form: []const u8) Ext {
    const mnemonic = mnemonicOf(form);
    // VSTATUS holds CRCMSGFLIP on CRC-only units (VCRC), the rest of its bits on VCU2.
    if (std.mem.indexOf(u8, form, "CRC") != null or std.mem.indexOf(u8, form, "VSTATUS") != null) return .vcrc;
    // `MOVL *(0:16bit),loc32` and `MOVL loc32,*(0:16bit)`, spelled VMOV32 by dis2000 with VCU support on.
    if (w0 >> 8 == 0xBD or w0 >> 8 == 0xBF) return .c28x;
    if (mnemonic[0] == 'V' or std.mem.startsWith(u8, mnemonic, "A_V")) return .vcu;
    if (isOneOf(mnemonic, &tmu0_mnemonics)) return .tmu0;
    if (isOneOf(mnemonic, &tmu1_mnemonics)) return .tmu1;
    const f64_name = std.mem.indexOf(u8, mnemonic, "F64") != null;
    if (!f64_name and (std.mem.indexOf(u8, mnemonic, "DIV") != null or std.mem.startsWith(u8, mnemonic, "SUBC4UI32") or
        std.mem.startsWith(u8, mnemonic, "SUBC2UI64"))) return .idiv;
    // FPU64 registers are `Rn` (64-bit) and `RnL` (low half); FPU32 ones `RnH`.
    if (f64_name or std.mem.eql(u8, mnemonic, "MOV64") or hasOperand(form, "Rn") or hasOperand(form, "RnL")) return .fpu64;
    if (w0 >> 12 == 0xE or hasOperand(form, "RnH") or std.mem.indexOf(u8, form, "STF") != null) return .fpu32;
    return .c28x;
}

fn hasOperand(form: []const u8, kind: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, form, " ,|");
    _ = it.next();
    while (it.next()) |operand| if (std.mem.eql(u8, operand, kind)) return true;
    return false;
}

fn writeReport(arena: Allocator, out: *Io.Writer, stages: []const Stage, encodings: []const []const Encoding) !void {
    var forms: std.StringArrayHashMapUnmanaged(Form) = .empty;
    // Encodings dis2000 rejects that decode as an instruction, per first word and decoded operation.
    const InvalidKey = struct { w0: u16, op: decode.Op };
    const InvalidStats = struct { count: u32, w1: u16 };
    var accepted_invalid: std.AutoArrayHashMapUnmanaged(InvalidKey, InvalidStats) = .empty;
    var invalid_total: u32 = 0;
    var total: usize = 0;
    for (encodings) |stage_encodings| for (stage_encodings) |e| {
        total += 1;
        const decoded = decode.decode(e.w0, e.w1);
        if (isInvalid(e.text)) {
            if (decoded) |d| {
                const stats = try accepted_invalid.getOrPutValue(arena, .{ .w0 = e.w0, .op = d.op }, .{ .count = 0, .w1 = e.w1 });
                stats.value_ptr.count += 1;
                invalid_total += 1;
            }
            continue;
        }
        const text_form = try formOf(arena, e.text);
        const ext = extensionOf(e.w0, text_form);
        // Excluded forms kept apart from supported ones of the same spelling (dis2000's VMOV32).
        const form = if (ext == .vcu) try std.mem.concat(arena, u8, &.{ text_form, " (VCU)" }) else text_form;
        const entry = try forms.getOrPut(arena, form);
        if (!entry.found_existing) entry.value_ptr.* = .{ .ext = ext, .example = e };
        entry.value_ptr.total += 1;
        if (decoded) |d| {
            if (d.size == e.size and std.mem.eql(u8, d.op.mnemonic(), mnemonicOf(e.text))) entry.value_ptr.decoded += 1;
        }
    };
    forms.sort(struct {
        keys: []const []const u8,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return std.mem.lessThan(u8, ctx.keys[a], ctx.keys[b]);
        }
    }{ .keys = forms.keys() });

    // Per-extension totals; a mnemonic is covered when all its forms are.
    var totals: std.EnumArray(Ext, Totals) = .initFill(.{});
    const MnemonicStats = struct { forms: u32 = 0, covered: u32 = 0, any: bool = false };
    var mnemonics: std.StringArrayHashMapUnmanaged(MnemonicStats) = .empty;
    for (forms.keys(), forms.values()) |key, form| {
        const t = totals.getPtr(form.ext);
        t.forms += 1;
        switch (form.status()) {
            .covered => t.covered += 1,
            .partial => t.partial += 1,
            .gap => {},
        }
        const m_key = try std.mem.concat(arena, u8, &.{ @tagName(form.ext), " ", mnemonicOf(key) });
        const m = try mnemonics.getOrPutValue(arena, m_key, .{});
        m.value_ptr.forms += 1;
        m.value_ptr.covered += @intFromBool(form.status() == .covered);
        m.value_ptr.any = m.value_ptr.any or form.decoded > 0;
    }
    for (mnemonics.keys(), mnemonics.values()) |key, m| {
        const ext = std.meta.stringToEnum(Ext, mnemonicOf(key)).?;
        const t = totals.getPtr(ext);
        t.mnemonics += 1;
        t.mnemonics_covered += @intFromBool(m.covered == m.forms);
        t.mnemonics_any += @intFromBool(m.any);
    }

    try out.writeAll("# ISA sweep\n\n");
    try out.print("{d} encodings swept:", .{total});
    for (stages, 0..) |stage, i| try out.print("{s} {s} {d}", .{ if (i == 0) "" else ",", stage.name, stage.count() });
    try out.writeAll(". A form is covered when `decode` matches `dis2000` (mnemonic and size) on all its encodings.\n");

    try out.writeAll("\n## Devices\n\n| Device | Forms | Covered | Partial | Mnemonics | Covered |\n|---|---:|---:|---:|---:|---:|\n");
    for (devices) |device| {
        var t: Totals = .{};
        for (device.exts) |ext| t.add(totals.get(ext));
        try out.print("| {s} | {d} | {d} ({d:.1} %) | {d} | {d} | {d} ({d:.1} %) |\n", .{
            device.name,     t.forms,       t.covered, percent(t.covered, t.forms), t.partial, t.mnemonics,
            t.mnemonics_covered, percent(t.mnemonics_covered, t.mnemonics),
        });
    }

    try out.writeAll("\n## Extensions\n\n| Extension | Forms | Covered | Partial | Mnemonics | Covered | Decoded in part |\n|---|---:|---:|---:|---:|---:|---:|\n");
    for (std.enums.values(Ext)) |ext| {
        const t = totals.get(ext);
        try out.print("| {s} | {d} | {d} | {d} | {d} | {d} | {d} |\n", .{
            ext.label(), t.forms, t.covered, t.partial, t.mnemonics, t.mnemonics_covered, t.mnemonics_any,
        });
    }

    try writeModes(arena, out, encodings[0]);
    try writeSemantic(arena, out, &forms);

    try out.writeAll("\n## Gaps\n\nForms not or partly decoded, VCU0/VCU2 left out.\n");
    for (std.enums.values(Ext)) |ext| {
        if (ext == .vcu) continue;
        var header = false;
        for (forms.keys(), forms.values()) |key, form| {
            if (form.ext != ext or form.status() == .covered) continue;
            if (!header) {
                try out.print("\n### {s}\n\n| Form | Status | Encodings | Example |\n|---|---|---:|---|\n", .{ext.label()});
                header = true;
            }
            try out.print("| `{s}` | {s} | {d}/{d} | `{x:0>4} {x:0>4}` `{s}` |\n", .{
                try escapeCell(arena, key), @tagName(form.status()), form.decoded, form.total,
                form.example.w0,        form.example.w1, try escapeCell(arena, form.example.text),
            });
        }
    }

    try out.print("\n## Invalid encodings accepted by the decoder\n\n{d} encodings `dis2000` rejects decode as an instruction.\n\n", .{invalid_total});
    if (invalid_total > 0) {
        try out.writeAll("| First word | Decoded as | Encodings | Example |\n|---|---|---:|---|\n");
        for (accepted_invalid.keys(), accepted_invalid.values()) |key, stats| {
            try out.print("| `{x:0>4}` | `{s}` | {d} | `{x:0>4} {x:0>4}` |\n", .{ key.w0, @tagName(key.op), stats.count, key.w0, stats.w1 });
        }
    }
}

/// Semantic table coverage: entries naming no swept form, and decoded forms (VCU0/VCU2 left out) without an entry.
fn writeSemantic(arena: Allocator, out: *Io.Writer, forms: *const std.StringArrayHashMapUnmanaged(Form)) !void {
    var tested: std.StringArrayHashMapUnmanaged(void) = .empty;
    var unknown: std.ArrayList([]const u8) = .empty;
    for (semantic.entries) |entry| {
        try tested.put(arena, entry.form, {});
        if (!forms.contains(entry.form)) try unknown.append(arena, entry.form);
    }

    var rows: Io.Writer.Allocating = .init(arena);
    var missing: Io.Writer.Allocating = .init(arena);
    var decoded_total: u32 = 0;
    var tested_total: u32 = 0;
    for (std.enums.values(Ext)) |ext| {
        if (ext == .vcu) continue;
        var ext_decoded: u32 = 0;
        var ext_tested: u32 = 0;
        for (forms.keys(), forms.values()) |key, form| {
            if (form.ext != ext or form.decoded == 0) continue;
            ext_decoded += 1;
            if (tested.contains(key)) {
                ext_tested += 1;
            } else {
                try missing.writer.print("- `{s}`: `{x:0>4} {x:0>4}` `{s}`\n", .{
                    try escapeCell(arena, key), form.example.w0, form.example.w1, try escapeCell(arena, form.example.text),
                });
            }
        }
        decoded_total += ext_decoded;
        tested_total += ext_tested;
        try rows.writer.print("| {s} | {d} | {d} | {d} |\n", .{ ext.label(), ext_decoded, ext_tested, ext_decoded - ext_tested });
    }

    try out.print("\n## Semantic table\n\n{d} entries in `tools/isa_semantic_table.zig`, executed by `zig build test`. {d} of {d} decoded forms have one.\n\n", .{ semantic.entries.len, tested_total, decoded_total });
    try out.writeAll("| Extension | Decoded forms | With entry | Missing |\n|---|---:|---:|---:|\n");
    try out.writeAll(rows.written());
    if (unknown.items.len > 0) {
        try out.writeAll("\nEntries naming no swept form:\n\n");
        for (unknown.items) |form| try out.print("- `{s}`\n", .{form});
    }
    try out.writeAll("\nDecoded forms without an entry:\n\n");
    try out.writeAll(missing.written());
}

/// Addressing modes of the `loc` field, from the 256 encodings of `MOV AL,loc16` (0x92xx).
fn writeModes(arena: Allocator, out: *Io.Writer, first_word: []const Encoding) !void {
    const Mode = struct { encodings: u32 = 0, supported: bool };
    var modes: std.StringArrayHashMapUnmanaged(Mode) = .empty;
    var supported_encodings: u32 = 0;
    for (first_word[0x9200..0x9300]) |e| {
        const comma = std.mem.indexOfScalar(u8, e.text, ',') orelse return error.UnexpectedListing;
        const operand = std.mem.trim(u8, e.text[comma + 1 ..], " ");
        const mode = (try isa_text.canonicalOperand(arena, operand)).text;
        const supported = isa_text.isSupportedMode(mode);
        const entry = try modes.getOrPutValue(arena, mode, .{ .supported = supported });
        entry.value_ptr.encodings += 1;
        supported_encodings += @intFromBool(supported);
    }
    var supported_modes: u32 = 0;
    for (modes.values()) |m| supported_modes += @intFromBool(m.supported);
    try out.print("\n## Addressing modes (`loc` field, AMODE = 0)\n\n{d}/256 encodings, {d}/{d} modes resolved by the CPU.\n\n", .{
        supported_encodings, supported_modes, modes.count(),
    });
    try out.writeAll("| Mode | Encodings | Supported |\n|---|---:|---|\n");
    for (modes.keys(), modes.values()) |mode, m| {
        try out.print("| `{s}` | {d} | {s} |\n", .{ mode, m.encodings, if (m.supported) "yes" else "**no**" });
    }
}

fn percent(part: u32, whole: u32) f64 {
    if (whole == 0) return 0;
    return 100.0 * @as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(whole));
}

/// Escapes the `|` of parallel instructions and flag lists, which would otherwise split a Markdown table cell.
fn escapeCell(arena: Allocator, text: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, arena, text, "|", "\\|");
}

test {
    _ = isa_text;
}

test "instruction forms" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "MOV AL, @0x0", "MOV AX,loc" },
        .{ "MOVL ACC, *-SP[4]", "MOVL ACC,loc" },
        .{ "MOV *+XAR4[0], ACC << 3", "MOV loc,ACC << s" },
        .{ "BANZ 0x000004, AR3--", "BANZ addr,ARn--" },
        .{ "SETC SXM|OVM", "SETC flags" },
        .{ "MOVB @AL, AH.MSB", "MOVB loc,AX.MSB" },
        .{ "B 0x000010, NEQ", "B addr,COND" },
        .{ "MPYF32 R0H, R1H, R2H || MOV32 @0x0, R3H", "MPYF32 RnH,RnH,RnH || MOV32 loc,RnH" },
        .{ "ADDF64 R0, R1, R2", "ADDF64 Rn,Rn,Rn" },
        .{ "XPREAD @0x0, *(0x0000)", "XPREAD loc,*(PA)" },
        .{ "MOVL P,", "MOVL P,loc" },
    };
    for (cases) |case| try t.expectEqualStrings(case[1], try formOf(arena, case[0]));
}

test "extensions" {
    const t = std.testing;
    try t.expectEqual(Ext.c28x, extensionOf(0x9200, "MOV AX,loc"));
    try t.expectEqual(Ext.fpu32, extensionOf(0xE700, "MPYF32 RnH,RnH,RnH"));
    try t.expectEqual(Ext.fpu64, extensionOf(0xE700, "ADDF64 Rn,Rn,Rn"));
    try t.expectEqual(Ext.fpu64, extensionOf(0xE200, "MOV32 RnL,loc"));
    try t.expectEqual(Ext.tmu0, extensionOf(0xE200, "SINPUF32 RnH,RnH"));
    try t.expectEqual(Ext.tmu1, extensionOf(0xE200, "LOG2F32 RnH,RnH"));
    try t.expectEqual(Ext.idiv, extensionOf(0xE500, "ABSI32DIV32 ACC,XARn,loc"));
    try t.expectEqual(Ext.tmu0, extensionOf(0xE200, "DIVF32 RnH,RnH,RnH"));
    try t.expectEqual(Ext.vcrc, extensionOf(0xE200, "VCRC32L_1 loc"));
    try t.expectEqual(Ext.vcrc, extensionOf(0xE200, "VMOV32 loc,VCRC"));
    try t.expectEqual(Ext.vcu, extensionOf(0xE200, "VCMPY VRn,VRn,VRn,VRn"));
    try t.expectEqual(Ext.c28x, extensionOf(0xBD00, "VMOV32 loc,loc"));
}
