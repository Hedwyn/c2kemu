//! Report written when a run stops on a fault (illegal instruction, unmapped
//! access, non-executable code) or, on request, at any stop: where the CPU is,
//! its registers, the stack around SP and the control-flow history leading
//! there. It saves bisecting `--max_cycles` and re-running to find out which
//! return or call went wrong.
//!
//! @date: 24.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

const cpu_mod = @import("../cpu.zig");
const memory = @import("../memory.zig");
const history_mod = @import("history.zig");
const state = @import("state.zig");

const Cpu = cpu_mod.Cpu;
const Address = memory.Address;

/// Stack words shown below and above SP.
const stack_below = 12;
const stack_above = 4;

/// Registers shown, four to a line.
const shown_registers = [_]state.Register{
    .acc, .p,   .xt,  .sp,  .xar0, .xar1, .xar2, .xar3,
    .xar4, .xar5, .xar6, .xar7, .rpc, .dp,  .st0, .st1,
    .ier,  .ifr,
};

pub const Options = struct {
    /// History entries shown (the ring may hold fewer, or be absent).
    history_count: usize = 16,
    names: ?history_mod.Names = null,
    /// Instruction the fault is reported at, for a stop at the jump that
    /// reached it (`--stop_on_null_exec`): PC is not there yet.
    heading: []const u8 = "stopped",
};

/// Writes the report for `cpu`, stopped at its PC.
pub fn write(w: *std.Io.Writer, cpu: *Cpu, options: Options) std.Io.Writer.Error!void {
    const mem = cpu.mem;
    try w.print("{s} at pc 0x{x:0>6}", .{ options.heading, cpu.pc });
    if (options.names) |names| try names.write(w, cpu.pc);
    try w.writeAll("\n");
    var lines: [1]state.Line = undefined;
    if (state.disassemble(mem, cpu.pc, &lines) == 1) {
        const line = lines[0];
        try w.print("  0x{x:0>4}", .{line.words[0]});
        if (line.size == 2) try w.print(" 0x{x:0>4}", .{line.words[1]}) else try w.writeAll("       ");
        try w.writeAll("  ");
        try line.write(w, null);
        try w.writeAll("\n");
    } else try w.writeAll("  (no memory at pc)\n");

    try w.writeAll("registers:\n");
    for (shown_registers, 0..) |register, k| {
        if (k % 4 == 0) try w.writeAll(" ");
        const value = state.get(cpu, register);
        const digits: usize = (register.bits() + 3) / 4;
        try w.print(" {t:<4} 0x{x:0>[2]}", .{ register, value, digits });
        if (k % 4 == 3 or k + 1 == shown_registers.len) try w.writeAll("\n");
    }

    try w.writeAll("stack (SP marked):\n");
    const sp: Address = cpu.sp;
    var at = sp -| stack_below;
    while (at < sp + stack_above) : (at += 1) {
        const mark: u8 = if (at == sp) '>' else ' ';
        if (mem.peek16(at)) |word| try w.print("  {c} 0x{x:0>4}: 0x{x:0>4}\n", .{ mark, at, word }) else |_| try w.print("  {c} 0x{x:0>4}: unmapped\n", .{ mark, at });
    }

    if (cpu.history) |ring| {
        try w.print("last {d} of {d} control transfers (oldest first):\n", .{ @min(options.history_count, ring.len()), ring.pushed });
        try ring.write(w, options.history_count, options.names);
    } else try w.writeAll("no control-flow history (run with --history <entries>)\n");
}
