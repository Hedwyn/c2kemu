//! Runs every entry of the ISA semantic table (`isa_semantic_table.zig`): loads
//! the encoding in code memory, applies the initial state, executes one
//! instruction and checks the expected state.
//!
//! @date: 12.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const t = std.testing;

const c2k = @import("c2kemu");
const table = @import("isa_semantic_table.zig");

const memory = c2k.memory;
const cpu_mod = c2k.cpu;

const code_base: memory.Address = 0x8000;

const test_device = &c2k.device.f28p65x;

test "ISA semantic table" {
    for (table.entries) |entry| {
        errdefer std.debug.print("ISA semantic entry failed: {s} ({x:0>4})\n", .{ entry.form, entry.words[0] });
        var mem = try memory.Memory.init(t.allocator, test_device.regions);
        defer mem.deinit(t.allocator);
        for (entry.words, 0..) |word, k| try mem.write16(@intCast(code_base + k), word);

        const cpu = try t.allocator.create(cpu_mod.Cpu);
        defer t.allocator.destroy(cpu);
        cpu.* = cpu_mod.Cpu.init(&mem, code_base);

        try apply(cpu, &mem, entry.init);
        const cycles_before = cpu.cycles;
        for (1..entry.steps) |_| try t.expectEqual(cpu_mod.Event.none, try cpu.step());
        if (entry.failure) |failure| {
            try t.expectError(failure, cpu.step());
            continue;
        }
        const event = try cpu.step();

        try t.expectEqual(if (entry.breakpoint) cpu_mod.Event.software_breakpoint else cpu_mod.Event.none, event);
        if (entry.cycles) |c| try t.expectEqual(c, cpu.cycles - cycles_before);
        try check(cpu, &mem, entry.expect);
    }
}

fn apply(cpu: *cpu_mod.Cpu, mem: *memory.Memory, regs: table.Regs) !void {
    if (regs.acc) |v| cpu.acc = v;
    if (regs.p) |v| cpu.p = v;
    if (regs.xt) |v| cpu.xt = v;
    for (regs.xar, 0..) |xar, n| if (xar) |v| {
        cpu.xar[n] = v;
    };
    if (regs.sp) |v| cpu.sp = v;
    if (regs.dp) |v| cpu.dp = v;
    if (regs.sxm) |v| cpu.st0.sxm = v;
    if (regs.ovm) |v| cpu.st0.ovm = v;
    if (regs.tc) |v| cpu.st0.tc = v;
    if (regs.c) |v| cpu.st0.c = v;
    if (regs.z) |v| cpu.st0.z = v;
    if (regs.n) |v| cpu.st0.n = v;
    if (regs.v) |v| cpu.st0.v = v;
    if (regs.pm) |v| cpu.st0.pm = v;
    if (regs.ovc) |v| cpu.st0.ovc = v;
    if (regs.ier) |v| cpu.ier = v;
    if (regs.ifr) |v| cpu.ifr = v;
    if (regs.dbgier) |v| cpu.dbgier = v;
    if (regs.rpc) |v| cpu.rpc = @intCast(v);
    if (regs.rb) |v| cpu.rb = v;
    if (regs.intm) |v| cpu.st1.intm = v;
    if (regs.dbgm) |v| cpu.st1.dbgm = v;
    if (regs.page0) |v| cpu.st1.page0 = v;
    if (regs.spa) |v| cpu.st1.spa = v;
    if (regs.eallow) |v| cpu.st1.eallow = v;
    if (regs.vmap) |v| cpu.st1.vmap = v;
    if (regs.amode) |v| cpu.st1.amode = v;
    if (regs.objmode) |v| cpu.st1.objmode = v;
    if (regs.cnf) |v| cpu.st1.cnf = v;
    if (regs.m0m1map) |v| cpu.st1.m0m1map = v;
    if (regs.xf) |v| cpu.st1.xf = v;
    if (regs.arp) |v| cpu.st1.arp = v;
    if (regs.loop) |v| cpu.st1.loop = v;
    for (regs.rh, 0..) |rh, n| if (rh) |v| {
        cpu.rh[n] = v;
    };
    for (regs.rl, 0..) |rl, n| if (rl) |v| {
        cpu.rl[n] = v;
    };
    for (regs.r64, 0..) |r64, n| if (r64) |v| {
        cpu.rh[n] = @truncate(v >> 32);
        cpu.rl[n] = @truncate(v);
    };
    if (regs.stf) |v| cpu.stf = @bitCast(v);
    if (regs.vcrc) |v| cpu.vcrc = v;
    if (regs.vcrcpoly) |v| cpu.vcrcpoly = v;
    if (regs.vcrcsize) |v| cpu.vcrcsize = v;
    if (regs.crcmsgflip) |v| cpu.crcmsgflip = v;
    for (regs.mem) |word| try mem.program16(@intCast(word.addr), word.value);
}

fn check(cpu: *cpu_mod.Cpu, mem: *memory.Memory, regs: table.Regs) !void {
    if (regs.acc) |v| try t.expectEqual(v, cpu.acc);
    if (regs.p) |v| try t.expectEqual(v, cpu.p);
    if (regs.xt) |v| try t.expectEqual(v, cpu.xt);
    for (regs.xar, 0..) |xar, n| if (xar) |v| try t.expectEqual(v, cpu.xar[n]);
    if (regs.sp) |v| try t.expectEqual(v, cpu.sp);
    if (regs.dp) |v| try t.expectEqual(v, cpu.dp);
    if (regs.pc) |v| try t.expectEqual(v, cpu.pc);
    if (regs.sxm) |v| try t.expectEqual(v, cpu.st0.sxm);
    if (regs.ovm) |v| try t.expectEqual(v, cpu.st0.ovm);
    if (regs.tc) |v| try t.expectEqual(v, cpu.st0.tc);
    if (regs.c) |v| try t.expectEqual(v, cpu.st0.c);
    if (regs.z) |v| try t.expectEqual(v, cpu.st0.z);
    if (regs.n) |v| try t.expectEqual(v, cpu.st0.n);
    if (regs.v) |v| try t.expectEqual(v, cpu.st0.v);
    if (regs.pm) |v| try t.expectEqual(v, cpu.st0.pm);
    if (regs.ovc) |v| try t.expectEqual(v, cpu.st0.ovc);
    if (regs.ier) |v| try t.expectEqual(v, cpu.ier);
    if (regs.ifr) |v| try t.expectEqual(v, cpu.ifr);
    if (regs.dbgier) |v| try t.expectEqual(v, cpu.dbgier);
    if (regs.rpc) |v| try t.expectEqual(v, cpu.rpc);
    if (regs.rb) |v| try t.expectEqual(v, cpu.rb);
    if (regs.intm) |v| try t.expectEqual(v, cpu.st1.intm);
    if (regs.dbgm) |v| try t.expectEqual(v, cpu.st1.dbgm);
    if (regs.page0) |v| try t.expectEqual(v, cpu.st1.page0);
    if (regs.spa) |v| try t.expectEqual(v, cpu.st1.spa);
    if (regs.eallow) |v| try t.expectEqual(v, cpu.st1.eallow);
    if (regs.vmap) |v| try t.expectEqual(v, cpu.st1.vmap);
    if (regs.amode) |v| try t.expectEqual(v, cpu.st1.amode);
    if (regs.objmode) |v| try t.expectEqual(v, cpu.st1.objmode);
    if (regs.cnf) |v| try t.expectEqual(v, cpu.st1.cnf);
    if (regs.m0m1map) |v| try t.expectEqual(v, cpu.st1.m0m1map);
    if (regs.xf) |v| try t.expectEqual(v, cpu.st1.xf);
    if (regs.arp) |v| try t.expectEqual(v, cpu.st1.arp);
    if (regs.loop) |v| try t.expectEqual(v, cpu.st1.loop);
    for (regs.rh, 0..) |rh, n| if (rh) |v| try t.expectEqual(v, cpu.rh[n]);
    for (regs.rl, 0..) |rl, n| if (rl) |v| try t.expectEqual(v, cpu.rl[n]);
    for (regs.r64, 0..) |r64, n| if (r64) |v| try t.expectEqual(v, @as(u64, cpu.rh[n]) << 32 | cpu.rl[n]);
    if (regs.stf) |v| try t.expectEqual(v, @as(u32, @bitCast(cpu.stf)));
    if (regs.vcrc) |v| try t.expectEqual(v, cpu.vcrc);
    if (regs.vcrcpoly) |v| try t.expectEqual(v, cpu.vcrcpoly);
    if (regs.vcrcsize) |v| try t.expectEqual(v, cpu.vcrcsize);
    if (regs.crcmsgflip) |v| try t.expectEqual(v, cpu.crcmsgflip);
    for (regs.mem) |word| try t.expectEqual(word.value, try mem.read16(@intCast(word.addr)));
}
