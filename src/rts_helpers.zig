//! Native runs of C28x compiler run-time support routines.
//!
//! The TI compiler calls library routines for operations the CPU has no
//! instruction for: 64-bit integer compare and modulo, software float
//! division. Firmware that keeps 64-bit timestamps calls them all the time, and
//! interpreting them costs a large share of the emulation time.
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
};

/// Code of the TI run-time support library (COFF ABI). Null words are not
/// compared: they hold the absolute address of another routine.
const ull_cmp_code = [_]?u16{ 0x28AC, 0xFFFF, 0x0F42, 0x6003, 0xA9A9, 0x0F44, 0x56B1, 0x00AC, 0x56B6, 0x01AC, 0x92AC, 0x7620 };

const ull_mod_code = [_]?u16{
    0xD500, 0xA0BD, 0xA0BD, 0xA0BD, 0xA0BD, 0xA0BD, 0xA0BD, 0x8AA9, 0xA9A5, 0x0F50, 0x6003, 0xA9A9, 0x0F52, 0x6111, 0x680E,
    0x0650, 0x6110, 0x0650, 0x1E4A, 0x0652, 0x1E4C, 0xA8A9, null,   null,   0x0646, 0xA348, 0xFE8C, 0x0006, 0xA8A9, 0x6FFD,
    0x5633, 0x6FFB, 0x0200, 0xA8AB, 0xF61F, 0x5617, 0x0052, 0xA0AB, 0xF61F, 0x5617, 0x0052, 0xFF5A, 0x0200, 0x6FEF,
};
/// Index in `ull_mod_code` of the `LCR MAINDIV` instruction.
const ull_mod_lcr = 22;

const maindiv_code = [_]?u16{
    0xD03F, 0x565E, 0x565E, 0x640E, 0x5635, 0x5652, 0x21A5, 0x5635, 0x5652, 0x22A8, 0x93A0, 0x9FAC, 0x9FA5, 0x97A0, 0x2AA8,
    0x56A0, 0xD881, 0x56A0, 0x8AA9, 0xA9A5, 0x064A, 0xFF53, 0x1E4A, 0xFF5A, 0x0648, 0xFF53, 0x1E48, 0x0F4C, 0x6003, 0xA9A9,
    0x0F4E, 0x680A, 0x0648, 0x565D, 0x004E, 0x5654, 0x004C, 0x1E48, 0xA94A, 0x3B08, 0x6F03, 0x0648, 0x2908, 0x0646, 0xFF53,
    0x1E46, 0x0644, 0xFF53, 0x1E44, 0xA8A9, 0xA0AB, 0x0008, 0xFFDE, 0x0006,
};

const fs_div_code = [_]?u16{
    0x3ABD, 0xB2BD, 0xAABD, 0xA2BD, 0xFE02, 0x2901, 0xBFA9, 0x0F12, 0xFF58, 0x615B, 0x5CA8, 0x917F, 0x08A8, 0x0080, 0x1E42,
    0x93A4, 0xFFD6, 0x5CA8, 0xBFA9, 0x0F16, 0x6167, 0x5DA8, 0x917F, 0x08A8, 0x0080, 0x59A8, 0x58A9, 0x93A5, 0xFFD6, 0x5DA8,
    0x93A4, 0x71A5, 0x18A8, 0x0100, 0x97A6, 0x18A4, 0x00FF, 0x18A5, 0x00FF, 0xDC7F, 0x92A4, 0x9EA5, 0x96A7, 0x644D, 0x08A9,
    0xFF01, 0x623E, 0x93A1, 0x92A0, 0xFF36, 0x59A8, 0x58A9, 0x0642, 0xFF35, 0xF60E, 0x1FA1, 0x5BA9, 0x01A3, 0xF60A, 0x1FA1,
    0x562D, 0x04A2, 0x2DA3, 0x36A0, 0xFF40, 0xF60B, 0x1FA1, 0xFF33, 0x9B00, 0xFF30, 0xFF54, 0x0CA2, 0x95A3, 0xFF40, 0x08A7,
    0x0001, 0xF61F, 0xFF77, 0x0920, 0xFF40, 0x08A7, 0x0001, 0xF61F, 0xFF77, 0xFF5A, 0x92A7, 0x6522, 0x08A9, 0xFF01, 0x6313,
    0xA9A9, 0xFF46, 0x917F, 0x5BA8, 0x5AA9, 0x25A6, 0x95A7, 0xFF96, 0x0CA2, 0x95A3, 0xBDA9, 0x0F12, 0xFE82, 0x82BE, 0x86BE,
    0x8BBE, 0x8EBE, 0x0006, 0x9B00, 0xFF57, 0x08A8, 0xFF7F, 0xFF5A, 0x93A6, 0x60F2, 0x28A8, 0x8000, 0x71AA, 0x92AB, 0x6FED,
    0xFF20, 0x0000, 0x6FEA, 0xFF5A, 0x93A4, 0x18A8, 0x0100, 0xFF96, 0x5CA8, 0xA9A9, 0x08A8, 0xFF7F, 0x1CA8, 0x8000, 0xCBA4,
    0x6FDD,
};

/// Most pages a matched routine and the routines it calls span.
const max_pages = 4;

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
    var found: Match = .{ .pc = pc };
    found.routine = blk: {
        if (codeAt(mem, &found, pc, &ull_cmp_code)) break :blk .ull_cmp;
        found.page_count = 0;
        if (codeAt(mem, &found, pc, &fs_div_code)) break :blk .fs_div;
        found.page_count = 0;
        if (codeAt(mem, &found, pc, &ull_mod_code)) {
            const lcr_hi = mem.words[pc + ull_mod_lcr];
            if (lcr_hi & 0xFFC0 == 0x7640) {
                const target: Address = @intCast(@as(u32, lcr_hi & 0x3F) << 16 | mem.words[pc + ull_mod_lcr + 1]);
                if (codeAt(mem, &found, target, &maindiv_code)) break :blk .ull_mod;
            }
        }
        return null;
    };
    return found;
}

/// Whether `code` is at `addr` in plain memory; its pages are added to `found`.
fn codeAt(mem: *Memory, found: *Match, addr: Address, code: []const ?u16) bool {
    if (@as(usize, addr) + code.len > memory.address_space_words) return false;
    // First word before the page lookups: most addresses fail there.
    if (mem.codeGeneration(addr) == null or mem.words[addr] != code[0].?) return false;
    if (!found.addPages(mem, addr, code.len)) return false;
    for (code[1..], mem.words[addr + 1 ..][0 .. code.len - 1]) |expected, word| {
        if (expected) |w| if (w != word) return false;
    }
    return true;
}

pub const Span = struct { start: Address, len: usize };

/// Code of `found`'s routine and of the routine it calls (empty if none).
pub fn spans(found: *const Match, mem: *const Memory) [2]Span {
    return switch (found.routine) {
        .ull_cmp => .{ .{ .start = found.pc, .len = ull_cmp_code.len }, .{ .start = found.pc, .len = 0 } },
        .fs_div => .{ .{ .start = found.pc, .len = fs_div_code.len }, .{ .start = found.pc, .len = 0 } },
        .ull_mod => blk: {
            const lcr_hi = mem.words[found.pc + ull_mod_lcr];
            const target: Address = @intCast(@as(u32, lcr_hi & 0x3F) << 16 | mem.words[found.pc + ull_mod_lcr + 1]);
            break :blk .{ .{ .start = found.pc, .len = ull_mod_code.len }, .{ .start = target, .len = maindiv_code.len } };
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
    rh: [2]u32 = .{ 0, 0 },
};

const Final = struct {
    acc: u32,
    p: u32,
    xt: u32,
    xar: [8]u32,
    sp: u16,
    rpc: Address,
    st0: u16,
    rh: [2]u32,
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
        .ull_cmp => &ull_cmp_code,
        .ull_mod => &ull_mod_code,
        .fs_div => &fs_div_code,
    };
    for (code, 0..) |word, k| try mem.write16(@intCast(routine_at + k), word orelse 0);
    switch (routine) {
        .ull_cmp => {
            // FFC XAR7,#routine
            try mem.write16(caller_at, 0x00C0 | @as(u16, @intCast(routine_at >> 16)));
            try mem.write16(caller_at + 1, @truncate(routine_at));
        },
        .fs_div => {
            // LCR #routine
            try mem.write16(caller_at, 0x7640 | @as(u16, @intCast(routine_at >> 16)));
            try mem.write16(caller_at + 1, @truncate(routine_at));
        },
        .ull_mod => {
            const maindiv_at: Address = routine_at + ull_mod_code.len;
            for (maindiv_code, 0..) |word, k| try mem.write16(@intCast(maindiv_at + k), word.?);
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
    cpu.rh[0..2].* = setup.rh;
    cpu.sp = sp_start;
    cpu.rpc = 0x3F_1234;
    var runs: usize = 0;
    while (true) : (runs += 1) {
        try testing.expect(runs < 100_000);
        const limit = if (slice) |n| cpu.cycles + n else std.math.maxInt(u64);
        if (try cpu.run(limit) == .software_breakpoint) break;
    }
    native_runs.* = cpu.rts_matches.native_runs;
    var final: Final = .{
        .acc = cpu.acc,
        .p = cpu.p,
        .xt = cpu.xt,
        .xar = cpu.xar,
        .sp = cpu.sp,
        .rpc = cpu.rpc,
        .st0 = @bitCast(cpu.st0),
        .rh = cpu.rh[0..2].*,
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
        setup.rh = .{ random.int(u32), random.int(u32) };
        // Mostly ordinary values, then zeros, extreme exponents, infinities
        // and NaNs, denormals.
        for (&setup.rh) |*operand| switch (k % 10) {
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
    for (ull_cmp_code, 0..) |word, k| try mem.write16(@intCast(routine_at + k), word.?);
    const found = match(mem, routine_at).?;
    try testing.expectEqual(Routine.ull_cmp, found.routine);
    try testing.expect(found.current(mem.page_gen));
    try mem.write16(routine_at + ull_cmp_code.len - 1, 0x0000);
    try testing.expect(!found.current(mem.page_gen));
    try testing.expectEqual(null, match(mem, routine_at));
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
    const saved: Saved = .save(cpu);
    const sp0 = cpu.sp;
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
    // The stack words written: XAR0..XAR3 pushed, operand 1. Popped back:
    // XAR0..XAR3 as on entry.
    for (0..4) |k| try cpu.mem.write32(sp0 +% @as(u16, @intCast(2 * k)), xar_pushed[k]);
    try cpu.mem.write32(sp0 +% 8, op1);
    cpu.xar[0..4].* = xar_pushed[0..4].*;
    const return_pc = cpu.rpc;
    const high = try cpu.mem.read16(sp0 -% 1);
    const low = try cpu.mem.read16(sp0 -% 2);
    cpu.sp = sp0 -% 2;
    cpu.rpc = @truncate(@as(u32, high) << 16 | low);
    return .{ .pc = return_pc, .cycles = fs_div_cycles, .instructions = fs_div_instructions };
}

/// Leaves `FS$$DIV` to the interpreter: the registers back as on entry.
fn leaveToInterpreter(cpu: *Cpu, saved: *const Saved) ?Result {
    saved.restore(cpu);
    return null;
}
