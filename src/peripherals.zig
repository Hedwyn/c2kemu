//! Device models of the F28P65x CPU1 peripherals, and their attachment to the
//! CPU1 address space. Peripherals without a model stay plain storage.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");
const dcc = @import("dcc.zig");

/// Devices are referenced by address once attached: a `Peripherals` must not
/// move or be freed while its `Memory` is in use.
pub const Peripherals = struct {
    dcc0: dcc.Dcc = .{},
    dcc1: dcc.Dcc = .{},
    dcc2: dcc.Dcc = .{},

    pub fn attach(self: *Peripherals, mem: *memory.Memory, gpa: std.mem.Allocator) memory.AttachError!void {
        try mem.attach(gpa, dcc.base_dcc0, dcc.frame_words, mmio.Device.of(dcc.Dcc, &self.dcc0));
        try mem.attach(gpa, dcc.base_dcc1, dcc.frame_words, mmio.Device.of(dcc.Dcc, &self.dcc1));
        try mem.attach(gpa, dcc.base_dcc2, dcc.frame_words, mmio.Device.of(dcc.Dcc, &self.dcc2));
    }
};

test "led_blink: DCC0 status reads 0 after clearing its flags" {
    const t = std.testing;
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const Cpu = @import("cpu.zig").Cpu;

    var elf = try elf_mod.Elf.parse(t.allocator, @embedFile("led_blink_elf"));
    defer elf.deinit(t.allocator);
    var mem = try memory.Memory.init(t.allocator, &memory.f28p65x_cpu1);
    defer mem.deinit(t.allocator);
    var periph: Peripherals = .{};
    try periph.attach(&mem, t.allocator);

    var cpu = Cpu.init(&mem, try loader.load(&mem, &elf));
    // SysCtl_isPLLValid disables DCC0 right after DCC_clearErrorFlag and
    // DCC_clearDoneFlag, which OR-in each flag.
    const stop: memory.Address = @intCast(elf.findSymbol("DCC_disableModule").?.value);
    try t.expectEqual(.none, try cpu.runUntil(stop, 1_000_000));
    try t.expectEqual(stop, cpu.pc);
    try t.expectEqual(0, try mem.read16(dcc.base_dcc0 + dcc.Dcc.Regs.offsetOf("STATUS")));
}
