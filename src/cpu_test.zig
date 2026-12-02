//! CPU core tests: one test per supported instruction (register/memory effects
//! and cycle count), plus `led_blink` startup from `code_start` to `main` and
//! the `rts_math` results checked against the same computations on the host.
//!
//! Instruction tests run small programs placed in RAMLS0 (0x8000), with the
//! stack at its reset location (0x400, RAMM1) and data in RAMLS2 (0x9000).
//! Opcodes were cross-checked against the TI assembler (`cl2000`/`dis2000`).
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const t = std.testing;

const memory = @import("memory.zig");
const elf_mod = @import("elf.zig");
const loader = @import("loader.zig");
const cpu_mod = @import("cpu.zig");
const peripherals = @import("peripherals.zig");
const pie_mod = @import("pie.zig");
const decode_mod = @import("decode.zig");
const mmio = @import("mmio.zig");
const trace = @import("trace.zig");

const Memory = memory.Memory;
const Address = memory.Address;
const Cpu = cpu_mod.Cpu;

const code_base: Address = 0x8000;
const data: Address = 0x9000;

const test_device = &@import("device/root.zig").f28p65x;

/// CPU in reset state with `code` loaded at `code_base`.
const Bench = struct {
    mem: Memory,
    cpu: Cpu,
    /// Attached by `attachPie`.
    pie: pie_mod.Pie,

    fn init(code: []const u16) !*Bench {
        const b = try t.allocator.create(Bench);
        errdefer t.allocator.destroy(b);
        b.mem = try Memory.init(t.allocator, test_device.regions);
        for (code, 0..) |word, k| try b.mem.write16(@intCast(code_base + k), word);
        b.cpu = Cpu.init(&b.mem, code_base);
        b.pie = .{};
        return b;
    }

    /// PIE attached and enabled: vectors fetched from its table (VMAP = 1).
    fn attachPie(b: *Bench) !void {
        try b.mem.attach(t.allocator, pie_mod.base, pie_mod.frame_words, mmio.Device.of(pie_mod.Pie, &b.pie));
        b.cpu.pie = &b.pie;
        b.pie.enabled = true;
    }

    fn deinit(b: *Bench) void {
        b.mem.deinit(t.allocator);
        t.allocator.destroy(b);
    }

    /// Executes one step; checks its cycle count and that PC moved by `size`
    /// words (pass null for flow-changing instructions).
    fn exec(b: *Bench, cycles: u64, size: ?u2) !void {
        const pc = b.cpu.pc;
        const start = b.cpu.cycles;
        try t.expectEqual(cpu_mod.Event.none, try b.cpu.step());
        try t.expectEqual(cycles, b.cpu.cycles - start);
        if (size) |words| try t.expectEqual(pc + words, b.cpu.pc);
    }

    fn rd(b: *Bench, addr: Address) !u16 {
        return b.mem.read16(addr);
    }

    fn wr(b: *Bench, addr: Address, v: u16) !void {
        try b.mem.write16(addr, v);
    }

    fn rd32(b: *Bench, addr: Address) !u32 {
        return b.mem.read32(addr);
    }

    fn wr32(b: *Bench, addr: Address, v: u32) !void {
        try b.mem.write32(addr, v);
    }

    fn expectNz(b: *Bench, n: bool, z: bool) !void {
        try t.expectEqual(n, b.cpu.st0.n);
        try t.expectEqual(z, b.cpu.st0.z);
    }
};

fn f32Bits(f: f32) u32 {
    return @bitCast(f);
}

test "led_blink runs from code_start to main" {
    var elf = try elf_mod.Elf.parse(t.allocator, @embedFile("led_blink_elf"));
    defer elf.deinit(t.allocator);
    var mem = try Memory.init(t.allocator, test_device.regions);
    defer mem.deinit(t.allocator);

    var cpu = Cpu.init(&mem, try loader.load(&mem, &elf));
    const main: memory.Address = @intCast(elf.findSymbol("main").?.value);
    try t.expectEqual(.none, try cpu.runUntil(main, 1_000_000));
    try t.expectEqual(main, cpu.pc);
    // C runtime state on entry to main.
    try t.expect(cpu.st1.objmode);
    try t.expect(!cpu.st1.amode);
    try t.expect(cpu.stf.rndf32);
    // Two return addresses pushed: _c_int00 -> _args_main -> main.
    try t.expectEqual(0x0404, cpu.sp);
}

/// Result slots of `examples/rts_math` (enum in its `main.c`), checked below.
const RtsSlot = enum(u16) {
    fadd, fsub, fmul, fdiv, fneg_div, fcmp, fabs, fmin, fmax,
    sqrtf, sinf, cosf, atan2f, fmodf, floorf,
    tmu_div, tmu_sqrt, tmu_sin, tmu_cos, tmu_atan2, tmu_atan, tmu_quad,
    f2i_pos, f2i_neg, f2u, i2f_pos, i2f_neg, u2f, f2i16, ll2f, f2ll_lo, f2ll_hi,
    mul32, div32, mod32, divu32, modu32, shr32, shru32, div16, mod16,
    mul64_lo, mul64_hi, div64_lo, div64_hi, mod64_lo, mod64_hi,
    divu64_lo, divu64_hi, modu64_lo, modu64_hi,
    shl64_lo, shl64_hi, shr64_lo, shr64_hi, shru64_lo, shru64_hi,
    cmp64, add64_lo, add64_hi,
    memcpy, memset, memmove, @"struct",
    fnptr, @"switch",
    crc32, popcnt, bitrev,
    count,
};

/// Expected `rts_math` results, computed on the host from the example's
/// inputs with C28x C semantics (16-bit `char`/`int`). Slots whose value
/// depends on RTS or TMU approximation algorithms are left null.
fn rtsExpected() [@intFromEnum(RtsSlot.count)]?u32 {
    const fa: f32 = 3.75;
    const fb: f32 = -1.25;
    const fneg: f32 = -12345.67;
    const ia: i32 = -1234567;
    const ib: i32 = 89;
    const ua: u32 = 0xDEADBEEF;
    const sa: i16 = -3000;
    const sb: i16 = 7;
    const la: i64 = -0x123456789A;
    const lb: i64 = 0x1234567;
    const ula: u64 = 0xFEDCBA9876543210;
    const shift: u5 = 13;
    const selector: u16 = 5;

    var r: [@intFromEnum(RtsSlot.count)]?u32 = @splat(null);
    const set = struct {
        fn one(res: *[@intFromEnum(RtsSlot.count)]?u32, slot: RtsSlot, v: u32) void {
            res[@intFromEnum(slot)] = v;
        }
        fn two(res: *[@intFromEnum(RtsSlot.count)]?u32, slot: RtsSlot, v: u64) void {
            res[@intFromEnum(slot)] = @truncate(v);
            res[@intFromEnum(slot) + 1] = @truncate(v >> 32);
        }
    };
    const bits = struct {
        fn of(f: f32) u32 {
            return @bitCast(f);
        }
        fn int(v: anytype) u32 {
            return @bitCast(@as(i32, v));
        }
    };

    set.one(&r, .fadd, bits.of(fa + fb));
    set.one(&r, .fsub, bits.of(fa - fb));
    set.one(&r, .fmul, bits.of(fa * fb));
    set.one(&r, .fdiv, bits.of(fa / fb));
    set.one(&r, .fcmp, 1);
    set.one(&r, .fabs, bits.of(@abs(fneg)));
    set.one(&r, .fmin, bits.of(fb));
    set.one(&r, .fmax, bits.of(fa));
    set.one(&r, .fmodf, bits.of(@rem(fneg, fa)));
    set.one(&r, .floorf, bits.of(@floor(fneg)));
    set.one(&r, .tmu_div, bits.of(fa / fb));
    set.one(&r, .f2i_pos, bits.int(@as(i32, @intFromFloat(fa * 1000.0))));
    set.one(&r, .f2i_neg, bits.int(@as(i32, @intFromFloat(fneg))));
    set.one(&r, .f2u, @intFromFloat(fa * 1.0e6));
    set.one(&r, .i2f_pos, bits.of(@floatFromInt(ib)));
    set.one(&r, .i2f_neg, bits.of(@floatFromInt(ia)));
    set.one(&r, .u2f, bits.of(@floatFromInt(ua)));
    set.one(&r, .f2i16, bits.int(@as(i16, @intFromFloat(fb * 100.0))));
    set.one(&r, .ll2f, bits.of(@floatFromInt(la)));
    set.two(&r, .f2ll_lo, @bitCast(@as(i64, @intFromFloat(fneg * 1.0e6))));

    set.one(&r, .mul32, @bitCast(ia *% ib));
    set.one(&r, .div32, @bitCast(@divTrunc(ia, ib)));
    set.one(&r, .mod32, @bitCast(@rem(ia, ib)));
    set.one(&r, .divu32, ua / @as(u32, @intCast(ib)));
    set.one(&r, .modu32, ua % @as(u32, @intCast(ib)));
    set.one(&r, .shr32, @bitCast(ia >> shift));
    set.one(&r, .shru32, ua >> shift);
    set.one(&r, .div16, bits.int(@divTrunc(sa, sb)));
    set.one(&r, .mod16, bits.int(@rem(sa, sb)));

    set.two(&r, .mul64_lo, @bitCast(la *% lb));
    set.two(&r, .div64_lo, @bitCast(@divTrunc(la, lb)));
    set.two(&r, .mod64_lo, @bitCast(@rem(la, lb)));
    set.two(&r, .divu64_lo, ula / @as(u64, @intCast(lb)));
    set.two(&r, .modu64_lo, ula % @as(u64, @intCast(lb)));
    set.two(&r, .shl64_lo, @as(u64, @bitCast(la)) << (@as(u6, shift) + 20));
    set.two(&r, .shr64_lo, @bitCast(la >> (@as(u6, shift) + 20)));
    set.two(&r, .shru64_lo, ula >> (@as(u6, shift) + 20));
    const ulb: u64 = @intCast(lb);
    set.one(&r, .cmp64, @as(u32, @intFromBool(la < lb)) | @as(u32, @intFromBool(ula > ulb)) << 1 |
        @as(u32, @intFromBool(la == -lb)) << 2 | @as(u32, @intFromBool(ula <= @as(u64, @bitCast(la)))) << 3);
    set.two(&r, .add64_lo, ula +% @as(u64, @bitCast(la)) -% ulb);

    // Memory: sizes are in 16-bit words (C28x char).
    var buffer: [64]u16 = undefined;
    for (&buffer, 0..) |*w, i| w.* = @truncate(i * shift);
    std.mem.copyBackwards(u16, buffer[3..43], buffer[0..40]);
    std.mem.copyForwards(u16, buffer[0..30], buffer[10..40]);
    var sum: u32 = 0;
    for (buffer) |w| sum = sum *% 31 +% w;
    set.one(&r, .memmove, sum);
    set.one(&r, .memset, 64 * selector);
    set.one(&r, .memcpy, (ua ^ (19 << 24)) + shift);
    set.one(&r, .@"struct", (ua ^ (7 << 24)) ^ bits.of(fa) ^ (shift + 1));

    var acc: i32 = ib;
    var x: u32 = ua;
    for (0..8) |i| {
        const k: u16 = @intCast(i);
        const arg = ia >> @intCast(i);
        acc = switch ((k + selector) & 3) {
            0 => acc +% arg,
            1 => acc -% arg,
            2 => acc *% arg,
            else => acc ^ arg,
        };
        x = switch ((k + selector) & 7) {
            0 => x +% 1,
            1 => x << 3,
            2 => x ^ 0x5A5A5A5A,
            3 => ~x,
            4 => x >> 5,
            5 => x *% 7,
            6 => x -% 0x1000,
            else => x | 0x8000_0001,
        };
    }
    set.one(&r, .fnptr, @bitCast(acc));
    set.one(&r, .@"switch", x);

    var bytes: [64]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(ua >> @intCast(i & 15));
    set.one(&r, .crc32, std.hash.Crc32.hash(&bytes));
    set.one(&r, .popcnt, @popCount(ua));
    set.one(&r, .bitrev, @bitReverse(ua));
    return r;
}

test "rts_math results match the host computations" {
    const devices = @import("device/root.zig");
    // F28P65x build (FPU64) and F28004x build (FPU32: doubles in software).
    try expectRtsMathResults(@embedFile("rts_math_elf"), &devices.f28p65x);
    try expectRtsMathResults(@embedFile("rts_math_f28004x_elf"), &devices.f280049);
}

fn expectRtsMathResults(image: []const u8, device: *const @import("device/root.zig").Device) !void {
    var rig: @import("test_rig.zig").Rig = undefined;
    try rig.init(t.allocator, image, .{ .target = device, .entry = .image, .arena = true });
    defer rig.deinit();
    const cpu = &rig.cpu;
    const mem = &rig.mem;
    // The F28004x build runs from the crystal: X1CNT counts in emulated time.
    rig.startTime();
    rig.periph.clocks.xtal_hz = @import("board/root.zig").presetByName(device.default_preset).?.xtal_hz;
    // Results block: value[count] (32-bit), checksum, done (1 once filled).
    const results = rig.symbol("rts_results");
    const count = @intFromEnum(RtsSlot.count);
    const done_addr = results + 2 * (count + 1);
    while (try mem.read32(done_addr) != 1) {
        try t.expect(cpu.cycles < 20_000_000);
        try t.expectEqual(.none, try cpu.step());
    }

    var failures: usize = 0;
    for (rtsExpected(), 0..) |expected, slot| {
        const actual = try mem.read32(@intCast(results + 2 * slot));
        const want = expected orelse continue;
        if (actual != want) {
            std.debug.print("rts_math slot {t}: 0x{x:0>8}, expected 0x{x:0>8}\n", .{ @as(RtsSlot, @enumFromInt(slot)), actual, want });
            failures += 1;
        }
    }
    // Library and TMU functions: within 2 ulp of the double-precision result.
    // The RTS division (`__c28xabi_divf`) is an integer reciprocal algorithm,
    // not always correctly rounded.
    const approx = [_]struct { RtsSlot, f64 }{
        .{ .fneg_div, 12345.669921875 / 3.75 },
        .{ .sqrtf, @sqrt(3.75) },
        .{ .sinf, @sin(@as(f64, @as(f32, 0.7))) },
        .{ .cosf, @cos(@as(f64, @as(f32, 0.7))) },
        .{ .atan2f, std.math.atan2(@as(f64, -1.25), 3.75) },
        .{ .tmu_sqrt, @sqrt(3.75) },
        .{ .tmu_sin, @sin(2.0 * std.math.pi * @as(f64, @as(f32, 0.15))) },
        .{ .tmu_cos, @cos(2.0 * std.math.pi * @as(f64, @as(f32, 0.15))) },
        .{ .tmu_atan2, std.math.atan2(@as(f64, -1.25), 3.75) / (2.0 * std.math.pi) },
    };
    for (approx) |entry| {
        const slot, const reference = entry;
        const actual: f32 = @bitCast(try mem.read32(@intCast(results + 2 * @as(Address, @intFromEnum(slot)))));
        const want: f32 = @floatCast(reference);
        const ulps = @abs(@as(i64, @as(i32, @bitCast(actual))) - @as(i32, @bitCast(want)));
        if (ulps > 2) {
            std.debug.print("rts_math slot {t}: {d}, expected {d} ({d} ulp)\n", .{ slot, actual, want, ulps });
            failures += 1;
        }
    }
    try t.expectEqual(0, failures);
}

/// Number of 32-bit `value[]` slots and of 16-bit words of the `int_math`
/// results block (layout in its `main.c`): `value[]`, `forms[64]` (written by
/// `forms.asm`), checksum, done.
const int_math_values = 63;
const int_math_words = 2 * int_math_values + 64 + 4;

/// Quotient and remainder of a truncated, Euclidean (remainder >= 0) or floored
/// (remainder of the denominator's sign) division.
fn hostDivision(comptime kind: enum { truncated, euclidean, floored }, n: i128, d: i128) [2]i128 {
    var q = @divTrunc(n, d);
    var r = @rem(n, d);
    switch (kind) {
        .truncated => {},
        .euclidean => if (r < 0) {
            q += if (d > 0) -1 else 1;
            r += if (d > 0) d else -d;
        },
        .floored => if (r != 0 and (r < 0) != (d < 0)) {
            q -= 1;
            r += d;
        },
    }
    return .{ q, r };
}

/// Host computation of the `int_math` results block.
fn intMathExpected() [int_math_words]u16 {
    const in = [8]i16{ -3000, 7, -32767, 1234, 0x7FFF, 3, 0xFF, 200 };
    const x = [6]i32{ 120, -45, 3001, -32768, 77, 9 };
    const c = [6]i32{ -7, 300, 12, 2, -1000, 32767 };
    const l: u32 = 0x0012_3456;
    const u: u16 = 0xBEEF;
    const v: u16 = 0x1234;
    const w32 = struct {
        fn of(value: i64) u32 {
            return @truncate(@as(u64, @bitCast(value)));
        }
    }.of;

    var mac: i32 = 0;
    for (x, c) |xi, ci| mac += xi * ci;
    const lo = struct {
        fn of(value: i128) u32 {
            return @truncate(@as(u128, @bitCast(value)));
        }
    }.of;
    const hi = struct {
        fn of(value: i128) u32 {
            return @truncate(@as(u128, @bitCast(value)) >> 32);
        }
    }.of;
    // Division inputs (`div_*`).
    const da = -1000003;
    const db = 37;
    const dc = 1000003;
    const dbn = -37;
    const dua: u32 = 4000000000;
    const dub: u32 = 0x8000_0001;
    const duc = 1000;
    const lla = -1000000000007;
    const llb = 1000;
    const llc = 123456789012345;
    const llbn = -9876;
    const ulla: u64 = 0xFFFF_FFFF_FFFF_FFF1;
    const ullb: u64 = 0x1_0000_0003;
    const s64 = hostDivision(.truncated, lla, llb);
    const s64n = hostDivision(.truncated, llc, llbn);
    const e32 = hostDivision(.euclidean, da, db);
    const f32_ = hostDivision(.floored, dc, dbn);
    const t6432 = hostDivision(.truncated, lla, db);
    const e6432 = hostDivision(.euclidean, lla, db);
    const f6432 = hostDivision(.floored, llc, dbn);
    const e64 = hostDivision(.euclidean, lla, llb);
    const f64_ = hostDivision(.floored, llc, llbn);
    const t32u = hostDivision(.truncated, da, duc);
    const t64u32 = hostDivision(.truncated, lla, duc);
    const t64u64 = hostDivision(.truncated, lla, ullb);
    const values = [int_math_values]u32{
        l -% 7,
        w32(@as(i64, x[2]) * 100),
        w32(@as(i64, x[1]) * u),
        v, // v < u: stored
        @bitCast(mac),
        l | 0x0006_8000,
        (l & 0xFFFF_0000) | u,
        v -% u,
        @intCast(@abs(x[1] - x[2])),
        0x7FFF, // 32767 + 120 saturated
        lo(@divTrunc(da, db)),
        lo(@rem(da, db)),
        lo(@divTrunc(dc, dbn)),
        lo(@rem(dc, dbn)),
        dua / dub,
        dua % dub,
        @as(u16, @bitCast(@as(i16, @divTrunc(-30001, 7)))),
        @as(u16, @bitCast(@as(i16, @rem(-30001, 7)))),
        65000 / 13,
        65000 % 13,
        lo(s64[0]),
        hi(s64[0]),
        lo(s64[1]),
        hi(s64[1]),
        lo(s64n[0]),
        hi(s64n[0]),
        lo(s64n[1]),
        hi(s64n[1]),
        lo(ulla / ullb),
        hi(ulla / ullb),
        lo(ulla % ullb),
        hi(ulla % ullb),
        lo(e32[0]),
        lo(e32[1]),
        lo(f32_[0]),
        lo(f32_[1]),
        lo(t6432[0]),
        hi(t6432[0]),
        lo(t6432[1]),
        lo(e6432[0]),
        hi(e6432[0]),
        lo(e6432[1]),
        lo(f6432[0]),
        hi(f6432[0]),
        lo(f6432[1]),
        lo(e64[0]),
        hi(e64[0]),
        lo(e64[1]),
        hi(e64[1]),
        lo(f64_[0]),
        hi(f64_[0]),
        lo(f64_[1]),
        hi(f64_[1]),
        lo(t32u[0]),
        lo(t32u[1]),
        lo(t64u32[0]),
        hi(t64u32[0]),
        lo(t64u32[1]),
        hi(t64u32[1]),
        lo(t64u64[0]),
        hi(t64u64[0]),
        lo(t64u64[1]),
        hi(t64u64[1]),
    };

    const a: i64 = in[0];
    const t_times_pl = w32(a * 0x8001);

    // FIR kernels: x = in[0..3], c = in[4..7]; 32-bit words of the inputs,
    // low word first, for DMAC/QMACL/IMACL.
    var fir: i64 = 0;
    for (0..4) |k| fir += (@as(i32, in[k]) * in[4 + k]) >> 1;
    const in32 = struct {
        fn of(low: i16, high: i16) i32 {
            return @bitCast(@as(u32, @as(u16, @bitCast(high))) << 16 | @as(u16, @bitCast(low)));
        }
    }.of;
    const x32 = [2]i64{ in32(in[0], in[1]), in32(in[2], in[3]) };
    const c32 = [2]i64{ in32(in[4], in[5]), in32(in[6], in[7]) };
    var qmacl: i64 = 0;
    var imacl: u32 = 0;
    for (x32, c32) |xk, ck| {
        qmacl += (xk * ck) >> 32;
        imacl +%= w32(xk * ck);
    }
    var delay_fir: i64 = 0;
    for (0..3) |k| delay_fir += (@as(i32, in[k]) * in[4 + k]) >> 2;

    // Status words: OVC (15:10), V (0x40), N (0x20), Z (0x10), C (0x08).
    var forms: [64]u16 = @splat(0);
    const words32 = [_]struct { usize, u32 }{
        .{ 0, 0x002A_0000 | @as(u32, @as(u16, @bitCast(in[0]))) },
        .{ 2, 0x0015_0000 | 7 },
        .{ 4, w32((0x10 << 15) - a - (7 << 3)) },
        .{ 6, w32((0x10 << 15) - a - (7 << 3) - (1234 << 16)) },
        .{ 8, 0x0020 }, // borrow with << 16: C cleared, N
        .{ 10, (0x7000 << 15) - (7 << 16) },
        .{ 12, 0x0000 }, // no borrow with << 16: C left clear
        .{ 14, 0x8000_0000 - 7 },
        .{ 16, 0xFC48 }, // overflow: OVC = -1, V, C
        .{ 18, 0x8000_0000 }, // saturated
        .{ 20, w32(-(a + 7 - 32767 + 1234)) },
        .{ 22, 0x0006_8000 | 0x1234 | 1 },
        .{ 24, 0x8006_9235 },
        .{ 26, w32(a * 1234) },
        .{ 28, w32(a * 200) },
        .{ 30, t_times_pl },
        .{ 32, t_times_pl },
        .{ 36, (7 << 16) | (t_times_pl & 0xFFFF) },
        .{ 42, 0x04D2_0000 | (0x7FFF + 7 + 0xFF) },
        .{ 48, w32(fir) },
        .{ 50, w32(@as(i32, in[1]) * in[5] + @as(i32, in[3]) * in[7]) },
        .{ 52, w32(@as(i32, in[0]) * in[4] + @as(i32, in[2]) * in[6]) },
        .{ 54, w32(qmacl) },
        .{ 56, imacl },
        .{ 58, w32(delay_fir) },
    };
    for (words32) |entry| {
        forms[entry[0]] = @truncate(entry[1]);
        forms[entry[0] + 1] = @truncate(entry[1] >> 16);
    }
    forms[34] = 7; // MOV loc16,AL,LO taken
    forms[35] = 0; // MOV loc16,AL,HI not taken
    forms[38] = 1234 - 7;
    forms[39] = 0x7FFF; // 0x8001 - 2
    forms[40] = 0x8001; // MOV loc16,AL,OV taken, clears V
    forms[41] = 0; // then not taken
    forms[44] = 1234 + 7;
    forms[45] = 6; // 0xFFFF + 7
    forms[46] = 7; // MOV loc16,AL,HIS on the carry
    // Delay line after MOVAD x 2 and DMOV: d[0], d[0], d[1], then d[2] copied.
    forms[60] = @bitCast(in[0]);
    forms[61] = @bitCast(in[0]);
    forms[62] = @bitCast(in[1]);
    forms[63] = @bitCast(in[1]);

    var block: [int_math_words]u16 = undefined;
    var sum: u32 = 0;
    for (values, 0..) |value, k| {
        block[2 * k] = @truncate(value);
        block[2 * k + 1] = @truncate(value >> 16);
        sum = std.math.rotl(u32, sum, 5) ^ value;
    }
    for (forms, 0..) |word, k| {
        block[2 * int_math_values + k] = word;
        sum = std.math.rotl(u32, sum, 5) ^ word;
    }
    block[int_math_words - 4] = @truncate(sum);
    block[int_math_words - 3] = @truncate(sum >> 16);
    block[int_math_words - 2] = 1;
    block[int_math_words - 1] = 0;
    return block;
}

test "int_math results match the host computations" {
    const devices = @import("device/root.zig");
    try expectIntMathResults(@embedFile("int_math_elf"), &devices.f28p65x);
    try expectIntMathResults(@embedFile("int_math_f28004x_elf"), &devices.f280049);
}

fn expectIntMathResults(image: []const u8, device: *const @import("device/root.zig").Device) !void {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, image);
    var mem = try Memory.init(arena, device.regions);
    var periph: peripherals.Peripherals = .{};
    try periph.attach(&mem, arena, &device.peripherals);

    var cpu = Cpu.init(&mem, try loader.load(&mem, &elf));
    var time: @import("timebase.zig").TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    periph.clocks.xtal_hz = @import("board/root.zig").presetByName(device.default_preset).?.xtal_hz;
    const results: Address = @intCast(elf.findSymbol("int_results").?.value);
    const fir_start: Address = @intCast(elf.findSymbol("forms_fir_start").?.value);
    const fir_end: Address = @intCast(elf.findSymbol("forms_fir_end").?.value);
    var fir_start_cycles: ?u64 = null;
    cpu.extensions = device.cpu_extensions;
    while (try mem.read32(results + int_math_words - 2) != 1) {
        try t.expect(cpu.cycles < 20_000_000);
        if (cpu.pc == fir_start) fir_start_cycles = cpu.cycles;
        if (cpu.pc == fir_end) {
            // SPM 1, ZAPA 1, RPT #3 1, MAC N + 2 with N = 3, ADDL 1 (SPRU430).
            try t.expectEqual(1 + 1 + 1 + (3 + 2) + 1, cpu.cycles - fir_start_cycles.?);
        }
        try t.expectEqual(.none, try cpu.step());
    }
    try t.expect(fir_start_cycles != null);

    var failures: usize = 0;
    for (intMathExpected(), 0..) |want, k| {
        const actual = try mem.read16(@intCast(results + k));
        if (actual != want) {
            std.debug.print("int_math word {d}: 0x{x:0>4}, expected 0x{x:0>4}\n", .{ k, actual, want });
            failures += 1;
        }
    }
    try t.expectEqual(0, failures);
}

/// Slots of the `iq_math` results block (enum of its `main.c`), then `done`.
const iq_math_values = 29;

/// Host computation of the `iq_math` IQ24 results (see its `main.c`).
fn iqMathExpected() [iq_math_values]u32 {
    const q = 24;
    const a: i64 = @as(i64, @intFromFloat(3.75 * (1 << q)));
    const b: i64 = @as(i64, @intFromFloat(-1.25 * (1 << q)));
    const big: i64 = 100 << q;
    const small: i64 = 2553;
    const limit: i64 = 10 << q;
    const step: f32 = 60.0 / 23500.0;
    const current: f32 = 10.0;
    const negative: f32 = -2.5;
    const counts: i64 = 2048;
    const scale = struct {
        fn word(x: i64) u32 {
            return @truncate(@as(u64, @bitCast(x)));
        }
        fn mpy(x: i64, y: i64) u32 {
            return word((x * y) >> q);
        }
        fn rmpy(x: i64, y: i64) u32 {
            return word((x * y + (1 << (q - 1))) >> q);
        }
        fn fromDouble(x: f32) i64 {
            return @intFromFloat(@as(f64, x) * 16777216.0);
        }
        fn fromFloat(x: f32) i64 {
            return @intFromFloat(x * 16777216.0);
        }
        fn clamp(x: i64, hi: i64) i64 {
            return @max(-hi, @min(hi, x));
        }
        fn float(x: i64) u32 {
            return @bitCast(@as(f32, @floatFromInt(x)) / 16777216.0);
        }
    };
    var out: [iq_math_values]u32 = undefined;
    out[0] = scale.mpy(a, b);
    out[1] = scale.mpy(a, small);
    out[2] = scale.mpy(b, small);
    out[3] = scale.mpy(big, a);
    out[4] = scale.rmpy(b, small);
    out[5] = scale.rmpy(b, a);
    out[6] = scale.word(scale.fromDouble(step));
    out[7] = scale.word(scale.fromFloat(step));
    out[8] = scale.word(scale.fromDouble(negative));
    out[9] = scale.word(scale.fromDouble(step * 0.01));
    out[10] = scale.float(a);
    out[11] = scale.float(small);
    out[12] = scale.word(scale.clamp(big, limit));
    out[13] = scale.word(scale.clamp(-big, limit));
    out[14] = scale.word(scale.clamp(a, limit));
    out[15] = scale.word(small * counts);
    out[16] = scale.word(@divTrunc(a << q, b));
    out[17] = scale.word(@divTrunc(small << q, a));
    out[18] = scale.word(-b);
    out[19] = @bitCast(@abs(negative));
    out[20] = @bitCast(@abs(current));
    out[21] = scale.word(@as(i64, @intFromFloat(0.0012207 * 16777216.0)) * counts);
    out[22] = scale.mpy(@as(i64, @intFromFloat(0.0049 * 16777216.0)) * counts, @intFromFloat(4.8 * 16777216.0));
    const step_iq = scale.fromDouble(step);
    var ref_iq: i64 = 0;
    var ref_float: f32 = 0;
    var ref_conv: f32 = 0;
    for (0..23500) |k| {
        ref_iq = scale.clamp(ref_iq + step_iq, limit);
        ref_float += step;
        ref_conv = @as(f32, @floatFromInt(scale.clamp(scale.fromDouble(ref_conv + step), limit))) / 16777216.0;
        if (k == 23) out[23] = scale.word(ref_iq);
    }
    out[24] = scale.word(ref_iq);
    out[25] = @bitCast(ref_float);
    out[26] = @bitCast(ref_conv);
    out[27] = scale.word(scale.fromDouble(current));
    out[28] = if (scale.fromDouble(current) < limit) 1 else 0;
    return out;
}

test "iq_math results match the host computations" {
    const device = &@import("device/root.zig").f280049;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, @embedFile("iq_math_f28004x_elf"));
    var mem = try Memory.init(arena, device.regions);
    var periph: peripherals.Peripherals = .{};
    try periph.attach(&mem, arena, &device.peripherals);

    var cpu = Cpu.init(&mem, try loader.load(&mem, &elf));
    var time: @import("timebase.zig").TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    periph.clocks.xtal_hz = @import("board/root.zig").presetByName(device.default_preset).?.xtal_hz;
    const results: Address = @intCast(elf.findSymbol("iq_results").?.value);
    cpu.extensions = device.cpu_extensions;
    while (try mem.read32(results + 2 * iq_math_values) != 1) {
        try t.expect(cpu.cycles < 50_000_000);
        try t.expectEqual(.none, try cpu.step());
    }
    var failures: usize = 0;
    for (iqMathExpected(), 0..) |want, k| {
        const actual = try mem.read32(results + 2 * @as(Address, @intCast(k)));
        // `_IQdiv` is a table-driven Newton-Raphson division that rounds: it may be one
        // least significant bit above the truncated quotient.
        const tolerance: u32 = if (k == 16 or k == 17) 1 else 0;
        if (@abs(@as(i64, actual) - @as(i64, want)) > tolerance) {
            std.debug.print("iq_math slot {d}: 0x{x:0>8}, expected 0x{x:0>8}\n", .{ k, actual, want });
            failures += 1;
        }
    }
    try t.expectEqual(0, failures);
}

/// Words of the `float_math` results block (layout in its `main.c`):
/// `value[14]`, `forms[121]` (written by `forms.asm`), `dvalue[34]`,
/// `dword[4]`, checksum, done.
const float_math_words = 14 + 121 + 34 + 4 + 2;

/// Host computation of the `float_math` results block, 32-bit words. RNDF32 and
/// RNDF64 = 1 (set by the C runtime): products and sums round to nearest. TMU
/// per-unit sine and EINVF32 / EINVF64 seeds as `Cpu` models them. `fpu64`:
/// FPU64 build (F28P65x): RNDF64 seen in STF snapshots, FPU64 slots of
/// `forms[]` written.
fn floatMathExpected(fpu64: bool) [float_math_words]u32 {
    const in_f = [8]f32{ 1.5, -2.25, 3.125, 0.1, -7.75, 1000.5, 70000.0, -0.4 };
    const in_c = [8]f32{ 0.5, 0.25, -1.75, 3.0, 0.001, -0.03125, 2.5, 1.0e-3 };
    const two_pi: f32 = @bitCast(@as(u32, 0x40C9_0FDB));
    const inv_two_pi: f32 = @bitCast(@as(u32, 0x3E22_F983));

    var dot: f32 = 0;
    var prod: f32 = 1;
    var diff: f32 = 0;
    for (in_f, in_c) |x, c| {
        dot += x * c;
        prod *= c + 1.0;
        diff = x - diff;
    }
    const per_unit: f32 = 2.0 * inv_two_pi;
    const sine: f32 = @floatCast(@sin(2.0 * std.math.pi * @as(f64, per_unit)));
    const values = [14]u32{
        f32Bits(517.0 * in_f[1]),
        f32Bits(4095.0 * (3.3 / 4096.0)),
        f32Bits(31533.0), // -1234 + 32767
        1000,
        65535,
        0xFFF9, // (uint16_t)(int16_t)-7.75
        f32Bits(dot),
        f32Bits(prod + diff),
        f32Bits(2.5),
        f32Bits(-1.5),
        f32Bits(0.3 * two_pi),
        f32Bits(per_unit),
        f32Bits(sine),
        6, // index of 70000.0
    };

    // STF snapshots: RNDF32 (0x200), ZI (0x20), NI (0x10), ZF (0x08), NF (0x04),
    // LUF (0x02), LVF (0x01).
    const inf: u32 = 0x7F80_0000;
    var forms = [57]u32{
        f32Bits(-4.0),   f32Bits(65532.0), f32Bits(-32768.0), f32Bits(32768.0),
        9,               0,                65535,             65535,
        2,               4,                0xFFFF_FFFE,       0xFFFF_8000,
        0xFFFC,
        f32Bits(5.5),    0x204,            f32Bits(-1.5),     0x208,
        inf,             0x200,            0,                 0x208,
        0x208,
        f32Bits(2.0),    0x2222_2222,      0x3333_3333,       0x208,
        f32Bits(4.0),    f32Bits(11.0),    f32Bits(44.0),     f32Bits(-3.0),
        inf,             0,                0x209,             0,
        0x20B,
        f32Bits(-5.0),   f32Bits(3.0),     f32Bits(-15.0),    f32Bits(-5.0),
        0x214,           f32Bits(2.5),     f32Bits(1.0),      0x228,
        f32Bits(1.0),    inf,              0x029,
        inf,             0x229,            0,                 0x22A,
        0,               0x229,            0xFF80_0000,       0,
        0x22B,
        0,               0x229,
    } ++ fpu32Forms() ++ @as([50]u32, if (fpu64) fpu64Forms() else @splat(0));
    const stf_words = [_]usize{ 14, 16, 18, 20, 21, 25, 32, 34, 39, 42, 45, 47, 49, 51, 54, 56, 62, 68, 70 };
    if (fpu64) for (stf_words) |k| {
        forms[k] |= 0x400;
    };

    var block: [float_math_words]u32 = undefined;
    var sum: u32 = 0;
    for (values ++ forms ++ floatMathDoubles(fpu64), 0..) |value, k| {
        block[k] = value;
        sum = std.math.rotl(u32, sum, 5) ^ value;
    }
    block[float_math_words - 2] = sum;
    block[float_math_words - 1] = 1;
    return block;
}

/// `forms[57..70]`: FPU32 forms beyond the compiler subset.
fn fpu32Forms() [14]u32 {
    // EINVF32 seed of 1/3 (8 mantissa bits), then two Newton-Raphson steps.
    const x: f32 = 3.0;
    var y: f32 = @bitCast(@as(u32, 0x3EAA_8000));
    for (0..2) |_| y = y * (2.0 - y * x);
    return .{
        0x3EAA_8000,       f32Bits(y),
        f32Bits(-0.625),   f32Bits(2.0),
        f32Bits(1.0),      0x260, // TF, ZI, RNDF32
        f32Bits(1.5),      f32Bits(1.5),
        0x1234_5678,       0,
        0xCAFE_BABE,       0x8000_0040, // SHDWS, TF
        f32Bits(9.0),      0x240,
    };
}

fn f64Words(d: f64) [2]u32 {
    const v: u64 = @bitCast(d);
    return .{ @truncate(v), @truncate(v >> 32) };
}

fn u64Words(v: u64) [2]u32 {
    return .{ @truncate(v), @truncate(v >> 32) };
}

/// `forms[71..120]`: FPU64 forms, F28P65x only.
fn fpu64Forms() [50]u32 {
    const tenth: f64 = 0.1;
    const fifth: f64 = 0.2;
    // EINVF64 seed of 1/3 (8 mantissa bits), then two Newton-Raphson steps.
    const x: f64 = 3.0;
    const seed: f64 = @bitCast(@as(u64, 0x3FD5_5000_0000_0000));
    var y = seed;
    for (0..2) |_| y = y * (2.0 - y * x);
    const odd = 0x1111_2222_3333_4444;
    // STF: RNDF64 | RNDF32 (0x600), TF (0x40), ZI (0x20), ZF (0x08), NF (0x04),
    // LUF (0x02), LVF (0x01).
    return f64Words(tenth + fifth) ++ u64Words(0x3FD3_3333_3333_3333) ++
        u64Words(0x7FF0_0000_0000_0000) ++ [_]u32{0x601} ++ u64Words(0) ++ [_]u32{0x602} ++
        f64Words(1.5) ++ u64Words(0xC000_0000_0000_0000) ++ [_]u32{0x604} ++
        f64Words(1.5) ++ f64Words(1.5) ++ [_]u32{0x628} ++
        u64Words(odd) ++ u64Words(0x4000_0000_0000_0001) ++ u64Words(odd) ++ [_]u32{0x640} ++
        f64Words(-0.625) ++ u64Words(0xC000_0000_0000_0000) ++ u64Words(0x43DF_FFFF_FFFF_FFFF) ++
        f64Words(0x1p64) ++
        f64Words(seed) ++ f64Words(y) ++
        [_]u32{ f32Bits(1.5), f32Bits(1.5) } ++ f64Words(1.5) ++ [_]u32{ 0x3FF8_0000, 0, 0x3FF8_0000, 0x648 } ++
        f64Words(1.0) ++ [_]u32{0x640};
}

/// `dvalue[]` and `dword[]`: double-precision computations of `main.c`.
/// FPU32 builds divide through the run-time library (`FD$$DIV`), which keeps
/// 54 quotient bits and no sticky bit: when the dividend mantissa is below the
/// divisor's, only 53 significant bits are left and the result is truncated
/// (1.5 / 0.1 gives the double below 15.0).
fn floatMathDoubles(fpu64: bool) [38]u32 {
    const in_d = [8]f64{ 1.5, -2.25, 0.1, 3.0, 1.0e10, -7.75, 123456.789, 0.3 };
    const in_dc = [8]f64{ 0.5, 0.25, -1.75, 3.0, 0.001, -0.03125, 2.5, 1.0e-3 };
    const in_i64: i64 = -1234567890123456789;
    const in_u64: u64 = 18000000000000000000;
    const in_f3: f32 = 0.1;
    var dot: f64 = 0;
    for (in_d, in_dc) |d, c| dot += d * c;
    const x = in_d[2];
    const poly = ((0.5 * x + 1.25) * x - 2.0) * x + 0.75;
    return f64Words(in_d[0] + in_d[2]) ++ f64Words(in_d[2] - in_d[7]) ++ f64Words(in_d[6] * in_d[2]) ++
        f64Words(in_d[6] / in_d[3]) ++
        f64Words(if (fpu64) in_d[0] / in_d[2] else std.math.nextAfter(f64, in_d[0] / in_d[2], 0)) ++ f64Words(dot) ++ f64Words(poly) ++
        f64Words(in_d[1]) ++ f64Words(7.75) ++ f64Words(-in_d[6]) ++
        f64Words(-123456789.0) ++ f64Words(4000000000.0) ++ f64Words(@floatFromInt(in_i64)) ++
        f64Words(@floatFromInt(in_u64)) ++ f64Words(in_f3) ++
        u64Words(@bitCast(@as(i64, -30_000_000_000))) ++ u64Words(1_000_000_000_000_000_000) ++
        [_]u32{ 0xFFFF_FFF9, 123456, f32Bits(@floatCast(in_d[6])), 1 };
}

test "float_math results match the host computations" {
    const devices = @import("device/root.zig");
    try expectFloatMathResults(@embedFile("float_math_elf"), &devices.f28p65x, true);
    try expectFloatMathResults(@embedFile("float_math_f28004x_elf"), &devices.f280049, false);
}

fn expectFloatMathResults(image: []const u8, device: *const @import("device/root.zig").Device, fpu64: bool) !void {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, image);
    var mem = try Memory.init(arena, device.regions);
    var periph: peripherals.Peripherals = .{};
    try periph.attach(&mem, arena, &device.peripherals);

    var cpu = Cpu.init(&mem, try loader.load(&mem, &elf));
    var time: @import("timebase.zig").TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    periph.clocks.xtal_hz = @import("board/root.zig").presetByName(device.default_preset).?.xtal_hz;
    const results: Address = @intCast(elf.findSymbol("float_results").?.value);
    while (try mem.read32(results + 2 * (float_math_words - 1)) != 1) {
        try t.expect(cpu.cycles < 20_000_000);
        try t.expectEqual(.none, try cpu.step());
    }

    var failures: usize = 0;
    for (floatMathExpected(fpu64), 0..) |want, k| {
        const actual = try mem.read32(@intCast(results + 2 * k));
        if (actual != want) {
            std.debug.print("float_math word {d}: 0x{x:0>8}, expected 0x{x:0>8}\n", .{ k, actual, want });
            failures += 1;
        }
    }
    try t.expectEqual(0, failures);
}

// ACC arithmetic.

test "code rewritten at the same address runs the new instruction" {
    // ADDB ACC,#1, then rewritten as SUBB ACC,#1: the decode cache must miss.
    var b = try Bench.init(&.{0x0901});
    defer b.deinit();
    try b.exec(1, 1);
    try t.expectEqual(1, b.cpu.acc);
    try b.mem.write16(code_base, 0x1901);
    b.cpu.pc = code_base;
    try b.exec(1, 1);
    try t.expectEqual(0, b.cpu.acc);
    try t.expectEqual(2, b.cpu.instructions);
}

test "code rewritten by 32-bit stores, programming and block copies runs the new instruction" {
    // ADDB ACC,#1 at 0x8000 and 0x8001.
    var b = try Bench.init(&.{ 0x0901, 0x0901 });
    defer b.deinit();
    try b.exec(1, 1);
    try b.exec(1, 1);
    try t.expectEqual(2, b.cpu.acc);
    // SUBB ACC,#1 twice, through one 32-bit store.
    try b.mem.write32(code_base, 0x1901_1901);
    b.cpu.pc = code_base;
    try b.exec(1, 1);
    try b.exec(1, 1);
    try t.expectEqual(0, b.cpu.acc);
    // Decoded again after the rewrite, then rewritten once more.
    try b.mem.write16(code_base, 0x0901);
    b.cpu.pc = code_base;
    try b.exec(1, 1);
    try t.expectEqual(1, b.cpu.acc);
    // Flash programming goes through program16.
    try b.mem.program16(0x080000, 0x0901);
    b.cpu.pc = 0x080000;
    try b.exec(1, 1);
    try b.mem.program16(0x080000, 0x1901);
    b.cpu.pc = 0x080000;
    try b.exec(1, 1);
    try t.expectEqual(1, b.cpu.acc);
    // Block copy over decoded code (PWRITE kernel path).
    b.cpu.pc = code_base;
    try b.exec(1, 1);
    const copy = b.mem.plainWords(code_base, 1, .write).?;
    copy[0] = 0x1901;
    b.cpu.pc = code_base;
    try b.exec(1, 1);
    try t.expectEqual(1, b.cpu.acc);
}

test "two-word instruction spanning a page boundary follows rewrites of its second word" {
    // ADD ACC,#imm16<<#0 at the last word of a page.
    const at: Address = code_base + memory.page_words - 1;
    var b = try Bench.init(&.{});
    defer b.deinit();
    try b.mem.write16(at, 0xFF10);
    try b.mem.write16(at + 1, 0x0001);
    b.cpu.pc = at;
    try b.exec(1, 2);
    try t.expectEqual(1, b.cpu.acc);
    try b.mem.write16(at + 1, 0x0005);
    b.cpu.pc = at;
    try b.exec(1, 2);
    try t.expectEqual(6, b.cpu.acc);
}

test "ADD ACC,#16bit<<#0..15" {
    // ADD ACC,#3<<10 ; ADD ACC,#0xFFFF<<8
    var b = try Bench.init(&.{ 0xFF1A, 0x0003, 0xFF18, 0xFFFF });
    defer b.deinit();
    b.cpu.acc = 1;
    try b.exec(1, 2);
    try t.expectEqual(0xC01, b.cpu.acc);
    // With SXM the constant is sign extended: 0xC01 + 0xFFFFFF00 carries out.
    b.cpu.st0.sxm = true;
    b.cpu.acc = 0x100;
    try b.exec(1, 2);
    try t.expectEqual(0, b.cpu.acc);
    try b.expectNz(false, true);
    try t.expect(b.cpu.st0.c);
}

test "ADDB ACC,#8bit: overflow counter and saturation" {
    var b = try Bench.init(&.{ 0x0980, 0x0980 });
    defer b.deinit();
    b.cpu.acc = 0x7FFF_FF80;
    try b.exec(1, 1);
    try t.expectEqual(0x8000_0000, b.cpu.acc);
    try t.expect(b.cpu.st0.v);
    try t.expectEqual(1, b.cpu.st0.ovc);
    b.cpu.st0.ovm = true;
    b.cpu.acc = 0x7FFF_FF80;
    try b.exec(1, 1);
    try t.expectEqual(0x7FFF_FFFF, b.cpu.acc);
    try t.expectEqual(1, b.cpu.st0.ovc);
}

test "SUBB ACC,#8bit" {
    var b = try Bench.init(&.{0x1901});
    defer b.deinit();
    try b.exec(1, 1);
    try t.expectEqual(0xFFFF_FFFF, b.cpu.acc);
    try b.expectNz(true, false);
    try t.expect(!b.cpu.st0.c);
}

test "ADDL ACC,loc32" {
    // ADDL ACC,*-SP[2]
    var b = try Bench.init(&.{0x0742});
    defer b.deinit();
    try b.wr32(0x3FE, 0x0001_0010);
    b.cpu.acc = 5;
    try b.exec(1, 1);
    try t.expectEqual(0x0001_0015, b.cpu.acc);
}

test "SUBL ACC,loc32" {
    // SUBL ACC,@XAR1
    var b = try Bench.init(&.{0x03A1});
    defer b.deinit();
    b.cpu.acc = 10;
    b.cpu.xar[1] = 3;
    try b.exec(1, 1);
    try t.expectEqual(7, b.cpu.acc);
    try t.expect(b.cpu.st0.c);
}

test "SUBL loc32,ACC" {
    // SUBL *-SP[14],ACC
    var b = try Bench.init(&.{ 0x5641, 0x004E });
    defer b.deinit();
    try b.wr32(0x400 - 14, 100);
    b.cpu.acc = 30;
    try b.exec(1, 2);
    try t.expectEqual(70, try b.rd32(0x400 - 14));
    try t.expectEqual(30, b.cpu.acc);
}

test "ADDU ACC,loc16" {
    // ADDU ACC,*XAR4++
    var b = try Bench.init(&.{0x0D84});
    defer b.deinit();
    try b.wr(data, 0xFFFF);
    b.cpu.xar[4] = data;
    b.cpu.acc = 1;
    try b.exec(1, 1);
    try t.expectEqual(0x1_0000, b.cpu.acc);
    try t.expectEqual(data + 1, b.cpu.xar[4]);
}

test "ADDCU ACC,loc16" {
    // ADDCU ACC,@AR2
    var b = try Bench.init(&.{0x0CA2});
    defer b.deinit();
    b.cpu.st0.c = true;
    b.cpu.acc = 1;
    b.cpu.xar[2] = 2;
    try b.exec(1, 1);
    try t.expectEqual(4, b.cpu.acc);
}

test "SUBU ACC,loc16" {
    // SUBU ACC,@AR3
    var b = try Bench.init(&.{0x01A3});
    defer b.deinit();
    b.cpu.acc = 0x1_0000;
    b.cpu.xar[3] = 1;
    try b.exec(1, 1);
    try t.expectEqual(0xFFFF, b.cpu.acc);
    try t.expect(b.cpu.st0.c);
}

test "SUBCU ACC,loc16 repeated: 16-bit unsigned division" {
    // RPT #15 || SUBCU ACC,@AR1
    var b = try Bench.init(&.{ 0xF60F, 0x1FA1 });
    defer b.deinit();
    b.cpu.acc = 100;
    b.cpu.xar[1] = 7;
    try b.exec(1, 1);
    try b.exec(16, 1);
    try t.expectEqual(14, b.cpu.al());
    try t.expectEqual(2, b.cpu.ah());
}

test "CMPL ACC,loc32" {
    // CMPL ACC,@XAR4
    var b = try Bench.init(&.{0x0FA4});
    defer b.deinit();
    b.cpu.acc = 0x8000_0000;
    b.cpu.xar[4] = 1;
    try b.exec(1, 1);
    // Infinite precision: -2^31 - 1 is negative.
    try b.expectNz(true, false);
    try t.expect(b.cpu.st0.c);
    try t.expectEqual(0x8000_0000, b.cpu.acc);
}

test "MOV ACC,#16bit<<#0..15" {
    // MOV ACC,#1<<15 ; MOV ACC,#0xFFFF
    var b = try Bench.init(&.{ 0xFF2F, 0x0001, 0xFF20, 0xFFFF });
    defer b.deinit();
    try b.exec(1, 2);
    try t.expectEqual(0x8000, b.cpu.acc);
    b.cpu.st0.sxm = true;
    try b.exec(1, 2);
    try t.expectEqual(0xFFFF_FFFF, b.cpu.acc);
    try b.expectNz(true, false);
}

test "MOV ACC,loc16<<#1..16" {
    // MOV ACC,AL<<1 ; MOV ACC,@AR6<<16
    var b = try Bench.init(&.{ 0x5603, 0x01A9, 0x25A6 });
    defer b.deinit();
    b.cpu.st0.sxm = true;
    b.cpu.acc = 0x8001;
    try b.exec(1, 2);
    try t.expectEqual(0xFFFF_0002, b.cpu.acc);
    b.cpu.xar[6] = 0x1234;
    try b.exec(1, 1);
    try t.expectEqual(0x1234_0000, b.cpu.acc);
}

test "MOVB ACC,#8bit" {
    var b = try Bench.init(&.{0x0217});
    defer b.deinit();
    b.cpu.acc = 0xFFFF_FFFF;
    try b.exec(1, 1);
    try t.expectEqual(0x17, b.cpu.acc);
    try b.expectNz(false, false);
}

test "MOVU ACC,loc16" {
    // MOVU ACC,@AH
    var b = try Bench.init(&.{0x0EA8});
    defer b.deinit();
    b.cpu.acc = 0x8001_0000;
    try b.exec(1, 1);
    try t.expectEqual(0x8001, b.cpu.acc);
    try b.expectNz(false, false);
}

test "MOVL ACC,loc32 / MOVL loc32,ACC" {
    // MOVL ACC,*-SP[6] ; MOVL *-SP[2],ACC
    var b = try Bench.init(&.{ 0x0646, 0x1E42 });
    defer b.deinit();
    try b.wr32(0x400 - 6, 0x8765_4321);
    try b.exec(1, 1);
    try t.expectEqual(0x8765_4321, b.cpu.acc);
    try b.expectNz(true, false);
    try b.exec(1, 1);
    try t.expectEqual(0x8765_4321, try b.rd32(0x3FE));
}

test "MPYU ACC,T,loc16" {
    // MPYU ACC,T,@AR0
    var b = try Bench.init(&.{0x36A0});
    defer b.deinit();
    b.cpu.xt = 0xFFFF_0000;
    b.cpu.xar[0] = 0xFFFF;
    try b.exec(1, 1);
    try t.expectEqual(0xFFFE_0001, b.cpu.acc);
    try b.expectNz(true, false);
}

test "LSL ACC,#1..16" {
    // LSL ACC,4
    var b = try Bench.init(&.{0xFF33});
    defer b.deinit();
    b.cpu.acc = 0x1800_0000;
    try b.exec(1, 1);
    try t.expectEqual(0x8000_0000, b.cpu.acc);
    try t.expect(b.cpu.st0.c);
}

test "SFR ACC,#1..16" {
    // SFR ACC,1 twice
    var b = try Bench.init(&.{ 0xFF40, 0xFF40 });
    defer b.deinit();
    b.cpu.st0.sxm = true;
    b.cpu.acc = 0x8000_0001;
    try b.exec(1, 1);
    try t.expectEqual(0xC000_0000, b.cpu.acc);
    try t.expect(b.cpu.st0.c);
    b.cpu.st0.sxm = false;
    try b.exec(1, 1);
    try t.expectEqual(0x6000_0000, b.cpu.acc);
}

test "LSLL ACC,T" {
    var b = try Bench.init(&.{0x563B});
    defer b.deinit();
    b.cpu.xt = 4 << 16;
    b.cpu.acc = 0x1000_0001;
    try b.exec(1, 1);
    try t.expectEqual(0x10, b.cpu.acc);
    try t.expect(b.cpu.st0.c);
}

test "LSRL ACC,T" {
    var b = try Bench.init(&.{ 0x5622, 0x5622 });
    defer b.deinit();
    b.cpu.st0.c = true;
    b.cpu.acc = 0xC;
    try b.exec(1, 1);
    // Shift by 0 clears C.
    try t.expectEqual(0xC, b.cpu.acc);
    try t.expect(!b.cpu.st0.c);
    b.cpu.xt = 3 << 16;
    try b.exec(1, 1);
    try t.expectEqual(1, b.cpu.acc);
    try t.expect(b.cpu.st0.c);
}

test "NEG ACC" {
    var b = try Bench.init(&.{ 0xFF54, 0xFF54, 0xFF54 });
    defer b.deinit();
    b.cpu.acc = 5;
    try b.exec(1, 1);
    try t.expectEqual(0xFFFF_FFFB, b.cpu.acc);
    try t.expect(!b.cpu.st0.c);
    b.cpu.acc = 0;
    try b.exec(1, 1);
    try t.expect(b.cpu.st0.c);
    b.cpu.acc = 0x8000_0000;
    try b.exec(1, 1);
    try t.expectEqual(0x8000_0000, b.cpu.acc);
    try t.expect(b.cpu.st0.v);
}

test "NOT ACC" {
    var b = try Bench.init(&.{0xFF55});
    defer b.deinit();
    b.cpu.acc = 0xFFFF_0000;
    try b.exec(1, 1);
    try t.expectEqual(0x0000_FFFF, b.cpu.acc);
    try b.expectNz(false, false);
}

test "SAT ACC" {
    var b = try Bench.init(&.{ 0xFF57, 0xFF57 });
    defer b.deinit();
    b.cpu.st0.ovc = 2;
    try b.exec(1, 1);
    try t.expectEqual(0x7FFF_FFFF, b.cpu.acc);
    try t.expect(b.cpu.st0.v);
    try t.expectEqual(0, b.cpu.st0.ovc);
    b.cpu.acc = 42;
    try b.exec(1, 1);
    try t.expectEqual(42, b.cpu.acc);
    try t.expect(!b.cpu.st0.v);
}

test "MOV OVC,loc16 / SAT64 ACC:P" {
    // MOV OVC,@AR4 ; SAT64 ACC:P ; MOV OVC,@AR4 ; SAT64 ACC:P ; SAT64 ACC:P
    var b = try Bench.init(&.{ 0x5602, 0x00A4, 0x563E, 0x5602, 0x00A4, 0x563E, 0x563E });
    defer b.deinit();
    // OVC = AR4(15:10): -1.
    b.cpu.xar[4] = 0xFC00;
    try b.exec(1, 2);
    try t.expectEqual(-1, b.cpu.st0.ovc);
    try b.exec(1, 1);
    try t.expectEqual(0x8000_0000, b.cpu.acc);
    try t.expectEqual(0, b.cpu.p);
    try t.expect(b.cpu.st0.v);
    try t.expectEqual(0, b.cpu.st0.ovc);
    try b.expectNz(true, false);
    b.cpu.xar[4] = 0x0400;
    try b.exec(1, 2);
    try t.expectEqual(1, b.cpu.st0.ovc);
    b.cpu.st0.c = true;
    try b.exec(1, 1);
    try t.expectEqual(0x7FFF_FFFF, b.cpu.acc);
    try t.expectEqual(0xFFFF_FFFF, b.cpu.p);
    try t.expect(!b.cpu.st0.c);
    try b.expectNz(false, false);
    // OVC = 0: unchanged, V cleared.
    b.cpu.acc = 0;
    b.cpu.p = 0;
    try b.exec(1, 1);
    try t.expect(!b.cpu.st0.v);
    try b.expectNz(false, true);
}

test "MOVB AX.LSB,loc16" {
    // MOVB AL.LSB,*+XAR2[3] ; MOVB AH.LSB,*+XAR2[0] ; MOVB AL.LSB,*+XAR2[AR0] ; MOVB AL.LSB,*XAR4++
    var b = try Bench.init(&.{ 0xC6DA, 0xC7C2, 0xC692, 0xC684 });
    defer b.deinit();
    try b.wr32(data, 0xB3B2_B1B0);
    try b.wr(data + 2, 0x80C4);
    b.cpu.xar[2] = data;
    b.cpu.xar[4] = data + 2;
    b.cpu.acc = 0xFFFF_FFFF;
    // Byte offset 3: high byte of the second word.
    try b.exec(1, 1);
    try t.expectEqual(0xFFFF_00B3, b.cpu.acc);
    try b.expectNz(false, false);
    try b.exec(1, 1);
    try t.expectEqual(0x00B0_00B3, b.cpu.acc);
    // Byte offset AR0 = 5: high byte of word data + 2.
    b.cpu.xar[0] = 5;
    try b.exec(1, 1);
    try t.expectEqual(0x00B0_0080, b.cpu.acc);
    // Other modes: low byte of the addressed word.
    try b.exec(1, 1);
    try t.expectEqual(0x00B0_00C4, b.cpu.acc);
    try t.expectEqual(data + 3, b.cpu.xar[4]);
    try b.wr(data + 3, 0xFF00);
    b.cpu.xar[4] = data + 3;
    b.cpu.pc = code_base + 3;
    try b.exec(1, 1);
    try t.expectEqual(0x00B0_0000, b.cpu.acc);
    try b.expectNz(false, true);
}

test "MOVB AX.MSB,loc16" {
    // MOVB AL.MSB,*+XAR2[3] ; MOVB AH.MSB,*+XAR2[0] ; MOVB AL.MSB,@AR7
    var b = try Bench.init(&.{ 0x38DA, 0x39C2, 0x38A7 });
    defer b.deinit();
    try b.wr32(data, 0xB3B2_B1B0);
    b.cpu.xar[2] = data;
    b.cpu.xar[7] = 0x1200;
    b.cpu.acc = 0x1122_3344;
    // Byte offset 3: high byte of the second word, AL.LSB kept.
    try b.exec(1, 1);
    try t.expectEqual(0x1122_B344, b.cpu.acc);
    try b.expectNz(true, false);
    try b.exec(1, 1);
    try t.expectEqual(0xB022_B344, b.cpu.acc);
    // Register mode: low byte of AR7.
    try b.exec(1, 1);
    try t.expectEqual(0xB022_0044, b.cpu.acc);
    try b.expectNz(false, false);
}

test "MOVB loc16,AX.LSB" {
    // MOVB *+XAR2[3],AL.LSB ; MOVB *+XAR2[0],AH.LSB ; MOVB *+XAR2[AR0],AL.LSB ; MOVB *XAR4++,AL.LSB
    var b = try Bench.init(&.{ 0x3CDA, 0x3DC2, 0x3C92, 0x3C84 });
    defer b.deinit();
    try b.wr32(data, 0xB3B2_B1B0);
    try b.wr(data + 2, 0x80C4);
    b.cpu.xar[2] = data;
    b.cpu.xar[4] = data + 2;
    b.cpu.acc = 0x1122_3344;
    // Byte offset 3: high byte of the second word, low byte kept.
    try b.exec(1, 1);
    try t.expectEqual(0x44B2, try b.cpu.mem.read16(data + 1));
    try b.exec(1, 1);
    try t.expectEqual(0xB122, try b.cpu.mem.read16(data));
    // Byte offset AR0 = 5: high byte of word data + 2.
    b.cpu.xar[0] = 5;
    try b.exec(1, 1);
    try t.expectEqual(0x44C4, try b.cpu.mem.read16(data + 2));
    // Other modes: low byte of the addressed word.
    try b.exec(1, 1);
    try t.expectEqual(0x4444, try b.cpu.mem.read16(data + 2));
    try t.expectEqual(data + 3, b.cpu.xar[4]);
}

test "ZERO RaH" {
    // ZERO R3H
    var b = try Bench.init(&.{0xE593});
    defer b.deinit();
    b.cpu.rh[3] = 0x3F80_0000;
    b.cpu.rh[2] = 0x4000_0000;
    try b.exec(1, 1);
    try t.expectEqual(0, b.cpu.rh[3]);
    try t.expectEqual(0x4000_0000, b.cpu.rh[2]);
}

test "TEST ACC" {
    var b = try Bench.init(&.{0xFF58});
    defer b.deinit();
    try b.exec(1, 1);
    try b.expectNz(false, true);
}

test "NORM ACC,XARn-- repeated" {
    // RPT #31 || NORM ACC,XAR7--
    var b = try Bench.init(&.{ 0xF61F, 0xFF77 });
    defer b.deinit();
    b.cpu.acc = 0x0001_0000;
    b.cpu.xar[7] = 31;
    try b.exec(1, 1);
    try b.exec(31 + 4, 1);
    try t.expectEqual(0x4000_0000, b.cpu.acc);
    try t.expectEqual(17, b.cpu.xar[7]);
    try t.expect(b.cpu.st0.tc);
}

// AX operations.

test "ADD AX,loc16" {
    // ADD AH,@AR3
    var b = try Bench.init(&.{0x95A3});
    defer b.deinit();
    b.cpu.acc = 0x7FFF_0000;
    b.cpu.xar[3] = 1;
    try b.exec(1, 1);
    try t.expectEqual(0x8000, b.cpu.ah());
    try t.expect(b.cpu.st0.v);
    try b.expectNz(true, false);
}

test "SUB AX,loc16" {
    // SUB AL,@AR5
    var b = try Bench.init(&.{0x9EA5});
    defer b.deinit();
    b.cpu.acc = 1;
    b.cpu.xar[5] = 2;
    try b.exec(1, 1);
    try t.expectEqual(0xFFFF, b.cpu.al());
    try t.expect(!b.cpu.st0.c);
    try b.expectNz(true, false);
}

test "AND AX,loc16" {
    // AND AL,*+XAR4[0] ; AND AH,*+XAR4[1]
    var b = try Bench.init(&.{ 0xCEC4, 0xCFCC });
    defer b.deinit();
    try b.wr(data, 0x0FF0);
    try b.wr(data + 1, 0x00FF);
    b.cpu.xar[4] = data;
    b.cpu.acc = 0xFFFF_FFFF;
    try b.exec(1, 1);
    try b.exec(1, 1);
    try t.expectEqual(0x00FF_0FF0, b.cpu.acc);
}

test "OR AX,loc16" {
    // OR AL,@PL
    var b = try Bench.init(&.{0xCAAB});
    defer b.deinit();
    b.cpu.p = 0x0000_8000;
    b.cpu.acc = 1;
    try b.exec(1, 1);
    try t.expectEqual(0x8001, b.cpu.al());
    try b.expectNz(true, false);
}

test "XOR AX,loc16" {
    // XOR AH,@AR5
    var b = try Bench.init(&.{0x71A5});
    defer b.deinit();
    b.cpu.acc = 0x00FF_0000;
    b.cpu.xar[5] = 0x00FF;
    try b.exec(1, 1);
    try t.expectEqual(0, b.cpu.ah());
    try b.expectNz(false, true);
}

test "CMP AX,loc16" {
    // CMP AL,*-SP[3]
    var b = try Bench.init(&.{0x5443});
    defer b.deinit();
    try b.wr(0x400 - 3, 1);
    b.cpu.acc = 0x8000;
    try b.exec(1, 1);
    try b.expectNz(true, false);
    try t.expect(b.cpu.st0.c);
}

test "MOV AX,loc16" {
    // MOV AL,*XAR4++ ; MOV AH,*-SP[1]
    var b = try Bench.init(&.{ 0x9284, 0x9341 });
    defer b.deinit();
    try b.wr(data, 0x8000);
    try b.wr(0x3FF, 0);
    b.cpu.xar[4] = data;
    try b.exec(1, 1);
    try t.expectEqual(0x8000, b.cpu.al());
    try t.expectEqual(data + 1, b.cpu.xar[4]);
    try b.expectNz(true, false);
    b.cpu.acc |= 0xFFFF_0000;
    try b.exec(1, 1);
    try t.expectEqual(0x0000_8000, b.cpu.acc);
    try b.expectNz(false, true);
}

test "AND AX,loc16,#16bit" {
    // AND AL,*-SP[1],#0x1F00
    var b = try Bench.init(&.{ 0xCC41, 0x1F00 });
    defer b.deinit();
    try b.wr(0x3FF, 0x1234);
    try b.exec(1, 2);
    try t.expectEqual(0x1200, b.cpu.al());
}

test "ADDB AX,#8bitSigned" {
    // ADDB AL,#-1
    var b = try Bench.init(&.{0x9CFF});
    defer b.deinit();
    try b.exec(1, 1);
    try t.expectEqual(0xFFFF, b.cpu.al());
    try t.expectEqual(0, b.cpu.ah());
}

test "ANDB AX,#8bit" {
    var b = try Bench.init(&.{0x901F});
    defer b.deinit();
    b.cpu.acc = 0xFFFF_FFFF;
    try b.exec(1, 1);
    try t.expectEqual(0xFFFF_001F, b.cpu.acc);
}

test "ORB AX,#8bit" {
    var b = try Bench.init(&.{0x5050});
    defer b.deinit();
    b.cpu.acc = 0x0F00;
    try b.exec(1, 1);
    try t.expectEqual(0x0F50, b.cpu.acc);
}

test "CMPB AX,#8bit" {
    var b = try Bench.init(&.{0x5210});
    defer b.deinit();
    b.cpu.acc = 0x10;
    try b.exec(1, 1);
    try b.expectNz(false, true);
    try t.expect(b.cpu.st0.c);
}

test "MOVB AX,#8bit" {
    var b = try Bench.init(&.{0x9B80});
    defer b.deinit();
    b.cpu.acc = 0xFFFF_1234;
    try b.exec(1, 1);
    try t.expectEqual(0x0080_1234, b.cpu.acc);
    try b.expectNz(false, false);
}

test "LSL AX,#1..16" {
    // LSL AH,7
    var b = try Bench.init(&.{0xFF96});
    defer b.deinit();
    b.cpu.acc = 0x0201_0000;
    try b.exec(1, 1);
    try t.expectEqual(0x0080, b.cpu.ah());
    try t.expect(b.cpu.st0.c);
}

test "LSR AX,#1..16" {
    // LSR AL,8
    var b = try Bench.init(&.{0xFFC7});
    defer b.deinit();
    b.cpu.acc = 0x1280;
    try b.exec(1, 1);
    try t.expectEqual(0x12, b.cpu.al());
    try t.expect(b.cpu.st0.c);
}

// loc16 destination.

test "MOV loc16,AX" {
    // MOV *XAR7++,AL ; MOV @AR6,AH ; MOV @AH,AL
    var b = try Bench.init(&.{ 0x9687, 0x97A6, 0x96A8 });
    defer b.deinit();
    b.cpu.xar[7] = data;
    b.cpu.xar[6] = 0xAAAA_0000;
    b.cpu.acc = 0x0000_8000;
    try b.exec(1, 1);
    try t.expectEqual(0x8000, try b.rd(data));
    try t.expectEqual(data + 1, b.cpu.xar[7]);
    try b.exec(1, 1);
    try t.expectEqual(0xAAAA_0000, b.cpu.xar[6]);
    // Flags only change when the destination is AH or AL.
    try b.expectNz(false, false);
    try b.exec(1, 1);
    try t.expectEqual(0x8000_8000, b.cpu.acc);
    try b.expectNz(true, false);
}

test "AND loc16,AX" {
    // AND *+XAR4[0],AL
    var b = try Bench.init(&.{0xC0C4});
    defer b.deinit();
    try b.wr(data, 0xFF00);
    b.cpu.xar[4] = data;
    b.cpu.acc = 0x00FF;
    try b.exec(1, 1);
    try t.expectEqual(0, try b.rd(data));
    try b.expectNz(false, true);
}

test "OR loc16,AX" {
    // OR *-SP[10],AL
    var b = try Bench.init(&.{0x984A});
    defer b.deinit();
    try b.wr(0x400 - 10, 0x0F00);
    b.cpu.acc = 0x8001;
    try b.exec(1, 1);
    try t.expectEqual(0x8F01, try b.rd(0x400 - 10));
    try b.expectNz(true, false);
}

test "ADD loc16,#16bitSigned" {
    // ADD AL,#-255
    var b = try Bench.init(&.{ 0x08A9, 0xFF01 });
    defer b.deinit();
    b.cpu.st0.v = true;
    b.cpu.acc = 0x0100;
    try b.exec(1, 2);
    try t.expectEqual(1, b.cpu.al());
    try t.expect(b.cpu.st0.c);
    try t.expect(!b.cpu.st0.v);
}

test "AND loc16,#16bitSigned" {
    // AND *+XAR4[0],#0xFFF0
    var b = try Bench.init(&.{ 0x18C4, 0xFFF0 });
    defer b.deinit();
    try b.wr(data, 0x123F);
    b.cpu.xar[4] = data;
    try b.exec(1, 2);
    try t.expectEqual(0x1230, try b.rd(data));
}

test "OR loc16,#16bit" {
    // OR *+XAR4[0],#2
    var b = try Bench.init(&.{ 0x1AC4, 0x0002 });
    defer b.deinit();
    try b.wr(data, 0x1);
    b.cpu.xar[4] = data;
    try b.exec(1, 2);
    try t.expectEqual(0x3, try b.rd(data));
}

test "XOR loc16,#16bit" {
    // XOR AH,#0x8000
    var b = try Bench.init(&.{ 0x1CA8, 0x8000 });
    defer b.deinit();
    b.cpu.acc = 0x8001_0000;
    try b.exec(1, 2);
    try t.expectEqual(0x0001_0000, b.cpu.acc);
    try b.expectNz(false, false);
}

test "MOV loc16,#16bit: direct addressing" {
    // MOVZ DP,#0x1C0 ; MOV @0x29,#0x68
    var b = try Bench.init(&.{ 0xB9C0, 0x2829, 0x0068 });
    defer b.deinit();
    try b.exec(1, 1);
    try t.expectEqual(0x1C0, b.cpu.dp);
    try b.exec(1, 2);
    try t.expectEqual(0x68, try b.rd(0x7029));
}

test "MOV loc16,#0" {
    // MOV *-SP[1],#0
    var b = try Bench.init(&.{0x2B41});
    defer b.deinit();
    try b.wr(0x3FF, 0xFFFF);
    try b.exec(1, 1);
    try t.expectEqual(0, try b.rd(0x3FF));
}

test "INC loc16" {
    // INC *-SP[2]
    var b = try Bench.init(&.{0x0A42});
    defer b.deinit();
    try b.wr(0x3FE, 0xFFFF);
    try b.exec(1, 1);
    try t.expectEqual(0, try b.rd(0x3FE));
    try b.expectNz(false, true);
    try t.expect(b.cpu.st0.c);
}

test "TBIT loc16,#bit" {
    // TBIT AL,#2 twice
    var b = try Bench.init(&.{ 0x42A9, 0x42A9 });
    defer b.deinit();
    b.cpu.acc = 0x4;
    try b.exec(1, 1);
    try t.expect(b.cpu.st0.tc);
    b.cpu.acc = 0x3;
    try b.exec(1, 1);
    try t.expect(!b.cpu.st0.tc);
}

test "MOV loc16,ARn" {
    // MOV *-SP[3],AR4
    var b = try Bench.init(&.{0x7C43});
    defer b.deinit();
    b.cpu.xar[4] = 0x0003_1234;
    try b.exec(1, 1);
    try t.expectEqual(0x1234, try b.rd(0x400 - 3));
}

test "MOVB loc16,#8bit,COND" {
    // MOVB *-SP[22],#0x12,UNC ; MOVB *-SP[22],#0x34,EQ
    var b = try Bench.init(&.{ 0x56BF, 0x1256, 0x56B1, 0x3456 });
    defer b.deinit();
    try b.exec(1, 2);
    try t.expectEqual(0x12, try b.rd(0x400 - 22));
    try b.exec(1, 2);
    try t.expectEqual(0x12, try b.rd(0x400 - 22));
}

test "MOV loc16,ACC<<#1..8" {
    // MOV @AR2,ACC<<5
    var b = try Bench.init(&.{ 0x562D, 0x04A2 });
    defer b.deinit();
    b.cpu.acc = 0x0000_0FFF;
    try b.exec(1, 2);
    try t.expectEqual(0xFFE0, b.cpu.xar[2]);
}

test "MOVH loc16,P" {
    // SPM 0 ; MOVH *+XAR4[0],P ; SPM +1 ; MOVH *+XAR4[0],P
    var b = try Bench.init(&.{ 0xFF69, 0x57C4, 0xFF68, 0x57C4 });
    defer b.deinit();
    b.cpu.p = 0x1234_5678;
    b.cpu.xar[4] = data;
    try b.exec(1, 1);
    try t.expectEqual(1, b.cpu.st0.pm);
    try b.exec(1, 1);
    try t.expectEqual(0x1234, try b.rd(data));
    try b.exec(1, 1);
    try b.exec(1, 1);
    try t.expectEqual(0x2468, try b.rd(data));
}

test "MOV *(0:16bit),loc16 / MOV loc16,*(0:16bit)" {
    // MOV *(0:0x9000),AL ; MOV AH,*(0:0x9000)
    var b = try Bench.init(&.{ 0xF4A9, 0x9000, 0xF5A8, 0x9000 });
    defer b.deinit();
    b.cpu.acc = 0xABCD;
    try b.exec(2, 2);
    try t.expectEqual(0xABCD, try b.rd(data));
    try b.exec(2, 2);
    try t.expectEqual(0xABCD_ABCD, b.cpu.acc);
}

// Auxiliary registers.

test "MOVL XARn,loc32" {
    // MOVL XAR4,*-SP[2] ; MOVL XAR7,@XAR4 ; MOVL XAR4,*--SP
    var b = try Bench.init(&.{ 0x8A42, 0xC5A4, 0x8ABE });
    defer b.deinit();
    try b.wr32(0x3FE, 0x0012_3456);
    try b.exec(1, 1);
    try t.expectEqual(0x0012_3456, b.cpu.xar[4]);
    try b.exec(1, 1);
    try t.expectEqual(0x0012_3456, b.cpu.xar[7]);
    b.cpu.sp = 0x402;
    try b.wr32(0x400, 0xCAFE);
    try b.exec(1, 1);
    try t.expectEqual(0xCAFE, b.cpu.xar[4]);
    try t.expectEqual(0x400, b.cpu.sp);
}

test "MOVL loc32,XARn" {
    // MOVL *SP++,XAR1 ; MOVL @P,XAR4
    var b = try Bench.init(&.{ 0xB2BD, 0xA8AB });
    defer b.deinit();
    b.cpu.xar[1] = 0x0001_0002;
    b.cpu.xar[4] = 0x0003_0004;
    try b.exec(1, 1);
    try t.expectEqual(0x0001_0002, try b.rd32(0x400));
    try t.expectEqual(0x402, b.cpu.sp);
    try b.exec(1, 1);
    try t.expectEqual(0x0003_0004, b.cpu.p);
}

test "MOVL XARn,#22bit" {
    // MOVL XAR4,#0x05D310 ; MOVL XAR1,#0x1C2 ; MOVL XAR6,#0x010002
    var b = try Bench.init(&.{ 0x8F05, 0xD310, 0x8D40, 0x01C2, 0x7681, 0x0002 });
    defer b.deinit();
    try b.exec(1, 2);
    try t.expectEqual(0x05_D310, b.cpu.xar[4]);
    try b.exec(1, 2);
    try t.expectEqual(0x1C2, b.cpu.xar[1]);
    try b.exec(1, 2);
    try t.expectEqual(0x01_0002, b.cpu.xar[6]);
}

test "MOVB XARn,#8bit" {
    var b = try Bench.init(&.{0xD401});
    defer b.deinit();
    b.cpu.xar[4] = 0xFFFF_FFFF;
    try b.exec(1, 1);
    try t.expectEqual(1, b.cpu.xar[4]);
}

test "MOVB AR6,#8bit" {
    var b = try Bench.init(&.{0xD603});
    defer b.deinit();
    b.cpu.xar[6] = 0x0001_FFFF;
    try b.exec(1, 1);
    try t.expectEqual(0x0001_0003, b.cpu.xar[6]);
}

test "MOVZ ARn,loc16" {
    // MOVZ AR4,*XAR5++ ; MOVZ AR6,@AL ; MOVZ AR7,*-SP[2]
    var b = try Bench.init(&.{ 0x5C85, 0x88A9, 0x8042 });
    defer b.deinit();
    try b.wr(data, 0x8000);
    try b.wr(0x3FE, 0x7);
    b.cpu.xar[5] = data;
    b.cpu.xar[4] = 0xFFFF_FFFF;
    b.cpu.acc = 0x55;
    try b.exec(1, 1);
    try t.expectEqual(0x8000, b.cpu.xar[4]);
    try b.exec(1, 1);
    try t.expectEqual(0x55, b.cpu.xar[6]);
    try b.exec(1, 1);
    try t.expectEqual(0x7, b.cpu.xar[7]);
}

test "ADDB/SUBB XARn,#7bit" {
    // ADDB XAR4,#127 ; SUBB XAR2,#1
    var b = try Bench.init(&.{ 0xDC7F, 0xDA81 });
    defer b.deinit();
    try b.exec(1, 1);
    try t.expectEqual(127, b.cpu.xar[4]);
    try b.exec(1, 1);
    try t.expectEqual(0xFFFF_FFFF, b.cpu.xar[2]);
}

// P, XT.

test "MOV PL/PH/T,loc16" {
    // MOV PL,@AL ; MOV PH,*XAR4++ ; MOV T,*-SP[3]
    var b = try Bench.init(&.{ 0x27A9, 0x2F84, 0x2D43 });
    defer b.deinit();
    try b.wr(data, 0x1234);
    try b.wr(0x400 - 3, 0x0005);
    b.cpu.xar[4] = data;
    b.cpu.acc = 0x5678;
    try b.exec(1, 1);
    try b.exec(1, 1);
    try t.expectEqual(0x1234_5678, b.cpu.p);
    try b.exec(1, 1);
    try t.expectEqual(5, b.cpu.t());
}

test "MOVL P,loc32 / MOVL loc32,P / MOVL P,ACC" {
    // MOVL P,*-SP[6] ; MOVL @ACC,P ; MOVL P,ACC
    var b = try Bench.init(&.{ 0xA346, 0xA9A9, 0xFF5A });
    defer b.deinit();
    try b.wr32(0x400 - 6, 0x8000_0000);
    try b.exec(1, 1);
    try t.expectEqual(0x8000_0000, b.cpu.p);
    try b.exec(1, 1);
    try t.expectEqual(0x8000_0000, b.cpu.acc);
    try b.expectNz(true, false);
    b.cpu.acc = 7;
    try b.exec(1, 1);
    try t.expectEqual(7, b.cpu.p);
}

// SP, DP.

test "ADDB/SUBB SP,#7bit" {
    var b = try Bench.init(&.{ 0xFE04, 0xFE84 });
    defer b.deinit();
    try b.exec(1, 1);
    try t.expectEqual(0x404, b.cpu.sp);
    try b.exec(1, 1);
    try t.expectEqual(0x400, b.cpu.sp);
}

test "ASP" {
    var b = try Bench.init(&.{ 0x761B, 0x761B });
    defer b.deinit();
    b.cpu.sp = 0x401;
    try b.exec(1, 1);
    try t.expectEqual(0x402, b.cpu.sp);
    try t.expect(b.cpu.st1.spa);
    try b.exec(1, 1);
    try t.expectEqual(0x402, b.cpu.sp);
    try t.expect(!b.cpu.st1.spa);
}

test "MOVW DP,#16bit" {
    var b = try Bench.init(&.{ 0x761F, 0x1234 });
    defer b.deinit();
    try b.exec(1, 2);
    try t.expectEqual(0x1234, b.cpu.dp);
}

// Status and modes.

test "SETC/CLRC mode" {
    // SETC SXM ; CLRC OVM ; SETC INTM ; CLRC PAGE0
    var b = try Bench.init(&.{ 0x3B01, 0x2902, 0x3B10, 0x2940 });
    defer b.deinit();
    b.cpu.st0.ovm = true;
    b.cpu.st1.page0 = true;
    b.cpu.st1.intm = false;
    try b.exec(1, 1);
    try t.expect(b.cpu.st0.sxm);
    try b.exec(1, 1);
    try t.expect(!b.cpu.st0.ovm);
    try b.exec(2, 1);
    try t.expect(b.cpu.st1.intm);
    try b.exec(1, 1);
    try t.expect(!b.cpu.st1.page0);
}

test "CLRC AMODE, SETC OBJMODE, SETC M0M1MAP" {
    var b = try Bench.init(&.{ 0x5616, 0x561F, 0x561A });
    defer b.deinit();
    b.cpu.st1.amode = true;
    b.cpu.st1.m0m1map = false;
    try b.exec(1, 1);
    try t.expect(!b.cpu.st1.amode);
    try b.exec(5, 1);
    try t.expect(b.cpu.st1.objmode);
    try b.exec(5, 1);
    try t.expect(b.cpu.st1.m0m1map);
}

test "EALLOW / EDIS" {
    var b = try Bench.init(&.{ 0x7622, 0x761A });
    defer b.deinit();
    try b.exec(4, 1);
    try t.expect(b.cpu.st1.eallow);
    try b.exec(4, 1);
    try t.expect(!b.cpu.st1.eallow);
}

// Program flow.

test "LB 22bit" {
    var b = try Bench.init(&.{ 0x0040, 0x8100 });
    defer b.deinit();
    try b.exec(4, null);
    try t.expectEqual(0x8100, b.cpu.pc);
}

test "LCR #22bit / LRETR" {
    var b = try Bench.init(&.{ 0x7640, 0x8100 });
    defer b.deinit();
    try b.wr(0x8100, 0x0006);
    b.cpu.rpc = 0x12_3456;
    try b.exec(4, null);
    try t.expectEqual(0x8100, b.cpu.pc);
    try t.expectEqual(0x8002, b.cpu.rpc);
    try t.expectEqual(0x402, b.cpu.sp);
    try t.expectEqual(0x3456, try b.rd(0x400));
    try t.expectEqual(0x0012, try b.rd(0x401));
    try b.exec(4, null);
    try t.expectEqual(0x8002, b.cpu.pc);
    try t.expectEqual(0x12_3456, b.cpu.rpc);
    try t.expectEqual(0x400, b.cpu.sp);
}

test "PUSH RPC / POP RPC" {
    var b = try Bench.init(&.{ 0x0004, 0x0007 });
    defer b.deinit();
    b.cpu.rpc = 0x12_3456;
    try b.exec(1, 1);
    try t.expectEqual(0x402, b.cpu.sp);
    try t.expectEqual(0x3456, try b.rd(0x400));
    try t.expectEqual(0x0012, try b.rd(0x401));
    b.cpu.rpc = 0;
    try b.exec(1, 1);
    try t.expectEqual(0x400, b.cpu.sp);
    try t.expectEqual(0x12_3456, b.cpu.rpc);
}

test "LCR *XARn" {
    var b = try Bench.init(&.{0x3E67});
    defer b.deinit();
    b.cpu.xar[7] = 0x8100;
    try b.exec(4, null);
    try t.expectEqual(0x8100, b.cpu.pc);
    try t.expectEqual(0x8001, b.cpu.rpc);
}

test "B 16bitOffset,COND" {
    // B 241,UNC ; at 0x80F1: B 0x10,EQ (not taken)
    var b = try Bench.init(&.{ 0xFFEF, 0x00F1 });
    defer b.deinit();
    try b.wr(0x80F1, 0xFFE1);
    try b.wr(0x80F2, 0x0010);
    try b.exec(7, null);
    try t.expectEqual(0x80F1, b.cpu.pc);
    try b.exec(4, 2);
}

test "BF 16bitOffset,COND: SysCtl_delay loop, 5 cycles per count" {
    // loop: SUBB ACC,#1 ; BF loop,GEQ
    var b = try Bench.init(&.{ 0x1901, 0x56C3, 0xFFFF });
    defer b.deinit();
    b.cpu.acc = 3;
    try t.expectEqual(.none, try b.cpu.runUntil(0x8003, 1000));
    // Counts 3, 2, 1, 0 loop back; -1 falls through.
    try t.expectEqual(4 * 5, b.cpu.cycles);
}

/// LC to a BAR loop counting XAR1 up to AR2, LRET back to ESTOP1.
const call_program = [_]u16{ 0x0080, 0x8003, 0x7624, 0xD901, 0x8FCA, 0xFFFF, 0x7614 };

test "LC, BAR, LRET and ESTOP1 in decoded blocks match stepping" {
    var reference = try Bench.init(&call_program);
    defer reference.deinit();
    reference.cpu.xar[2] = 5;
    while (try reference.cpu.step() == .none) {}

    var b = try Bench.init(&call_program);
    defer b.deinit();
    b.cpu.xar[2] = 5;
    try t.expectEqual(.software_breakpoint, try b.cpu.run(1_000_000));
    // LC 4, ADDB 5 x 1, BAR 4 x 4 taken and 2 not taken, LRET 8, ESTOP1 1.
    try t.expectEqual(4 + 5 + 4 * 4 + 2 + 8 + 1, b.cpu.cycles);
    try t.expectEqual(5, b.cpu.xar[1]);
    try t.expectEqual(0x8003, b.cpu.pc);
    try t.expectEqual(0x400, b.cpu.sp);
    try t.expectEqual(reference.cpu.pc, b.cpu.pc);
    try t.expectEqual(reference.cpu.cycles, b.cpu.cycles);
    try t.expectEqual(reference.cpu.instructions, b.cpu.instructions);
}

/// Loop with an RPT-repeated NOP and a countdown, ended by ESTOP0.
const block_program = [_]u16{ 0x020A, 0xF603, 0x7700, 0x1901, 0x56C3, 0xFFFF, 0x7625 };

test "run (decoded blocks) matches stepping: state, cycles and instruction count" {
    var reference = try Bench.init(&block_program);
    defer reference.deinit();
    while (try reference.cpu.step() == .none) {}

    var b = try Bench.init(&block_program);
    defer b.deinit();
    try t.expectEqual(.software_breakpoint, try b.cpu.run(1_000_000));
    try t.expectEqual(reference.cpu.pc, b.cpu.pc);
    try t.expectEqual(reference.cpu.acc, b.cpu.acc);
    try t.expectEqual(reference.cpu.cycles, b.cpu.cycles);
    try t.expectEqual(reference.cpu.instructions, b.cpu.instructions);
    try t.expectEqual(reference.mem.elapsed, b.mem.elapsed);
}

test "run stops at the first instruction boundary reaching the cycle budget, in blocks too" {
    var reference = try Bench.init(&block_program);
    defer reference.deinit();
    var b = try Bench.init(&block_program);
    defer b.deinit();
    // Slices of 7 cycles, as the CLI run loop would do.
    var limit: u64 = 0;
    while (b.cpu.pc != 0x8007) {
        limit += 7;
        const event = try b.cpu.run(limit);
        while (reference.cpu.cycles < limit and try reference.cpu.step() == .none) {}
        try t.expectEqual(reference.cpu.pc, b.cpu.pc);
        try t.expectEqual(reference.cpu.cycles, b.cpu.cycles);
        try t.expectEqual(reference.cpu.instructions, b.cpu.instructions);
        if (event == .software_breakpoint) break;
    }
}

test "run follows code rewritten between slices and an invalid opcode stops it" {
    // ADDB ACC,#1 twice, then an invalid opcode trapping through the boot ROM vector 19 (not emulated).
    var b = try Bench.init(&.{ 0x0901, 0x0901, 0xE5FF });
    defer b.deinit();
    try t.expectError(error.IllegalInstruction, b.cpu.run(1000));
    try t.expectEqual(0x8002, b.cpu.pc);
    try t.expectEqual(2, b.cpu.acc);
    // The failed trap is counted, as by `step`.
    try t.expectEqual(3, b.cpu.instructions);
    // The block is decoded again after a rewrite.
    try b.mem.write16(code_base, 0x1901);
    b.cpu.pc = code_base;
    try t.expectError(error.IllegalInstruction, b.cpu.run(2000));
    try t.expectEqual(2, b.cpu.acc);
    try t.expectEqual(6, b.cpu.instructions);
}

test "a block chained to a block of another page follows code rewritten there" {
    // LB 0x8040, to ADDB ACC,#1 ; ESTOP0 on another page.
    var b = try Bench.init(&.{ 0x0040, 0x8040 });
    defer b.deinit();
    try b.wr(0x8040, 0x0901);
    try b.wr(0x8041, 0x7625);
    // From the second run on, the LB block chains to its target.
    for (1..4) |count| {
        b.cpu.pc = code_base;
        try t.expectEqual(.software_breakpoint, try b.cpu.run(1_000_000));
        try t.expectEqual(count, b.cpu.acc);
    }
    // SUBB ACC,#1: only the target page changes, the LB block stays.
    try b.wr(0x8040, 0x1901);
    b.cpu.pc = code_base;
    try t.expectEqual(.software_breakpoint, try b.cpu.run(1_000_000));
    try t.expectEqual(2, b.cpu.acc);
}

test "SB 8bitOffset,COND" {
    // SB 2,UNC ; - ; SB -2,EQ (taken) ; SB 1,NEQ (not taken)
    var b = try Bench.init(&.{ 0x6F02, 0x0000, 0x7700, 0x6000 });
    defer b.deinit();
    try b.wr(0x8002, 0x61FE);
    try b.exec(4, null);
    try t.expectEqual(0x8002, b.cpu.pc);
    b.cpu.st0.z = true;
    try b.exec(7, null);
    try t.expectEqual(0x8000, b.cpu.pc);
    try b.wr(0x8000, 0x6001);
    try b.exec(4, 1);
}

test "BANZ 16bitOffset,ARn--" {
    // BANZ -0,AR6-- at 0x8000 (branch onto itself)
    var b = try Bench.init(&.{ 0x000E, 0x0000 });
    defer b.deinit();
    b.cpu.xar[6] = 0x0001_0001;
    try b.exec(4, null);
    try t.expectEqual(0x8000, b.cpu.pc);
    try t.expectEqual(0x0001_0000, b.cpu.xar[6]);
    try b.exec(2, 2);
    try t.expectEqual(0x0001_FFFF, b.cpu.xar[6]);
}

test "RPT #8bit || NOP" {
    var b = try Bench.init(&.{ 0xF645, 0x7700 });
    defer b.deinit();
    try b.exec(1, 1);
    try b.exec(0x45 + 1, 1);
}

test "RPT before a non-repeatable instruction executes it once" {
    // RPT #3 || ADDB ACC,#1
    var b = try Bench.init(&.{ 0xF603, 0x0901 });
    defer b.deinit();
    try b.exec(1, 1);
    try b.exec(1, 1);
    try t.expectEqual(1, b.cpu.acc);
}

test "NOP {*ind}" {
    // NOP *XAR4++
    var b = try Bench.init(&.{0x7784});
    defer b.deinit();
    try b.exec(1, 1);
    try t.expectEqual(1, b.cpu.xar[4]);
}

test "ESTOP0 reports a software breakpoint" {
    var b = try Bench.init(&.{0x7625});
    defer b.deinit();
    try t.expectEqual(cpu_mod.Event.software_breakpoint, try b.cpu.step());
    try t.expectEqual(0x8001, b.cpu.pc);
    try t.expectEqual(4, b.cpu.cycles);
}

test "invalid encodings trap as illegal instructions, return address after the first word" {
    // Unassigned opcode; ABSF32 R0H,R0H with reserved second-word bits set; ADD ACC,loc << 16 with a reserved
    // shift bit. ISR: IRET.
    const cases = [_][2]u16{ .{ 0xE5FF, 0x7700 }, .{ 0xE695, 0x0040 }, .{ 0x5604, 0x1000 } };
    for (cases) |words| {
        var b = try Bench.init(&words);
        defer b.deinit();
        b.cpu.st1.vmap = false;
        try b.wr(isr_base, 0x7602);
        try b.wr32(2 * cpu_mod.illegal_vector, isr_base);
        try stepTo(b, isr_base, 8);
        try t.expectEqual(cpu_mod.illegal_vector, b.cpu.int_vector);
        try stepTo(b, 0x8001, 8);
    }
}

// FPU.

test "MOV32 RaH,mem32{,CNDF}" {
    // MOV32 R0H,*-SP[16],UNCF ; MOV32 R1H,*-SP[16],EQ (ZF clear: not loaded)
    var b = try Bench.init(&.{ 0xE2AF, 0x0050, 0xE2A1, 0x0150 });
    defer b.deinit();
    try b.wr32(0x400 - 16, f32Bits(-2.0));
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-2.0), b.cpu.rh[0]);
    try t.expect(b.cpu.stf.nf and b.cpu.stf.ni and !b.cpu.stf.zf and !b.cpu.stf.zi);
    try b.exec(1, 2);
    try t.expectEqual(0, b.cpu.rh[1]);
}

test "MOV32 mem32,RaH" {
    // MOV32 *-SP[16],R0H
    var b = try Bench.init(&.{ 0xE203, 0x0050 });
    defer b.deinit();
    b.cpu.rh[0] = 0x1234_5678;
    try b.exec(1, 2);
    try t.expectEqual(0x1234_5678, try b.rd32(0x400 - 16));
}

test "MOV32 ACC,RaH / MOV32 RaH,ACC" {
    // MOV32 ACC,R1H ; MOV32 R0H,ACC
    var b = try Bench.init(&.{ 0xBFA9, 0x0F16, 0xBDA9, 0x0F12 });
    defer b.deinit();
    b.cpu.acc = 1;
    try b.exec(1, 2);
    try t.expectEqual(0, b.cpu.acc);
    // The compiler relies on Z after a move into ACC.
    try b.expectNz(false, true);
    b.cpu.acc = 0x4000_0000;
    try b.exec(1, 2);
    try t.expectEqual(0x4000_0000, b.cpu.rh[0]);
}

test "UI32TOF32 RaH,mem32" {
    // UI32TOF32 R0H,*-SP[10]
    var b = try Bench.init(&.{ 0xE284, 0x004A });
    defer b.deinit();
    b.cpu.stf.rndf32 = true;
    try b.wr32(0x400 - 10, 200_000_000);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(200_000_000.0), b.cpu.rh[0]);
}

test "F32TOUI32 RaH,RbH" {
    // F32TOUI32 R0H,R0H ; F32TOUI32 R3H,R5H
    var b = try Bench.init(&.{ 0xE68A, 0x0000, 0xE68A, 0x002B });
    defer b.deinit();
    b.cpu.rh[0] = f32Bits(3.7);
    b.cpu.rh[5] = f32Bits(-1.0);
    try b.exec(1, 2);
    try t.expectEqual(3, b.cpu.rh[0]);
    try b.exec(1, 2);
    try t.expectEqual(0, b.cpu.rh[3]);
}

test "ADDF32 RaH,#16FHi,RbH" {
    // ADDF32 R0H,#1.0,R0H
    var b = try Bench.init(&.{ 0xE88F, 0xE000 });
    defer b.deinit();
    b.cpu.stf.rndf32 = true;
    b.cpu.rh[0] = f32Bits(2.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(3.0), b.cpu.rh[0]);
}

test "ADDF32 rounding: RNDF32 = 1 to nearest, 0 toward zero" {
    // ADDF32 R0H,#1.0,R0H ; ADDF32 R1H,#1.0,R1H
    var b = try Bench.init(&.{ 0xE88F, 0xE000, 0xE88F, 0xE009 });
    defer b.deinit();
    // 1.5 * 2^-24: 0.75 ulp of 1.0.
    b.cpu.rh[0] = 0x33C0_0000;
    b.cpu.rh[1] = 0x33C0_0000;
    b.cpu.stf.rndf32 = true;
    try b.exec(1, 2);
    try t.expectEqual(0x3F80_0001, b.cpu.rh[0]);
    b.cpu.stf.rndf32 = false;
    try b.exec(1, 2);
    try t.expectEqual(0x3F80_0000, b.cpu.rh[1]);
}

test "MPYF32 RaH,#16FHi,RbH" {
    // MPYF32 R0H,#2.0,R0H
    var b = try Bench.init(&.{ 0xE850, 0x0000 });
    defer b.deinit();
    b.cpu.rh[0] = f32Bits(1.5);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(3.0), b.cpu.rh[0]);
}

test "MPYF32 RaH,RbH,RcH: underflow flushes to zero" {
    // MPYF32 R1H,R2H,R1H ; MPYF32 R0H,R0H,R1H
    var b = try Bench.init(&.{ 0xE700, 0x0051, 0xE700, 0x0040 });
    defer b.deinit();
    b.cpu.rh[1] = f32Bits(3.0);
    b.cpu.rh[2] = f32Bits(4.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(12.0), b.cpu.rh[1]);
    b.cpu.rh[0] = f32Bits(1e-30);
    b.cpu.rh[1] = f32Bits(1e-20);
    try b.exec(1, 2);
    try t.expectEqual(0, b.cpu.rh[0]);
    try t.expect(b.cpu.stf.luf);
}

test "SUBF32 RaH,RbH,RcH" {
    // SUBF32 R0H,R1H,R0H
    var b = try Bench.init(&.{ 0xE720, 0x0008 });
    defer b.deinit();
    b.cpu.rh[0] = f32Bits(1.0);
    b.cpu.rh[1] = f32Bits(4.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(3.0), b.cpu.rh[0]);
}

test "CMPF32 RaH,#16FHi / CMPF32 RaH,RbH" {
    // CMPF32 R0H,#1.0 ; CMPF32 R3H,R0H
    var b = try Bench.init(&.{ 0xE811, 0xFC00, 0xE694, 0x0003 });
    defer b.deinit();
    b.cpu.rh[0] = f32Bits(0.5);
    try b.exec(1, 2);
    try t.expect(b.cpu.stf.nf and !b.cpu.stf.zf);
    b.cpu.rh[3] = f32Bits(0.5);
    try b.exec(1, 2);
    try t.expect(!b.cpu.stf.nf and b.cpu.stf.zf);
}

test "MOVIZ RaH,#16FHi" {
    var b = try Bench.init(&.{ 0xE802, 0x24B0 });
    defer b.deinit();
    b.cpu.rh[0] = 0xFFFF_FFFF;
    try b.exec(1, 2);
    try t.expectEqual(0x4496_0000, b.cpu.rh[0]);
}

test "MOVST0 FLAG" {
    // MOVST0 NF,ZF
    var b = try Bench.init(&.{0xAD14});
    defer b.deinit();
    b.cpu.stf.nf = true;
    b.cpu.st0.z = true;
    b.cpu.st0.tc = true;
    try b.exec(1, 1);
    try b.expectNz(true, false);
    try t.expect(b.cpu.st0.tc);
}

test "SETFLG FLAG,VALUE" {
    // SETFLG RNDF32=1 ; SETFLG RNDF32=0,RNDF64=1
    var b = try Bench.init(&.{ 0xE610, 0x0200, 0xE630, 0x0400 });
    defer b.deinit();
    try b.exec(1, 2);
    try t.expect(b.cpu.stf.rndf32);
    try b.exec(1, 2);
    try t.expect(!b.cpu.stf.rndf32 and b.cpu.stf.rndf64);
}

// ACC arithmetic and logic (extended set).

test "ABS ACC / ABSTC ACC / NEGTC ACC" {
    // ABS ACC ; ABS ACC ; ABSTC ACC ; NEGTC ACC
    var b = try Bench.init(&.{ 0xFF56, 0xFF56, 0x565F, 0x5632 });
    defer b.deinit();
    b.cpu.acc = @bitCast(@as(i32, -5));
    b.cpu.st0.c = true;
    try b.exec(1, 1);
    try t.expectEqual(5, b.cpu.acc);
    try t.expect(!b.cpu.st0.c);
    b.cpu.acc = 0x8000_0000;
    b.cpu.st0.ovm = true;
    try b.exec(1, 1);
    try t.expectEqual(0x7FFF_FFFF, b.cpu.acc);
    try t.expect(b.cpu.st0.v);
    b.cpu.acc = @bitCast(@as(i32, -3));
    try b.exec(1, 1);
    try t.expectEqual(3, b.cpu.acc);
    try t.expect(b.cpu.st0.tc);
    try b.exec(1, 1);
    try t.expectEqual(@as(u32, @bitCast(@as(i32, -3))), b.cpu.acc);
    try b.expectNz(true, false);
}

test "CSB ACC" {
    var b = try Bench.init(&.{ 0x5635, 0x5635 });
    defer b.deinit();
    b.cpu.acc = 0x0000_1234;
    try b.exec(1, 1);
    try t.expectEqual(18, b.cpu.t());
    try t.expect(!b.cpu.st0.tc);
    b.cpu.acc = 0xFFFF_FFF0;
    try b.exec(1, 1);
    try t.expectEqual(27, b.cpu.t());
    try t.expect(b.cpu.st0.tc);
}

test "ROL ACC / ROR ACC" {
    var b = try Bench.init(&.{ 0xFF53, 0xFF52 });
    defer b.deinit();
    b.cpu.acc = 0x8000_0001;
    b.cpu.st0.c = false;
    try b.exec(1, 1);
    try t.expectEqual(0x0000_0002, b.cpu.acc);
    try t.expect(b.cpu.st0.c);
    try b.exec(1, 1);
    try t.expectEqual(0x8000_0001, b.cpu.acc);
    try t.expect(!b.cpu.st0.c);
}

test "ASRL ACC,T" {
    var b = try Bench.init(&.{ 0x5610, 0x5610 });
    defer b.deinit();
    b.cpu.acc = 0x8000_0010;
    b.cpu.xt = 5 << 16;
    try b.exec(1, 1);
    try t.expectEqual(0xFC00_0000, b.cpu.acc);
    try t.expect(b.cpu.st0.c);
    b.cpu.xt = 0;
    try b.exec(1, 1);
    try t.expect(!b.cpu.st0.c);
    try b.expectNz(true, false);
}

test "ADDCL ACC,loc32 / SUBBL ACC,loc32" {
    // ADDCL ACC,@XAR7 ; SUBBL ACC,@XAR1
    var b = try Bench.init(&.{ 0x5640, 0x00A7, 0x5654, 0x00A1 });
    defer b.deinit();
    b.cpu.acc = 1;
    b.cpu.xar[7] = 2;
    b.cpu.st0.c = true;
    try b.exec(1, 2);
    try t.expectEqual(4, b.cpu.acc);
    b.cpu.acc = 10;
    b.cpu.xar[1] = 3;
    b.cpu.st0.c = false;
    try b.exec(1, 2);
    try t.expectEqual(6, b.cpu.acc);
    try t.expect(b.cpu.st0.c);
}

test "ADDL loc32,ACC" {
    // ADDL *-SP[2],ACC
    var b = try Bench.init(&.{ 0x5601, 0x0042 });
    defer b.deinit();
    b.cpu.sp = 0x402;
    try b.wr32(0x400, 0xFFFF_FFFF);
    b.cpu.acc = 3;
    try b.exec(1, 2);
    try t.expectEqual(2, try b.rd32(0x400));
    try t.expect(b.cpu.st0.c);
}

test "RPT || SUBCUL ACC,loc32: 32-bit unsigned division" {
    // RPT #31 || SUBCUL ACC,@XT
    var b = try Bench.init(&.{ 0xF61F, 0x5617, 0x00AC });
    defer b.deinit();
    b.cpu.acc = 0;
    b.cpu.p = 100;
    b.cpu.xt = 7;
    try b.exec(1, 1);
    try b.exec(32, 2);
    try t.expectEqual(14, b.cpu.p);
    try t.expectEqual(2, b.cpu.acc);
}

test "SUB ACC,#16bit<<#0..15" {
    // SUB ACC,#1<<12
    var b = try Bench.init(&.{ 0xFF0C, 0x0001 });
    defer b.deinit();
    b.cpu.acc = 0x5000;
    try b.exec(1, 2);
    try t.expectEqual(0x4000, b.cpu.acc);
}

test "OR ACC,loc16 / XOR ACC,loc16" {
    // OR ACC,@AR4 ; XOR ACC,@AR7
    var b = try Bench.init(&.{ 0xAFA4, 0xB7A7 });
    defer b.deinit();
    b.cpu.acc = 0xF000_0001;
    b.cpu.xar[4] = 0xFFFF_0102;
    b.cpu.xar[7] = 0x0103;
    try b.exec(1, 1);
    try t.expectEqual(0xF000_0103, b.cpu.acc);
    try b.exec(1, 1);
    try t.expectEqual(0xF000_0000, b.cpu.acc);
    try b.expectNz(true, false);
}

test "MOVL loc32,ACC,COND" {
    // MOVL @XAR7,ACC,TC ; MOVL @XAR0,ACC,TC
    var b = try Bench.init(&.{ 0x5648, 0x0DA7, 0x5648, 0x0DA0 });
    defer b.deinit();
    b.cpu.acc = 0x1234_5678;
    b.cpu.st0.tc = true;
    try b.exec(1, 2);
    try t.expectEqual(0x1234_5678, b.cpu.xar[7]);
    b.cpu.st0.tc = false;
    try b.exec(1, 2);
    try t.expectEqual(0, b.cpu.xar[0]);
}

// ACC:P.

test "LSL64 / LSR64 / ASR64 ACC:P,#1..16" {
    // LSL64 ACC:P,#1 ; LSR64 ACC:P,#5 ; ASR64 ACC:P,#3
    var b = try Bench.init(&.{ 0x56A0, 0x5694, 0x5682 });
    defer b.deinit();
    b.cpu.acc = 0x8000_0000;
    b.cpu.p = 0x0000_0001;
    try b.exec(1, 1);
    try t.expectEqual(0, b.cpu.acc);
    try t.expectEqual(2, b.cpu.p);
    try t.expect(b.cpu.st0.c);
    b.cpu.acc = 0x8000_0000;
    b.cpu.p = 0x0000_0030;
    try b.exec(1, 1);
    try t.expectEqual(0x0400_0000, b.cpu.acc);
    try t.expectEqual(0x0000_0001, b.cpu.p);
    try t.expect(b.cpu.st0.c);
    b.cpu.acc = 0x8000_0000;
    b.cpu.p = 0;
    try b.exec(1, 1);
    try t.expectEqual(0xF000_0000, b.cpu.acc);
    try t.expect(!b.cpu.st0.c);
    try b.expectNz(true, false);
}

test "LSL64 / LSR64 / ASR64 ACC:P,T" {
    // LSL64 ACC:P,T ; LSR64 ACC:P,T ; ASR64 ACC:P,T
    var b = try Bench.init(&.{ 0x5652, 0x565B, 0x562C });
    defer b.deinit();
    b.cpu.xt = 36 << 16;
    b.cpu.acc = 0;
    b.cpu.p = 0x1800_0001;
    try b.exec(1, 1);
    try t.expectEqual(0x8000_0010, b.cpu.acc);
    try t.expectEqual(0, b.cpu.p);
    try t.expect(b.cpu.st0.c);
    b.cpu.acc = 0xF000_0000;
    b.cpu.p = 0;
    try b.exec(1, 1);
    try t.expectEqual(0, b.cpu.acc);
    try t.expectEqual(0x0F00_0000, b.cpu.p);
    b.cpu.acc = 0xF000_0000;
    b.cpu.p = 0;
    try b.exec(1, 1);
    try t.expectEqual(0xFFFF_FFFF, b.cpu.acc);
    try t.expectEqual(0xFF00_0000, b.cpu.p);
}

test "NEG64 ACC:P / CMP64 ACC:P / ZAPA" {
    var b = try Bench.init(&.{ 0x5658, 0x565E, 0x565E, 0x5633 });
    defer b.deinit();
    b.cpu.acc = 0;
    b.cpu.p = 1;
    try b.exec(1, 1);
    try t.expectEqual(0xFFFF_FFFF, b.cpu.acc);
    try t.expectEqual(0xFFFF_FFFF, b.cpu.p);
    try t.expect(!b.cpu.st0.c);
    // ACC overflowed to positive: CMP64 reports it negative, then clears V.
    b.cpu.acc = 0x7FFF_FFFF;
    b.cpu.st0.v = true;
    try b.exec(1, 1);
    try b.expectNz(true, false);
    try t.expect(!b.cpu.st0.v);
    try b.exec(1, 1);
    try b.expectNz(false, false);
    b.cpu.st0.ovc = 3;
    try b.exec(1, 1);
    try t.expectEqual(0, b.cpu.acc);
    try t.expectEqual(0, b.cpu.p);
    try t.expectEqual(0, b.cpu.st0.ovc);
}

// AX and loc16 (extended set).

test "NEG AX / XORB AX,#8bit" {
    // NEG AL ; NEG AH ; XORB AL,#1 ; XORB AH,#1
    var b = try Bench.init(&.{ 0xFF5C, 0xFF5D, 0xF001, 0xF101 });
    defer b.deinit();
    b.cpu.acc = 0x8000_0005;
    try b.exec(1, 1);
    try t.expectEqual(0x8000_FFFB, b.cpu.acc);
    try b.exec(1, 1);
    try t.expectEqual(0x8000_FFFB, b.cpu.acc);
    try t.expect(b.cpu.st0.v);
    try b.exec(1, 1);
    try t.expectEqual(0x8000_FFFA, b.cpu.acc);
    try b.exec(1, 1);
    try t.expectEqual(0x8001_FFFA, b.cpu.acc);
}

test "MOV loc16,P / MOV loc16,T" {
    // MOV *XAR7++,P ; MOV @AR5,T
    var b = try Bench.init(&.{ 0x3F87, 0x21A5 });
    defer b.deinit();
    b.cpu.xar[7] = data;
    b.cpu.p = 0x0001_2345;
    b.cpu.st0.pm = 1;
    try b.exec(1, 1);
    try t.expectEqual(0x2345, try b.rd(data));
    try t.expectEqual(data + 1, b.cpu.xar[7]);
    b.cpu.xt = 0x1234_0000;
    try b.exec(1, 1);
    try t.expectEqual(0x1234, @as(u16, @truncate(b.cpu.xar[5])));
}

test "SUB loc16,AX / XOR loc16,AX" {
    // SUB @T,AL ; XOR @AR6,AH
    var b = try Bench.init(&.{ 0x74AC, 0xF3A6 });
    defer b.deinit();
    b.cpu.xt = 10 << 16;
    b.cpu.acc = 0x00F0_0003;
    try b.exec(1, 1);
    try t.expectEqual(7, b.cpu.t());
    b.cpu.xar[6] = 0x00FF;
    try b.exec(1, 1);
    try t.expectEqual(0x000F, @as(u16, @truncate(b.cpu.xar[6])));
}

test "ADD loc16,AX" {
    // ADD @AR0,AH ; ADD @T,AL
    var b = try Bench.init(&.{ 0x73A0, 0x72AC });
    defer b.deinit();
    b.cpu.xar[0] = 0x0001_0002;
    b.cpu.acc = 0x0005_FFFF;
    try b.exec(1, 1);
    // Low 16 bits only, as any @ARn destination.
    try t.expectEqual(0x0001_0007, b.cpu.xar[0]);
    b.cpu.xt = 1 << 16;
    try b.exec(1, 1);
    try t.expectEqual(0, b.cpu.t());
    try t.expect(b.cpu.st0.c and b.cpu.st0.z);
}

test "PUSH loc16 / POP loc16 / PUSH P / POP P" {
    // PUSH @AH ; POP @AL ; PUSH P ; POP P
    var b = try Bench.init(&.{ 0x22A8, 0x2AA9, 0x761D, 0x7611 });
    defer b.deinit();
    b.cpu.acc = 0x8001_0000;
    try b.exec(2, 1);
    try t.expectEqual(0x401, b.cpu.sp);
    try b.exec(2, 1);
    try t.expectEqual(0x8001_8001, b.cpu.acc);
    try b.expectNz(true, false);
    try t.expectEqual(0x400, b.cpu.sp);
    b.cpu.p = 0xCAFE_F00D;
    try b.exec(1, 1);
    try t.expectEqual(0xCAFE_F00D, try b.rd32(0x400));
    b.cpu.p = 0;
    try b.exec(1, 1);
    try t.expectEqual(0xCAFE_F00D, b.cpu.p);
    try t.expectEqual(0x400, b.cpu.sp);
}

test "RPT || PREAD / PWRITE: XAR7 walks through a shadow copy" {
    // RPT #2 || PREAD *XAR4++,*XAR7 ; PWRITE *XAR7,*XAR4++
    var b = try Bench.init(&.{ 0xF602, 0x2484, 0x2684 });
    defer b.deinit();
    for (0..3) |k| try b.wr(data + 0x10 + @as(Address, @intCast(k)), @intCast(0xA0 + k));
    b.cpu.xar[7] = data + 0x10;
    b.cpu.xar[4] = data;
    try b.exec(1, 1);
    try b.exec(4, 1);
    try t.expectEqual(0xA0, try b.rd(data));
    try t.expectEqual(0xA2, try b.rd(data + 2));
    try t.expectEqual(data + 0x10, b.cpu.xar[7]);
    try t.expectEqual(data + 3, b.cpu.xar[4]);
    try b.wr(data + 3, 0x55);
    try b.exec(2, 1);
    try t.expectEqual(0x55, try b.rd(data + 0x10));
}

test "RPT loc16 || PREAD: count read from AR1, above the 8-bit range" {
    // RPT @AR1 || PREAD *XAR6++,*XAR7 (COFF RTS .cinit copy)
    var b = try Bench.init(&.{ 0xF7A1, 0x2486 });
    defer b.deinit();
    const count = 299;
    for (0..count + 1) |k| try b.wr(data + 0x400 + @as(Address, @intCast(k)), @intCast(0x1000 + k));
    b.cpu.xar[1] = count;
    b.cpu.xar[6] = data;
    b.cpu.xar[7] = data + 0x400;
    try b.exec(4, 1);
    try t.expectEqual(count, b.cpu.rptc.?);
    // PREAD: 2 cycles, then 1 per repetition.
    try b.exec(2 + count, 1);
    for (0..count + 1) |k| try t.expectEqual(0x1000 + k, try b.rd(data + @as(Address, @intCast(k))));
    try t.expectEqual(data + count + 1, b.cpu.xar[6]);
    try t.expectEqual(data + 0x400, b.cpu.xar[7]);
    try t.expectEqual(null, b.cpu.rptc);
}

/// Runs `code` (an RPT followed by the repeated instruction) on two benches
/// prepared by `setup`, one with the RPT kernels and one per-step, and checks
/// both end in the same state.
fn expectKernelMatchesReference(code: []const u16, seed: u64, comptime setup: fn (*Bench, std.Random) anyerror!void) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    // Benches are built once and rewound per round: allocating a whole device
    // memory dominates the cost of a round otherwise.
    var pair: [2]*Bench = undefined;
    for (&pair) |*slot| slot.* = try Bench.init(code);
    defer for (pair) |bench| bench.deinit();
    for (0..200) |_| {
        const state = prng.random().int(u64);
        for (pair, 0..) |bench, k| {
            for (code, 0..) |word, offset| try bench.mem.write16(@intCast(code_base + offset), word);
            bench.cpu = Cpu.init(&bench.mem, code_base);
            bench.cpu.rpt_kernels = k == 0;
            var rng = std.Random.DefaultPrng.init(state);
            try setup(bench, rng.random());
            try bench.exec(1, 1);
            _ = try bench.cpu.step();
        }
        const kernel, const reference = .{ &pair[0].cpu, &pair[1].cpu };
        try t.expectEqual(reference.acc, kernel.acc);
        try t.expectEqual(reference.p, kernel.p);
        try t.expectEqual(reference.cycles, kernel.cycles);
        try t.expectEqual(reference.instructions, kernel.instructions);
        try t.expectEqual(reference.xar, kernel.xar);
        try t.expectEqual(reference.st0, kernel.st0);
        try t.expectEqualSlices(u16, pair[1].mem.words[data..][0..0x400], pair[0].mem.words[data..][0..0x400]);
    }
}

fn setupSubcul(b: *Bench, rng: std.Random) !void {
    const den = if (rng.boolean()) rng.int(u32) else rng.int(u32) >> rng.uintLessThan(u5, 31);
    b.cpu.acc = if (rng.boolean()) rng.uintLessThan(u32, @max(den, 1)) else rng.int(u32);
    b.cpu.p = rng.int(u32);
    b.cpu.xt = den;
}

fn setupSubcu(b: *Bench, rng: std.Random) !void {
    const den: u16 = if (rng.boolean()) rng.int(u16) else rng.int(u16) >> rng.uintLessThan(u4, 15);
    b.cpu.acc = if (rng.boolean()) rng.uintLessThan(u32, @as(u32, @max(den, 1)) << 16) else rng.int(u32);
    b.cpu.xar[1] = den;
}

fn setupBlockCopy(b: *Bench, rng: std.Random) !void {
    for (0..0x400) |k| try b.wr(data + @as(Address, @intCast(k)), rng.int(u16));
    b.cpu.xar[7] = data + rng.uintLessThan(u16, 0x200);
    b.cpu.xar[4] = data + rng.uintLessThan(u16, 0x200);
}

test "RPT kernels: SUBCUL matches per-step" {
    inline for (.{ 0, 1, 7, 31, 32, 33, 63, 255 }) |n| {
        try expectKernelMatchesReference(&.{ 0xF600 | n, 0x5617, 0x00AC }, n, setupSubcul);
    }
}

test "RPT kernels: SUBCU matches per-step" {
    inline for (.{ 0, 1, 7, 15, 16, 17, 31, 255 }) |n| {
        try expectKernelMatchesReference(&.{ 0xF600 | n, 0x1FA1 }, n, setupSubcu);
    }
}

test "RPT kernels: PREAD / PWRITE match per-step, overlapping ranges included" {
    inline for (.{ 0, 1, 2, 63, 64, 200 }) |n| {
        try expectKernelMatchesReference(&.{ 0xF600 | n, 0x2484 }, n, setupBlockCopy);
        try expectKernelMatchesReference(&.{ 0xF600 | n, 0x2684 }, n, setupBlockCopy);
    }
}

fn setupAbsCopy(b: *Bench, rng: std.Random) !void {
    for (0..0x400) |k| try b.wr(data + @as(Address, @intCast(k)), rng.int(u16));
    b.cpu.xar[4] = data + rng.uintLessThan(u16, 0x200);
    b.cpu.acc = rng.int(u32);
}

test "RPT kernels: MOV block copies through *(0:16bit) and fills match per-step" {
    inline for (.{ 0, 1, 2, 63, 64, 200 }) |n| {
        // MOV *XAR4++,*(0:0x9100) ; MOV *(0:0x9100),*XAR4++
        try expectKernelMatchesReference(&.{ 0xF600 | n, 0xF584, 0x9100 }, n, setupAbsCopy);
        try expectKernelMatchesReference(&.{ 0xF600 | n, 0xF484, 0x9100 }, n, setupAbsCopy);
        // MOV *XAR4++,#0x1234 ; MOV *XAR4++,#0 ; MOV *XAR4++,AL ; MOV *XAR4++,AH
        try expectKernelMatchesReference(&.{ 0xF600 | n, 0x2884, 0x1234 }, n, setupAbsCopy);
        try expectKernelMatchesReference(&.{ 0xF600 | n, 0x2B84 }, n, setupAbsCopy);
        try expectKernelMatchesReference(&.{ 0xF600 | n, 0x9684 }, n, setupAbsCopy);
        try expectKernelMatchesReference(&.{ 0xF600 | n, 0x9784 }, n, setupAbsCopy);
    }
}

/// FIR with RPT || MAC, a LOOPZ wait and an XCALL/XRETC pair, ended by ESTOP0.
const c2xlp_program = [_]u16{
    0xFF6A, // SPM -1
    0x5633, // ZAPA
    0xF602, // RPT #2
    0x5607, 0x8786, // || MAC P,*XAR6++,*XAR7++
    0x10AC, // ADDL ACC,P << PM
    0x2C86, 0x0001, // LOOPZ *XAR6++,#1 (skips zero words)
    0x7625, // ESTOP0
};

test "C2xLP-era kernel in decoded blocks matches stepping" {
    var benches: [2]*Bench = undefined;
    for (&benches) |*slot| {
        slot.* = try Bench.init(&c2xlp_program);
        const b = slot.*;
        for ([_]u16{ 1, 2, 3, 0, 0, 5 }, 0..) |v, k| try b.wr(data + @as(Address, @intCast(k)), v);
        for ([_]u16{ 4, 0xFFFB, 6 }, 0..) |v, k| try b.wr(data + 0x100 + @as(Address, @intCast(k)), v);
        b.cpu.xar[6] = data;
        b.cpu.xar[7] = data + 0x100;
    }
    defer for (benches) |b| b.deinit();
    const reference, const b = .{ benches[0], benches[1] };
    while (try reference.cpu.step() == .none) {}
    try t.expectEqual(.software_breakpoint, try b.cpu.run(1_000_000));
    // (1*4 >> 1) + (2*-5 >> 1) + (3*6 >> 1) = 2 - 5 + 9.
    try t.expectEqual(6, b.cpu.acc);
    // LOOPZ reads 0, 0 then 5: two loops and the exit, 5 cycles each.
    try t.expectEqual(data + 6, b.cpu.xar[6]);
    try t.expectEqual(1 + 1 + 1 + (2 + 2) + 1 + 3 * 5 + 4, b.cpu.cycles);
    try t.expectEqual(reference.cpu.pc, b.cpu.pc);
    try t.expectEqual(reference.cpu.acc, b.cpu.acc);
    try t.expectEqual(reference.cpu.cycles, b.cpu.cycles);
    try t.expectEqual(reference.cpu.instructions, b.cpu.instructions);
}

test "MOVL *(0:16bit),loc32 / MOVL loc32,*(0:16bit) (VMOV32)" {
    // VMOV32 *(0:0x9000),XAR4 ; VMOV32 ACC,*(0:0x9002)
    var b = try Bench.init(&.{ 0xBDA4, 0x9000, 0xBFA9, 0x9002 });
    defer b.deinit();
    b.cpu.xar[4] = 0x0012_3456;
    try b.wr32(data + 2, 0xDEAD_BEEF);
    try b.exec(2, 2);
    try t.expectEqual(0x0012_3456, try b.rd32(data));
    try b.exec(2, 2);
    try t.expectEqual(0xDEAD_BEEF, b.cpu.acc);
}

// P, XT and multiplications (extended set).

test "MOVL XT,loc32 / MOVL loc32,XT / MOVP T,loc16" {
    // MOVL XT,*-SP[4] ; MOVL @ACC,XT ; MOVP T,@AL
    var b = try Bench.init(&.{ 0x8744, 0xABA9, 0x16A9 });
    defer b.deinit();
    try b.wr32(0x3FC, 0x8000_1234);
    try b.exec(1, 1);
    try t.expectEqual(0x8000_1234, b.cpu.xt);
    try b.exec(1, 1);
    try t.expectEqual(0x8000_1234, b.cpu.acc);
    try b.expectNz(true, false);
    b.cpu.p = 0x10;
    b.cpu.st0.pm = 1;
    try b.exec(1, 1);
    try t.expectEqual(0x1234, b.cpu.t());
    try t.expectEqual(0x10, b.cpu.acc);
}

test "ADDUL P,loc32 / SUBUL P,loc32" {
    // ADDUL P,@XAR7 ; SUBUL P,@XAR3
    var b = try Bench.init(&.{ 0x5657, 0x00A7, 0x565D, 0x00A3 });
    defer b.deinit();
    b.cpu.p = 0xFFFF_FFFF;
    b.cpu.xar[7] = 1;
    try b.exec(1, 2);
    try t.expectEqual(0, b.cpu.p);
    try t.expect(b.cpu.st0.c and b.cpu.st0.z);
    try t.expectEqual(1, b.cpu.st0.ovc);
    b.cpu.xar[3] = 1;
    try b.exec(1, 2);
    try t.expectEqual(0xFFFF_FFFF, b.cpu.p);
    try t.expect(!b.cpu.st0.c);
    try t.expectEqual(0, b.cpu.st0.ovc);
}

test "MPY ACC,T,loc16 / MPYB P,T,#8bit" {
    // MPY ACC,T,@AR4 ; MPYB P,T,#200
    var b = try Bench.init(&.{ 0x12A4, 0x31C8 });
    defer b.deinit();
    b.cpu.xt = @as(u32, 0xFFFD) << 16; // T = -3
    b.cpu.xar[4] = 7;
    try b.exec(1, 1);
    try t.expectEqual(@as(u32, @bitCast(@as(i32, -21))), b.cpu.acc);
    try b.exec(1, 1);
    try t.expectEqual(@as(u32, @bitCast(@as(i32, -600))), b.cpu.p);
}

test "IMPYL / IMPYXUL / QMPYUL" {
    // IMPYL ACC,XT,@ACC ; IMPYL P,XT,@XAR4 ; IMPYXUL P,XT,@ACC ; QMPYUL P,XT,@XAR4
    var b = try Bench.init(&.{ 0x5644, 0x00A9, 0x5605, 0x00A4, 0x5665, 0x00A9, 0x5647, 0x00A4 });
    defer b.deinit();
    b.cpu.xt = @bitCast(@as(i32, -3));
    b.cpu.acc = 100_000;
    try b.exec(2, 2);
    try t.expectEqual(@as(u32, @bitCast(@as(i32, -300_000))), b.cpu.acc);
    b.cpu.xar[4] = 0x4000_0000;
    b.cpu.st0.pm = 0; // left shift by 1
    try b.exec(1, 2);
    try t.expectEqual(0x8000_0000, b.cpu.p); // low 32 bits of -0xC000_0000 << 1
    b.cpu.st0.pm = 1;
    b.cpu.acc = 0xFFFF_FFFF; // unsigned
    try b.exec(1, 2);
    try t.expectEqual(3, b.cpu.p); // low 32 bits of -3 * 0xFFFF_FFFF
    b.cpu.xt = 0xFFFF_FFFF;
    b.cpu.xar[4] = 0xFFFF_FFFF;
    try b.exec(1, 2);
    try t.expectEqual(0xFFFF_FFFE, b.cpu.p);
}

// Program flow (extended set).

test "SBF 8bitOffset,COND" {
    // SBF 4,EQ ; ... ; SBF -2,NTC (not taken)
    var b = try Bench.init(&.{ 0xEC04, 0x7700, 0x7700, 0x7700, 0xEFFE });
    defer b.deinit();
    b.cpu.st0.z = true;
    try b.exec(4, null);
    try t.expectEqual(code_base + 4, b.cpu.pc);
    b.cpu.st0.tc = true;
    try b.exec(4, 1);
}

test "RPTB label,#16bit / RPTB label,loc16" {
    // RPTB +2,#2 ; ADDB AL,#1 ; ADDB AH,#1 ; RPTB +1,@AR6 ; ADDB AL,#1
    var b = try Bench.init(&.{ 0xB582, 0x0002, 0x9C01, 0x9D01, 0xB501, 0x00A6, 0x9C01, 0x7700 });
    defer b.deinit();
    try b.exec(1, 2);
    try t.expectEqual(.none, try b.cpu.runUntil(code_base + 4, 100));
    try t.expectEqual(0x0003_0003, b.cpu.acc);
    try t.expectEqual(7, b.cpu.cycles);
    b.cpu.xar[6] = 4;
    try b.exec(4, 2);
    try t.expectEqual(.none, try b.cpu.runUntil(code_base + 7, 100));
    try t.expectEqual(0x0003_0008, b.cpu.acc);
    try t.expectEqual(null, b.cpu.rptb);
}

// FPU (extended set).

test "MOV32 RaH,RbH{,CNDF} / MOVXI RaH,#16bit" {
    // MOV32 R0H,R5H,UNCF ; MOV32 R0H,R1H,GT ; MOVXI R0H,#0xF983
    var b = try Bench.init(&.{ 0xE6CF, 0x0028, 0xE6C2, 0x0008, 0xE80F, 0xCC18 });
    defer b.deinit();
    b.cpu.rh[5] = f32Bits(-2.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-2.0), b.cpu.rh[0]);
    try t.expect(b.cpu.stf.nf);
    b.cpu.rh[1] = f32Bits(1.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-2.0), b.cpu.rh[0]);
    try b.exec(1, 2);
    try t.expectEqual(0xC000_F983, b.cpu.rh[0]);
}

test "ABSF32 / NEGF32 / CMPF32 RaH,#0.0" {
    // ABSF32 R3H,R5H ; NEGF32 R0H,R1H,UNCF ; CMPF32 R5H,#0.0
    var b = try Bench.init(&.{ 0xE695, 0x002B, 0xE6AF, 0x0008, 0xE5A5 });
    defer b.deinit();
    b.cpu.rh[5] = f32Bits(-2.5);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(2.5), b.cpu.rh[3]);
    b.cpu.rh[1] = f32Bits(1.5);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-1.5), b.cpu.rh[0]);
    try t.expect(b.cpu.stf.nf and !b.cpu.stf.zf);
    try b.exec(1, 1);
    try t.expect(b.cpu.stf.nf and !b.cpu.stf.zf);
}

test "ADDF32 RaH,RbH,RcH / SUBF32 RaH,#16FHi,RbH" {
    // ADDF32 R1H,R2H,R3H ; SUBF32 R2H,#1.5,R2H
    var b = try Bench.init(&.{ 0xE710, 0x00D1, 0xE8CF, 0xF012 });
    defer b.deinit();
    b.cpu.rh[2] = f32Bits(0.25);
    b.cpu.rh[3] = f32Bits(2.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(2.25), b.cpu.rh[1]);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(1.25), b.cpu.rh[2]);
}

test "MAXF32 / MINF32 RaH,RbH" {
    // MAXF32 R0H,R5H ; MINF32 R0H,R5H
    var b = try Bench.init(&.{ 0xE696, 0x0028, 0xE697, 0x0028 });
    defer b.deinit();
    b.cpu.rh[0] = f32Bits(1.0);
    b.cpu.rh[5] = f32Bits(3.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(3.0), b.cpu.rh[0]);
    try t.expect(b.cpu.stf.nf);
    b.cpu.rh[5] = f32Bits(-1.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-1.0), b.cpu.rh[0]);
}

test "F32TOI16 / F32TOI32 / I32TOF32 / UI32TOF32" {
    // F32TOI16 R0H,R2H ; F32TOI32 R1H,R7H ; I32TOF32 R1H,R2H ; UI32TOF32 R1H,R2H ; I32TOF32 R0H,*-SP[4]
    var b = try Bench.init(&.{ 0xE68C, 0x0010, 0xE688, 0x0039, 0xE689, 0x0011, 0xE68B, 0x0011, 0xE288, 0x0044 });
    defer b.deinit();
    b.cpu.rh[2] = f32Bits(-40000.7);
    try b.exec(1, 2);
    try t.expectEqual(0xFFFF_8000, b.cpu.rh[0]); // saturated to -32768
    b.cpu.rh[7] = f32Bits(-7.9);
    try b.exec(1, 2);
    try t.expectEqual(@as(u32, @bitCast(@as(i32, -7))), b.cpu.rh[1]);
    b.cpu.rh[2] = @bitCast(@as(i32, -12));
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-12.0), b.cpu.rh[1]);
    try b.exec(1, 2);
    // RNDF32 = 0 (reset): rounded toward zero.
    try t.expectEqual(f32Bits(4294967040.0), b.cpu.rh[1]);
    try b.wr32(0x3FC, @bitCast(@as(i32, -3)));
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-3.0), b.cpu.rh[0]);
}

test "EISQRTF32 RaH,RbH" {
    // EISQRTF32 R1H,R0H
    var b = try Bench.init(&.{ 0xE692, 0x0001 });
    defer b.deinit();
    b.cpu.rh[0] = f32Bits(4.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(0.5), b.cpu.rh[1]);
}

test "MPYF32/ADDF32/SUBF32 || MOV32: sources read before writes" {
    // MPYF32 R5H,R0H,R4H || MOV32 R3H,*+XAR4[4]
    // MPYF32 R5H,R0H,R4H || MOV32 *+XAR4[4],R1H
    // ADDF32 R6H,R5H,R3H || MOV32 R2H,*+XAR4[6]
    // SUBF32 R0H,R0H,R1H || MOV32 R7H,*+XAR5[0]
    var b = try Bench.init(&.{ 0xE308, 0x2BE4, 0xE008, 0x29E4, 0xE317, 0x72F4, 0xE322, 0x07C5 });
    defer b.deinit();
    b.cpu.xar[4] = data;
    b.cpu.xar[5] = data + 8;
    try b.wr32(data + 4, f32Bits(10.0));
    try b.wr32(data + 6, f32Bits(20.0));
    try b.wr32(data + 8, f32Bits(30.0));
    b.cpu.rh[0] = f32Bits(2.0);
    b.cpu.rh[4] = f32Bits(3.0);
    b.cpu.rh[1] = f32Bits(0.5);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(6.0), b.cpu.rh[5]);
    try t.expectEqual(f32Bits(10.0), b.cpu.rh[3]);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(0.5), try b.rd32(data + 4));
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(16.0), b.cpu.rh[6]);
    try t.expectEqual(f32Bits(20.0), b.cpu.rh[2]);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(1.5), b.cpu.rh[0]);
    try t.expectEqual(f32Bits(30.0), b.cpu.rh[7]);
}

test "TMU: DIVF32 / SQRTF32 / SINPUF32 / COSPUF32 / ATANPUF32" {
    // DIVF32 R0H,R4H,R5H ; SQRTF32 R7H,R4H ; SINPUF32 R2H,R3H ; COSPUF32 R0H,R1H ; ATANPUF32 R0H,R6H
    var b = try Bench.init(&.{ 0xE274, 0x0160, 0xE277, 0x0027, 0xE278, 0x001A, 0xE279, 0x0008, 0xE27A, 0x0030 });
    defer b.deinit();
    b.cpu.rh[4] = f32Bits(9.0);
    b.cpu.rh[5] = f32Bits(-4.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-2.25), b.cpu.rh[0]);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(3.0), b.cpu.rh[7]);
    b.cpu.rh[3] = f32Bits(1.25); // a quarter turn past a full one
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(1.0), b.cpu.rh[2]);
    b.cpu.rh[1] = f32Bits(0.5);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-1.0), b.cpu.rh[0]);
    b.cpu.rh[6] = f32Bits(1.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(0.125), b.cpu.rh[0]);
}

test "TMU: QUADF32 RaH,RbH,RcH,RdH" {
    // QUADF32 R1H,R6H,R5H,R4H (R5H = Y, R4H = X), twice
    var b = try Bench.init(&.{ 0xE27C, 0x0971, 0xE27C, 0x0971 });
    defer b.deinit();
    b.cpu.rh[5] = f32Bits(1.0);
    b.cpu.rh[4] = f32Bits(-2.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(0.5), b.cpu.rh[1]);
    try t.expectEqual(f32Bits(-0.5), b.cpu.rh[6]);
    b.cpu.rh[5] = f32Bits(-4.0);
    b.cpu.rh[4] = f32Bits(1.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-0.25), b.cpu.rh[1]);
    try t.expectEqual(f32Bits(0.25), b.cpu.rh[6]);
}

test "I16TOF32 / UI16TOF32 RaH,RbH and RaH,mem16: low 16 bits, exact" {
    // I16TOF32 R4H,R0H ; UI16TOF32 R5H,R6H ; I16TOF32 R3H,*+XAR4[2] ; UI16TOF32 R5H,*-SP[3]
    var b = try Bench.init(&.{ 0xE68D, 0x0004, 0xE68F, 0x0035, 0xE2C8, 0x03D4, 0xE2C4, 0x0543 });
    defer b.deinit();
    b.cpu.rh[0] = 0x1234_FFFC;
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-4.0), b.cpu.rh[4]);
    b.cpu.rh[6] = 0x1234_800F;
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(32783.0), b.cpu.rh[5]);
    b.cpu.xar[4] = data;
    try b.wr(data + 2, 0x8000);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-32768.0), b.cpu.rh[3]);
    try b.wr(0x400 - 3, 0xFFFF);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(65535.0), b.cpu.rh[5]);
    try t.expectEqual(cpu_mod.Stf{}, b.cpu.stf);
}

test "F32TOUI16 / F32TOUI16R / F32TOI16R: truncation, ties to even, saturation" {
    // F32TOUI16 R1H,R2H ; F32TOUI16R R1H,R2H ; F32TOI16R R1H,R2H
    var b = try Bench.init(&.{ 0xE68E, 0x0011, 0xE68E, 0x8011, 0xE68C, 0x8011, 0xE68E, 0x0011 });
    defer b.deinit();
    b.cpu.rh[1] = 0xFFFF_FFFF;
    b.cpu.rh[2] = f32Bits(9.9);
    try b.exec(1, 2);
    try t.expectEqual(9, b.cpu.rh[1]);
    b.cpu.rh[2] = f32Bits(2.5);
    try b.exec(1, 2);
    try t.expectEqual(2, b.cpu.rh[1]);
    b.cpu.rh[2] = f32Bits(-3.5);
    try b.exec(1, 2);
    try t.expectEqual(0xFFFF_FFFC, b.cpu.rh[1]);
    b.cpu.rh[2] = f32Bits(300000.0);
    b.cpu.pc = code_base;
    try b.exec(1, 2);
    try t.expectEqual(0xFFFF, b.cpu.rh[1]);
    b.cpu.rh[2] = f32Bits(-9.0);
    b.cpu.pc = code_base;
    try b.exec(1, 2);
    try t.expectEqual(0, b.cpu.rh[1]);
}

test "MOV16 mem16,RaH" {
    // MOV16 *+XAR4[1],R3H
    var b = try Bench.init(&.{ 0xE213, 0x03CC });
    defer b.deinit();
    b.cpu.xar[4] = data;
    try b.wr(data + 2, 0x5555);
    b.cpu.rh[3] = 0x1234_ABCD;
    try b.exec(1, 2);
    try t.expectEqual(0xABCD, try b.rd(data + 1));
    try t.expectEqual(0x5555, try b.rd(data + 2));
}

test "MAXF32 / MINF32 RaH,#16FHi: flags of RaH vs the immediate" {
    // MAXF32 R2H,#1.5 ; MINF32 R2H,#-2.0
    var b = try Bench.init(&.{ 0xE821, 0xFE02, 0xE836, 0x0002 });
    defer b.deinit();
    b.cpu.rh[2] = f32Bits(-1.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(1.5), b.cpu.rh[2]);
    try t.expect(b.cpu.stf.nf and !b.cpu.stf.zf);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-2.0), b.cpu.rh[2]);
    try t.expect(!b.cpu.stf.nf and !b.cpu.stf.zf);
}

test "MAXF32 / MINF32: NaN read and left as infinity, denormal as +0" {
    // MAXF32 R0H,R5H ; MINF32 R0H,R5H
    var b = try Bench.init(&.{ 0xE696, 0x0028, 0xE697, 0x0028 });
    defer b.deinit();
    b.cpu.rh[0] = 0xFFC0_0001; // -NaN: -inf
    b.cpu.rh[5] = 0x0000_0001; // denormal: 0
    try b.exec(1, 2);
    try t.expectEqual(0, b.cpu.rh[0]);
    try t.expect(b.cpu.stf.nf);
    b.cpu.rh[0] = 0x8000_0000; // -0 equals the denormal
    try b.exec(1, 2);
    try t.expectEqual(0x8000_0000, b.cpu.rh[0]);
    try t.expect(b.cpu.stf.zf and !b.cpu.stf.nf);
}

test "MAXF32 / MINF32 RaH,RbH || MOV32 RcH,RdH: move only when taken" {
    // MAXF32 R1H,R2H || MOV32 R3H,R4H ; MINF32 R1H,R2H || MOV32 R3H,R4H
    var b = try Bench.init(&.{ 0xE69C, 0x08D1, 0xE69D, 0x08D1 });
    defer b.deinit();
    b.cpu.rh[1] = f32Bits(1.0);
    b.cpu.rh[2] = f32Bits(2.0);
    b.cpu.rh[4] = 0xAAAA_AAAA;
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(2.0), b.cpu.rh[1]);
    try t.expectEqual(0xAAAA_AAAA, b.cpu.rh[3]);
    b.cpu.rh[2] = f32Bits(3.0);
    b.cpu.rh[4] = 0xBBBB_BBBB;
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(2.0), b.cpu.rh[1]);
    try t.expectEqual(0xAAAA_AAAA, b.cpu.rh[3]);
    try t.expect(b.cpu.stf.nf);
}

test "MPYF32 || ADDF32 / SUBF32: sources read before writes, LVF from either half" {
    // MPYF32 R1H,R2H,R3H || ADDF32 R4H,R5H,R6H ; MPYF32 R7H,R6H,R5H || SUBF32 R0H,R1H,R2H
    var b = try Bench.init(&.{ 0xE743, 0x58D1, 0xE751, 0x1177 });
    defer b.deinit();
    b.cpu.stf.rndf32 = true;
    b.cpu.rh[2] = f32Bits(3.0);
    b.cpu.rh[3] = f32Bits(0.5);
    b.cpu.rh[5] = f32Bits(0x1p127);
    b.cpu.rh[6] = f32Bits(0x1p127);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(1.5), b.cpu.rh[1]);
    try t.expectEqual(0x7F80_0000, b.cpu.rh[4]);
    try t.expect(b.cpu.stf.lvf and !b.cpu.stf.luf);
    b.cpu.rh[0] = f32Bits(100.0);
    b.cpu.rh[5] = f32Bits(2.0);
    b.cpu.rh[6] = f32Bits(4.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(8.0), b.cpu.rh[7]);
    try t.expectEqual(f32Bits(-1.5), b.cpu.rh[0]);
}

test "MACF32 R3H/R7H || MOV32 RaH,mem32: accumulate, multiply, load with flags" {
    // MACF32 R3H,R2H,R4H,R5H,R6H || MOV32 R0H,*XAR4++
    // MACF32 R7H,R6H,R4H,R5H,R1H || MOV32 R0H,*XAR4++
    var b = try Bench.init(&.{ 0xE33D, 0x6084, 0xE3C3, 0x6084 });
    defer b.deinit();
    b.cpu.xar[4] = data;
    try b.wr32(data, f32Bits(-5.0));
    b.cpu.rh[2] = f32Bits(2.0);
    b.cpu.rh[3] = f32Bits(1.0);
    b.cpu.rh[5] = f32Bits(3.0);
    b.cpu.rh[6] = f32Bits(4.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(3.0), b.cpu.rh[3]);
    try t.expectEqual(f32Bits(12.0), b.cpu.rh[4]);
    try t.expectEqual(f32Bits(-5.0), b.cpu.rh[0]);
    try t.expect(b.cpu.stf.nf and b.cpu.stf.ni and !b.cpu.stf.zf and !b.cpu.stf.zi);
    b.cpu.rh[1] = f32Bits(0.5);
    b.cpu.rh[7] = f32Bits(1.0);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(5.0), b.cpu.rh[7]);
    try t.expectEqual(f32Bits(1.5), b.cpu.rh[4]);
    try t.expectEqual(0, b.cpu.rh[0]);
    try t.expect(b.cpu.stf.zf and b.cpu.stf.zi and !b.cpu.stf.nf);
}

test "parallel MOV32 loads set the move flags" {
    // MPYF32 R5H,R0H,R4H || MOV32 R3H,*+XAR4[4]
    var b = try Bench.init(&.{ 0xE308, 0x2BE4 });
    defer b.deinit();
    b.cpu.xar[4] = data;
    b.cpu.stf.zf = true;
    try b.wr32(data + 4, f32Bits(-10.0));
    try b.exec(1, 2);
    try t.expect(b.cpu.stf.nf and b.cpu.stf.ni and !b.cpu.stf.zf);
}

test "NEGF32 RaH,RbH,CNDF: RbH copied when the condition fails" {
    // NEGF32 R0H,R1H,EQ
    var b = try Bench.init(&.{ 0xE6A1, 0x0008 });
    defer b.deinit();
    b.cpu.rh[1] = f32Bits(1.5);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(1.5), b.cpu.rh[0]);
}

test "FPU overflow: infinity whatever RNDF32, LVF; underflow: +0, LUF" {
    // ADDF32 R1H,R0H,R0H ; MPYF32 R2H,R3H,R3H
    var b = try Bench.init(&.{ 0xE710, 0x0001, 0xE700, 0x00DA });
    defer b.deinit();
    b.cpu.rh[0] = 0x7F7F_FFFF;
    try b.exec(1, 2);
    try t.expectEqual(0x7F80_0000, b.cpu.rh[1]);
    try t.expect(b.cpu.stf.lvf);
    b.cpu.rh[3] = f32Bits(-1e-30);
    try b.exec(1, 2);
    try t.expectEqual(0, b.cpu.rh[2]);
    try t.expect(b.cpu.stf.luf);
}

test "TMU: MPY2PIF32 / DIV2PIF32, rounded to nearest whatever RNDF32" {
    // MPY2PIF32 R1H,R2H ; DIV2PIF32 R1H,R2H ; MPY2PIF32 R1H,R2H
    var b = try Bench.init(&.{ 0xE270, 0x0011, 0xE271, 0x0011, 0xE270, 0x0011 });
    defer b.deinit();
    const two_pi: f32 = @bitCast(@as(u32, 0x40C9_0FDB));
    b.cpu.rh[2] = f32Bits(0.3);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(@as(f32, 0.3) * two_pi), b.cpu.rh[1]);
    b.cpu.rh[2] = 0x00A0_0000;
    try b.exec(1, 2);
    try t.expectEqual(0, b.cpu.rh[1]);
    try t.expect(b.cpu.stf.luf);
    b.cpu.rh[2] = f32Bits(0x1p127);
    try b.exec(1, 2);
    try t.expectEqual(0x7F80_0000, b.cpu.rh[1]);
    try t.expect(b.cpu.stf.lvf);
}

test "TMU: DIVF32 / SQRTF32 boundary cases" {
    // DIVF32 R0H,R4H,R5H ; SQRTF32 R7H,R4H
    var b = try Bench.init(&.{ 0xE274, 0x0160, 0xE277, 0x0027 });
    defer b.deinit();
    const cases = [_]struct { u32, u32, u32, bool, bool }{
        // b, c, result, LVF, LUF
        .{ 0, 0, 0, true, false },
        .{ 0, 0x7F80_0000, 0, false, true },
        .{ 0xFF80_0000, f32Bits(2.0), 0xFF80_0000, true, false },
        .{ f32Bits(-1.0), 0, 0xFF80_0000, true, false },
        .{ 0x7F80_0000, 0x7F80_0000, 0x7F80_0000, false, true },
        .{ f32Bits(1.0), 0xFF80_0000, 0, false, true },
        .{ f32Bits(9.0), f32Bits(-4.0), f32Bits(-2.25), false, false },
    };
    for (cases) |case| {
        b.cpu.stf = .{};
        b.cpu.rh[4] = case[0];
        b.cpu.rh[5] = case[1];
        b.cpu.pc = code_base;
        try b.exec(1, 2);
        try t.expectEqual(case[2], b.cpu.rh[0]);
        try t.expectEqual(case[3], b.cpu.stf.lvf);
        try t.expectEqual(case[4], b.cpu.stf.luf);
    }
    b.cpu.stf = .{};
    b.cpu.rh[4] = f32Bits(-4.0);
    try b.exec(1, 2);
    try t.expectEqual(0, b.cpu.rh[7]);
    try t.expect(b.cpu.stf.lvf);
}

test "FPU64: MOV32 RaL moves" {
    // MOV32 R7L,*--SP,UNCF ; MOV32 *SP++,R6L ; MOV32 P,R0L ; MOV32 R0L,ACC
    var b = try Bench.init(&.{ 0xE29F, 0x07BE, 0xE202, 0x06BD, 0xBFAB, 0x0F10, 0xBDA9, 0x0F10 });
    defer b.deinit();
    b.cpu.sp = 0x402;
    try b.wr32(0x400, 0x1122_3344);
    try b.exec(1, 2);
    try t.expectEqual(0x1122_3344, b.cpu.rl[7]);
    try t.expectEqual(0x400, b.cpu.sp);
    b.cpu.rl[6] = 0x5566_7788;
    try b.exec(1, 2);
    try t.expectEqual(0x5566_7788, try b.rd32(0x400));
    b.cpu.rl[0] = 0xAABB_CCDD;
    try b.exec(1, 2);
    try t.expectEqual(0xAABB_CCDD, b.cpu.p);
    b.cpu.acc = 0x0102_0304;
    try b.exec(1, 2);
    try t.expectEqual(0x0102_0304, b.cpu.rl[0]);
}

test "FPU64: F32TOF64 / F64TOF32 / F64TOI64 / I64TOF64" {
    // F32TOF64 R2,R5H ; F64TOF32 R3H,R2 ; F64TOI64 R2,R4 ; I64TOF64 R3,R1
    var b = try Bench.init(&.{ 0xE691, 0x002A, 0xE690, 0x0013, 0xE684, 0x8022, 0xE685, 0x800B });
    defer b.deinit();
    b.cpu.rh[5] = f32Bits(-1.5);
    try b.exec(1, 2);
    const d: u64 = @bitCast(@as(f64, -1.5));
    try t.expectEqual(@as(u32, @truncate(d >> 32)), b.cpu.rh[2]);
    try t.expectEqual(@as(u32, @truncate(d)), b.cpu.rl[2]);
    try b.exec(1, 2);
    try t.expectEqual(f32Bits(-1.5), b.cpu.rh[3]);
    const big: u64 = @bitCast(@as(f64, -1.0e12 - 0.5));
    b.cpu.rh[4] = @truncate(big >> 32);
    b.cpu.rl[4] = @truncate(big);
    try b.exec(1, 2);
    const i: u64 = @bitCast(@as(i64, -1_000_000_000_000));
    try t.expectEqual(@as(u32, @truncate(i >> 32)), b.cpu.rh[2]);
    try t.expectEqual(@as(u32, @truncate(i)), b.cpu.rl[2]);
    b.cpu.rh[1] = 0;
    b.cpu.rl[1] = 12345;
    try b.exec(1, 2);
    const r: u64 = @bitCast(@as(f64, 12345.0));
    try t.expectEqual(@as(u32, @truncate(r >> 32)), b.cpu.rh[3]);
}

// Production firmware set (bootloader).

test "ADD ACC,loc16{<<16,<<s} / AND ACC,loc16" {
    // ADD ACC,@AR4 ; ADD ACC,@AR4<<16 ; ADD ACC,@AR4<<3 ; AND ACC,@AR4
    var b = try Bench.init(&.{ 0x81A4, 0x05A4, 0x5604, 0x03A4, 0x89A4 });
    defer b.deinit();
    b.cpu.acc = 1;
    b.cpu.xar[4] = 2;
    try b.exec(1, 1);
    try t.expectEqual(3, b.cpu.acc);
    // No carry: C unchanged by the 16-bit shift form.
    b.cpu.st0.c = true;
    try b.exec(1, 1);
    try t.expectEqual(0x0002_0003, b.cpu.acc);
    try t.expect(b.cpu.st0.c);
    try b.exec(1, 2);
    try t.expectEqual(0x0002_0013, b.cpu.acc);
    try b.exec(1, 1);
    try t.expectEqual(2, b.cpu.acc);
}

test "SUB ACC,loc16{<<16,<<s}: C, V, OVC, saturation" {
    // SUB ACC,@AR4 ; SUB ACC,@AR4<<16 ; SUB ACC,@AR4<<3 ; SUB ACC,@AR4<<16
    var b = try Bench.init(&.{ 0xAEA4, 0x04A4, 0x5600, 0x03A4, 0x04A4 });
    defer b.deinit();
    b.cpu.acc = 1;
    b.cpu.xar[4] = 2;
    try b.exec(1, 1);
    try t.expectEqual(0xFFFF_FFFF, b.cpu.acc);
    try t.expect(!b.cpu.st0.c);
    try b.expectNz(true, false);
    // No borrow: C left clear by the 16-bit shift form.
    try b.exec(1, 1);
    try t.expectEqual(0xFFFD_FFFF, b.cpu.acc);
    try t.expect(!b.cpu.st0.c);
    try b.exec(1, 2);
    try t.expectEqual(0xFFFD_FFEF, b.cpu.acc);
    try t.expect(b.cpu.st0.c);
    // Borrow: cleared by the 16-bit shift form.
    b.cpu.acc = 0x0001_0000;
    b.cpu.xar[4] = 3;
    try b.exec(1, 1);
    try t.expectEqual(0xFFFE_0000, b.cpu.acc);
    try t.expect(!b.cpu.st0.c);
    try t.expect(!b.cpu.st0.v);
}

test "SUB ACC,loc16 overflow: OVC counts, OVM saturates, SXM sign-extends" {
    // SUB ACC,@AR4 ; SUB ACC,@AR4
    var b = try Bench.init(&.{ 0xAEA4, 0xAEA4 });
    defer b.deinit();
    b.cpu.st0.sxm = true;
    b.cpu.acc = 0x8000_0000;
    b.cpu.xar[4] = 1;
    try b.exec(1, 1);
    try t.expectEqual(0x7FFF_FFFF, b.cpu.acc);
    try t.expect(b.cpu.st0.v);
    try t.expectEqual(-1, b.cpu.st0.ovc);
    // -1 sign-extended: 0x7FFF_FFFF + 1 overflows, saturated with OVM.
    b.cpu.st0.ovm = true;
    b.cpu.xar[4] = 0xFFFF;
    try b.exec(1, 1);
    try t.expectEqual(0x7FFF_FFFF, b.cpu.acc);
    try t.expectEqual(-1, b.cpu.st0.ovc);
}

test "RPT || SUB ACC,loc16" {
    // RPT #2 || SUB ACC,*XAR4++
    var b = try Bench.init(&.{ 0xF602, 0xAE84 });
    defer b.deinit();
    b.cpu.xar[4] = data;
    try b.wr(data, 1);
    try b.wr(data + 1, 2);
    try b.wr(data + 2, 3);
    b.cpu.acc = 10;
    try b.exec(1, 1);
    try b.exec(3, 1);
    try t.expectEqual(4, b.cpu.acc);
    try t.expectEqual(data + 3, b.cpu.xar[4]);
}

test "OR ACC,#16bit<<#0..16" {
    // OR ACC,#0xd<<15 ; OR ACC,#0x8000<<16 ; OR ACC,#0
    var b = try Bench.init(&.{ 0x3E1F, 0x000D, 0x564A, 0x8000, 0x3E10, 0x0000 });
    defer b.deinit();
    b.cpu.acc = 1;
    try b.exec(1, 2);
    try t.expectEqual(0x0006_8001, b.cpu.acc);
    try b.expectNz(false, false);
    try b.exec(1, 2);
    try t.expectEqual(0x8006_8001, b.cpu.acc);
    try b.expectNz(true, false);
    b.cpu.acc = 0;
    try b.exec(1, 2);
    try b.expectNz(false, true);
}

test "MPY P,T,loc16 / MPYB ACC,T,#8bit / MPYXU ACC,T,loc16 / MPYXU P,T,loc16" {
    // MPY P,T,@AR4 ; MPYB ACC,T,#200 ; MPYXU ACC,T,@PL ; MPYXU P,T,@AR5 ; MPYB ACC,T,#0
    var b = try Bench.init(&.{ 0x33A4, 0x35C8, 0x30AB, 0x32A5, 0x3500 });
    defer b.deinit();
    b.cpu.xt = @as(u32, 0xFFFD) << 16; // T = -3
    b.cpu.xar[4] = 0xFFF9; // -7
    try b.exec(1, 1);
    try t.expectEqual(21, b.cpu.p);
    try b.exec(1, 1);
    try t.expectEqual(@as(u32, @bitCast(@as(i32, -600))), b.cpu.acc);
    try b.expectNz(true, false);
    // PL = 21, unsigned.
    try b.exec(1, 1);
    try t.expectEqual(@as(u32, @bitCast(@as(i32, -63))), b.cpu.acc);
    // AR5 = 0xFFFF taken as 65535.
    b.cpu.xar[5] = 0xFFFF;
    try b.exec(1, 1);
    try t.expectEqual(@as(u32, @bitCast(@as(i32, -3 * 65535))), b.cpu.p);
    try b.exec(1, 1);
    try t.expectEqual(0, b.cpu.acc);
    try b.expectNz(false, true);
}

test "MPYA P,T,loc16: product shift, RPT multiply-accumulate" {
    // MPYA P,T,@AR4 ; RPT #2 || MPYA P,T,*XAR5++
    var b = try Bench.init(&.{ 0x17A4, 0xF602, 0x1785 });
    defer b.deinit();
    b.cpu.st0.pm = 1; // no shift
    b.cpu.xt = @as(u32, 0xFFFD) << 16; // T = -3
    b.cpu.acc = 10;
    b.cpu.p = 5;
    b.cpu.xar[4] = 7;
    try b.exec(1, 1);
    try t.expectEqual(15, b.cpu.acc);
    try t.expectEqual(@as(u32, @bitCast(@as(i32, -21))), b.cpu.p);
    b.cpu.xar[5] = data;
    try b.wr(data, 1);
    try b.wr(data + 1, 2);
    try b.wr(data + 2, 0xFFFF);
    try b.exec(1, 1);
    try b.exec(3, 1);
    // ACC accumulates the previous products: 15 - 21 - 3 - 6, P = -3 * -1.
    try t.expectEqual(@as(u32, @bitCast(@as(i32, -15))), b.cpu.acc);
    try t.expectEqual(3, b.cpu.p);
    try b.expectNz(true, false);
    // PM = 0: P added shifted left by one.
    b.cpu.st0.pm = 0;
    b.cpu.pc = code_base;
    b.cpu.acc = 0;
    try b.exec(1, 1);
    try t.expectEqual(6, b.cpu.acc);
}

test "MOV AR6/7,loc16" {
    // MOV AR6,@AL ; MOV AR7,*+XAR4[3]
    var b = try Bench.init(&.{ 0x5EA9, 0x5FDC });
    defer b.deinit();
    b.cpu.acc = 0x0000_8001;
    b.cpu.xar[6] = 0x0012_3456;
    b.cpu.xar[7] = 0x0034_0000;
    b.cpu.xar[4] = data;
    try b.wr(data + 3, 0xBEEF);
    b.cpu.st0.z = true;
    try b.exec(1, 1);
    try t.expectEqual(0x0012_8001, b.cpu.xar[6]);
    try b.exec(1, 1);
    try t.expectEqual(0x0034_BEEF, b.cpu.xar[7]);
    // Flags untouched.
    try b.expectNz(false, true);
}

test "MOV loc16,AX,COND" {
    // MOV @AR6,AL,LO ; MOV *XAR2++,AL,EQ ; MOV @AL,AH,OV ; MOV @PH,AL,LO
    var b = try Bench.init(&.{ 0x562A, 0x08A6, 0x562A, 0x0182, 0x562B, 0x0BA9, 0x562A, 0x08AA });
    defer b.deinit();
    b.cpu.acc = 0x0000_1234;
    b.cpu.st0.c = false;
    try b.exec(1, 2);
    try t.expectEqual(0x1234, @as(u16, @truncate(b.cpu.xar[6])));
    // Condition false: no store, the post-increment still happens.
    b.cpu.xar[2] = data;
    b.cpu.st0.z = false;
    try b.exec(1, 2);
    try t.expectEqual(0, try b.rd(data));
    try t.expectEqual(data + 1, b.cpu.xar[2]);
    // To AL: N and Z from the moved value; testing V clears it.
    b.cpu.acc = 0x8000_0001;
    b.cpu.st0.v = true;
    try b.exec(1, 2);
    try t.expectEqual(0x8000_8000, b.cpu.acc);
    try b.expectNz(true, false);
    try t.expect(!b.cpu.st0.v);
    b.cpu.st0.c = true;
    b.cpu.p = 0x1111_2222;
    try b.exec(1, 2);
    try t.expectEqual(0x1111_2222, b.cpu.p);
}

test "SUBR loc16,AX" {
    // SUBR @AR6,AH ; SUBR @T,AL ; SUBR *+XAR4[1],AL
    var b = try Bench.init(&.{ 0xEBA6, 0xEAAC, 0xEACC });
    defer b.deinit();
    b.cpu.acc = 0x0005_8000;
    b.cpu.xar[6] = 0x0001_0007;
    try b.exec(1, 1);
    try t.expectEqual(0x0001_FFFE, b.cpu.xar[6]);
    try t.expect(!b.cpu.st0.c);
    try b.expectNz(true, false);
    // 0x8000 - 1 overflows: V set.
    b.cpu.xt = 1 << 16;
    try b.exec(1, 1);
    try t.expectEqual(0x7FFF, b.cpu.t());
    try t.expect(b.cpu.st0.v and b.cpu.st0.c);
    try b.expectNz(false, false);
    b.cpu.xar[4] = data;
    try b.wr(data + 1, 0x8000);
    try b.exec(1, 1);
    try t.expectEqual(0, try b.rd(data + 1));
    try b.expectNz(false, true);
}

test "ADD loc16,AX: PL, PH, ARn, T destinations" {
    // ADD @PL,AL ; ADD @PL,AH ; ADD @AR1,AL
    var b = try Bench.init(&.{ 0x72AB, 0x73AB, 0x72A1 });
    defer b.deinit();
    b.cpu.p = 0x1234_FFFF;
    b.cpu.acc = 0x7FFF_0001;
    try b.exec(1, 1);
    // Carry out of PL does not reach PH.
    try t.expectEqual(0x1234_0000, b.cpu.p);
    try t.expect(b.cpu.st0.c);
    try b.expectNz(false, true);
    try b.exec(1, 1);
    try t.expectEqual(0x1234_7FFF, b.cpu.p);
    try t.expect(!b.cpu.st0.c and !b.cpu.st0.v);
    b.cpu.xar[1] = 0xABCD_7FFF;
    try b.exec(1, 1);
    try t.expectEqual(0xABCD_8000, b.cpu.xar[1]);
    try t.expect(b.cpu.st0.v);
    try b.expectNz(true, false);
}

test "ASR AX,#imm / LSL, LSR AX,T / NOT AX / MIN, MAX AX,loc16" {
    // ASR AL,4 ; LSL AH,T ; LSR AL,T ; NOT AH ; MIN AL,@AH ; MAX AH,@AL
    var b = try Bench.init(&.{ 0xFFA3, 0xFF67, 0xFF62, 0xFF5F, 0x5674, 0x00A8, 0x5673, 0x00A9 });
    defer b.deinit();
    b.cpu.acc = 0x1234_8018;
    try b.exec(1, 1);
    try t.expectEqual(0xF801, b.cpu.al());
    try t.expect(b.cpu.st0.c);
    try b.expectNz(true, false);
    b.cpu.xt = 4 << 16;
    try b.exec(1, 1);
    try t.expectEqual(0x2340, b.cpu.ah());
    try t.expect(b.cpu.st0.c);
    try b.exec(1, 1);
    try t.expectEqual(0x0F80, b.cpu.al());
    try t.expect(!b.cpu.st0.c);
    try b.exec(1, 1);
    try t.expectEqual(0xDCBF, b.cpu.ah());
    // Signed comparison: AH is negative.
    try b.exec(1, 2);
    try t.expectEqual(0xDCBF, b.cpu.al());
    b.cpu.setAl(0x0001);
    try b.exec(1, 2);
    try t.expectEqual(0x0001, b.cpu.ah());
}

test "DEC loc16 / CMP loc16,#16bitSigned / MPYU P,T,loc16" {
    // DEC @AR4 ; CMP @AR4,#-1 ; MPYU P,T,@AR4
    var b = try Bench.init(&.{ 0x0BA4, 0x1BA4, 0xFFFF, 0x37A4 });
    defer b.deinit();
    try b.exec(1, 1);
    try t.expectEqual(0xFFFF, b.cpu.xar[4]);
    try b.expectNz(true, false);
    try t.expect(!b.cpu.st0.c);
    try b.exec(1, 2);
    try b.expectNz(false, true);
    try t.expect(b.cpu.st0.c);
    b.cpu.xt = 0xFFFF_0000;
    b.cpu.xar[4] = 2;
    try b.exec(1, 1);
    try t.expectEqual(0x0001_FFFE, b.cpu.p);
}

test "PUSH/POP ST0, ST1, AR1H:AR0H" {
    // PUSH ST0 ; PUSH ST1 ; PUSH AR1H:AR0H ; POP AR1H:AR0H ; POP ST1 ; POP ST0
    var b = try Bench.init(&.{ 0x7618, 0x7608, 0x0005, 0x0003, 0x7600, 0x7613 });
    defer b.deinit();
    b.cpu.st0.tc = true;
    const st0 = b.cpu.st0;
    const st1 = b.cpu.st1;
    b.cpu.xar[0] = 0xAAAA_0000;
    b.cpu.xar[1] = 0xBBBB_0000;
    try b.exec(1, 1);
    try b.exec(1, 1);
    try b.exec(1, 1);
    try t.expectEqual(0x404, b.cpu.sp);
    try t.expectEqual(0xBBBB_AAAA, try b.rd32(0x402));
    b.cpu.xar[0] = 0x1234;
    b.cpu.xar[1] = 0x5678;
    try b.exec(1, 1);
    try t.expectEqual(0xAAAA_1234, b.cpu.xar[0]);
    try t.expectEqual(0xBBBB_5678, b.cpu.xar[1]);
    b.cpu.st0 = .{};
    b.cpu.st1 = .{ .intm = false };
    try b.exec(1, 1);
    try b.exec(1, 1);
    try t.expectEqual(st0, b.cpu.st0);
    try t.expectEqual(st1, b.cpu.st1);
    try t.expectEqual(0x400, b.cpu.sp);
}

test "IER / IFR moves and masks" {
    // OR IER,#3 ; AND IER,#1 ; MOV @AR4,IER ; MOV IER,@AH ; OR IFR,#0xF0 ; AND IFR,#0x10
    var b = try Bench.init(&.{ 0x7623, 0x0003, 0x7626, 0x0001, 0x20A4, 0x23A8, 0x7627, 0x00F0, 0x762F, 0x0010 });
    defer b.deinit();
    try b.exec(2, 2);
    try b.exec(2, 2);
    try t.expectEqual(1, b.cpu.ier);
    try b.exec(1, 1);
    try t.expectEqual(1, b.cpu.xar[4]);
    b.cpu.setAh(0x8001);
    try b.exec(5, 1);
    try t.expectEqual(0x8001, b.cpu.ier);
    try b.exec(2, 2);
    try b.exec(2, 2);
    try t.expectEqual(0x10, b.cpu.ifr);
}

test "FFC XAR7,22bit / LB *XAR7" {
    // FFC XAR7,0x008004 ; NOP ; NOP ; LB *XAR7
    var b = try Bench.init(&.{ 0x00C0, 0x8004, 0x7700, 0x7700, 0x7620 });
    defer b.deinit();
    try b.exec(4, null);
    try t.expectEqual(code_base + 4, b.cpu.pc);
    try t.expectEqual(code_base + 2, b.cpu.xar[7]);
    try b.exec(4, null);
    try t.expectEqual(code_base + 2, b.cpu.pc);
}

test "VCRC CRC-32: VCRCCLR / VMOV32 / VCRC32L_1 / VCRC32H_1" {
    // VCRCCLR ; VMOV32 VCRC,*+XAR4[0] ; ADDB XAR4,#2 ;
    // 4 x (VCRC32L_1 *+XAR4[0] ; VCRC32H_1 *XAR4++) ; VCRC32L_1 *+XAR4[0] ; VMOV32 *+XAR4[2],VCRC
    var code: [20]u16 = undefined;
    @memcpy(code[0..4], &[_]u16{ 0xE524, 0xE3F2, 0x00C4, 0xDC02 });
    for (0..4) |k| @memcpy(code[4 + 4 * k ..][0..4], &[_]u16{ 0xE2C1, 0x00C4, 0xE2C2, 0x0084 });
    var b = try Bench.init(&(code ++ [_]u16{ 0xE2C1, 0x00C4, 0xE206, 0x00D4 }));
    defer b.deinit();
    b.cpu.vcrc = 0x1234;
    try b.exec(1, 1);
    try t.expectEqual(0, b.cpu.vcrc);
    // CRC-32/MPEG-2 of "123456789", 16-bit words fed low byte first.
    b.cpu.xar[4] = data;
    try b.wr32(data, 0xFFFF_FFFF);
    for ([_]u16{ 0x3231, 0x3433, 0x3635, 0x3837, 0xFF39 }, 0..) |word, k| try b.wr(data + 2 + @as(Address, @intCast(k)), word);
    try t.expectEqual(.none, try b.cpu.runUntil(code_base + code.len + 4, 100));
    try t.expectEqual(0x0376_E6E7, b.cpu.vcrc);
    try t.expectEqual(0x0376_E6E7, try b.rd32(data + 8));
}

/// Runs CRC instructions over the bytes of `msg` (16-bit words, low byte first):
/// `low` / `high` opcodes alternately, then `tail` (bits of a last partial byte,
/// configured before by the caller through VCRCSIZE), and returns VCRC.
/// Opcodes are the first word; the second is the operation selector (w1(15:8)).
fn runCrc(msg: []const u8, low: [2]u16, high: [2]u16, seed: u32, setup: []const u16, flip: bool) !u32 {
    var code: [64]u16 = undefined;
    var n: usize = 0;
    for (setup) |w| {
        code[n] = w;
        n += 1;
    }
    // VSETCRCMSGFLIP / VCLRCRCMSGFLIP.
    code[n] = if (flip) 0xE52C else 0xE52D;
    n += 1;
    for (0..msg.len) |k| {
        // *+XAR4[0] for the low byte, *XAR4++ after the high byte.
        const op = if (k % 2 == 0) low else high;
        code[n] = op[0];
        code[n + 1] = op[1] | @as(u16, if (k % 2 == 0) 0xC4 else 0x84);
        n += 2;
    }
    var b = try Bench.init(code[0..n]);
    defer b.deinit();
    b.cpu.xar[4] = data;
    b.cpu.vcrc = seed;
    var k: usize = 0;
    while (k < msg.len) : (k += 2) {
        const hi: u16 = if (k + 1 < msg.len) msg[k + 1] else 0;
        try b.wr(data + @as(Address, @intCast(k / 2)), hi << 8 | msg[k]);
    }
    try t.expectEqual(.none, try b.cpu.runUntil(code_base + @as(Address, @intCast(n)), 200));
    return b.cpu.vcrc;
}

fn bitReflect(v: u32, width: u6) u32 {
    return @bitReverse(v) >> @intCast(32 - @as(u7, width));
}

test "VCRC fixed polynomials: catalogue check values of \"123456789\"" {
    const msg = "123456789";
    const Case = struct { low: [2]u16, high: [2]u16, width: u6, seed: u32, msb_first: u32, reflected: u32 };
    // CRCMSGFLIP = 0: CRC most significant bit first, published check value.
    // CRCMSGFLIP = 1: bits least significant first; VCRC holds the reflected
    // CRC bit-reversed, checked against the reflected variant of the same
    // polynomial seeded with `seed` bit-reversed.
    const cases = [_]Case{
        // CRC-8/SMBUS; reflected: host reference.
        .{ .low = .{ 0xE2CB, 0x0000 }, .high = .{ 0xE2CC, 0x0000 }, .width = 8, .seed = 0, .msb_first = 0xF4, .reflected = 0x20 },
        // CRC-16/UMTS; CRC-16/ARC.
        .{ .low = .{ 0xE2CE, 0x0000 }, .high = .{ 0xE2CF, 0x0000 }, .width = 16, .seed = 0, .msb_first = 0xFEE8, .reflected = 0xBB3D },
        // CRC-16/IBM-3740; reflected: host reference.
        .{ .low = .{ 0xE2CE, 0x1000 }, .high = .{ 0xE2CF, 0x1000 }, .width = 16, .seed = 0xFFFF, .msb_first = 0x29B1, .reflected = 0x6F91 },
        // CRC-24/FLEXRAY-A; reflected: host reference.
        .{ .low = .{ 0xE2CB, 0x0100 }, .high = .{ 0xE2CB, 0x0200 }, .width = 24, .seed = 0xFE_DCBA, .msb_first = 0x79_79BD, .reflected = 0x80_21DC },
        // CRC-32/MPEG-2; CRC-32/ISO-HDLC before its final XOR.
        .{ .low = .{ 0xE2C1, 0x0000 }, .high = .{ 0xE2C2, 0x0000 }, .width = 32, .seed = 0xFFFF_FFFF, .msb_first = 0x0376_E6E7, .reflected = ~@as(u32, 0xCBF4_3926) },
        // Castagnoli polynomial, MSB first: host reference; CRC-32/ISCSI before its final XOR.
        .{ .low = .{ 0xE2CB, 0x0300 }, .high = .{ 0xE2CB, 0x0400 }, .width = 32, .seed = 0xFFFF_FFFF, .msb_first = 0xFABB_F0EA, .reflected = ~@as(u32, 0xE306_9283) },
    };
    for (cases) |c| {
        try t.expectEqual(c.msb_first, try runCrc(msg, c.low, c.high, c.seed, &.{}, false));
        const flipped = try runCrc(msg, c.low, c.high, c.seed, &.{}, true);
        try t.expectEqual(c.reflected, bitReflect(flipped, c.width));
    }
}

test "VCRC configurable polynomial: sizes, bit orders, partial bytes" {
    const msg = "123456789";
    const vcrcl = [2]u16{ 0xE2CB, 0x0600 };
    const vcrch = [2]u16{ 0xE2CB, 0x0700 };
    // VMOVZI / VMOVIX VCRCPOLY, VSETCRCSIZE #psize:#dsize.
    const Setup = struct {
        fn of(comptime poly: u32, comptime psize: u5, comptime dsize: u3) [6]u16 {
            return .{ 0xE754, poly & 0xFFFF, 0xE755, poly >> 16, 0xE756, @as(u16, dsize) << 8 | psize };
        }
    };
    // CRCMSGFLIP = 1 (C2000Ware `CRC_runConfigPoly*Reflected`): MSB-first CRC.
    // CRC-17/CAN-FD, CRC-15/CAN, CRC-32/MPEG-2.
    try t.expectEqual(0x0_4F03, try runCrc(msg, vcrcl, vcrch, 0, &Setup.of(0x1_685B, 16, 7), true));
    try t.expectEqual(0x059E, try runCrc(msg, vcrcl, vcrch, 0, &Setup.of(0x4599, 14, 7), true));
    try t.expectEqual(0x0376_E6E7, try runCrc(msg, vcrcl, vcrch, 0xFFFF_FFFF, &Setup.of(0x04C1_1DB7, 31, 7), true));
    // CRCMSGFLIP = 0 (C2000Ware `CRC_runConfigPoly*`): VCRC bit-reversed is the
    // reflected CRC. CRC-16/MODBUS, CRC-32/ISO-HDLC, CRC-5/USB.
    try t.expectEqual(0x4B37, bitReflect(try runCrc(msg, vcrcl, vcrch, 0xFFFF, &Setup.of(0x8005, 15, 7), false), 16));
    try t.expectEqual(0xCBF4_3926, ~bitReflect(try runCrc(msg, vcrcl, vcrch, 0xFFFF_FFFF, &Setup.of(0x04C1_1DB7, 31, 7), false), 32));
    try t.expectEqual(0x19, bitReflect(try runCrc(msg, vcrcl, vcrch, 0x1F, &Setup.of(0x05, 4, 7), false), 5) ^ 0x1F);

    // 13 bits: "1", then the 5 low bits of "2" (VCRCH with DSIZE = 4), as the
    // bitwise routine of C2000Ware's VCRC library feeds them. Host reference.
    // CRCMSGFLIP = 1, 4-bit polynomial 0x3 (EnDat), MSB first.
    try t.expectEqual(0xD, try partialCrc(0x3, 3, 0, true));
    // CRCMSGFLIP = 0, 0x8005, LSB first: reflected CRC bit-reversed.
    try t.expectEqual(0xE535, try partialCrc(0x8005, 15, 0, false));
}

/// CRC of "1" then the 5 low bits of "2": VCRCL with DSIZE = 7, VMOV16
/// VCRCDSIZE = 4, VCRCH, as C2000Ware `CRC_runConfigPolyBits` sequences them.
fn partialCrc(comptime poly: u32, comptime psize: u5, seed: u32, flip: bool) !u32 {
    var b = try Bench.init(&.{
        0xE754, poly & 0xFFFF, 0xE755, poly >> 16, 0xE756, 0x0700 | @as(u16, psize), // poly, sizes
        if (flip) 0xE52C else 0xE52D,
        0xE2CB, 0x06C4, // VCRCL *+XAR4[0]
        0xE2CB, 0x05CC, // VMOV16 VCRCDSIZE,*+XAR4[1]
        0xE2CB, 0x07C4, // VCRCH *+XAR4[0]
    });
    defer b.deinit();
    b.cpu.xar[4] = data;
    b.cpu.vcrc = seed;
    try b.wr(data, 0x3231);
    try b.wr(data + 1, 4);
    try t.expectEqual(.none, try b.cpu.runUntil(code_base + 13, 20));
    return b.cpu.vcrc;
}

test "VCRC registers: VSWAPCRC, VMOV32 VCRCPOLY / VCRCSIZE / VSTATUS, reset" {
    // VMOV32 VCRCPOLY,*+XAR4[0] ; VMOV32 VCRCSIZE,*+XAR4[2] ; VMOV32 VSTATUS,*+XAR4[4] ;
    // VSWAPCRC ; VMOV32 *+XAR4[6],VCRCSIZE ; VMOV32 *+XAR4[6],VSTATUS
    var b = try Bench.init(&.{ 0xE3F2, 0x01C4, 0xE3F2, 0x02D4, 0xE2B0, 0x00E4, 0xE52E, 0xE206, 0x02F4, 0xE20D, 0x00F4 });
    defer b.deinit();
    b.cpu.xar[4] = data;
    try b.wr32(data, 0x1EDC_6F41);
    try b.wr32(data + 2, 0xFFFF_FFFF);
    try b.wr32(data + 4, 0x8000_0001);
    b.cpu.vcrc = 0xAABB_CCDD;
    try t.expectEqual(.none, try b.cpu.runUntil(code_base + 11, 20));
    try t.expectEqual(0x1EDC_6F41, b.cpu.vcrcpoly);
    try t.expectEqual(0x001F_0007, b.cpu.vcrcsize);
    try t.expect(b.cpu.crcmsgflip);
    try t.expectEqual(0xAABB_DDCC, b.cpu.vcrc);
    // VSTATUS reads CRCMSGFLIP only.
    try t.expectEqual(0x8000_0000, try b.rd32(data + 6));
    b.cpu.reset(.por);
    try t.expectEqual(0, b.cpu.vcrcpoly);
    try t.expectEqual(0, b.cpu.vcrcsize);
    try t.expect(!b.cpu.crcmsgflip);
}

test "MOV32 mem32,STF / MOV32 STF,mem32" {
    // MOV32 *+XAR4[0],STF ; MOV32 STF,*+XAR4[2]
    var b = try Bench.init(&.{ 0xE200, 0x00C4, 0xE280, 0x00D4 });
    defer b.deinit();
    b.cpu.xar[4] = data;
    b.cpu.stf.zf = true;
    try b.wr32(data + 2, 0x4);
    try b.exec(1, 2);
    try t.expectEqual(@as(u32, @bitCast(b.cpu.stf)), try b.rd32(data));
    try b.exec(1, 2);
    try t.expect(b.cpu.stf.nf and !b.cpu.stf.zf);
}

// Interrupts.

const isr_base: Address = 0x8100;

/// Stepping with interrupts: one step, then the PC and cycle count expected
/// (instruction cycles plus entry latency when an interrupt is taken).
fn stepTo(b: *Bench, pc: Address, cycles: u64) !void {
    const start = b.cpu.cycles;
    try t.expectEqual(cpu_mod.Event.none, try b.cpu.step());
    try t.expectEqual(pc, b.cpu.pc);
    try t.expectEqual(cycles, b.cpu.cycles - start);
}

test "interrupt entry through the PIE: context saved, ST1 set up, IRET restores it" {
    // NOP ; NOP, ISR: IRET
    var b = try Bench.init(&.{ 0x7700, 0x7700 });
    defer b.deinit();
    try b.attachPie();
    try b.wr(isr_base, 0x7602);
    try b.wr32(pie_mod.channelVectorAddress(1, 7), isr_base);
    b.pie.channel_enables[0] = 0x40;

    const c = &b.cpu;
    c.acc = 0x1111_2222;
    c.p = 0x3333_4444;
    c.xt = 0x5555_6666;
    c.xar[0] = 0xAAAA_0A0A;
    c.xar[1] = 0xBBBB_0B0B;
    c.dp = 0x0123;
    c.st0 = .{ .sxm = true, .c = true, .pm = 3 };
    c.st1 = .{ .intm = false, .dbgm = false, .loop = true, .eallow = true, .idlestat = true };
    c.ier = 0x8001;
    const st0: u16 = @bitCast(c.st0);
    const st1: u16 = @bitCast(c.st1);
    b.pie.raise(1, 7);

    // Taken after the NOP: 1 cycle + entry latency.
    try stepTo(b, isr_base, 1 + cpu_mod.interrupt_latency);
    try t.expectEqual(0, c.ifr);
    try t.expectEqual(0x8000, c.ier);
    try t.expect(c.st1.intm and c.st1.dbgm and !c.st1.loop and !c.st1.eallow and !c.st1.idlestat);
    try t.expectEqual(0, b.pie.flags[0]);
    try t.expectEqual(1, c.int_depth);
    try t.expectEqual(1, c.int_vector);
    // SP even (0x400): pairs from 0x400, SP left odd.
    const image = [_]u16{ st0, 0x5555, 0x2222, 0x1111, 0x4444, 0x3333, 0x0A0A, 0x0B0B, st1, 0x0123, 0x8001, 0, 0x8001, 0 };
    for (image, 0..) |word, k| try t.expectEqual(word, try b.rd(@intCast(0x400 + k)));
    try t.expectEqual(0x40F, c.sp);

    // The ISR clobbers the saved registers.
    c.acc = 0;
    c.p = 0;
    c.xt = 0;
    c.xar[0] = 0xAAAA_0000;
    c.xar[1] = 0xBBBB_0000;
    c.dp = 0;
    c.st0 = .{};
    c.st1.loop = true;
    try stepTo(b, 0x8001, 8);
    try t.expectEqual(0x1111_2222, c.acc);
    try t.expectEqual(0x3333_4444, c.p);
    try t.expectEqual(0x5555_0000, c.xt);
    try t.expectEqual(0xAAAA_0A0A, c.xar[0]);
    try t.expectEqual(0xBBBB_0B0B, c.xar[1]);
    try t.expectEqual(0x0123, c.dp);
    try t.expectEqual(st0, @as(u16, @bitCast(c.st0)));
    // LOOP and IDLESTAT keep their current value.
    try t.expectEqual(st1 & ~@as(u16, 0x80), @as(u16, @bitCast(c.st1)));
    try t.expectEqual(0x8001, c.ier);
    try t.expectEqual(0x400, c.sp);
    try t.expectEqual(0, c.int_depth);
}

test "interrupt entry with SP odd leaves the word at SP untouched" {
    var b = try Bench.init(&.{ 0x7700, 0x7700 });
    defer b.deinit();
    try b.wr(isr_base, 0x7602);
    b.cpu.st1.vmap = false;
    try b.wr32(2 * 13, isr_base);
    b.cpu.sp = 0x401;
    try b.wr(0x401, 0xCAFE);
    b.cpu.st1.intm = false;
    b.cpu.ier = 1 << 12;
    b.cpu.ifr = 1 << 12;

    try stepTo(b, isr_base, 1 + cpu_mod.interrupt_latency);
    try t.expectEqual(0xCAFE, try b.rd(0x401));
    try t.expectEqual(0x8001, try b.rd(0x40E));
    try t.expectEqual(0x410, b.cpu.sp);
    try stepTo(b, 0x8001, 8);
    try t.expectEqual(0x401, b.cpu.sp);
}

test "interrupt priority: RTOSINT, then INT1 to INT14, then DLOGINT" {
    var b = try Bench.init(&.{ 0x7700, 0x7700 });
    defer b.deinit();
    b.cpu.st1.vmap = false;
    for ([_]u5{ 1, 5, 15, 16 }) |vector| {
        const isr = isr_base + 2 * @as(Address, vector);
        try b.wr(isr, 0x7602);
        try b.wr32(2 * @as(Address, vector), isr);
    }
    b.cpu.st1.intm = false;
    b.cpu.ier = 0xFFFF;
    b.cpu.ifr = 1 << 0 | 1 << 4 | 1 << 14 | 1 << 15;

    try stepTo(b, isr_base + 2 * 16, 1 + cpu_mod.interrupt_latency);
    // Each IRET returns with INTM clear: the next one is taken at once.
    try stepTo(b, isr_base + 2 * 1, 8 + cpu_mod.interrupt_latency);
    try stepTo(b, isr_base + 2 * 5, 8 + cpu_mod.interrupt_latency);
    try stepTo(b, isr_base + 2 * 15, 8 + cpu_mod.interrupt_latency);
    try stepTo(b, 0x8001, 8);
    try t.expectEqual(0, b.cpu.ifr);
    try t.expectEqual(0xFFFF, b.cpu.ier);
}

test "interrupt masking: IER, INTM; CLRC INTM and OR IER take it" {
    // NOP ; CLRC INTM ; SETC INTM ; OR IER,#4 ; NOP
    var b = try Bench.init(&.{ 0x7700, 0x2910, 0x3B10, 0x7623, 0x0004, 0x7700 });
    defer b.deinit();
    b.cpu.st1.vmap = false;
    try b.wr(isr_base, 0x7602);
    try b.wr32(2 * 3, isr_base);
    b.cpu.ifr = 1 << 2;
    b.cpu.ier = 1 << 2;

    // INTM set.
    try stepTo(b, 0x8001, 1);
    // CLRC INTM: taken after it.
    try stepTo(b, isr_base, 2 + cpu_mod.interrupt_latency);
    try stepTo(b, 0x8002, 8);
    // Not enabled in IER any more.
    b.cpu.ifr = 1 << 2;
    b.cpu.ier = 0;
    try stepTo(b, 0x8003, 2);
    b.cpu.st1.intm = false;
    try stepTo(b, isr_base, 2 + cpu_mod.interrupt_latency);
    try t.expectEqual(0x8005, try b.rd32(0x40C));
}

test "interrupt not taken between RPT and the instruction it repeats" {
    // RPT #3 || NOP ; NOP
    var b = try Bench.init(&.{ 0xF603, 0x7700, 0x7700 });
    defer b.deinit();
    b.cpu.st1.vmap = false;
    try b.wr(isr_base, 0x7602);
    try b.wr32(2 * 1, isr_base);
    b.cpu.st1.intm = false;
    b.cpu.ier = 1;
    b.cpu.ifr = 1;
    // Pending at the end of RPT: deferred until the repetitions are done.
    try stepTo(b, 0x8001, 1);
    try stepTo(b, isr_base, 4 + cpu_mod.interrupt_latency);
    try t.expectEqual(0x8002, try b.rd32(0x40C));
}

test "interrupted repeat block resumes after IRET" {
    var b = try Bench.init(&.{ 0x7700, 0x7700 });
    defer b.deinit();
    b.cpu.st1.vmap = false;
    try b.wr(isr_base, 0x7602);
    try b.wr32(2 * 1, isr_base);
    b.cpu.st1.intm = false;
    b.cpu.ier = 1;
    b.cpu.ifr = 1;
    const block: cpu_mod.RepeatBlock = .{ .start = 0x8000, .end = 0x8002, .count = 3 };
    b.cpu.rptb = block;
    b.cpu.attention = true;
    try stepTo(b, isr_base, 1 + cpu_mod.interrupt_latency);
    try t.expectEqual(null, b.cpu.rptb);
    try stepTo(b, 0x8001, 8);
    try t.expectEqual(block, b.cpu.rptb.?);
}

test "nested interrupts: ISR clearing INTM after its own IER masking" {
    // Main: NOP ; NOP. ISR1: CLRC INTM ; IRET. ISR2: IRET.
    var b = try Bench.init(&.{ 0x7700, 0x7700 });
    defer b.deinit();
    b.cpu.st1.vmap = false;
    try b.wr(isr_base, 0x2910);
    try b.wr(isr_base + 1, 0x7602);
    try b.wr(isr_base + 0x10, 0x7602);
    try b.wr32(2 * 1, isr_base);
    try b.wr32(2 * 2, isr_base + 0x10);
    b.cpu.st1.intm = false;
    b.cpu.ier = 0x3;
    b.cpu.ifr = 0x3;

    try stepTo(b, isr_base, 1 + cpu_mod.interrupt_latency);
    try t.expectEqual(0x2, b.cpu.ier);
    // EINT: INT2 nests, INT1 stays masked by IER.
    try stepTo(b, isr_base + 0x10, 2 + cpu_mod.interrupt_latency);
    try t.expectEqual(2, b.cpu.int_depth);
    try t.expectEqual(0x0, b.cpu.ier);
    try stepTo(b, isr_base + 1, 8);
    try t.expectEqual(1, b.cpu.int_depth);
    try t.expectEqual(0x2, b.cpu.ier);
    try t.expect(!b.cpu.st1.intm);
    try stepTo(b, 0x8001, 8);
    try t.expectEqual(0, b.cpu.int_depth);
    try t.expectEqual(0x3, b.cpu.ier);
    try t.expectEqual(0x400, b.cpu.sp);
}

test "TRAP #n and INTR: taken whatever INTM and IER" {
    // TRAP #20 ; INTR INT3 ; INTR NMI ; NOP
    var b = try Bench.init(&.{ 0x0034, 0x0012, 0x7616, 0x7700 });
    defer b.deinit();
    try b.attachPie();
    try b.wr(isr_base, 0x7602);
    try b.wr32(pie_mod.cpuVectorAddress(20), isr_base);
    try b.wr32(pie_mod.cpuVectorAddress(18), isr_base);
    // INTR INT3 through the PIE: group 3 with no flag uses channel 1.
    try b.wr32(pie_mod.channelVectorAddress(3, 1), isr_base);
    b.cpu.ier = 0x4;
    b.cpu.ifr = 0x4;

    try stepTo(b, isr_base, 8);
    try t.expectEqual(20, b.cpu.int_vector);
    try t.expectEqual(0x4, b.cpu.ier);
    try t.expectEqual(0x4, b.cpu.ifr);
    try t.expectEqual(0x8001, try b.rd32(0x40C));
    try stepTo(b, 0x8001, 8);

    try stepTo(b, isr_base, 8);
    try t.expectEqual(3, b.cpu.int_vector);
    try t.expectEqual(0, b.cpu.ier);
    try t.expectEqual(0, b.cpu.ifr);
    // The saved IER is the one before the entry.
    try t.expectEqual(0x4, try b.rd(0x40A));
    try stepTo(b, 0x8002, 8);
    try t.expectEqual(0x4, b.cpu.ier);

    try stepTo(b, isr_base, 8);
    try t.expectEqual(18, b.cpu.int_vector);
    try stepTo(b, 0x8003, 8);
}

test "OR IFR raises an interrupt, AND IFR cancels it" {
    // OR IFR,#0x10 ; AND IFR,#0xFFEF ; CLRC INTM ; NOP
    var b = try Bench.init(&.{ 0x7627, 0x0010, 0x762F, 0xFFEF, 0x2910, 0x7700 });
    defer b.deinit();
    b.cpu.st1.vmap = false;
    try b.wr(isr_base, 0x7602);
    try b.wr32(2 * 5, isr_base);
    b.cpu.ier = 0x10;
    try stepTo(b, 0x8002, 2);
    try t.expectEqual(0x10, b.cpu.ifr);
    try stepTo(b, 0x8004, 2);
    try t.expectEqual(0, b.cpu.ifr);
    try stepTo(b, 0x8005, 2);

    // INTM clear: taken right after OR IFR.
    b.cpu.pc = code_base;
    try stepTo(b, isr_base, 2 + cpu_mod.interrupt_latency);
    try t.expectEqual(0x8002, try b.rd32(0x40C));
}

test "run takes interrupts at block boundaries" {
    // OR IER,#1 ; SB 0,UNC (loop on itself). ISR: ESTOP0.
    var b = try Bench.init(&.{ 0x7623, 0x0001, 0x6F00 });
    defer b.deinit();
    try b.attachPie();
    try b.wr(isr_base, 0x7625);
    try b.wr32(pie_mod.channelVectorAddress(1, 1), isr_base);
    b.pie.channel_enables[0] = 1;
    b.cpu.st1.intm = false;

    try t.expectEqual(.none, try b.cpu.run(200));
    try t.expectEqual(0x8002, b.cpu.pc);
    // Raised from outside between two runs, as a device would.
    b.pie.raise(1, 1);
    try t.expectEqual(.software_breakpoint, try b.cpu.run(400));
    try t.expectEqual(isr_base + 1, b.cpu.pc);
    try t.expectEqual(0x8002, try b.rd32(0x40C));
    try t.expectEqual(1, b.cpu.int_depth);

    // OR IFR inside a block of straight-line code: taken after it.
    // NOP ; OR IFR,#2 ; NOP ; ESTOP0
    var c = try Bench.init(&.{ 0x7700, 0x7627, 0x0002, 0x7700, 0x7625 });
    defer c.deinit();
    c.cpu.st1.vmap = false;
    try c.wr(isr_base, 0x7625);
    try c.wr32(2 * 2, isr_base);
    c.cpu.st1.intm = false;
    c.cpu.ier = 2;
    try t.expectEqual(.software_breakpoint, try c.cpu.run(1000));
    try t.expectEqual(isr_base + 1, c.cpu.pc);
    try t.expectEqual(0x8003, try c.rd32(0x40C));
    // NOP, OR IFR, entry, ESTOP0.
    try t.expectEqual(1 + 2 + cpu_mod.interrupt_latency + 4, c.cpu.cycles);
}

test "interrupt vector faults: boot ROM, null and non-executable vectors" {
    var b = try Bench.init(&.{ 0x7700, 0x7700 });
    defer b.deinit();
    b.cpu.st1.intm = false;
    b.cpu.ier = 1;
    b.cpu.ifr = 1;
    // VMAP = 1 without the PIE.
    try t.expectError(error.InterruptVectorUnavailable, b.cpu.step());
    try t.expectEqual(cpu_mod.VectorFault{ .vector = 1, .address = null }, b.cpu.vector_fault.?);

    try b.attachPie();
    b.cpu.ifr = 1;
    try t.expectError(error.InvalidInterruptVector, b.cpu.step());
    try t.expectEqual(cpu_mod.VectorFault{ .vector = 1, .address = pie_mod.channelVectorAddress(1, 1) }, b.cpu.vector_fault.?);

    // TRAP #13 to a peripheral address.
    try b.wr(code_base + 2, 0x002D);
    b.cpu.pc = code_base + 2;
    try b.wr32(pie_mod.cpuVectorAddress(13), pie_mod.base);
    try t.expectError(error.InvalidInterruptVector, b.cpu.step());
    const fault = b.cpu.vector_fault.?;
    try t.expectEqual(13, fault.vector);
    try t.expectEqual(pie_mod.base, fault.isr);
    var buffer: [128]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{f}", .{fault});
    try t.expectEqualStrings("interrupt vector 13 read at 0x000d1a: 0x000ce0 is not executable", text);
}

test "interrupt entries and returns published on the trace bus" {
    var b = try Bench.init(&.{ 0x0034, 0x7700 });
    defer b.deinit();
    b.cpu.st1.vmap = false;
    try b.wr(isr_base, 0x7602);
    try b.wr32(2 * 20, isr_base);
    var time: @import("timebase.zig").TimeBase = .init(&b.cpu.cycles, 100_000_000);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(t.allocator);
    try b.cpu.connect(t.allocator, &bus);
    var buffer: [8]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(t.allocator, .{ .ring = &ring });
    try bus.begin(t.allocator);

    try stepTo(b, isr_base, 8);
    try stepTo(b, 0x8001, 8);
    const expected = [_]struct { trace.SignalId, u64 }{
        .{ b.cpu.int_vector_signal, 20 },
        .{ b.cpu.int_depth_signal, 1 },
        .{ b.cpu.int_depth_signal, 0 },
    };
    const events = ring.readable();
    try t.expectEqual(expected.len, events.len);
    for (expected, events) |e, event| {
        try t.expectEqual(e[0], event.signal);
        try t.expectEqual(e[1], event.value);
    }
}

// ISR and fault instructions.

test "ASP / NASP" {
    // ASP ; NASP ; NASP
    var b = try Bench.init(&.{ 0x761B, 0x7617, 0x7617 });
    defer b.deinit();
    b.cpu.sp = 0x401;
    try b.exec(1, 1);
    try t.expectEqual(0x402, b.cpu.sp);
    try t.expect(b.cpu.st1.spa);
    try b.exec(1, 1);
    try t.expectEqual(0x401, b.cpu.sp);
    try t.expect(!b.cpu.st1.spa);
    // SPA clear: no operation.
    try b.exec(1, 1);
    try t.expectEqual(0x401, b.cpu.sp);
}

test "PUSH / POP of T:ST0, DP:ST1, ARn:ARm, DP, IFR, DBGIER" {
    var b = try Bench.init(&.{
        0x7619, 0x7609, 0x760F, 0x760B, 0x760A, 0x760E, // PUSH T:ST0, DP:ST1, AR3:AR2, DP, IFR, DBGIER
        0x7612, 0x0002, 0x7603, 0x7605, 0x7601, 0x7615, // POP DBGIER, IFR, DP, AR3:AR2, DP:ST1, T:ST0
    });
    defer b.deinit();
    const c = &b.cpu;
    c.xt = 0x1234_5678;
    c.st0 = @bitCast(@as(u16, 0x0055));
    c.st1 = @bitCast(@as(u16, 0x8A0B));
    c.dp = 0x0300;
    c.xar[2] = 0xAAAA_2222;
    c.xar[3] = 0xBBBB_3333;
    c.ifr = 0x0042;
    c.dbgier = 0x0081;
    for (0..6) |_| try b.exec(1, 1);
    try t.expectEqual(0x409, c.sp);
    try t.expectEqual(0x1234_0055, try b.rd32(0x400));
    try t.expectEqual(0x0300_8A0B, try b.rd32(0x402));
    try t.expectEqual(0x3333_2222, try b.rd32(0x404));
    try t.expectEqual(0x0300, try b.rd(0x406));
    try t.expectEqual(0x0042, try b.rd(0x407));
    try t.expectEqual(0x0081, try b.rd(0x408));

    c.xt = 0;
    c.st0 = .{};
    c.st1 = .{};
    c.dp = 0;
    c.xar[2] = 0xAAAA_0000;
    c.xar[3] = 0xBBBB_0000;
    c.ifr = 0;
    c.dbgier = 0;
    try b.exec(5, 1);
    try t.expectEqual(0x0081, c.dbgier);
    try b.exec(5, 1);
    try t.expectEqual(0x0042, c.ifr);
    try b.exec(1, 1);
    try t.expectEqual(0x0300, c.dp);
    try b.exec(1, 1);
    // ARnH halves unchanged.
    try t.expectEqual(0xAAAA_2222, c.xar[2]);
    try t.expectEqual(0xBBBB_3333, c.xar[3]);
    c.dp = 0;
    try b.exec(5, 1);
    try t.expectEqual(0x8A0B, @as(u16, @bitCast(c.st1)));
    try t.expectEqual(0x0300, c.dp);
    try b.exec(1, 1);
    // TL unchanged.
    try t.expectEqual(0x1234_0000, c.xt);
    try t.expectEqual(0x0055, @as(u16, @bitCast(c.st0)));
    try t.expectEqual(0x400, c.sp);
}

test "PUSH RB / POP RB of an active repeat block" {
    // PUSH RB ; NOP ; POP RB ; NOP
    var b = try Bench.init(&.{ 0xFFF0, 0x7700, 0xFFF1, 0x7700 });
    defer b.deinit();
    const block: cpu_mod.RepeatBlock = .{ .start = 0x8000, .end = 0x8004, .count = 5 };
    b.cpu.rptb = block;
    try b.exec(1, 1);
    try t.expectEqual(cpu_mod.rb_ra | 4 << 23 | 4 << 16 | 5, try b.rd32(0x400));
    b.cpu.rptb = null;
    try b.exec(1, 1);
    // Resumed from RSIZE, RE and RC around the next PC.
    try b.exec(1, 1);
    try t.expectEqual(block, b.cpu.rptb.?);
    try t.expectEqual(0x400, b.cpu.sp);
}

test "__interrupt function with FPU and RPTB saves interrupting a repeat block" {
    // Main: repeat block of two NOPs. ISR, as cl2000 emits it for an
    // `__interrupt` function using the FPU and a repeat block:
    //   ASP ; PUSH RB ; MOV32 *SP++,STF ; MOV32 *SP++,R0H
    //   RPTB #2 { ADDF32 R0H,R0H,R1H }
    //   MOV32 R0H,*--SP,UNCF ; MOV32 STF,*--SP ; POP RB ; NASP ; IRET
    var b = try Bench.init(&.{ 0x7700, 0x7700 });
    defer b.deinit();
    const isr = [_]u16{
        0x761B, 0xFFF0, 0xE200, 0x00BD, 0xE203, 0x00BD,
        0xB582, 0x0002, 0xE710, 0x0040, 0xE2AF, 0x00BE,
        0xE280, 0x00BE, 0xFFF1, 0x7617, 0x7602,
    };
    for (isr, 0..) |word, k| try b.wr(@intCast(isr_base + k), word);
    const isr_restore = isr_base + 10;
    b.cpu.st1.vmap = false;
    try b.wr32(2 * 1, isr_base);
    b.cpu.st1.intm = false;
    b.cpu.ier = 1;
    b.cpu.ifr = 1;
    b.cpu.rh[0] = f32Bits(5.0);
    b.cpu.rh[1] = f32Bits(1.0);
    b.cpu.stf.rndf32 = true;
    const block: cpu_mod.RepeatBlock = .{ .start = 0x8000, .end = 0x8002, .count = 3 };
    b.cpu.rptb = block;
    b.cpu.attention = true;

    try stepTo(b, isr_base, 1 + cpu_mod.interrupt_latency);
    _ = try b.cpu.runUntil(isr_restore, 1000);
    // ASP aligned the odd SP left by the entry; RB saved with RAS set.
    try t.expect(b.cpu.st1.spa);
    try t.expectEqual(cpu_mod.rb_ras | 2 << 23 | 2 << 16 | 3, try b.rd32(0x410));
    // The ISR's own block ran 3 times.
    try t.expectEqual(f32Bits(8.0), b.cpu.rh[0]);
    try t.expectEqual(null, b.cpu.rptb);
    b.cpu.stf = .{};

    _ = try b.cpu.runUntil(0x8001, 1000);
    try t.expectEqual(block, b.cpu.rptb.?);
    try t.expectEqual(f32Bits(5.0), b.cpu.rh[0]);
    try t.expect(b.cpu.stf.rndf32);
    try t.expect(!b.cpu.st1.spa);
    try t.expectEqual(0x400, b.cpu.sp);
    try t.expectEqual(0, b.cpu.int_depth);
    // The main block goes on: 3 more passes, then past its end.
    _ = try b.cpu.runUntil(0x8002, 1000);
    try t.expectEqual(null, b.cpu.rptb);
}

test "ITRAP0 traps through vector 19, return address after it" {
    // ITRAP0 ; NOP, ISR: IRET
    var b = try Bench.init(&.{ 0x0000, 0x7700 });
    defer b.deinit();
    b.cpu.st1.vmap = false;
    try b.wr(isr_base, 0x7602);
    try b.wr32(2 * cpu_mod.illegal_vector, isr_base);
    b.cpu.ier = 0x0001;
    try stepTo(b, isr_base, 8);
    try t.expect(b.cpu.st1.intm);
    try t.expectEqual(0x0001, b.cpu.ier);
    try t.expectEqual(cpu_mod.illegal_vector, b.cpu.int_vector);
    try stepTo(b, 0x8001, 8);
}

test "ITRAP1 without a usable vector 19 stops on an illegal instruction" {
    var b = try Bench.init(&.{0xFFFF});
    defer b.deinit();
    // VMAP = 1 without the PIE: boot ROM vector.
    try t.expectError(error.IllegalInstruction, b.cpu.step());
    try t.expectEqual(0x8000, b.cpu.pc);
    try t.expectEqual(cpu_mod.VectorFault{ .vector = cpu_mod.illegal_vector, .address = null }, b.cpu.vector_fault.?);
    // In a block too.
    b.cpu.vector_fault = null;
    try t.expectError(error.IllegalInstruction, b.cpu.run(100));
    try t.expectEqual(0x8000, b.cpu.pc);
}

test "extension instructions are illegal on a device without the extension" {
    // IEXP2F32 R0H,R0H (TMU1) ; SUBC4UI32 (IDIV) ; NOP, ISR: IRET
    var b = try Bench.init(&.{ 0xE273, 0x0000, 0xE564, 0x7700 });
    defer b.deinit();
    b.cpu.extensions = .initOne(.idiv);
    b.cpu.st1.vmap = false;
    try b.wr(isr_base, 0x7602);
    try b.wr32(2 * cpu_mod.illegal_vector, isr_base);
    b.cpu.rh[0] = f32Bits(1.0);
    try stepTo(b, isr_base, 8);
    try t.expectEqual(cpu_mod.illegal_vector, b.cpu.int_vector);
    try t.expectEqual(f32Bits(1.0), b.cpu.rh[0]);
    // Return address after both words; IDIV runs on this device.
    try stepTo(b, 0x8002, 8);
    b.cpu.rh[1] = 0xF000_0000;
    b.cpu.rh[3] = 3;
    _ = try b.cpu.step();
    try t.expectEqual(5, b.cpu.rh[1]);
    // The device descriptors say which extensions are there.
    const devices = @import("device/root.zig");
    try t.expect(devices.f28p65x.cpu_extensions.contains(.idiv));
    try t.expect(devices.f28p65x.cpu_extensions.contains(.tmu1));
    try t.expectEqual(0, devices.f280049.cpu_extensions.count());
}

test "ABORTI" {
    var b = try Bench.init(&.{0x0001});
    defer b.deinit();
    b.cpu.st1.dbgm = false;
    try b.exec(2, 1);
    try t.expect(b.cpu.st1.dbgm);
    try t.expect(b.cpu.st1.intm);
}

/// Device raising PIE channel 1.7 (the Timer0 channel) `delay` cycles after
/// it is first advanced.
const AlarmDevice = struct {
    pie: *pie_mod.Pie,
    left: ?u64,
    /// Raises the NMI instead of PIE channel 1.7.
    nmi: bool = false,

    pub fn read(_: *AlarmDevice, _: mmio.Offset, _: mmio.Width) u32 {
        return 0;
    }

    pub fn write(_: *AlarmDevice, _: mmio.Offset, _: u32, _: mmio.Width) void {}

    pub fn tick(self: *AlarmDevice, cycles: u64) void {
        const left = self.left orelse return;
        if (cycles < left) {
            self.left = left - cycles;
            return;
        }
        self.left = null;
        if (self.nmi) self.pie.raiseNmi() else self.pie.raise(1, 7);
    }

    pub fn cyclesUntilChange(self: *const AlarmDevice) u64 {
        return self.left orelse std.math.maxInt(u64);
    }
};

/// IDLE ; ESTOP0, ISR: IRET, woken by `alarm` through PIE channel 1.7.
fn idleBench(alarm: *AlarmDevice) !*Bench {
    var b = try Bench.init(&.{ 0x7621, 0x7625 });
    errdefer b.deinit();
    try b.attachPie();
    alarm.* = .{ .pie = &b.pie, .left = 1000 };
    try b.mem.attach(t.allocator, 0x000C00, 8, mmio.Device.of(AlarmDevice, alarm));
    try b.wr(isr_base, 0x7602);
    try b.wr32(pie_mod.channelVectorAddress(1, 7), isr_base);
    b.pie.channel_enables[0] = 0x40;
    b.cpu.ier = 1;
    return b;
}

test "IDLE waits for a timer interrupt without executing instructions" {
    var alarm: AlarmDevice = undefined;
    var b = try idleBench(&alarm);
    defer b.deinit();
    b.cpu.st1.intm = false;
    // Within the budget: stops in IDLE, time moved to the budget.
    try t.expectEqual(cpu_mod.Event.none, try b.cpu.run(500));
    try t.expectEqual(0x8000, b.cpu.pc);
    try t.expectEqual(500, b.cpu.cycles);
    try t.expectEqual(1, b.cpu.instructions);
    try t.expect(b.cpu.st1.idlestat);
    // Interrupt at cycle 1000: ISR, then back after IDLE.
    try t.expectEqual(cpu_mod.Event.software_breakpoint, try b.cpu.run(100_000));
    try t.expectEqual(0x8002, b.cpu.pc);
    try t.expectEqual(1000 + cpu_mod.interrupt_latency + 8 + 4, b.cpu.cycles);
    // IDLE, IRET, ESTOP0.
    try t.expectEqual(3, b.cpu.instructions);
    try t.expect(!b.cpu.st1.idlestat);
}

test "IDLE with INTM set resumes after it without taking the interrupt" {
    var alarm: AlarmDevice = undefined;
    var b = try idleBench(&alarm);
    defer b.deinit();
    try stepTo(b, 0x8000, 5);
    try stepTo(b, 0x8000, 995);
    try stepTo(b, 0x8001, 0);
    try t.expectEqual(1, b.cpu.ifr);
    try t.expectEqual(1, b.cpu.instructions);
    try t.expect(!b.cpu.st1.idlestat);
}

test "IDLE with an interrupt already pending does not wait" {
    var b = try Bench.init(&.{ 0x7621, 0x7700 });
    defer b.deinit();
    b.cpu.ier = 4;
    b.cpu.ifr = 4;
    try stepTo(b, 0x8001, 5);
}

test "IDLE woken by an NMI, taken with INTM set and no IER bit" {
    var alarm: AlarmDevice = undefined;
    var b = try idleBench(&alarm);
    defer b.deinit();
    alarm.nmi = true;
    b.cpu.ier = 0;
    try b.wr32(pie_mod.cpuVectorAddress(decode_mod.nmi_vector), isr_base);
    try t.expectEqual(cpu_mod.Event.software_breakpoint, try b.cpu.run(100_000));
    try t.expectEqual(0x8002, b.cpu.pc);
    try t.expectEqual(1000 + cpu_mod.interrupt_latency + 8 + 4, b.cpu.cycles);
    try t.expectEqual(decode_mod.nmi_vector, b.cpu.int_vector);
    try t.expectEqual(3, b.cpu.instructions);
}

test "NMI from the NMI module: taken after the current instruction whatever INTM, IER untouched" {
    const nmi_mod = @import("nmi.zig");
    // NOP ; NOP, ISR: IRET.
    var b = try Bench.init(&.{ 0x7700, 0x7700 });
    defer b.deinit();
    try b.attachPie();
    b.pie.mem = &b.mem;
    var nmi: nmi_mod.Nmi = .{ .pie = &b.pie };
    try b.mem.attach(t.allocator, nmi_mod.base, nmi_mod.frame_words, mmio.Device.of(nmi_mod.Nmi, &nmi));
    try b.wr(isr_base, 0x7602);
    try b.wr32(pie_mod.cpuVectorAddress(decode_mod.nmi_vector), isr_base);
    b.cpu.ier = 0x5;
    try t.expect(b.cpu.st1.intm);
    try b.wr(nmi_mod.base, nmi_mod.cfg_nmie);
    try b.wr(nmi_mod.base + nmi_mod.Nmi.Regs.offsetOf("NMIFLGFRC"), nmi_mod.flg_clockfail);
    try b.exec(1 + cpu_mod.interrupt_latency, null);
    try t.expectEqual(isr_base, b.cpu.pc);
    try t.expectEqual(decode_mod.nmi_vector, b.cpu.int_vector);
    try t.expectEqual(0x5, b.cpu.ier);
    // IRET back to the second NOP; NMIINT still set: no second NMI.
    try b.exec(8, null);
    try t.expectEqual(0x8001, b.cpu.pc);
    try b.exec(1, 1);
}

test "IDLE in STANDBY or HALT mode is not supported" {
    var b = try Bench.init(&.{0x7621});
    defer b.deinit();
    b.cpu.lpmcr = data;
    try b.wr(data, 1);
    try t.expectError(error.UnsupportedLowPowerMode, b.cpu.step());
    try b.wr(data, 0);
    try stepTo(b, 0x8000, 5);
}

const history_mod = @import("debugger/history.zig");

/// Runs the bench until it fails, through `run` (blocks) or `step`.
fn runToFault(b: *Bench, blocks: bool) anyerror {
    for (0..1000) |_| {
        const event = if (blocks) b.cpu.run(b.cpu.cycles + 1) else b.cpu.step();
        _ = event catch |err| return err;
    }
    return error.NoFault;
}

fn expectTransfer(ring: *const history_mod.History, index: usize, kind: history_mod.Kind, source: Address, target: Address) !void {
    const entry = ring.at(index);
    try t.expectEqual(kind, entry.kind);
    try t.expectEqual(source, entry.source);
    try t.expectEqual(target, entry.target);
}

test "history: a return to a zeroed address reports the returning instruction and the calls" {
    for ([_]bool{ true, false }) |blocks| {
        // 0x8000: LCR 0x8100 ; 0x8100: LCR 0x8200, LRETR ; 0x8200: LRETR
        var b = try Bench.init(&.{ 0x7640, 0x8100 });
        defer b.deinit();
        for ([_]u16{ 0x7640, 0x8200, 0x0006 }, 0..) |word, k| try b.wr(@intCast(0x8100 + k), word);
        try b.wr(0x8200, 0x0006);
        var ring = try history_mod.History.init(t.allocator, 8);
        defer ring.deinit(t.allocator);
        b.cpu.enableHistory(&ring);
        // The callee's return address is lost.
        try t.expectEqual(.none, try b.cpu.runUntil(0x8200, 1000));
        b.cpu.rpc = 0;
        try t.expectEqual(error.IllegalInstruction, runToFault(b, blocks));
        try t.expectEqual(0, b.cpu.pc);
        try t.expectEqual(@as(usize, 3), ring.len());
        try expectTransfer(&ring, 0, .call, 0x8000, 0x8100);
        try expectTransfer(&ring, 1, .call, 0x8100, 0x8200);
        try expectTransfer(&ring, 2, .ret, 0x8200, 0);
    }
}

test "history: a call through a null pointer reports the call site" {
    for ([_]bool{ true, false }) |blocks| {
        var b = try Bench.init(&.{0x3E67});
        defer b.deinit();
        var ring = try history_mod.History.init(t.allocator, 8);
        defer ring.deinit(t.allocator);
        b.cpu.enableHistory(&ring);
        b.cpu.xar[7] = 0;
        try t.expectEqual(error.IllegalInstruction, runToFault(b, blocks));
        try t.expectEqual(0, b.cpu.pc);
        try expectTransfer(&ring, ring.len() - 1, .call, 0x8000, 0);
    }
}

test "history: taken branches only, interrupt entries included" {
    // B 241,UNC ; at 0x80F1: B 0x10,EQ (not taken), then NOP.
    var b = try Bench.init(&.{ 0xFFEF, 0x00F1 });
    defer b.deinit();
    try b.wr(0x80F1, 0xFFE1);
    try b.wr(0x80F2, 0x0010);
    var ring = try history_mod.History.init(t.allocator, 8);
    defer ring.deinit(t.allocator);
    b.cpu.enableHistory(&ring);
    try b.exec(7, null);
    try b.exec(4, 2);
    try t.expectEqual(@as(usize, 1), ring.len());
    try expectTransfer(&ring, 0, .branch, 0x8000, 0x80F1);
}

test "null exec: stops before a zero word, at the jump that got there" {
    for ([_]bool{ true, false }) |blocks| {
        var b = try Bench.init(&.{0x3E67});
        defer b.deinit();
        var ring = try history_mod.History.init(t.allocator, 8);
        defer ring.deinit(t.allocator);
        b.cpu.enableHistory(&ring);
        b.cpu.stopOnNullExec(true);
        // Zeroed RAM.
        b.cpu.xar[7] = data;
        const err = runToFault(b, blocks);
        try t.expectEqual(error.NoFault, err);
        try t.expectEqual(points_mod.Halt.null_exec, b.mem.debug_halt);
        try t.expectEqual(data, b.cpu.pc);
        try expectTransfer(&ring, ring.len() - 1, .call, 0x8000, data);
    }
}

test "write watch: names the instruction that wrote" {
    // MOVW DP,#0x240 (0x9000); MOV @0,#5; MOV AL,@0; ESTOP0.
    var b = try Bench.init(&.{ 0x761F, 0x0240, 0x2800, 0x0005, 0x9200, 0x7625 });
    defer b.deinit();
    var watches: points_mod.Watches = .{};
    defer watches.deinit(t.allocator);
    try watches.items.append(t.allocator, .{ .start = data, .len = 1, .access = .write });
    try b.mem.applyWatches(t.allocator, &watches);
    b.cpu.trackWriter();
    try t.expectEqual(cpu_mod.Event.debug_halt, try b.cpu.run(1000));
    try t.expectEqual(points_mod.Halt.watchpoint, b.mem.debug_halt);
    try t.expectEqual(0x8002, b.mem.watch_pc);
    try t.expectEqual(0x8004, b.cpu.pc);
}

const points_mod = @import("debugger/points.zig");
