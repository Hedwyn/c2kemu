//! Watchdog control registers (WD frame of system control).
//!
//! The watchdog is enabled at reset and resets the device unless firmware either
//! services it or disables it, which is usually the first thing `main` does
//! (driverlib's `SysCtl_disableWatchdog`).
//!
//! Register storage only: the counter does not run, so the watchdog never
//! expires, and writing wrong WDCHK bits to WDCR does not reset the device.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");

pub const base: memory.Address = 0x007000;
pub const frame_words = 0x2C;

pub const wdcr_wdchk = 0x38;
pub const wdcr_wddis = 0x40;

pub const Watchdog = struct {
    regs: Regs = .init,

    pub const Regs = mmio.RegisterFile(&.{
        // WDOVERRIDE (bit 0) set at reset, cleared by writing 1. WDINTS read-only.
        .{ .name = "SCSR", .offset = 0x22, .reset = 0x1, .w1c = 0x1, .read_only = 0x4 },
        .{ .name = "WDCNTR", .offset = 0x23, .read_only = 0xFFFF },
        .{ .name = "WDKEY", .offset = 0x25 },
        .{ .name = "SYNCBUSYWD", .offset = 0x28, .read_only = 0xFFFF },
        // WDCHK must be written as 0b101 and always reads 0.
        .{ .name = "WDCR", .offset = 0x29, .write_only = wdcr_wdchk },
        // FIRSTKEY (bit 8) is read-only.
        .{ .name = "WDWCR", .offset = 0x2A, .read_only = 0x100 },
    });

    comptime {
        std.debug.assert(Regs.len <= frame_words);
    }

    pub fn read(self: *Watchdog, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    pub fn write(self: *Watchdog, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.regs.write(offset, value, width);
    }

    pub fn enabled(self: *const Watchdog) bool {
        return self.regs.get("WDCR") & wdcr_wddis == 0;
    }
};

test "SysCtl_disableWatchdog sequence" {
    var wd: Watchdog = .{};
    const wdcr = Watchdog.Regs.offsetOf("WDCR");
    try std.testing.expect(wd.enabled());
    wd.write(wdcr, wd.read(wdcr, .w16) | 0x28 | wdcr_wddis, .w16);
    try std.testing.expect(!wd.enabled());
    try std.testing.expectEqual(wdcr_wddis, wd.read(wdcr, .w16));
}
