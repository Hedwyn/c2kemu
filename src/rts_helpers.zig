//! Native runs of C28x compiler run-time support routines.
//!
//! The TI compiler calls library routines for operations the CPU has no
//! instruction for: 64-bit integer compare and modulo, software float
//! division. Firmware that keeps 64-bit timestamps calls them all the time, and
//! interpreting them costs a large share of the emulation time. The float
//! logarithm of the math library (FPU32 code) is run natively too: control
//! firmware may call it at its loop rate.
//!
//! Float results come from the CPU's own FPU operations, applied in the order
//! of the code: rounding, flushed denormals and STF flags are those of the
//! interpreted instructions, never those of host arithmetic.
//!
//! The routines are recognised by their code, not by their symbol: images
//! loaded from hex files have no symbols. When decoding reaches the entry point
//! of one of them, the CPU runs a native version instead (`Cpu.callNative`),
//! which leaves the state the interpreted routine would: results, registers,
//! flags, stack words, cycle and instruction counts. Paths not implemented
//! natively are interpreted.
//!
//! A native run is atomic, the interpreted routine is not: an interrupt or the
//! end of a run slice can fall between its instructions. The CPU only runs the
//! native version when no device change and no cycle limit falls within the
//! routine's cycles, so that the timeline is the same either way.
//!
//! A match records the generations of the pages the routine lies in: code
//! written over it (flash programming, RAM copy) makes the entry point decode
//! again.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const memory = @import("memory.zig");
const cpu_mod = @import("cpu.zig");

const Address = memory.Address;
const Memory = memory.Memory;
const Cpu = cpu_mod.Cpu;
const Error = cpu_mod.Error;

pub const Routine = enum {
    /// `ULL$$CMP`: unsigned 64-bit compare, ACC:P against the stack argument;
    /// called with FFC, returns -1, 0 or 1 in AL (and T) through `LB *XAR7`.
    ull_cmp,
    /// `ULL$$MOD`: unsigned 64-bit modulo, ACC:P by the stack argument, result
    /// in ACC:P. Its divisions by 2^32 or more call `MAINDIV`.
    ull_mod,
    /// `FS$$DIV`: float division R0H / R1H into R0H, in integer arithmetic
    /// (SUBCU, MPYU, NORM): not the FPU's rounding, hence not `a / b` on the host.
    fs_div,
    /// `logf` (`log` too, as double is float in the COFF ABI): natural
    /// logarithm of R0H into R0H, FPU32 code calling `FS$$DIV` once. Run with
    /// the CPU's own FPU operations, in the order of the code.
    logf,
};

/// Signature of a routine of the TI run-time support library (COFF ABI):
/// hashes of its code, so that the emulator holds none of TI's code (the
/// tests have it, `ti_rts_code.zig`). A different compiler version may
/// compile a routine differently: it is then not recognised, and interpreted.
const Signature = struct {
    /// Words of code.
    len: u16,
    /// Hash of the first two words: rejects most addresses at once.
    prefix: u64,
    /// Hash of all the words, those of `wildcards` taken as zero.
    digest: u64,
    /// Words not compared: the absolute address of another routine, paths
    /// left to the interpreter whatever they hold.
    wildcards: []const WordRange = &.{},
};

pub const WordRange = struct { start: u16, len: u16 };

/// Longest routine with a signature, in words.
const max_signature_len = 299;

/// Hash of the first two of `words`, as in `Signature.prefix`.
pub fn prefixOf(words: *const [2]u16) u64 {
    const bytes: [2]u16 = .{ std.mem.nativeToLittle(u16, words[0]), std.mem.nativeToLittle(u16, words[1]) };
    return std.hash.Wyhash.hash(0, std.mem.asBytes(&bytes));
}

/// Hash of `words` with those of `wildcards` taken as zero, as in `Signature.digest`.
pub fn digestOf(words: []const u16, wildcards: []const WordRange) u64 {
    var buffer: [max_signature_len]u16 = undefined;
    const masked = buffer[0..words.len];
    for (masked, words) |*out, word| out.* = std.mem.nativeToLittle(u16, word);
    for (wildcards) |range| @memset(masked[range.start..][0..range.len], 0);
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(masked));
}

const ull_cmp_signature: Signature = .{ .len = 12, .prefix = 0x2BAC_FEF3_F94B_28C2, .digest = 0x3887_F061_547E_B906 };

/// `ULL$$MOD`: its `LCR MAINDIV` (`ull_mod_lcr`) not compared.
const ull_mod_signature: Signature = .{ .len = 44, .prefix = 0xB8BE_D388_62C7_A977, .digest = 0xC5A4_A7B9_E5ED_7044, .wildcards = &.{.{ .start = ull_mod_lcr, .len = 2 }} };
/// Index in `ULL$$MOD` of the `LCR MAINDIV` instruction.
const ull_mod_lcr = 22;

const maindiv_signature: Signature = .{ .len = 54, .prefix = 0x4462_0977_3BF2_CC45, .digest = 0x42D7_9CB7_C645_5024 };

const fs_div_signature: Signature = .{ .len = 136, .prefix = 0x56B2_3321_1319_F278, .digest = 0x286F_5EDA_71D7_8450 };

/// `logf`: only the words of the paths run natively are compared, the others
/// (special operands, |x - 1| small) are interpreted whatever they hold; the
/// `LCR FS$$DIV` (`logf_lcr`) is not compared either.
const logf_signature: Signature = .{ .len = 299, .prefix = 0x24A3_3259_2FFD_DAEF, .digest = 0x0C70_DF83_6848_1730, .wildcards = &.{
    .{ .start = 18, .len = 28 },
    .{ .start = 52, .len = 4 },
    .{ .start = logf_lcr, .len = 2 },
    .{ .start = 225, .len = 62 },
} };

/// Index in `logf` of the `LCR FS$$DIV` instruction.
const logf_lcr = 101;

/// Most pages a matched routine and the routines it calls span: `logf` (299
/// words) and `FS$$DIV` (136) up to 6 and 4 pages.
const max_pages = 10;

/// A routine found at `pc`, valid while its pages keep their generations.
pub const Match = struct {
    pc: Address = invalid_pc,
    routine: Routine = .ull_cmp,
    pages: [max_pages]u32 = @splat(0),
    gens: [max_pages]u32 = @splat(0),
    page_count: u8 = 0,

    const invalid_pc = std.math.maxInt(Address);

    /// Whether the code matched is still in place.
    pub fn current(self: *const Match, page_gens: *const [memory.page_count]u32) bool {
        for (self.pages[0..self.page_count], self.gens[0..self.page_count]) |page, gen| {
            if (page_gens[page] != gen) return false;
        }
        return true;
    }

    /// Records the pages of `len` words at `addr`, which must hold plain
    /// memory. False when one is not plain memory or too many pages.
    fn addPages(self: *Match, mem: *Memory, addr: Address, len: usize) bool {
        const first = addr / memory.page_words;
        const last = (@as(usize, addr) + len - 1) / memory.page_words;
        if (last >= memory.page_count) return false;
        for (first..last + 1) |page| {
            if (std.mem.indexOfScalar(u32, self.pages[0..self.page_count], @intCast(page)) != null) continue;
            if (self.page_count == max_pages) return false;
            const gen = mem.codeGeneration(@intCast(page * memory.page_words)) orelse return false;
            self.pages[self.page_count] = @intCast(page);
            self.gens[self.page_count] = gen;
            self.page_count += 1;
        }
        return true;
    }
};

/// Routines matched so far. Decoded entry points refer to their slot; a slot
/// taken over by another match makes them decode again (`Cpu.callNative`).
pub const Matches = struct {
    slots: [16]Match = @splat(.{}),
    next: u8 = 0,
    /// Calls run natively, and calls interpreted (path not implemented, or
    /// an interruption possible before the routine returns).
    native_runs: u64 = 0,
    interpreted_runs: u64 = 0,

    pub fn add(self: *Matches, found: Match) u8 {
        const slot = self.next;
        self.slots[slot] = found;
        self.next = (slot + 1) % @as(u8, self.slots.len);
        return slot;
    }
};

/// The routine whose code starts at `pc`, null when there is none.
pub fn match(mem: *Memory, pc: Address) ?Match {
    // Hashed once for all signatures: most addresses fail there.
    const prefix = prefixAt(mem, pc) orelse return null;
    var found: Match = .{ .pc = pc };
    found.routine = blk: {
        if (signatureAt(mem, &found, pc, prefix, &ull_cmp_signature)) break :blk .ull_cmp;
        found.page_count = 0;
        if (signatureAt(mem, &found, pc, prefix, &fs_div_signature)) break :blk .fs_div;
        found.page_count = 0;
        if (signatureAt(mem, &found, pc, prefix, &logf_signature)) {
            if (calleeAt(mem, &found, pc + logf_lcr, &fs_div_signature)) break :blk .logf;
        }
        found.page_count = 0;
        if (signatureAt(mem, &found, pc, prefix, &ull_mod_signature)) {
            if (calleeAt(mem, &found, pc + ull_mod_lcr, &maindiv_signature)) break :blk .ull_mod;
        }
        return null;
    };
    return found;
}

/// Target of the `LCR #22bit` at `addr`, null when there is none.
fn lcrTarget(mem: *const Memory, addr: Address) ?Address {
    const lcr_hi = mem.words[addr];
    if (lcr_hi & 0xFFC0 != 0x7640) return null;
    return @intCast(@as(u32, lcr_hi & 0x3F) << 16 | mem.words[addr + 1]);
}

/// `prefixOf` the words at `addr`, null when they are not plain memory.
fn prefixAt(mem: *Memory, addr: Address) ?u64 {
    if (@as(usize, addr) + 2 > memory.address_space_words) return null;
    if (mem.codeGeneration(addr) == null) return null;
    return prefixOf(mem.words[addr..][0..2]);
}

/// Whether the routine of `signature` is at `addr` in plain memory, the words
/// there hashing to `prefix`; its pages are added to `found`.
fn signatureAt(mem: *Memory, found: *Match, addr: Address, prefix: u64, signature: *const Signature) bool {
    if (prefix != signature.prefix) return false;
    if (@as(usize, addr) + signature.len > memory.address_space_words) return false;
    if (!found.addPages(mem, addr, signature.len)) return false;
    return digestOf(mem.words[addr..][0..signature.len], signature.wildcards) == signature.digest;
}

/// Whether the `LCR` at `lcr` calls the routine of `signature`; its pages are
/// added to `found`.
fn calleeAt(mem: *Memory, found: *Match, lcr: Address, signature: *const Signature) bool {
    const target = lcrTarget(mem, lcr) orelse return false;
    const prefix = prefixAt(mem, target) orelse return false;
    return signatureAt(mem, found, target, prefix, signature);
}

pub const Span = struct { start: Address, len: usize };

/// Code of `found`'s routine and of the routine it calls (empty if none).
pub fn spans(found: *const Match, mem: *const Memory) [2]Span {
    return switch (found.routine) {
        .ull_cmp => .{ .{ .start = found.pc, .len = ull_cmp_signature.len }, .{ .start = found.pc, .len = 0 } },
        .fs_div => .{ .{ .start = found.pc, .len = fs_div_signature.len }, .{ .start = found.pc, .len = 0 } },
        .ull_mod => .{
            .{ .start = found.pc, .len = ull_mod_signature.len },
            .{ .start = lcrTarget(mem, found.pc + ull_mod_lcr).?, .len = maindiv_signature.len },
        },
        .logf => .{
            .{ .start = found.pc, .len = logf_signature.len },
            .{ .start = lcrTarget(mem, found.pc + logf_lcr).?, .len = fs_div_signature.len },
        },
    };
}

/// End of a native run.
pub const Result = struct {
    /// Where the routine returns to.
    pc: Address,
    cycles: u32,
    /// Instructions the interpreted routine executes, each repetition of a
    /// repeated one included.
    instructions: u32,
};

/// Runs `routine` natively from the CPU state at its entry point, if it
/// takes at most `budget` cycles and its path is implemented. Null otherwise,
/// the CPU state untouched: the routine is then interpreted.
pub fn run(cpu: *Cpu, routine: Routine, budget: u64) Error!?Result {
    return switch (routine) {
        .ull_cmp => ullCmp(cpu, budget),
        .ull_mod => ullMod(cpu, budget),
        .fs_div => fsDiv(cpu, budget),
        .logf => logf(cpu, budget),
    };
}

// Cycle counts of the instructions, as the interpreter charges them.
const sb_taken = 7;
const sb_not_taken = 4;
const sb_unconditional = 4;
const lretr = 4;
const lb = 4;
/// `RPT #31 || SUBCUL`: the RPT, then 32 executions.
const rpt_subcul_32 = 1 + 32;

/// The 64-bit stack argument whose high half is at `sp - offset`. Null when
/// it cannot be read: the interpreted routine then reports the fault.
fn stackU64(cpu: *Cpu, offset: u16) ?u64 {
    const high = cpu.mem.read32(cpu.sp -% offset) catch return null;
    const low = cpu.mem.read32(cpu.sp -% offset -% 2) catch return null;
    return @as(u64, high) << 32 | low;
}

fn ullCmp(cpu: *Cpu, budget: u64) Error!?Result {
    // MOV T,#-1; CMPL ACC,*-SP[2]; SB NEQ; [MOVL ACC,P; CMPL ACC,*-SP[4]];
    // MOVB T,#0,EQ; MOVB T,#1,HI; MOV AL,T; LB *XAR7
    const b = stackU64(cpu, 2) orelse return null;
    const b_high: u32 = @truncate(b >> 32);
    const b_low: u32 = @truncate(b);
    const highs_differ = cpu.acc != b_high;
    const cycles: u32 = if (highs_differ) 2 + sb_taken + 3 + lb else 2 + sb_not_taken + 2 + 3 + lb;
    if (cycles > budget) return null;
    var t: u16 = 0xFFFF;
    if (highs_differ) {
        cpu.compare(@as(i32, @bitCast(cpu.acc)), @as(i32, @bitCast(b_high)), cpu.acc, b_high);
    } else {
        cpu.acc = cpu.p;
        cpu.compare(@as(i32, @bitCast(cpu.acc)), @as(i32, @bitCast(b_low)), cpu.acc, b_low);
    }
    if (cpu.st0.z) t = 0;
    if (cpu.st0.c and !cpu.st0.z) t = 1;
    cpu.setT(t);
    cpu.setAl(t);
    cpu.setNz16(t);
    return .{ .pc = @truncate(cpu.xar[7] & 0x3F_FFFF), .cycles = cycles, .instructions = if (highs_differ) 7 else 9 };
}

fn ullMod(cpu: *Cpu, budget: u64) Error!?Result {
    // Pushes six 32-bit zeros, then compares the dividend (ACC:P, kept in
    // XAR4:XAR5) with the divisor: equal gives 0 (ZAPA), lower returns the
    // dividend, a divisor below 2^32 two RPT || SUBCUL divisions
    // (MODUDenHighZero), any other the MAINDIV loop (interpreted).
    const sp0 = cpu.sp;
    // The divisor lies below the return address: *-SP[16] once 12 words are pushed.
    const b = stackU64(cpu, 4) orelse return null;
    const b_high: u32 = @truncate(b >> 32);
    const b_low: u32 = @truncate(b);
    const a = @as(u64, cpu.acc) << 32 | cpu.p;
    const highs_differ = cpu.acc != b_high;
    const compared: u32 = if (highs_differ) sb_taken else sb_not_taken + 2;
    const compared_instructions: u32 = if (highs_differ) 1 else 3;
    const prologue = 10;
    const epilogue = 1 + lretr;
    var cycles: u32 = prologue + compared;
    var instructions: u32 = 10 + compared_instructions;
    const Path = enum { equal, lower, high_zero };
    const path: Path = if (a == b) .equal else if (a < b) .lower else if (b_high == 0) .high_zero else return null;
    switch (path) {
        .equal => {
            cycles += sb_taken + 1 + sb_unconditional;
            instructions += 3;
        },
        .lower => {
            cycles += sb_not_taken + sb_taken + 1 + sb_unconditional;
            instructions += 4;
        },
        .high_zero => {
            cycles += sb_not_taken + sb_not_taken + 1 + sb_taken + 2 + rpt_subcul_32 + 1 + rpt_subcul_32 + 2 + sb_unconditional;
            instructions += 4 + 2 + (1 + 32) + 1 + (1 + 32) + 2 + 1;
        },
    }
    cycles += epilogue;
    instructions += 2;
    if (cycles > budget) return null;

    for (0..6) |k| try cpu.mem.write32(sp0 +% @as(u16, @intCast(2 * k)), 0);
    cpu.xar[4] = cpu.acc;
    cpu.xar[5] = cpu.p;
    // The first compare: the high halves, then the low ones if equal.
    if (highs_differ) {
        cpu.compare(@as(i32, @bitCast(cpu.acc)), @as(i32, @bitCast(b_high)), cpu.acc, b_high);
    } else {
        cpu.acc = cpu.p;
        cpu.setNz32(cpu.acc);
        cpu.compare(@as(i32, @bitCast(cpu.acc)), @as(i32, @bitCast(b_low)), cpu.acc, b_low);
    }
    switch (path) {
        .equal => {
            cpu.acc = 0;
            cpu.p = 0;
            cpu.st0.ovc = 0;
            cpu.st0.n = false;
            cpu.st0.z = true;
        },
        .lower => {
            cpu.acc = cpu.xar[4];
            cpu.setNz32(cpu.acc);
        },
        .high_zero => {
            cpu.setNz32(b_high);
            cpu.acc = 0;
            cpu.setNz32(0);
            cpu.p = cpu.xar[4];
            cpu.subculSteps(b_low, 32);
            cpu.p = cpu.xar[5];
            cpu.subculSteps(b_low, 32);
            cpu.p = cpu.acc;
            cpu.acc = 0;
            cpu.setNz32(0);
        },
    }
    // RET4: SUBB SP,#12 (back to the entry SP), LRETR.
    cpu.sp = sp0;
    const return_pc = cpu.rpc;
    const high = try cpu.mem.read16(cpu.sp -% 1);
    const low = try cpu.mem.read16(cpu.sp -% 2);
    cpu.sp -%= 2;
    cpu.rpc = @truncate(@as(u32, high) << 16 | low);
    return .{ .pc = return_pc, .cycles = cycles, .instructions = instructions };
}

// Tests: each routine runs interpreted and natively from the same state; the
// state after the return must be the same.

const testing = std.testing;
/// The routines' code, TI's (test data, under TI's license).
const ti_code = @import("ti_rts_code.zig");
const test_device = &@import("device/root.zig").f28p65x;

/// The caller: FFC or LCR to the routine, then ESTOP0.
const caller_at: Address = 0x8000;
/// Not page-aligned: the longer routines span pages.
const routine_at: Address = 0x8123;
const sp_start: u16 = 0x500;
const estop0: u16 = 0x7625;

const Setup = struct {
    acc: u32,
    p: u32,
    xt: u32,
    xar: [8]u32,
    st0: u16,
    /// Stack argument, below the caller's SP.
    arg: u64,
    rh: [8]u32 = @splat(0),
    stf: u32 = 0,
};

const Final = struct {
    acc: u32,
    p: u32,
    xt: u32,
    xar: [8]u32,
    sp: u16,
    rpc: Address,
    st0: u16,
    rh: [8]u32,
    stf: u32,
    pc: Address,
    cycles: u64,
    instructions: u64,
    stack: [0x80]u16,
};

/// Runs `routine` from `setup` until the caller's ESTOP0, in slices of
/// `slice` cycles (null: one run). `matched` tells whether the entry point
/// decoded as a native call.
fn runCase(routine: Routine, setup: Setup, native: bool, slice: ?u64, native_runs: *u64) !Final {
    const mem = try testing.allocator.create(Memory);
    defer testing.allocator.destroy(mem);
    mem.* = try Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    const code: []const ?u16 = switch (routine) {
        .ull_cmp => &ti_code.ull_cmp,
        .ull_mod => &ti_code.ull_mod,
        .fs_div => &ti_code.fs_div,
        .logf => &ti_code.logf,
    };
    for (code, 0..) |word, k| try mem.write16(@intCast(routine_at + k), word orelse 0);
    switch (routine) {
        .ull_cmp => {
            // FFC XAR7,#routine
            try mem.write16(caller_at, 0x00C0 | @as(u16, @intCast(routine_at >> 16)));
            try mem.write16(caller_at + 1, @truncate(routine_at));
        },
        .logf => {
            const fs_div_at: Address = routine_at + ti_code.logf.len;
            for (ti_code.fs_div, 0..) |word, k| try mem.write16(@intCast(fs_div_at + k), word.?);
            try mem.write16(routine_at + logf_lcr, 0x7640 | @as(u16, @intCast(fs_div_at >> 16)));
            try mem.write16(routine_at + logf_lcr + 1, @truncate(fs_div_at));
            // LCR #routine
            try mem.write16(caller_at, 0x7640 | @as(u16, @intCast(routine_at >> 16)));
            try mem.write16(caller_at + 1, @truncate(routine_at));
        },
        .fs_div => {
            // LCR #routine
            try mem.write16(caller_at, 0x7640 | @as(u16, @intCast(routine_at >> 16)));
            try mem.write16(caller_at + 1, @truncate(routine_at));
        },
        .ull_mod => {
            const maindiv_at: Address = routine_at + ti_code.ull_mod.len;
            for (ti_code.maindiv, 0..) |word, k| try mem.write16(@intCast(maindiv_at + k), word.?);
            try mem.write16(routine_at + ull_mod_lcr, 0x7640 | @as(u16, @intCast(maindiv_at >> 16)));
            try mem.write16(routine_at + ull_mod_lcr + 1, @truncate(maindiv_at));
            // LCR #routine
            try mem.write16(caller_at, 0x7640 | @as(u16, @intCast(routine_at >> 16)));
            try mem.write16(caller_at + 1, @truncate(routine_at));
        },
    }
    try mem.write16(caller_at + 2, estop0);
    try mem.write32(sp_start - 4, @truncate(setup.arg));
    try mem.write32(sp_start - 2, @truncate(setup.arg >> 32));

    const cpu = try testing.allocator.create(Cpu);
    defer testing.allocator.destroy(cpu);
    cpu.* = Cpu.init(mem, caller_at);
    cpu.setNativeRoutines(native);
    cpu.acc = setup.acc;
    cpu.p = setup.p;
    cpu.xt = setup.xt;
    cpu.xar = setup.xar;
    cpu.st0 = @bitCast(setup.st0);
    cpu.rh = setup.rh;
    cpu.stf = @bitCast(setup.stf);
    cpu.sp = sp_start;
    cpu.rpc = 0x3F_1234;
    var runs: usize = 0;
    while (true) : (runs += 1) {
        try testing.expect(runs < 100_000);
        const limit = if (slice) |n| cpu.cycles + n else std.math.maxInt(u64);
        if (try cpu.run(limit) == .software_breakpoint) break;
    }
    native_runs.* = cpu.rts_matches.native_runs;
    return finalOf(cpu, mem);
}

fn finalOf(cpu: *const Cpu, mem: *const Memory) Final {
    var final: Final = .{
        .acc = cpu.acc,
        .p = cpu.p,
        .xt = cpu.xt,
        .xar = cpu.xar,
        .sp = cpu.sp,
        .rpc = cpu.rpc,
        .st0 = @bitCast(cpu.st0),
        .rh = cpu.rh,
        .stf = @bitCast(cpu.stf),
        .pc = cpu.pc,
        .cycles = cpu.cycles,
        .instructions = cpu.instructions,
        .stack = undefined,
    };
    @memcpy(&final.stack, mem.words[sp_start - 0x40 ..][0..0x80]);
    return final;
}

/// Checks the native run of `routine` against the interpreted one for
/// `setup`, in one run and in slices too short for the native run. Returns
/// whether it ran natively, which must be `expect_native` if not null.
fn expectSameAsInterpreted(routine: Routine, setup: Setup, expect_native: ?bool) !bool {
    var native_runs: u64 = 0;
    const interpreted = try runCase(routine, setup, false, null, &native_runs);
    try testing.expectEqual(0, native_runs);
    const native = try runCase(routine, setup, true, null, &native_runs);
    const ran_natively = native_runs == 1;
    if (expect_native) |expected| try testing.expectEqual(expected, ran_natively);
    try testing.expectEqualDeep(interpreted, native);
    // Slices shorter than the routine: interpreted.
    const sliced = try runCase(routine, setup, true, 3, &native_runs);
    try testing.expectEqual(0, native_runs);
    try testing.expectEqualDeep(interpreted, sliced);
    return ran_natively;
}

fn randomSetup(random: std.Random, arg: u64) Setup {
    var xar: [8]u32 = undefined;
    for (&xar) |*r| r.* = random.int(u32);
    // XAR7 holds the return address of FFC: set by the call.
    return .{
        .acc = random.int(u32),
        .p = random.int(u32),
        .xt = random.int(u32),
        .xar = xar,
        .st0 = random.int(u16),
        .arg = arg,
    };
}

test "ULL$$CMP: native run leaves the interpreted state" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..300) |k| {
        var setup = randomSetup(random, random.int(u64));
        const a = @as(u64, setup.acc) << 32 | setup.p;
        setup.arg = switch (k % 4) {
            0 => a,
            1 => (a & 0xFFFF_FFFF_0000_0000) | random.int(u32),
            2 => a +% random.intRangeAtMost(u64, 0, 3) -% 1,
            else => setup.arg,
        };
        _ = try expectSameAsInterpreted(.ull_cmp, setup, true);
    }
}

test "ULL$$MOD: native run leaves the interpreted state, MAINDIV interpreted" {
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();
    for (0..300) |k| {
        var setup = randomSetup(random, 0);
        const a = @as(u64, setup.acc) << 32 | setup.p;
        setup.arg = switch (k % 6) {
            0 => a,
            1 => random.int(u32),
            2 => random.intRangeAtMost(u64, 0, 3),
            3 => a +% 1,
            4 => (a & 0xFFFF_FFFF_0000_0000) | random.int(u32),
            else => random.int(u64),
        };
        const b = setup.arg;
        const native = a == b or a < b or b >> 32 == 0;
        _ = try expectSameAsInterpreted(.ull_mod, setup, native);
    }
}

test "FS$$DIV: native run leaves the interpreted state, special operands interpreted" {
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    var natives: usize = 0;
    const count = 1000;
    for (0..count) |k| {
        var setup = randomSetup(random, 0);
        setup.rh[0..2].* = .{ random.int(u32), random.int(u32) };
        // Mostly ordinary values, then zeros, extreme exponents, infinities
        // and NaNs, denormals.
        for (setup.rh[0..2]) |*operand| switch (k % 10) {
            0 => operand.* &= 0x8000_0000,
            1 => operand.* |= 0x7F80_0000,
            2 => operand.* &= 0x807F_FFFF,
            3 => operand.* = (operand.* & 0x81FF_FFFF) | if (random.boolean()) @as(u32, 0x7E00_0000) else 0x0100_0000,
            else => operand.* = @bitCast(@as(f32, @floatFromInt(random.intRangeAtMost(i32, -100_000, 100_000))) / 64.0),
        };
        if (try expectSameAsInterpreted(.fs_div, setup, null)) natives += 1;
    }
    try testing.expect(natives > count / 2);
}

test "a routine written over decodes again" {
    const mem = try testing.allocator.create(Memory);
    defer testing.allocator.destroy(mem);
    mem.* = try Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    for (ti_code.ull_cmp, 0..) |word, k| try mem.write16(@intCast(routine_at + k), word.?);
    const found = match(mem, routine_at).?;
    try testing.expectEqual(Routine.ull_cmp, found.routine);
    try testing.expect(found.current(mem.page_gen));
    try mem.write16(routine_at + ti_code.ull_cmp.len - 1, 0x0000);
    try testing.expect(!found.current(mem.page_gen));
    try testing.expectEqual(null, match(mem, routine_at));
}

/// Float of exponent field `exponent` and mantissa field `mantissa`.
fn floatBits(exponent: u32, mantissa: u32) u32 {
    return exponent << 23 | (mantissa & 0x7F_FFFF);
}

/// Whether `logf` runs natively from `setup`. When it does not, checks that
/// it left the CPU and the stack as they were: those operands take the paths
/// whose code `ti_code.logf` does not hold, so the test image cannot run them.
fn logfRunsNatively(setup: Setup) !bool {
    const mem = try testing.allocator.create(Memory);
    defer testing.allocator.destroy(mem);
    mem.* = try Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    const cpu = try testing.allocator.create(Cpu);
    defer testing.allocator.destroy(cpu);
    cpu.* = Cpu.init(mem, routine_at);
    cpu.acc = setup.acc;
    cpu.p = setup.p;
    cpu.xt = setup.xt;
    cpu.xar = setup.xar;
    cpu.st0 = @bitCast(setup.st0);
    cpu.rh = setup.rh;
    cpu.stf = @bitCast(setup.stf);
    cpu.sp = sp_start;
    cpu.rpc = 0x3F_1234;
    const before = finalOf(cpu, mem);
    if (try logf(cpu, std.math.maxInt(u64)) != null) return true;
    try testing.expectEqualDeep(before, finalOf(cpu, mem));
    return false;
}

test "logf: native run leaves the interpreted state, other operands left to the interpreter" {
    var prng: std.Random.DefaultPrng = .init(4);
    const random = prng.random();
    var natives: usize = 0;
    const count = 2000;
    for (0..count) |k| {
        var setup = randomSetup(random, 0);
        for (&setup.rh) |*r| r.* = random.int(u32);
        setup.stf = random.int(u32);
        // The four ways to combine k with the polynomial (k = 0 for x in
        // [sqrt(2)/2, sqrt(2)), i > 0 for mantissas in [0x30A3D0, 0x35C288]),
        // their bounds, mantissas around the short series' window, extreme
        // exponents, then the special operands.
        const exponent = random.intRangeAtMost(u32, 1, 254);
        const mantissa = random.int(u32);
        setup.rh[0] = switch (k % 10) {
            0, 1 => floatBits(exponent, mantissa),
            2 => floatBits(if (random.boolean()) 127 else 126, mantissa),
            3 => floatBits(127, random.intRangeAtMost(u32, 0x30_A3D0 - 2, 0x35_C288 + 2)),
            4 => floatBits(exponent, random.intRangeAtMost(u32, 0x30_A3D0 - 2, 0x35_C288 + 2)),
            5 => floatBits(exponent, random.intRangeAtMost(u32, 0x7F_3FFE, 0x80_4002)),
            6 => floatBits(if (random.boolean()) 1 else 254, mantissa),
            7 => floatBits(126, random.intRangeAtMost(u32, 0x35_04F0, 0x35_0500)),
            8 => switch (random.uintLessThan(u8, 6)) {
                0 => mantissa & 0x8000_0000,
                1 => mantissa | 0x8000_0000,
                2 => mantissa & 0x807F_FFFF,
                3 => mantissa | 0x7F80_0000,
                4 => floatBits(exponent, 0),
                else => 0x3F80_0000,
            },
            else => switch (random.uintLessThan(u8, 4)) {
                0 => 0x7F7F_FFFF,
                1 => 0x0080_0000,
                2 => 0x0080_0001,
                else => floatBits(exponent, mantissa) | 0x8000_0000,
            },
        };
        if (!try logfRunsNatively(setup)) continue;
        _ = try expectSameAsInterpreted(.logf, setup, true);
        natives += 1;
    }
    try testing.expect(natives > count / 2);
}

test "logf: written over, in its code or in FS$$DIV's, decodes again" {
    const mem = try testing.allocator.create(Memory);
    defer testing.allocator.destroy(mem);
    mem.* = try Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    const fs_div_at: Address = routine_at + ti_code.logf.len + 0x100;
    for (ti_code.logf, 0..) |word, k| try mem.write16(@intCast(routine_at + k), word orelse 0);
    for (ti_code.fs_div, 0..) |word, k| try mem.write16(@intCast(fs_div_at + k), word.?);
    try mem.write16(routine_at + logf_lcr, 0x7640 | @as(u16, @intCast(fs_div_at >> 16)));
    try mem.write16(routine_at + logf_lcr + 1, @truncate(fs_div_at));
    var found = match(mem, routine_at).?;
    try testing.expectEqual(Routine.logf, found.routine);
    try testing.expect(found.current(mem.page_gen));
    // A word of a path left to the interpreter: same routine once decoded again.
    try mem.write16(routine_at + ti_code.logf_head.len, 0x1234);
    try testing.expect(!found.current(mem.page_gen));
    found = match(mem, routine_at).?;
    try testing.expectEqual(Routine.logf, found.routine);
    try mem.write16(fs_div_at + ti_code.fs_div.len - 1, 0x0000);
    try testing.expect(!found.current(mem.page_gen));
    try testing.expectEqual(null, match(mem, routine_at));
}

/// Checks `signature` against `code`: length, wildcards on the null words, hashes.
fn expectSignature(signature: *const Signature, code: []const ?u16) !void {
    try testing.expectEqual(code.len, signature.len);
    var words: [max_signature_len]u16 = undefined;
    for (words[0..code.len], code, 0..) |*word, expected, k| {
        const wildcard = for (signature.wildcards) |range| {
            if (k >= range.start and k < range.start + range.len) break true;
        } else false;
        try testing.expectEqual(expected == null, wildcard);
        word.* = expected orelse 0;
    }
    try testing.expectEqual(prefixOf(words[0..2]), signature.prefix);
    try testing.expectEqual(digestOf(words[0..code.len], signature.wildcards), signature.digest);
}

test "signatures hash the routines' code" {
    try expectSignature(&ull_cmp_signature, &ti_code.ull_cmp);
    try expectSignature(&ull_mod_signature, &ti_code.ull_mod);
    try expectSignature(&maindiv_signature, &ti_code.maindiv);
    try expectSignature(&fs_div_signature, &ti_code.fs_div);
    try expectSignature(&logf_signature, &ti_code.logf);
}

/// `FS$$DIV` without a zero operand nor an exponent out of range: the
/// instructions from its entry to its return, none of the branches taken
/// (the repeated SUBCU and NORM counted per repetition).
const fs_div_cycles = 219;
const fs_div_instructions = 192;

/// Registers `FS$$DIV` changes before it knows whether it leaves its main path.
const Saved = struct {
    acc: u32,
    p: u32,
    xt: u32,
    xar: [8]u32,
    st0: cpu_mod.St0,

    fn save(cpu: *const Cpu) Saved {
        return .{ .acc = cpu.acc, .p = cpu.p, .xt = cpu.xt, .xar = cpu.xar, .st0 = cpu.st0 };
    }

    fn restore(self: *const Saved, cpu: *Cpu) void {
        cpu.acc = self.acc;
        cpu.p = self.p;
        cpu.xt = self.xt;
        cpu.xar = self.xar;
        cpu.st0 = self.st0;
    }
};

fn ar(cpu: *const Cpu, n: u3) u16 {
    return @truncate(cpu.xar[n]);
}

fn setAr(cpu: *Cpu, n: u3, v: u16) void {
    cpu.xar[n] = (cpu.xar[n] & 0xFFFF_0000) | v;
}

/// `ADD loc16,#16bit` on AH or AL: V cleared first.
fn addImm16(cpu: *Cpu, value: u16, imm: u16) u16 {
    cpu.st0.v = false;
    return cpu.addSub16(value, imm, false);
}

fn lslAcc(cpu: *Cpu, shift: u5) void {
    cpu.st0.c = (cpu.acc << (shift - 1)) & 0x8000_0000 != 0;
    cpu.acc <<= shift;
    cpu.setNz32(cpu.acc);
}

/// SFR ACC with SXM clear.
fn sfrAcc(cpu: *Cpu, shift: u5) void {
    cpu.st0.c = (cpu.acc >> (shift - 1)) & 1 != 0;
    cpu.acc >>= shift;
    cpu.setNz32(cpu.acc);
}

fn lsrAh(cpu: *Cpu, shift: u4) void {
    const v = cpu.ah();
    cpu.st0.c = (v >> (shift - 1)) & 1 != 0;
    cpu.setAh(v >> shift);
    cpu.setNz16(cpu.ah());
}

fn lslAh(cpu: *Cpu, shift: u4) void {
    const shifted = @as(u32, cpu.ah()) << shift;
    cpu.st0.c = shifted & 0x1_0000 != 0;
    cpu.setAh(@truncate(shifted));
    cpu.setNz16(@truncate(shifted));
}

fn movAx(cpu: *Cpu, comptime high: bool, v: u16) void {
    if (high) cpu.setAh(v) else cpu.setAl(v);
    cpu.setNz16(v);
}

/// `RPT #31 || NORM ACC,XARn--`.
fn norm32(cpu: *Cpu, n: u3) void {
    for (0..32) |_| {
        const top = cpu.acc >> 30;
        if (cpu.acc != 0 and (top == 0 or top == 3)) {
            cpu.acc <<= 1;
            cpu.st0.tc = false;
            cpu.xar[n] -%= 1;
        } else {
            cpu.st0.tc = true;
        }
    }
    cpu.setNz32(cpu.acc);
}

fn fsDiv(cpu: *Cpu, budget: u64) Error!?Result {
    if (fs_div_cycles > budget) return null;
    const sp0 = cpu.sp;
    const xar_pushed = cpu.xar;
    const op1 = fsDivBody(cpu) orelse return null;
    try writeFsDivFrame(cpu, sp0, &xar_pushed, op1);
    const return_pc = cpu.rpc;
    const high = try cpu.mem.read16(sp0 -% 1);
    const low = try cpu.mem.read16(sp0 -% 2);
    cpu.sp = sp0 -% 2;
    cpu.rpc = @truncate(@as(u32, high) << 16 | low);
    return .{ .pc = return_pc, .cycles = fs_div_cycles, .instructions = fs_div_instructions };
}

/// The stack words `FS$$DIV` writes from `sp0`, its SP on entry: XAR0..XAR3
/// pushed, then operand 1.
fn writeFsDivFrame(cpu: *Cpu, sp0: u16, xar_pushed: *const [8]u32, op1: u32) Error!void {
    for (0..4) |k| try cpu.mem.write32(sp0 +% @as(u16, @intCast(2 * k)), xar_pushed[k]);
    try cpu.mem.write32(sp0 +% 8, op1);
}

/// `FS$$DIV` on the registers, from its entry to its return, with neither
/// stack access nor SP change: returns operand 1 as saved on the stack, or
/// null with the registers as on entry for the paths left to the interpreter.
fn fsDivBody(cpu: *Cpu) ?u32 {
    const saved: Saved = .save(cpu);
    const xar_pushed = cpu.xar;
    // MOVL *SP++,XAR0..XAR3; ADDB SP,#2; CLRC SXM
    cpu.st0.sxm = false;
    // Operand 1: sign in AR4, exponent + 128 in AH, saved at *-SP[2].
    cpu.acc = cpu.rh[0];
    cpu.setNz32(cpu.acc);
    if (cpu.st0.z) return leaveToInterpreter(cpu, &saved);
    cpu.xar[4] = cpu.ah();
    movAx(cpu, true, cpu.ah() & 0x7F);
    cpu.setAh(addImm16(cpu, cpu.ah(), 0x80));
    const op1 = cpu.acc;
    movAx(cpu, true, ar(cpu, 4));
    lsrAh(cpu, 7);
    cpu.xar[4] = cpu.ah();
    // Operand 2: mantissa in AR1:AR0.
    cpu.acc = cpu.rh[1];
    cpu.setNz32(cpu.acc);
    if (cpu.st0.z) return leaveToInterpreter(cpu, &saved);
    cpu.xar[5] = cpu.ah();
    movAx(cpu, true, cpu.ah() & 0x7F);
    cpu.setAh(addImm16(cpu, cpu.ah(), 0x80));
    cpu.xar[1] = cpu.ah();
    cpu.xar[0] = cpu.al();
    movAx(cpu, true, ar(cpu, 5));
    lsrAh(cpu, 7);
    cpu.xar[5] = cpu.ah();
    // Sign of the result in AR6, exponent difference in AR7.
    movAx(cpu, true, ar(cpu, 4));
    movAx(cpu, true, cpu.ah() ^ ar(cpu, 5));
    movAx(cpu, true, cpu.ah() & 0x0100);
    setAr(cpu, 6, cpu.ah());
    setAr(cpu, 4, ar(cpu, 4) & 0xFF);
    cpu.setNz16(ar(cpu, 4));
    setAr(cpu, 5, ar(cpu, 5) & 0xFF);
    cpu.setNz16(ar(cpu, 5));
    cpu.xar[4] +%= 127;
    movAx(cpu, false, ar(cpu, 4));
    cpu.setAl(cpu.addSub16(cpu.al(), ar(cpu, 5), true));
    setAr(cpu, 7, cpu.al());
    if (cpu.st0.n) return leaveToInterpreter(cpu, &saved);
    cpu.setAl(addImm16(cpu, cpu.al(), 0xFF01));
    if (!cpu.st0.z and !cpu.st0.n) return leaveToInterpreter(cpu, &saved);
    // Mantissa division: three SUBCU rounds, then the correction product.
    movAx(cpu, true, ar(cpu, 1));
    movAx(cpu, false, ar(cpu, 0));
    lslAcc(cpu, 7);
    cpu.xar[1] = cpu.ah();
    cpu.xar[0] = cpu.al();
    cpu.acc = op1;
    cpu.setNz32(cpu.acc);
    lslAcc(cpu, 6);
    cpu.subcuSteps(ar(cpu, 1), 15);
    cpu.xar[3] = cpu.al();
    cpu.acc = cpu.addSub32(cpu.acc, ar(cpu, 3), 0, true);
    cpu.subcuSteps(ar(cpu, 1), 11);
    setAr(cpu, 2, @truncate(cpu.acc << 5));
    cpu.setT(ar(cpu, 3));
    cpu.acc = @as(u32, ar(cpu, 3)) * ar(cpu, 0);
    cpu.setNz32(cpu.acc);
    sfrAcc(cpu, 1);
    cpu.subcuSteps(ar(cpu, 1), 12);
    lslAcc(cpu, 4);
    // MOVB AH,#0
    cpu.setAh(0);
    cpu.st0.n = false;
    cpu.st0.z = true;
    lslAcc(cpu, 1);
    // NEG ACC
    if (cpu.acc == 0x8000_0000) {
        cpu.st0.v = true;
        if (cpu.st0.ovm) cpu.acc = 0x7FFF_FFFF;
    } else {
        cpu.acc = 0 -% cpu.acc;
    }
    cpu.st0.c = cpu.acc == 0;
    cpu.setNz32(cpu.acc);
    cpu.acc = cpu.addSub32(cpu.acc, ar(cpu, 2), @intFromBool(cpu.st0.c), false);
    cpu.setAh(cpu.addSub16(cpu.ah(), ar(cpu, 3), false));
    sfrAcc(cpu, 1);
    // Normalisation, the exponent in AR7.
    setAr(cpu, 7, addImm16(cpu, ar(cpu, 7), 1));
    norm32(cpu, 7);
    cpu.acc = cpu.addSub32(cpu.acc, 32, 0, false);
    sfrAcc(cpu, 1);
    setAr(cpu, 7, addImm16(cpu, ar(cpu, 7), 1));
    norm32(cpu, 7);
    cpu.p = cpu.acc;
    movAx(cpu, false, ar(cpu, 7));
    if (cpu.st0.z or cpu.st0.n) return leaveToInterpreter(cpu, &saved);
    cpu.setAl(addImm16(cpu, cpu.al(), 0xFF01));
    if (!cpu.st0.n) return leaveToInterpreter(cpu, &saved);
    // Packing: sign, exponent, mantissa.
    cpu.acc = cpu.p;
    cpu.setNz32(cpu.acc);
    sfrAcc(cpu, 7);
    movAx(cpu, true, cpu.ah() & 0x7F);
    cpu.xar[3] = cpu.ah();
    cpu.xar[2] = cpu.al();
    cpu.acc = @as(u32, ar(cpu, 6)) << 16;
    cpu.setNz32(cpu.acc);
    cpu.setAh(cpu.addSub16(cpu.ah(), ar(cpu, 7), false));
    lslAh(cpu, 7);
    cpu.acc = cpu.addSub32(cpu.acc, ar(cpu, 2), @intFromBool(cpu.st0.c), false);
    cpu.setAh(cpu.addSub16(cpu.ah(), ar(cpu, 3), false));
    cpu.rh[0] = cpu.acc;
    // XAR0..XAR3 popped back as on entry.
    cpu.xar[0..4].* = xar_pushed[0..4].*;
    return op1;
}

/// Leaves `FS$$DIV` to the interpreter: the registers back as on entry.
fn leaveToInterpreter(cpu: *Cpu, saved: *const Saved) ?u32 {
    saved.restore(cpu);
    return null;
}

/// `logf` from its entry to the `ADDF32` before the `SB LEQ` testing i
/// (`LCR FS$$DIV` included, `FS$$DIV` itself excluded).
const logf_head_cycles = 98;
const logf_head_instructions = 80;

/// How `logf` combines the polynomial with the exponent k, after the head.
const LogfTail = enum {
    /// i <= 0, k != 0 (the common case).
    k,
    /// i <= 0, k == 0.
    no_k,
    /// i > 0 (f close to sqrt(2) - 1), k == 0: the hfsq variant.
    hfsq_no_k,
    /// i > 0, k != 0.
    hfsq_k,

    /// From the `SB LEQ` to the `LRETR` included.
    fn cycles(self: LogfTail) u32 {
        return switch (self) {
            .k => 39,
            .no_k => 38,
            .hfsq_no_k => 36,
            .hfsq_k => 43,
        };
    }

    fn instructions(self: LogfTail) u32 {
        return switch (self) {
            .k => 24,
            .no_k => 17,
            .hfsq_no_k => 21,
            .hfsq_k => 28,
        };
    }
};

/// Saved by `logf` before it changes anything, for the fallback to the
/// interpreter: what `Saved` holds and the FPU registers.
const LogfSaved = struct {
    regs: Saved,
    rh: [8]u32,
    stf: cpu_mod.Stf,

    fn save(cpu: *const Cpu) LogfSaved {
        return .{ .regs = .save(cpu), .rh = cpu.rh, .stf = cpu.stf };
    }

    fn restore(self: *const LogfSaved, cpu: *Cpu) void {
        self.regs.restore(cpu);
        cpu.rh = self.rh;
        cpu.stf = self.stf;
    }
};

const fpuOperand = cpu_mod.fpuOperand;
const floatHi = cpu_mod.floatHi;

/// `ADDF32` / `SUBF32` / `MPYF32 RaH,RbH,RcH`: Ra = Rb op Rc.
fn fpuArith(cpu: *Cpu, comptime op: enum { add, sub, mul }, ra: u3, rb: u3, rc: u3) void {
    const b = fpuOperand(cpu.rh[rb]);
    const c = fpuOperand(cpu.rh[rc]);
    cpu.rh[ra] = switch (op) {
        .add => cpu.arithF32(.add, b, c),
        .sub => cpu.arithF32(.sub, b, c),
        .mul => cpu.arithF32(.mul, b, c),
    };
}

/// `ASRL ACC,T` with T = 23.
fn asrlAcc23(cpu: *Cpu) void {
    cpu.st0.c = (cpu.acc >> 22) & 1 != 0;
    cpu.acc = @bitCast(@as(i32, @bitCast(cpu.acc)) >> 23);
    cpu.setNz32(cpu.acc);
}

/// `MOVL ACC,loc32`, any form: N and Z set.
fn movAcc(cpu: *Cpu, v: u32) void {
    cpu.acc = v;
    cpu.setNz32(v);
}

/// fdlibm's `logf` for the positive normal operands with |x - 1| not small:
/// x = 2^k (1 + f), log(1 + f) from s = f / (2 + f) (`FS$$DIV`, the only
/// call) and a polynomial in s^2. Special operands (0, negative, denormal,
/// infinity, NaN) and the short series for f close to 0 are interpreted.
fn logf(cpu: *Cpu, budget: u64) Error!?Result {
    const ix = cpu.rh[0];
    const ix_signed: i32 = @bitCast(ix);
    if (ix_signed < 0x0080_0000 or ix_signed >= 0x7F80_0000) return null;
    const hx = ix & 0x007F_FFFF;
    if ((hx + 0x8000) & 0x007F_FFFF < 0xC000) return null;
    const k = (ix_signed >> 23) - 127 + @as(i32, @intCast(((hx + 0x4A_FB20) >> 23) & 1));
    const i_positive = @as(i32, @bitCast((hx -% 0x30_A3D0) | (0x35_C288 -% hx))) > 0;
    const tail: LogfTail = if (i_positive)
        (if (k == 0) .hfsq_no_k else .hfsq_k)
    else
        (if (k == 0) .no_k else .k);
    const cycles = logf_head_cycles + fs_div_cycles + tail.cycles();
    if (cycles > budget) return null;

    const saved: LogfSaved = .save(cpu);
    const sp0 = cpu.sp;
    const rpc0 = cpu.rpc;
    // MOVL *SP++,XAR1; MOVL *SP++,XAR2; MOV32 *SP++,R4H..R7H; ADDB SP,#2:
    // written at the end, popped back as on entry.
    const xar1_pushed = cpu.xar[1];
    const xar2_pushed = cpu.xar[2];
    const rh_pushed = cpu.rh[4..8].*;
    // MOV32 XAR6,R0H; MOVB AL,#0; MOVB AH,#0x80; MOVL XAR2,XAR6;
    // CMPL ACC,XAR6; SB LEQ (taken).
    cpu.xar[6] = ix;
    movAx(cpu, false, 0);
    movAx(cpu, true, 0x80);
    cpu.xar[2] = ix;
    cpu.compare(@as(i32, @bitCast(cpu.acc)), ix_signed, cpu.acc, ix);
    // MOVB XAR1,#0; MOVB AL,#0; MOV AH,#0x7F80; CMPL ACC,XAR2; SB GT (taken).
    cpu.xar[1] = 0;
    movAx(cpu, false, 0);
    movAx(cpu, true, 0x7F80);
    cpu.compare(@as(i32, @bitCast(cpu.acc)), ix_signed, cpu.acc, ix);
    // k = (ix >> 23) - 127 in XAR1; MOVL P,XAR2; MOVL ACC,XAR2;
    // MOV T,#23; AND PH,#0x7F; ASRL ACC,T; ADDL ACC,XAR1; SUBB ACC,#127;
    // MOVL XAR1,ACC.
    cpu.p = cpu.xar[2];
    movAcc(cpu, cpu.xar[2]);
    cpu.setT(23);
    const ph: u16 = @truncate((cpu.p >> 16) & 0x7F);
    cpu.p = (cpu.p & 0xFFFF) | @as(u32, ph) << 16;
    cpu.setNz16(ph);
    asrlAcc23(cpu);
    cpu.acc = cpu.addSub32(cpu.acc, cpu.xar[1], 0, false);
    cpu.acc = cpu.addSub32(cpu.acc, 127, 0, true);
    cpu.xar[1] = cpu.acc;
    // i = (hx + 0x4AFB20) & 0x800000, k += i >> 23: MOV AL,#0xFB20;
    // MOVB AH,#0x4A; ADDL ACC,P; MOVL XAR6,ACC; ASRL ACC,T; MOVB AH,#0;
    // ANDB AL,#1; ADDL XAR1,ACC.
    movAx(cpu, false, 0xFB20);
    movAx(cpu, true, 0x4A);
    cpu.acc = cpu.addSub32(cpu.acc, cpu.p, 0, false);
    cpu.xar[6] = cpu.acc;
    asrlAcc23(cpu);
    movAx(cpu, true, 0);
    movAx(cpu, false, cpu.al() & 1);
    cpu.xar[1] = cpu.addSub32(cpu.xar[1], cpu.acc, 0, false);
    // x = hx | (i ^ 0x3F800000) in R0H: MOVL ACC,XAR6; ANDB AH,#0x80;
    // ANDB AL,#0; XOR AH,#0x3F80; OR AL,PL; OR AH,PH; MOV32 R0H,ACC.
    movAcc(cpu, cpu.xar[6]);
    movAx(cpu, true, cpu.ah() & 0x80);
    movAx(cpu, false, 0);
    movAx(cpu, true, cpu.ah() ^ 0x3F80);
    movAx(cpu, false, cpu.al() | @as(u16, @truncate(cpu.p)));
    movAx(cpu, true, cpu.ah() | @as(u16, @truncate(cpu.p >> 16)));
    cpu.rh[0] = cpu.acc;
    // MOVL XAR4,#0xC000; MOVL XAR2,P; MOVL ACC,P; ADD ACC,#1 << 15;
    // f = x - 1 in R4H; ANDB AH,#0x7F; CMPL ACC,XAR4; B LT (not taken).
    cpu.xar[4] = 0xC000;
    cpu.xar[2] = cpu.p;
    movAcc(cpu, cpu.p);
    cpu.acc = cpu.addSub32(cpu.acc, 0x8000, 0, false);
    cpu.rh[4] = cpu.arithF32(.add, fpuOperand(cpu.rh[0]), floatHi(0xBF80));
    movAx(cpu, true, cpu.ah() & 0x7F);
    cpu.compare(@as(i32, @bitCast(cpu.acc)), 0xC000, cpu.acc, 0xC000);
    // s = f / (2 + f): ADDF32 R1H,#2.0,R4H; MOV32 R0H,R4H,UNCF; LCR FS$$DIV.
    cpu.rh[1] = cpu.arithF32(.add, fpuOperand(cpu.rh[4]), floatHi(0x4000));
    cpu.rh[0] = cpu.rh[4];
    cpu.setFpuMoveFlags(cpu.rh[0]);
    const xar_at_div = cpu.xar;
    const op1 = fsDivBody(cpu) orelse {
        saved.restore(cpu);
        return null;
    };
    // Polynomial: z = s^2 (R5H), w = z^2 (R3H), t1 = w (Lg2 + w Lg4) (R6H
    // then R5H), t2 = z (Lg1 + w Lg3) (R2H), R = t1 + t2 (R3H), with the
    // integer computation of i interleaved.
    // MOVIZ / MOVXI pairs: the constant is complete before it is read.
    cpu.rh[7] = 0x3F2A_AAAA;
    cpu.rh[2] = 0x3E91 << 16;
    fpuArith(cpu, .mul, 5, 0, 0);
    movAcc(cpu, cpu.xar[2]);
    cpu.xar[4] = 0x30_A3D0;
    cpu.rh[2] |= 0xE9EE;
    fpuArith(cpu, .mul, 3, 5, 5);
    cpu.rh[1] = cpu.xar[1];
    cpu.acc = cpu.addSub32(cpu.acc, cpu.xar[4], 0, true);
    fpuArith(cpu, .mul, 6, 2, 3);
    cpu.xar[4] = 0x35_C288;
    cpu.rh[2] = 0x3E78 << 16;
    cpu.p = cpu.xar[4];
    cpu.rh[2] |= 0x9E26;
    fpuArith(cpu, .add, 6, 6, 7);
    cpu.p = cpu.addSubUnsigned32(cpu.p, cpu.xar[2], true);
    const k_int: i32 = @bitCast(cpu.rh[1]);
    cpu.rh[1] = cpu.finishF32(@floatFromInt(k_int), @floatFromInt(k_int));
    fpuArith(cpu, .mul, 7, 2, 3);
    movAx(cpu, false, cpu.al() | @as(u16, @truncate(cpu.p)));
    fpuArith(cpu, .mul, 5, 5, 6);
    cpu.rh[6] = 0x3ECC_CE13;
    fpuArith(cpu, .add, 2, 6, 7);
    movAx(cpu, true, cpu.ah() | @as(u16, @truncate(cpu.p >> 16)));
    fpuArith(cpu, .mul, 2, 3, 2);
    cpu.setNz32(cpu.acc);
    fpuArith(cpu, .add, 3, 2, 5);
    std.debug.assert((cpu.st0.z or cpu.st0.n) != i_positive);
    // R1H holds dk, R4H f, R3H R, R0H s. ln2_hi = 0x3F317180, ln2_lo =
    // 0x3717F7D1.
    if (i_positive) {
        // hfsq = 0.5 f^2: MPYF32 R2H,#0.5,R4H; MOVL ACC,XAR1;
        // MPYF32 R2H,R4H,R2H; SB EQ.
        cpu.rh[2] = cpu.arithF32(.mul, fpuOperand(cpu.rh[4]), floatHi(0x3F00));
        movAcc(cpu, cpu.xar[1]);
        fpuArith(cpu, .mul, 2, 4, 2);
        if (tail == .hfsq_k) {
            // dk ln2_hi - ((hfsq - (s (hfsq + R) + dk ln2_lo)) - f).
            fpuArith(cpu, .add, 5, 3, 2);
            cpu.rh[3] = 0x3717 << 16;
            cpu.rh[7] = 0x3F31 << 16;
            fpuArith(cpu, .mul, 0, 0, 5);
            cpu.rh[3] |= 0xF7D1;
            fpuArith(cpu, .mul, 5, 3, 1);
            cpu.rh[7] |= 0x7180;
            fpuArith(cpu, .add, 0, 0, 5);
            fpuArith(cpu, .mul, 1, 7, 1);
            fpuArith(cpu, .sub, 0, 2, 0);
            logfFinishK(cpu);
        } else {
            // f - (hfsq - s (hfsq + R)).
            fpuArith(cpu, .add, 1, 3, 2);
            fpuArith(cpu, .mul, 0, 0, 1);
            fpuArith(cpu, .sub, 0, 2, 0);
            fpuArith(cpu, .sub, 0, 4, 0);
        }
    } else {
        // MOVL ACC,XAR1; SB EQ.
        movAcc(cpu, cpu.xar[1]);
        if (tail == .k) {
            // dk ln2_hi - ((s (f - R) - dk ln2_lo) - f).
            fpuArith(cpu, .sub, 5, 4, 3);
            cpu.rh[2] = 0x3717 << 16;
            cpu.rh[3] = 0x3F31 << 16;
            cpu.rh[2] |= 0xF7D1;
            fpuArith(cpu, .mul, 0, 0, 5);
            fpuArith(cpu, .mul, 2, 2, 1);
            cpu.rh[3] |= 0x7180;
            fpuArith(cpu, .sub, 0, 0, 2);
            fpuArith(cpu, .mul, 1, 3, 1);
            logfFinishK(cpu);
        } else {
            // f - s (f - R).
            fpuArith(cpu, .sub, 1, 4, 3);
            fpuArith(cpu, .mul, 0, 0, 1);
            fpuArith(cpu, .sub, 0, 4, 0);
        }
    }
    // SUBB SP,#2; MOV32 R7H..R4H,*--SP,UNCF; MOVL XAR2,*--SP;
    // MOVL XAR1,*--SP; LRETR.
    var r: u3 = 7;
    while (r >= 4) : (r -= 1) {
        cpu.rh[r] = rh_pushed[r - 4];
        cpu.setFpuMoveFlags(cpu.rh[r]);
    }
    cpu.xar[2] = xar2_pushed;
    cpu.xar[1] = xar1_pushed;

    // The stack words written: the pushes of `logf` from SP, the return
    // address pushed by the LCR (RPC on entry), the frame of `FS$$DIV`.
    try cpu.mem.write32(sp0, xar1_pushed);
    try cpu.mem.write32(sp0 +% 2, xar2_pushed);
    for (rh_pushed, 0..) |v, n| try cpu.mem.write32(sp0 +% @as(u16, @intCast(4 + 2 * n)), v);
    try cpu.mem.write16(sp0 +% 14, @truncate(rpc0));
    try cpu.mem.write16(sp0 +% 15, @truncate(rpc0 >> 16));
    try writeFsDivFrame(cpu, sp0 +% 16, &xar_at_div, op1);
    const high = try cpu.mem.read16(sp0 -% 1);
    const low = try cpu.mem.read16(sp0 -% 2);
    cpu.sp = sp0 -% 2;
    cpu.rpc = @truncate(@as(u32, high) << 16 | low);
    return .{
        .pc = rpc0,
        .cycles = cycles,
        .instructions = logf_head_instructions + fs_div_instructions + tail.instructions(),
    };
}

/// `$C$L10`, the end of the paths with k != 0: SUBF32 R0H,R0H,R4H; NOP;
/// SUBF32 R0H,R1H,R0H.
fn logfFinishK(cpu: *Cpu) void {
    fpuArith(cpu, .sub, 0, 0, 4);
    fpuArith(cpu, .sub, 0, 1, 0);
}
