//! C28x disassembler: the text of decoded instructions, for the debugger
//! (`disassemble` requests, instruction breakpoints).
//!
//! Instructions are written in TI syntax, as `dis2000` prints them: same
//! mnemonics, operand order and addressing mode spelling, so that listings
//! from the TI tools and the debugger read the same. Two differences when the
//! instruction address is known (`Options.pc`): branch and call targets are
//! absolute addresses instead of offsets, and they are named after the
//! function or label at that address when a `Symbolizer` is given.
//! `zig build disasm-check` compares the text with `dis2000` over the whole
//! encoding space.
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
pub const decode = @import("decode.zig");

const Instruction = decode.Instruction;
const Op = decode.Op;
const Writer = std.Io.Writer;

/// Names code addresses (branch targets).
pub const Symbolizer = struct {
    ctx: *const anyopaque,
    /// Writes the name of `addr` (`main`, `loop+0x4`); false when it has none
    /// (nothing written).
    name: *const fn (ctx: *const anyopaque, w: *Writer, addr: u32) Writer.Error!bool,
};

pub const Options = struct {
    /// Address of the instruction: branch targets become absolute. Null:
    /// offsets, as `dis2000` prints them.
    pc: ?u32 = null,
    symbolizer: ?Symbolizer = null,
};

/// Writes `instr` in TI syntax: mnemonic, a blank, operands separated by
/// `,`. Parallel instructions are joined by ` || `.
pub fn write(w: *Writer, instr: Instruction, options: Options) Writer.Error!void {
    const f: Formatter = .{ .w = w, .instr = instr, .options = options };
    try f.instruction();
}

/// Branch target of a branch or call at `pc`, null for other instructions
/// (and for computed targets: `LB *XAR7`, `LCR *XARn`, returns).
pub fn branchTarget(instr: Instruction, pc: u32) ?u32 {
    const mask: u32 = 0x3F_FFFF;
    return switch (instr.op) {
        .lb_imm22, .lcr_imm22, .lc_imm22, .ffc_imm22 => instr.imm,
        .b_cond, .bf_cond, .banz, .bar => (pc +% @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(instr.imm)))))))) & mask,
        .sb_cond, .sbf_cond => (pc +% @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(instr.imm)))))))) & mask,
        // Program memory addresses of the C2xLP flow instructions: high 64K.
        .xb_pma_arpn, .xb_pma_cond, .xcall_pma_arpn, .xcall_pma_cond, .xbanz, .xbanz_arpn => 0x3F_0000 | instr.imm,
        else => null,
    };
}

/// Condition codes of the integer instructions.
const conditions = [16][]const u8{
    "NEQ", "EQ", "GT", "GEQ", "LT", "LEQ", "HI", "HIS", "LO", "LOS", "NOV", "OV", "NTC", "TC", "NBIO", "UNC",
};

/// Condition codes of the FPU instructions (CNDF); `dis2000` prints nothing for
/// the reserved codes 6 to 9.
const fpu_conditions = [16][]const u8{
    "NEQ", "EQ", "GT", "GEQ", "LT", "LEQ", "", "", "", "", "TF", "NTF", "LU", "LV", "UNC", "UNCF",
};

/// ST0 / ST1 bits of `SETC` / `CLRC` (low byte of the opcode).
const mode_flags = [8][]const u8{ "SXM", "OVM", "TC", "C", "INTM", "DBGM", "PAGE0", "VMAP" };

/// STF flags of `SETFLG` / `SAVE`, bit order of the mask.
const setflg_flags = [_][]const u8{ "LVF", "LUF", "NF", "ZF", "NI", "ZI", "TF", "RNDQ16", "RNDQ32", "RNDF32", "RNDF64" };

/// ST0 flags `MOVST0` loads from STF, bit order of the mask.
const movst0_flags = [_][]const u8{ "LVF", "LUF", "NF", "NI", "ZF", "ZI", "CI", "TF" };

const Formatter = struct {
    w: *Writer,
    instr: Instruction,
    options: Options,

    fn instruction(f: Formatter) Writer.Error!void {
        const i = f.instr;
        try f.w.writeAll(i.op.mnemonic());
        const text = template(i.op);
        if (text.len == 0) return special(f);
        try f.w.writeByte(' ');
        try f.expand(text);
    }

    /// Expands `{field}` placeholders of `text`; other characters are copied.
    fn expand(f: Formatter, text: []const u8) Writer.Error!void {
        var k: usize = 0;
        while (k < text.len) {
            if (text[k] != '{') {
                try f.w.writeByte(text[k]);
                k += 1;
                continue;
            }
            const end = std.mem.indexOfScalarPos(u8, text, k, '}').?;
            try f.field(text[k + 1 .. end]);
            k = end + 1;
        }
    }

    fn field(f: Formatter, name: []const u8) Writer.Error!void {
        const i = f.instr;
        const w = f.w;
        const eql = std.mem.eql;
        if (eql(u8, name, "l16")) return loc(w, i.loc, .w16);
        if (eql(u8, name, "l32")) return loc(w, i.loc, .w32);
        // Register modes named as the other width, as `dis2000` does for a few
        // FPU and VCRC moves.
        if (eql(u8, name, "l16x")) return loc(w, i.loc, .w32);
        if (eql(u8, name, "l32a")) return loc(w, i.loc, .w16);
        if (eql(u8, name, "ax")) return w.writeAll(if (i.reg == 0) "AL" else "AH");
        if (eql(u8, name, "ar")) return w.print("AR{d}", .{i.reg});
        if (eql(u8, name, "arm1")) return w.print("{d}", .{@as(u4, i.reg) + 1});
        if (eql(u8, name, "reg")) return w.print("{d}", .{i.reg});
        if (eql(u8, name, "reg2")) return w.print("{d}", .{i.reg2});
        if (eql(u8, name, "xar")) return w.print("XAR{d}", .{i.reg});
        if (eql(u8, name, "ra")) return w.print("R{d}H", .{i.reg});
        if (eql(u8, name, "rb")) return w.print("R{d}H", .{i.reg2});
        if (eql(u8, name, "rc")) return w.print("R{d}H", .{i.reg3});
        if (eql(u8, name, "rd")) return w.print("R{d}H", .{i.reg4});
        if (eql(u8, name, "ral")) return w.print("R{d}L", .{i.reg});
        if (eql(u8, name, "rbl")) return w.print("R{d}L", .{i.reg2});
        if (eql(u8, name, "da")) return w.print("R{d}", .{i.reg});
        if (eql(u8, name, "db")) return w.print("R{d}", .{i.reg2});
        if (eql(u8, name, "dc")) return w.print("R{d}", .{i.reg3});
        if (eql(u8, name, "dd")) return w.print("R{d}", .{i.reg4});
        if (eql(u8, name, "re")) return w.print("R{d}H", .{i.imm & 7});
        if (eql(u8, name, "rf")) return w.print("R{d}H", .{(i.imm >> 3) & 7});
        if (eql(u8, name, "de")) return w.print("R{d}", .{i.imm & 7});
        if (eql(u8, name, "df")) return w.print("R{d}", .{(i.imm >> 3) & 7});
        if (eql(u8, name, "incdec")) return w.writeAll(if (i.imm == 1) "++" else "--");
        if (eql(u8, name, "cond")) return w.writeAll(conditions[i.cond]);
        if (eql(u8, name, "cndf")) return w.writeAll(fpu_conditions[i.cond]);
        if (eql(u8, name, "u")) return w.print("{d}", .{i.imm});
        if (eql(u8, name, "s8")) return w.print("{d}", .{@as(i8, @bitCast(@as(u8, @truncate(i.imm))))});
        if (eql(u8, name, "s16")) return w.print("{d}", .{@as(i16, @bitCast(@as(u16, @truncate(i.imm))))});
        if (eql(u8, name, "x")) return w.print("0x{x}", .{i.imm});
        if (eql(u8, name, "x2")) return w.print("0x{x:0>2}", .{i.imm});
        if (eql(u8, name, "x4")) return w.print("0x{x:0>4}", .{i.imm});
        if (eql(u8, name, "x6")) return w.print("0x{x:0>6}", .{i.imm});
        // XAR6 / XAR7 (own opcodes) with two digits, XAR0..5 without.
        if (eql(u8, name, "xb")) return if (i.reg >= 6) w.print("0x{x:0>2}", .{i.imm}) else w.print("0x{x}", .{i.imm});
        if (eql(u8, name, "sh")) return w.print("{d}", .{i.shift});
        // `#imm << shift`: decimal without shift, hex with.
        if (eql(u8, name, "ishift")) {
            if (i.shift == 0) return w.print("#{d}", .{i.imm});
            return w.print("#0x{x} << {d}", .{ i.imm, i.shift });
        }
        if (eql(u8, name, "lshift")) {
            if (i.shift != 0) try w.print(" << {d}", .{i.shift});
            return;
        }
        if (eql(u8, name, "xshift")) {
            if (i.shift == 16) return w.print("#0x{x:0>4} << 16", .{i.imm});
            try w.print("#0x{x}", .{i.imm});
            if (i.shift != 0) try w.print(" << {d}", .{i.shift});
            return;
        }
        if (eql(u8, name, "target")) return f.target();
        unreachable;
    }

    /// Branch or call target: absolute (named when possible) when the
    /// instruction address is known, else as `dis2000` prints it.
    fn target(f: Formatter) Writer.Error!void {
        const i = f.instr;
        const w = f.w;
        if (f.options.pc) |pc| {
            const addr = branchTarget(i, pc).?;
            if (f.options.symbolizer) |s| if (try s.name(s.ctx, w, addr)) return;
            return w.print("0x{x:0>6}", .{addr});
        }
        return switch (i.op) {
            .lb_imm22, .lcr_imm22, .lc_imm22, .ffc_imm22 => w.print("0x{x:0>6}", .{i.imm}),
            .sb_cond, .sbf_cond => w.print("{d}", .{@as(i8, @bitCast(@as(u8, @truncate(i.imm))))}),
            .xb_pma_arpn, .xb_pma_cond, .xcall_pma_arpn, .xcall_pma_cond, .xbanz, .xbanz_arpn => w.print("0x{x:0>4}", .{i.imm}),
            else => w.print("{d}", .{@as(i16, @bitCast(@as(u16, @truncate(i.imm))))}),
        };
    }

    /// Operations whose operands do not fit a template.
    fn special(f: Formatter) Writer.Error!void {
        const i = f.instr;
        const w = f.w;
        switch (i.op) {
            .setc_mode, .clrc_mode => {
                try w.writeByte(' ');
                try flagList(w, &mode_flags, i.imm, "|", "0");
            },
            .setc_st1, .clrc_st1 => try w.writeAll(switch (i.imm) {
                decode.st1_amode => " AMODE",
                decode.st1_objmode => " OBJMODE",
                decode.st1_cnf => " CNF",
                decode.st1_m0m1map => " M0M1MAP",
                else => " XF",
            }),
            .movst0 => {
                try w.writeByte(' ');
                try flagList(w, &movst0_flags, i.imm, ",", "#0");
            },
            .setflg, .save => {
                const mask = i.imm >> 16;
                var first = true;
                for (setflg_flags, 0..) |name, bit| {
                    if (mask >> @intCast(bit) & 1 == 0) continue;
                    try w.writeAll(if (first) " " else ",");
                    first = false;
                    try w.print("{s}={d}", .{ name, i.imm >> @intCast(bit) & 1 });
                }
            },
            .intr => switch (i.imm) {
                decode.nmi_vector => try w.writeAll(" NMI"),
                decode.emuint_vector => try w.writeAll(" EMU"),
                15 => try w.writeAll(" DLOGINT"),
                16 => try w.writeAll(" RTOSINT"),
                else => try w.print(" INT{d}", .{i.imm}),
            },
            .spm => try w.writeAll(switch (i.imm) {
                0 => " #1",
                1 => " #0",
                else => |pm| switch (pm) {
                    2 => " #-1",
                    3 => " #-2",
                    4 => " #-3",
                    5 => " #-4",
                    6 => " #-5",
                    else => " #-6",
                },
            }),
            // `dis2000` names the register modes of XAR6 / XAR7 as 32-bit ones.
            .nop => if (i.loc != 0) {
                try w.writeByte(' ');
                try loc(w, i.loc, if (i.loc == 0xA6 or i.loc == 0xA7) .w32 else .w16);
            },
            .rptb_loc16 => {
                try w.print(" #$+{d},", .{i.imm + 2});
                try loc(w, i.loc, .w16);
            },
            .rptb_imm16 => try w.print(" #$+{d},#0x{x}", .{ (i.imm & 0x7F) + 2, i.imm >> 8 }),
            .norm_acc_arp => try w.print(" ACC,{s}", .{normStep(i.imm)}),
            .xbanz => {
                try w.writeByte(' ');
                try f.target();
                try w.print(",{s}", .{normStep(i.shift)});
            },
            .xbanz_arpn => {
                try w.writeByte(' ');
                try f.target();
                if (i.shift == @backingInt(decode.NormStep.none)) {
                    try w.print(",*ARP{d}", .{i.reg});
                } else {
                    try w.print(",{s},ARP{d}", .{ normStep(i.shift), i.reg });
                }
            },
            .vsetcrcsize => try w.print(" #{d}:#{d}", .{ i.imm & 0x1F, (i.imm >> 8) & 7 }),
            .mpyf64_mov32_load, .addf64_mov32_load, .subf64_mov32_load, .macf64_mov32_load => {
                const move: decode.ParallelMove64 = @bitCast(i.imm);
                try w.writeByte(' ');
                if (i.op == .macf64_mov32_load) try w.writeAll(if (move.r7) "R7,R6," else "R3,R2,");
                try w.print("R{d},R{d},R{d} || MOV32 R{d}{s},", .{ i.reg, i.reg2, i.reg3, i.reg4, if (move.low) "L" else "H" });
                try loc(w, i.loc, .w32);
            },
            .mpyf64_mov32_store, .addf64_mov32_store, .subf64_mov32_store => {
                const move: decode.ParallelMove64 = @bitCast(i.imm);
                try w.print(" R{d},R{d},R{d} || MOV32 ", .{ i.reg, i.reg2, i.reg3 });
                try loc(w, i.loc, .w32);
                try w.print(",R{d}{s}", .{ i.reg4, if (move.low) "L" else "H" });
            },
            .mov32_rah_reg, .mov32_ral_reg => {
                try w.print(" R{d}{s},", .{ i.reg, if (i.op == .mov32_rah_reg) "H" else "L" });
                try loc(w, i.loc, .w32);
            },
            .mov32_reg_rah, .mov32_reg_ral => {
                try w.writeByte(' ');
                try loc(w, i.loc, .w32);
                try w.print(",R{d}{s}", .{ i.reg, if (i.op == .mov32_reg_rah) "H" else "L" });
            },
            .mac_p_loc16_xar7, .dmac_loc32_xar7, .qmacl_loc32_xar7, .imacl_loc32_xar7 => {
                try w.writeAll(if (i.op == .dmac_loc32_xar7) " ACC:P," else " P,");
                try loc(w, i.loc, if (i.op == .mac_p_loc16_xar7) .w16 else .w32);
                try w.writeAll(if (i.reg == 1) ",*XAR7++" else ",*XAR7");
            },
            else => {},
        }
    }
};

fn normStep(step: u32) []const u8 {
    return switch (@as(decode.NormStep, @enumFromInt(@as(u3, @truncate(step))))) {
        .none => "*",
        .inc => "*++",
        .dec => "*--",
        .inc_ar0 => "*0++",
        .dec_ar0 => "*0--",
    };
}

/// `names[bit]` for each bit set in `mask`, joined by `sep`; `none` when no
/// bit is set.
fn flagList(w: *Writer, names: []const []const u8, mask: u32, sep: []const u8, none: []const u8) Writer.Error!void {
    var first = true;
    for (names, 0..) |name, bit| {
        if (mask >> @intCast(bit) & 1 == 0) continue;
        if (!first) try w.writeAll(sep);
        first = false;
        try w.writeAll(name);
    }
    if (first) try w.writeAll(none);
}

pub const Width = enum { w16, w32 };

/// Text of a loc16 / loc32 addressing-mode byte (AMODE = 0). `width` names
/// the register modes (`@ARn` / `@XARn`, `@AL` / `@ACC`...).
pub fn loc(w: *Writer, byte: u8, width: Width) Writer.Error!void {
    const n: u3 = @truncate(byte);
    switch (byte >> 6) {
        0b00 => return w.print("@0x{x}", .{byte & 0x3F}),
        0b01 => return w.print("*-SP[{d}]", .{byte & 0x3F}),
        0b11 => return w.print("*+XAR{d}[{d}]", .{ n, (byte >> 3) & 7 }),
        else => {},
    }
    switch (@as(u3, @truncate(byte >> 3))) {
        0b000 => try w.print("*XAR{d}++", .{n}),
        0b001 => try w.print("*--XAR{d}", .{n}),
        0b010 => try w.print("*+XAR{d}[AR0]", .{n}),
        0b011 => try w.print("*+XAR{d}[AR1]", .{n}),
        0b100 => try w.print("@{s}AR{d}", .{ if (width == .w32) "X" else "", n }),
        0b101 => try w.writeAll(switch (width) {
            .w16 => switch (n) {
                0 => "@AH",
                1 => "@AL",
                2 => "@PH",
                3 => "@PL",
                4 => "@T",
                5 => "@SP",
                6 => "*BR0++",
                7 => "*BR0--",
            },
            .w32 => switch (n) {
                0, 1 => "@ACC",
                2, 3 => "@P",
                4 => "@XT",
                // Not a valid 32-bit operand: `dis2000` prints nothing.
                5 => "",
                6 => "*BR0++",
                7 => "*BR0--",
            },
        }),
        0b110 => try w.print("*ARP{d}", .{n}),
        0b111 => try w.writeAll(switch (n) {
            0 => "*",
            1 => "*++",
            2 => "*--",
            3 => "*0++",
            4 => "*0--",
            5 => "*SP++",
            6 => "*--SP",
            7 => "*AR6%++",
        }),
    }
}

/// Operand template of `op`: `{field}` placeholders (see `Formatter.field`),
/// other characters copied. Empty for operations without operands and for
/// those `Formatter.special` writes.
fn template(op: Op) []const u8 {
    return switch (op) {
        .add_acc_imm16_shift, .mov_acc_imm16_shift, .sub_acc_imm16_shift => "ACC,{ishift}",
        .or_acc_imm16_shift, .and_acc_imm16_shift, .xor_acc_imm16_shift => "ACC,{xshift}",
        .addb_acc_imm8, .subb_acc_imm8, .movb_acc_imm8 => "ACC,#{u}",
        .addl_acc_loc32, .subl_acc_loc32, .cmpl_acc_loc32, .movl_acc_loc32, .addcl_acc_loc32, .subbl_acc_loc32, .subcul_acc_loc32, .addul_acc_loc32, .subul_acc_loc32, .maxl_acc_loc32, .minl_acc_loc32 => "ACC,{l32}",
        .subl_loc32_acc, .movl_loc32_acc, .addl_loc32_acc, .subrl_loc32_acc => "{l32},ACC",
        .addu_acc_loc16, .addcu_acc_loc16, .subu_acc_loc16, .subcu_acc_loc16, .movu_acc_loc16, .or_acc_loc16, .xor_acc_loc16, .and_acc_loc16, .zalr_acc_loc16, .sbbu_acc_loc16 => "ACC,{l16}",
        .mov_acc_loc16_shift, .add_acc_loc16_shift, .sub_acc_loc16_shift => "ACC,{l16}{lshift}",
        .mpyu_acc_t_loc16, .mpy_acc_t_loc16, .mpyxu_acc_t_loc16 => "ACC,T,{l16}",
        .lsl_acc_imm, .sfr_acc_imm => "ACC,{sh}",
        .lsll_acc_t, .lsrl_acc_t, .asrl_acc_t, .lsl_acc_t, .sfr_acc_t => "ACC,T",
        .neg_acc, .not_acc, .sat_acc, .test_acc, .abs_acc, .abstc_acc, .negtc_acc, .csb_acc, .rol_acc, .ror_acc => "ACC",
        .norm_acc_xarn => "ACC,{xar}{incdec}",
        .movl_loc32_acc_cond => "{l32},ACC,{cond}",
        .add_acc_loc16_t, .sub_acc_loc16_t, .mov_acc_loc16_t => "ACC,{l16} << T",
        .addl_acc_p_pm, .subl_acc_p_pm, .movl_acc_p_pm, .cmpl_acc_p_pm => "ACC,P << PM",

        .asr64_imm, .lsl64_imm, .lsr64_imm => "ACC:P,{sh}",
        .asr64_t, .lsl64_t, .lsr64_t => "ACC:P,T",
        .neg64, .sat64, .cmp64 => "ACC:P",
        .mov_ovc_loc16, .movu_ovc_loc16 => "OVC,{l16}",

        .add_ax_loc16, .sub_ax_loc16, .and_ax_loc16, .or_ax_loc16, .xor_ax_loc16, .cmp_ax_loc16, .mov_ax_loc16, .min_ax_loc16, .max_ax_loc16 => "{ax},{l16}",
        .movb_ax_lsb_loc16 => "{ax}.LSB,{l16}",
        .movb_ax_msb_loc16 => "{ax}.MSB,{l16}",
        .movb_loc16_ax_lsb => "{l16},{ax}.LSB",
        .movb_loc16_ax_msb => "{l16},{ax}.MSB",
        .and_ax_loc16_imm16 => "{ax},{l16},#{x}",
        .addb_ax_imm8s => "{ax},#{s8}",
        .andb_ax_imm8, .orb_ax_imm8, .cmpb_ax_imm8, .movb_ax_imm8, .xorb_ax_imm8 => "{ax},#{x}",
        .lsl_ax_imm, .lsr_ax_imm, .asr_ax_imm => "{ax},{sh}",
        .asr_ax_t, .lsl_ax_t, .lsr_ax_t => "{ax},T",
        .neg_ax, .not_ax, .sxtb_ax, .flip_ax => "{ax}",

        .mov_loc16_ax, .and_loc16_ax, .or_loc16_ax, .subr_loc16_ax, .add_loc16_ax, .sub_loc16_ax, .xor_loc16_ax => "{l16},{ax}",
        .add_loc16_imm16s, .cmp_loc16_imm16s => "{l16},#{s16}",
        .and_loc16_imm16, .or_loc16_imm16, .xor_loc16_imm16, .mov_loc16_imm16 => "{l16},#{x4}",
        .mov_loc16_zero => "{l16},#0",
        .inc_loc16, .dec_loc16, .push_loc16, .pop_loc16, .sqra_loc16, .sqrs_loc16, .dmov_loc16, .rpt_loc16 => "{l16}",
        .tbit_loc16_bit, .tset_loc16_bit, .tclr_loc16_bit => "{l16},#{x}",
        .tbit_loc16_t => "{l16},T",
        .movh_loc16_acc_shift, .mov_loc16_acc_shift => "{l16},ACC << {sh}",
        .mov_loc16_ovc, .movu_loc16_ovc => "{l16},OVC",
        .mov_loc16_arn => "{l16},{ar}",
        .mov_loc16_ax_cond => "{l16},{ax},{cond}",
        .movb_loc16_imm8_cond => "{l16},#{x2},{cond}",
        .movh_loc16_p, .mov_loc16_p => "{l16},P",
        .mov_abs16_loc16 => "*(0:{x4}),{l16}",
        .mov_loc16_abs16 => "{l16},*(0:{x4})",
        .mov_loc16_t => "{l16},T",
        .pread => "{l16},*XAR7",
        .pwrite => "*XAR7,{l16}",
        .movl_abs16_loc32 => "*(0:{x4}),{l32}",
        .movl_loc32_abs16 => "{l32},*(0:{x4})",

        .movl_xarn_loc32 => "{xar},{l32}",
        .movl_loc32_xarn => "{l32},{xar}",
        .movl_xarn_imm22 => "{xar},#{x6}",
        .movb_xarn_imm8 => "{xar},#{xb}",
        .movb_arn_imm8 => "{ar},#{x}",
        .movz_arn_loc16, .mov_arn_loc16 => "{ar},{l16}",
        .addb_xarn_imm7, .subb_xarn_imm7 => "{xar},#{u}",
        .mov_xarn_pc => "{xar},PC",
        .cmpr => "{u}",

        .mov_pl_loc16 => "PL,{l16}",
        .mov_ph_loc16 => "PH,{l16}",
        .mov_t_loc16, .movp_t_loc16, .mova_t_loc16, .movs_t_loc16, .movad_t_loc16 => "T,{l16}",
        .movl_p_loc32, .addul_p_loc32, .subul_p_loc32, .maxcul_p_loc32, .mincul_p_loc32 => "P,{l32}",
        .movl_loc32_p => "{l32},P",
        .movl_p_acc => "P,ACC",
        .movl_xt_loc32, .movdl_xt_loc32 => "XT,{l32}",
        .movl_loc32_xt => "{l32},XT",
        .push_p, .pop_p => "P",
        .movx_tl_loc16 => "TL,{l16}",
        .mov_tl_zero => "TL,#0",
        .mov_pm_ax => "PM,{ax}",

        .mpyb_p_t_imm8 => "P,T,#{u}",
        .mpyu_p_t_loc16, .mpy_p_t_loc16, .mpya_p_t_loc16, .mpyxu_p_t_loc16, .mpys_p_t_loc16 => "P,T,{l16}",
        .mpyb_acc_t_imm8 => "ACC,T,#{u}",
        .impyl_acc_xt_loc32, .qmpyl_acc_xt_loc32 => "ACC,XT,{l32}",
        .impyl_p_xt_loc32, .impyxul_p_xt_loc32, .qmpyul_p_xt_loc32, .qmpyl_p_xt_loc32, .qmpyal_p_xt_loc32, .qmpysl_p_xt_loc32, .qmpyxul_p_xt_loc32, .impyal_p_xt_loc32, .impysl_p_xt_loc32 => "P,XT,{l32}",
        .mpy_acc_loc16_imm16 => "ACC,{l16},#{s16}",
        .mpy_p_loc16_imm16, .mpya_p_loc16_imm16 => "P,{l16},#{s16}",

        .addb_sp_imm7, .subb_sp_imm7 => "SP,#{u}",
        .push_dp, .pop_dp => "DP",
        .movw_dp_imm16, .movz_dp_imm10, .mov_dp_imm10 => "DP,#{x}",
        .clrc_ovc => "OVC",
        .push_st0, .pop_st0 => "ST0",
        .push_st1, .pop_st1 => "ST1",
        .push_ar1h_ar0h, .pop_ar1h_ar0h => "AR1H:AR0H",
        .push_t_st0, .pop_t_st0 => "T:ST0",
        .push_dp_st1, .pop_dp_st1 => "DP:ST1",
        .push_arn_arm, .pop_arn_arm => "AR{arm1}:{ar}",
        .push_rb, .pop_rb => "RB",

        .mov_loc16_ier => "{l16},IER",
        .mov_ier_loc16 => "IER,{l16}",
        .and_ier_imm16, .or_ier_imm16 => "IER,#{x4}",
        .and_ifr_imm16, .or_ifr_imm16 => "IFR,#{x4}",
        .trap => "#{u}",
        .push_ifr, .pop_ifr => "IFR",
        .push_dbgier, .pop_dbgier => "DBGIER",
        .iack_imm16 => "#{x4}",

        .lb_imm22, .lcr_imm22, .lc_imm22 => "{target}",
        .lcr_xarn => "*{xar}",
        .ffc_imm22 => "XAR7,{target}",
        .lb_xar7, .lc_xar7 => "*XAR7",
        .push_rpc, .pop_rpc => "RPC",
        .b_cond, .bf_cond, .sb_cond, .sbf_cond => "{target},{cond}",
        .banz => "{target},{ar}--",
        .rpt_imm8 => "#{u}",
        .bar => "{target},{ar},AR{reg2},{cond}",

        .mac_p_loc16_pma => "P,{l16},0:{x4}",
        .xmac_loc16_pma, .xmacd_loc16_pma => "P,{l16},*({x4})",
        .adrk_imm8, .sbrk_imm8 => "#{u}",
        .xpread_loc16_pma, .in_loc16_pa => "{l16},*({x4})",
        .xpread_loc16_al => "{l16},*AL",
        .xpwrite_al_loc16 => "*AL,{l16}",
        .out_pa_loc16, .uout_pa_loc16 => "*({x4}),{l16}",
        .loopz_loc16_imm16, .loopnz_loc16_imm16 => "{l16},#{x4}",
        .xb_al, .xcall_al => "*AL",
        .xb_pma_arpn, .xcall_pma_arpn => "{target},*,ARP{reg}",
        .xb_pma_cond, .xcall_pma_cond => "{target},{cond}",
        .xretc_cond => "{cond}",

        .mov32_mem32_rah => "{l32},{ra}",
        .mov32_rah_mem32 => "{ra},{l32a},{cndf}",
        .mov32_ral_mem32 => "{ral},{l32a},{cndf}",
        .mov32_rah_rbh, .negf32 => "{ra},{rb},{cndf}",
        .mov64, .negf64, .swapf => "{da},{db},{cndf}",
        .ui32tof32_rah_mem32, .i32tof32_rah_mem32, .movd32_rah_mem32, .movdd32_rah_mem32 => "{ra},{l32}",
        .i16tof32_rah_mem16, .ui16tof32_rah_mem16 => "{ra},{l16x}",
        .mov16_mem16_rah => "{l16x},{ra}",
        .f32toui32, .cmpf32, .absf32, .maxf32, .minf32, .f32toi16, .f32toi32, .i32tof32, .ui32tof32, .eisqrtf32, .i16tof32, .ui16tof32, .f32toi16r, .f32toui16, .f32toui16r, .sqrtf32, .sinpuf32, .cospuf32, .atanpuf32, .mpy2pif32, .div2pif32, .iexp2f32, .log2f32, .fracf32, .einvf32 => "{ra},{rb}",
        .addf32_imm, .subf32_imm, .mpyf32_imm => "{ra},#{x},{rb}",
        .mpyf32, .subf32, .addf32, .divf32 => "{ra},{rb},{rc}",
        .cmpf32_imm, .movxi, .maxf32_imm, .minf32_imm => "{ra},#{x}",
        .moviz => "{da},#{x}",
        .cmpf32_zero => "{ra},#0.0",
        .zero_rah => "{da}",
        .mpyf32_mov32_load, .addf32_mov32_load, .subf32_mov32_load => "{ra},{rb},{rc} || MOV32 {rd},{l32}",
        .mpyf32_mov32_store, .addf32_mov32_store, .subf32_mov32_store => "{ra},{rb},{rc} || MOV32 {l32},{rd}",
        .macf32_r3_mov32_load => "R3H,R2H,{ra},{rb},{rc} || MOV32 {rd},{l32}",
        .macf32_r7_mov32_load => "R7H,R6H,{ra},{rb},{rc} || MOV32 {rd},{l32}",
        .macf32_mem32_xar7 => "{ra},{rb},{l32},*XAR7++",
        .mpyf32_addf32 => "{ra},{rb},{rc} || ADDF32 {rd},{re},{rf}",
        .mpyf32_subf32 => "{ra},{rb},{rc} || SUBF32 {rd},{re},{rf}",
        .maxf32_mov32 => "{ra},{rb} || MOV32 {rc},{rd}",
        .minf32_mov32 => "{ra},{rb} || MOV32 {rc},{rd}",
        .quadf32 => "{ra},{rb},{rc},{rd}",

        .mov32_mem32_ral => "{l32},{ral}",
        .movdd32_ral_mem32 => "{ral},{l32}",
        .f32tof64, .i32tof64, .ui32tof64 => "{da},{rb}",
        .f64tof32, .f64toi32, .f64toui32 => "{ra},{db}",
        .f64toi64, .i64tof64, .ui64tof64, .f64toui64, .fracf64, .einvf64, .eisqrtf64, .absf64, .cmpf64, .maxf64, .minf64 => "{da},{db}",
        .testtf => "{cndf}",
        .movix_ral, .movxi_ral => "{ral},#{x}",
        .mov32_rah_rbl => "{ra},{rbl}",
        .mov32_ral_rbh => "{ral},{rb}",
        .f32tof64_mem32, .f32dtof64_mem32, .i32tof64_mem32, .ui32tof64_mem32 => "{da},{l32}",
        .cmpf64_imm, .maxf64_imm, .minf64_imm => "{da},#{x}",
        .cmpf64_zero => "{da},#0.0",
        .maxf64_mov64 => "{da},{db} || MOV64 {dc},{dd}",
        .minf64_mov64 => "{da},{db} || MOV64 {dc},{dd}",
        .mpyf64, .addf64, .subf64 => "{da},{db},{dc}",
        .mpyf64_imm, .addf64_imm, .subf64_imm => "{da},#{x},{db}",
        .mpyf64_addf64 => "{da},{db},{dc} || ADDF64 {dd},{de},{df}",
        .mpyf64_subf64 => "{da},{db},{dc} || SUBF64 {dd},{de},{df}",
        .predivf64 => "R0H,R2,R1,R3",
        .subc3f64 => "R2,R1,R3",
        .postdivf64 => "R1,R0H",

        .absi32div32, .subc4ui32 => "R2H,R1H,R3H",
        .absi32div32u => "R2H,R1H",
        .negi32div32 => "R1H,R2H",
        .enegi32div32, .mnegi32div32 => "R1H,R2H,R3H",
        .absi64div32 => "R2H,R1H:R0H,R3H",
        .absi64div32u => "R2H,R1H:R0H",
        .negi64div32 => "R1H:R0H,R2H",
        .enegi64div32, .mnegi64div32 => "R1H:R0H,R2H,R3H",
        .absi64div64, .subc2ui64 => "R2H:R4H,R1H:R0H,R3H:R5H",
        .absi64div64u => "R2H:R4H,R1H:R0H",
        .negi64div64 => "R1H:R0H,R2H:R4H",
        .enegi64div64, .mnegi64div64 => "R1H:R0H,R2H:R4H,R3H:R5H",

        .mov32_mem32_stf => "{l32},STF",
        .mov32_stf_mem32 => "STF,{l32}",
        .vcrc8l_1, .vcrc8h_1, .vcrc16p1l_1, .vcrc16p1h_1, .vcrc16p2l_1, .vcrc16p2h_1, .vcrc24l_1, .vcrc24h_1, .vcrc32l_1, .vcrc32h_1, .vcrc32p2l_1, .vcrc32p2h_1, .vcrcl, .vcrch => "{l16}",
        .vmov32_vcrc_mem32 => "VCRC,{l32}",
        .vmov32_mem32_vcrc => "{l32},VCRC",
        .vmov32_vcrcpoly_mem32 => "VCRCPOLY,{l32a}",
        .vmov32_mem32_vcrcpoly => "{l32a},VCRCPOLY",
        .vmov32_vcrcsize_mem32 => "VCRCSIZE,{l32}",
        .vmov32_mem32_vcrcsize => "{l32},VCRCSIZE",
        .vmov32_vstatus_mem32 => "VSTATUS,{l32}",
        .vmov32_mem32_vstatus => "{l32},VSTATUS",
        .vmov16_vcrcdsize_mem16 => "VCRCDSIZE,{l16}",
        .vmov16_vcrcpsize_mem16 => "VCRCPSIZE,{l16}",
        .vmovzi_vcrcpoly, .vmovix_vcrcpoly => "VCRCPOLY,#{x4}",

        .hook, .native_call => "#{u}",
        else => "",
    };
}

// Tests.

const testing = std.testing;

fn expectText(expected: []const u8, w0: u16, w1: u16, options: Options) !void {
    var buffer: [96]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try write(&w, decode.decode(w0, w1).?, options);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "text of each operand kind" {
    try expectText("MOVL XAR4,#0x05d310", 0x8F05, 0xD310, .{});
    try expectText("MOV AL,*+XAR7[7]", 0x92FF, 0, .{});
    try expectText("MOVL ACC,@XT", 0x06AC, 0, .{});
    try expectText("ADD ACC,#0x5 << 3", 0xFF13, 5, .{});
    try expectText("SB -126,UNC", 0x6F82, 0, .{});
    try expectText("SETC SXM|OVM", 0x3B03, 0, .{});
    try expectText("MPYF32 R0H,R1H,R2H || MOV32 R3H,*XAR4++", 0xE304, 0x4384, .{});
}

test "branch targets: absolute with the instruction address, named by the symbolizer" {
    try expectText("SB 0x008004,UNC", 0x6F02, 0, .{ .pc = 0x8002 });
    try expectText("SB 0x007f84,UNC", 0x6F82, 0, .{ .pc = 0x8002 });
    const Names = struct {
        fn name(_: *const anyopaque, w: *Writer, addr: u32) Writer.Error!bool {
            if (addr != 0x8100) return false;
            try w.writeAll("main");
            return true;
        }
    };
    const symbolizer: Symbolizer = .{ .ctx = undefined, .name = Names.name };
    try expectText("LCR main", 0x7640, 0x8100, .{ .pc = 0x8000, .symbolizer = symbolizer });
    try expectText("LCR 0x008200", 0x7640, 0x8200, .{ .pc = 0x8000, .symbolizer = symbolizer });
}
