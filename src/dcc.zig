//! Dual-clock comparator (DCC): counts two clocks against each other to check a
//! clock frequency. Driverlib's `SysCtl_setClock` uses DCC0 to validate the PLL
//! output before switching SYSCLK to it.
//!
//! Register storage and access semantics only: counting and the DONE/ERR result
//! of a measurement are not emulated yet.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");

pub const base_dcc0: memory.Address = 0x05E700;
pub const base_dcc1: memory.Address = 0x05E740;
pub const base_dcc2: memory.Address = 0x05E780;
pub const frame_words = 0x40;

pub const status_err = 0x1;
pub const status_done = 0x2;

pub const Dcc = struct {
    regs: Regs = .init,

    // Registers are 32-bit, but the two halves of a register are two words apart
    // (driverlib reaches the upper half of CNTSEED0 at offset 0x0A), so each half
    // is modelled as a 16-bit register.
    pub const Regs = mmio.RegisterFile(&.{
        .{ .name = "GCTRL", .offset = 0x00 },
        .{ .name = "CNTSEED0", .offset = 0x08 },
        .{ .name = "CNTSEED0_H", .offset = 0x0A, .read_only = 0xFFF0 },
        .{ .name = "VALIDSEED0", .offset = 0x0C },
        .{ .name = "CNTSEED1", .offset = 0x10 },
        .{ .name = "CNTSEED1_H", .offset = 0x12, .read_only = 0xFFF0 },
        .{ .name = "STATUS", .offset = 0x14, .read_only = 0xFFFC, .w1c = status_err | status_done },
        .{ .name = "CNT0", .offset = 0x18, .read_only = 0xFFFF },
        .{ .name = "CNT0_H", .offset = 0x1A, .read_only = 0xFFFF },
        .{ .name = "VALID0", .offset = 0x1C, .read_only = 0xFFFF },
        .{ .name = "CNT1", .offset = 0x20, .read_only = 0xFFFF },
        .{ .name = "CNT1_H", .offset = 0x22, .read_only = 0xFFFF },
        // Clock source selection only accepts writes carrying KEY = 0xA.
        .{ .name = "CLKSRC1", .offset = 0x24, .key = .{ .mask = 0xF000, .value = 0xA000 } },
        .{ .name = "CLKSRC0", .offset = 0x28 },
    });

    pub fn read(self: *Dcc, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    pub fn write(self: *Dcc, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.regs.write(offset, value, width);
    }
};

test "STATUS flags are write-1-to-clear" {
    var dcc: Dcc = .{};
    const status = Dcc.Regs.offsetOf("STATUS");
    dcc.regs.set("STATUS", status_err | status_done);
    // DCC_clearErrorFlag then DCC_clearDoneFlag: read-modify-write ORs.
    dcc.write(status, dcc.read(status, .w16) | status_err, .w16);
    try std.testing.expectEqual(0, dcc.read(status, .w16));
    dcc.regs.set("STATUS", status_done);
    dcc.write(status, dcc.read(status, .w16) | status_done, .w16);
    try std.testing.expectEqual(0, dcc.read(status, .w16));
}

test "CLKSRC1 is key-protected" {
    var dcc: Dcc = .{};
    const clksrc1 = Dcc.Regs.offsetOf("CLKSRC1");
    dcc.write(clksrc1, 0x0002, .w16);
    try std.testing.expectEqual(0, dcc.read(clksrc1, .w16));
    dcc.write(clksrc1, 0xA002, .w16);
    try std.testing.expectEqual(0x0002, dcc.read(clksrc1, .w16));
}
