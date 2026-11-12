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
        errdefer std.debug.print("ISA semantic entry failed: {s}\n", .{entry.form});
        var mem = try memory.Memory.init(t.allocator, test_device.regions);
        defer mem.deinit(t.allocator);
        for (entry.words, 0..) |word, k| try mem.write16(@intCast(code_base + k), word);

        const cpu = try t.allocator.create(cpu_mod.Cpu);
        defer t.allocator.destroy(cpu);
        cpu.* = cpu_mod.Cpu.init(&mem, code_base);

        if (entry.init.acc) |v| cpu.acc = v;
        if (entry.init.p) |v| cpu.p = v;
        if (entry.init.sxm) |v| cpu.st0.sxm = v;
        if (entry.init.n) |v| cpu.st0.n = v;
        if (entry.init.z) |v| cpu.st0.z = v;
        if (entry.init.c) |v| cpu.st0.c = v;

        try t.expectEqual(cpu_mod.Event.none, try cpu.step());

        if (entry.expect.acc) |v| try t.expectEqual(v, cpu.acc);
        if (entry.expect.p) |v| try t.expectEqual(v, cpu.p);
        if (entry.expect.sxm) |v| try t.expectEqual(v, cpu.st0.sxm);
        if (entry.expect.n) |v| try t.expectEqual(v, cpu.st0.n);
        if (entry.expect.z) |v| try t.expectEqual(v, cpu.st0.z);
        if (entry.expect.c) |v| try t.expectEqual(v, cpu.st0.c);
    }
}
