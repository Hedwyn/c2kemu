//! Disassembler check: instruction text of `src/disasm.zig` against `dis2000`.
//!
//! The debugger shows code with `disasm.zig`. This tool disassembles the
//! encodings swept by `zig build isa-sweep` (its `.obj` files) with `dis2000`
//! and with `disasm.zig`, and reports, per operation, the encodings whose text
//! differs (blanks after commas ignored). Encodings the decoder rejects or
//! decodes as another instruction are left to the ISA sweep. Branch targets are
//! printed as `dis2000` does (relative offsets, no symbols).
//!
//! Usage: `zig build disasm-check [-- --cgt <dir>] [--work <dir>] [--examples <n>]`.
//! Run `zig build isa-sweep` first: it writes the objects to `zig-out/isa-sweep`.
//! `--examples <n>` lists `n` reference texts per operation instead.
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const disasm = @import("disasm");

const decode = disasm.decode;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const objects = [_][]const u8{ "first_word", "first_word_retry", "xar7_second_word", "second_word", "sub_opcode" };

const Options = struct {
    cgt: []const u8,
    work: []const u8,
    examples: ?usize = null,
};

const Encoding = struct {
    w0: u16,
    w1: u16,
    size: u2,
    text: []const u8,
};

const Mismatch = struct { w0: u16, w1: u16, expected: []const u8, got: []const u8 };

const OpReport = struct {
    total: u32 = 0,
    mismatched: u32 = 0,
    samples: std.ArrayList(Mismatch) = .empty,
    texts: std.StringArrayHashMapUnmanaged(void) = .empty,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var out_buffer: [4096]u8 = undefined;
    var out_file_writer: Io.File.Writer = .init(.stdout(), io, &out_buffer);
    const out = &out_file_writer.interface;
    const options = try parseArgs(arena, init);

    var reports: [@typeInfo(decode.Op).@"enum".field_names.len]OpReport = @splat(.{});
    var text: Io.Writer.Allocating = .init(arena);
    for (objects) |name| {
        const obj_path = try std.fmt.allocPrint(arena, "{s}/{s}.obj", .{ options.work, name });
        const dis2000 = try std.fs.path.join(arena, &.{ options.cgt, "bin", "dis2000" });
        const result = try std.process.run(arena, io, .{ .argv = &.{ dis2000, "-i", "-r", "-q", obj_path } });
        if (!result.term.success()) {
            std.log.err("dis2000 {s} failed (run `zig build isa-sweep` first): {s}", .{ obj_path, result.stderr });
            return error.ToolFailed;
        }
        for (try parseListing(arena, result.stdout)) |e| {
            const instr = decode.decode(e.w0, e.w1) orelse continue;
            if (instr.size != e.size) continue;
            if (!std.mem.eql(u8, mnemonicOf(e.text), instr.op.mnemonic())) continue;
            const report = &reports[@intFromEnum(instr.op)];
            report.total += 1;
            if (options.examples) |n| {
                if (report.texts.count() < n) try report.texts.put(arena, e.text, {});
                continue;
            }
            text.clearRetainingCapacity();
            try disasm.write(&text.writer, instr, .{});
            const got = try normalize(arena, text.written());
            if (std.mem.eql(u8, got, e.text)) continue;
            report.mismatched += 1;
            if (report.samples.items.len < 4) try report.samples.append(arena, .{
                .w0 = e.w0,
                .w1 = e.w1,
                .expected = e.text,
                .got = try arena.dupe(u8, got),
            });
        }
    }

    var total: u64 = 0;
    var mismatched: u64 = 0;
    var ops_mismatched: u32 = 0;
    for (&reports, 0..) |*report, i| {
        const op: decode.Op = @enumFromInt(i);
        total += report.total;
        mismatched += report.mismatched;
        if (options.examples != null) {
            if (report.total == 0) continue;
            try out.print("{t}:", .{op});
            for (report.texts.keys()) |t| try out.print(" `{s}`", .{t});
            try out.writeAll("\n");
            continue;
        }
        if (report.mismatched == 0) continue;
        ops_mismatched += 1;
        try out.print("{t}: {d} / {d}\n", .{ op, report.mismatched, report.total });
        for (report.samples.items) |m| try out.print("    {x:0>4} {x:0>4}  `{s}`  got `{s}`\n", .{ m.w0, m.w1, m.expected, m.got });
    }
    try out.print("\n{d} / {d} encodings differ, {d} operations\n", .{ mismatched, total, ops_mismatched });
    try out.flush();
}

fn parseArgs(arena: Allocator, init: std.process.Init) !Options {
    const args = try init.minimal.args.toSlice(arena);
    const home = init.environ_map.get("HOME") orelse "";
    var options: Options = .{
        .cgt = try std.fs.path.join(arena, &.{ home, "ti", "ti-cgt-c2000_22.6.1.LTS" }),
        .work = "zig-out/isa-sweep",
    };
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        const arg = args[i];
        if (i + 1 >= args.len) return error.MissingOptionValue;
        if (std.mem.eql(u8, arg, "--cgt")) {
            options.cgt = args[i + 1];
        } else if (std.mem.eql(u8, arg, "--work")) {
            options.work = args[i + 1];
        } else if (std.mem.eql(u8, arg, "--examples")) {
            options.examples = try std.fmt.parseInt(usize, args[i + 1], 10);
        } else return error.UnknownOption;
    }
    return options;
}

/// Instruction lines are `<addr>   <word>   <text>`; the second word of a
/// two-word instruction has no text; `||` lines continue the previous
/// instruction.
fn parseListing(arena: Allocator, listing: []const u8) ![]Encoding {
    const Line = struct { word: u16, text: ?[]const u8 };
    var lines: std.ArrayList(Line) = .empty;
    var it = std.mem.splitScalar(u8, listing, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "||")) {
            if (lines.items.len == 0) continue;
            const last = &lines.items[lines.items.len - 1];
            const head = last.text orelse continue;
            last.text = try std.mem.concat(arena, u8, &.{ head, "||", trimmed[2..] });
            continue;
        }
        if (line.len < 15 or line[8] != ' ') continue;
        _ = std.fmt.parseInt(usize, line[0..8], 16) catch continue;
        const word = std.fmt.parseInt(u16, line[11..15], 16) catch continue;
        const text = std.mem.trim(u8, line[15..], " \t\r");
        try lines.append(arena, .{ .word = word, .text = if (text.len == 0) null else text });
    }
    var encodings: std.ArrayList(Encoding) = .empty;
    for (lines.items, 0..) |line, i| {
        const text = line.text orelse continue;
        const next: ?Line = if (i + 1 < lines.items.len) lines.items[i + 1] else null;
        try encodings.append(arena, .{
            .w0 = line.word,
            .w1 = if (next) |n| n.word else 0,
            .size = if (next != null and next.?.text == null) 2 else 1,
            .text = try normalize(arena, text),
        });
    }
    return encodings.items;
}

/// Blanks collapsed to one, none after commas or around `||`.
fn normalize(arena: Allocator, text: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r");
    while (tokens.next()) |token| {
        if (result.items.len > 0) {
            const last = result.items[result.items.len - 1];
            if (last != ',' and last != '|' and token[0] != '|' and token[0] != ',') try result.append(arena, ' ');
        }
        try result.appendSlice(arena, token);
    }
    return result.items;
}

fn mnemonicOf(text: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, text, " |") orelse text.len;
    return text[0..end];
}
