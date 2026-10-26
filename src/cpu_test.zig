//! CPU core tests: one test per supported instruction (register/memory effects
//! and cycle count), plus `led_blink` startup from `code_start` to `main`.
//!
//! Instruction tests run small programs placed in RAMLS0 (0x8000), with the
//! stack at its reset location (0x400, RAMM1) and data in RAMLS2 (0x9000).
//! Opcodes were cross-checked against the TI assembler (`cl2000`/`dis2000`).
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const t = std.testing;

const memory = @import("memory.zig");
const elf_mod = @import("elf.zig");
const loader = @import("loader.zig");
const cpu_mod = @import("cpu.zig");

const Memory = memory.Memory;
const Address = memory.Address;
const Cpu = cpu_mod.Cpu;

const code_base: Address = 0x8000;
const data: Address = 0x9000;

/// CPU in reset state with `code` loaded at `code_base`.
const Bench = struct {
    mem: Memory,
    cpu: Cpu,

    fn init(code: []const u16) !*Bench {
        const b = try t.allocator.create(Bench);
        errdefer t.allocator.destroy(b);
        b.mem = try Memory.init(t.allocator, &memory.f28p65x_cpu1);
        for (code, 0..) |word, k| try b.mem.write16(@intCast(code_base + k), word);
        b.cpu = Cpu.init(&b.mem, code_base);
        return b;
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
    var mem = try Memory.init(t.allocator, &memory.f28p65x_cpu1);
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

// ACC arithmetic.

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

test "unknown opcode" {
    var b = try Bench.init(&.{0x0000});
    defer b.deinit();
    try t.expectError(error.UnknownOpcode, b.cpu.step());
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
