//! NMI module (NMIINTRUPT frame): routes critical error flags to the CPU's
//! non-maskable interrupt, and resets the device when firmware does not handle
//! them in time (NMI watchdog).
//!
//! A source flag set in NMIFLG (by a source, or forced through NMIFLGFRC)
//! sets NMIFLG.NMIINT once NMICFG.NMIE is set, which requests the CPU's NMI
//! (vector 18, taken whatever INTM). Another NMI is only requested after
//! firmware clears NMIINT through NMIFLGCLR, with a source flag set again or
//! still set. NMIE is set once by firmware (the boot ROM on hardware, which is
//! not emulated) and only cleared by a reset.
//!
//! While any source flag is set, the NMI watchdog counter (NMIWDCNT) counts
//! SYSCLK cycles; reaching NMIWDPRD resets the device (NMIWDRS). Clearing every
//! source flag stops and clears it. NMISHDFLG keeps a copy of the flags set,
//! across warm resets (cleared by a power-on reset).
//!
//! Only the software force is modelled as a source: clock fail detection,
//! uncorrectable memory errors and the other hardware sources never set their
//! flag. Any flag bit but NMIINT can be forced.
//!
//! @date: 12.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");
const pie = @import("pie.zig");
const reset_mod = @import("reset.zig");

/// NMICFG, the first register. Same address on every device.
pub const base: memory.Address = 0x007060;
pub const frame_words = 0x10;

pub const cfg_nmie = 0x1;
pub const flg_nmiint = 0x1;
/// Source flags (every bit but NMIINT).
pub const flg_sources = 0xFFFE;
/// Clock fail detection, the same flag on every device.
pub const flg_clockfail = 0x2;

pub const Nmi = struct {
    regs: Regs = .init,
    /// NMIWDCNT, in SYSCLK cycles, while a source flag is set.
    count: u64 = 0,
    /// Receives the NMI requests. Without it, NMIINT sets but no NMI is taken.
    pie: ?*pie.Pie = null,
    /// Receives the NMI watchdog reset. Without it, the counter stops at
    /// NMIWDPRD.
    reset_controller: ?*reset_mod.Controller = null,

    pub const Regs = mmio.RegisterFile(&.{
        .{ .name = "NMICFG", .offset = 0x0 },
        .{ .name = "NMIFLG", .offset = 0x1, .read_only = 0xFFFF },
        .{ .name = "NMIFLGCLR", .offset = 0x2, .write_only = 0xFFFF },
        .{ .name = "NMIFLGFRC", .offset = 0x3, .write_only = 0xFFFF },
        .{ .name = "NMIWDCNT", .offset = 0x4, .read_only = 0xFFFF },
        .{ .name = "NMIWDPRD", .offset = 0x5, .reset = 0xFFFF },
        .{ .name = "NMISHDFLG", .offset = 0x6, .read_only = 0xFFFF },
    });

    pub fn read(self: *Nmi, offset: mmio.Offset, width: mmio.Width) u32 {
        self.regs.set("NMIWDCNT", @intCast(@min(self.count, 0xFFFF)));
        return self.regs.read(offset, width);
    }

    /// NMIWDCNT follows elapsed time.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        return offset == Regs.offsetOf("NMIWDCNT");
    }

    pub fn write(self: *Nmi, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        if (width == .w32) {
            self.write(offset, value & 0xFFFF, .w16);
            self.write(offset + 1, value >> 16, .w16);
            return;
        }
        const flags = self.regs.get("NMIFLG");
        switch (offset) {
            // NMIE: set once, kept until a reset.
            Regs.offsetOf("NMICFG") => self.regs.set("NMICFG", self.regs.get("NMICFG") | (value & cfg_nmie)),
            Regs.offsetOf("NMIFLGCLR") => self.regs.set("NMIFLG", flags & ~value),
            Regs.offsetOf("NMIFLGFRC") => {
                const forced = value & flg_sources;
                self.regs.set("NMIFLG", flags | forced);
                self.regs.set("NMISHDFLG", self.regs.get("NMISHDFLG") | forced);
            },
            else => self.regs.write(offset, value, width),
        }
        if (self.regs.get("NMIFLG") & flg_sources == 0) self.count = 0;
        self.update();
    }

    pub fn tick(self: *Nmi, cycles: u64) void {
        if (!self.counting()) return;
        const period: u64 = self.regs.get("NMIWDPRD");
        self.count = @min(self.count + cycles, period);
        if (self.count < period) return;
        if (self.reset_controller) |ctl| ctl.requestReset(.nmiwdrs);
    }

    /// Cycles until NMIWDCNT reaches NMIWDPRD.
    pub fn cyclesUntilChange(self: *const Nmi) u64 {
        if (!self.counting()) return std.math.maxInt(u64);
        return @max(1, @as(u64, self.regs.get("NMIWDPRD")) -| self.count);
    }

    /// Device reset: NMI disabled, flags and counter cleared; NMISHDFLG kept
    /// by warm resets.
    pub fn reset(self: *Nmi, kind: mmio.ResetKind) void {
        const shadow = if (kind == .power_on) 0 else self.regs.get("NMISHDFLG");
        self.regs = .init;
        self.regs.set("NMISHDFLG", shadow);
        self.count = 0;
    }

    /// The watchdog counts while a source flag is set and it has not expired.
    fn counting(self: *const Nmi) bool {
        return self.regs.get("NMIFLG") & flg_sources != 0 and self.count < self.regs.get("NMIWDPRD");
    }

    /// Sets NMIINT, requesting the NMI, when enabled with a source flag set.
    fn update(self: *Nmi) void {
        const flags = self.regs.get("NMIFLG");
        if (flags & flg_nmiint != 0 or flags & flg_sources == 0) return;
        if (self.regs.get("NMICFG") & cfg_nmie == 0) return;
        self.regs.set("NMIFLG", flags | flg_nmiint);
        if (self.pie) |p| p.raiseNmi();
    }
};

const testing = std.testing;

fn offsetOf(comptime name: []const u8) mmio.Offset {
    return Nmi.Regs.offsetOf(name);
}

test "forced flag: NMIINT and NMI request once NMIE is set, another only after NMIINT is cleared" {
    var p: pie.Pie = .{};
    var nmi: Nmi = .{ .pie = &p };
    nmi.write(offsetOf("NMIFLGFRC"), flg_clockfail, .w16);
    try testing.expectEqual(flg_clockfail, nmi.read(offsetOf("NMIFLG"), .w16));
    try testing.expect(!p.takeNmi());
    // NMIE: set once, a write of 0 keeps it.
    nmi.write(offsetOf("NMICFG"), cfg_nmie, .w16);
    nmi.write(offsetOf("NMICFG"), 0, .w16);
    try testing.expectEqual(cfg_nmie, nmi.read(offsetOf("NMICFG"), .w16));
    try testing.expectEqual(flg_clockfail | flg_nmiint, nmi.read(offsetOf("NMIFLG"), .w16));
    try testing.expect(p.takeNmi());
    // NMIINT set: no new request on another force.
    nmi.write(offsetOf("NMIFLGFRC"), 0x2000, .w16);
    try testing.expect(!p.takeNmi());
    // Flags cleared but one, then NMIINT: requested again.
    nmi.write(offsetOf("NMIFLGCLR"), flg_clockfail, .w16);
    nmi.write(offsetOf("NMIFLGCLR"), flg_nmiint, .w16);
    try testing.expect(p.takeNmi());
    try testing.expectEqual(0x2000 | flg_nmiint, nmi.read(offsetOf("NMIFLG"), .w16));
    // NMIINT cannot be forced.
    nmi.write(offsetOf("NMIFLGCLR"), 0xFFFF, .w16);
    nmi.write(offsetOf("NMIFLGFRC"), flg_nmiint, .w16);
    try testing.expectEqual(0, nmi.read(offsetOf("NMIFLG"), .w16));
    try testing.expectEqual(flg_clockfail | 0x2000, nmi.read(offsetOf("NMISHDFLG"), .w16));
}

test "NMI watchdog: counts while a source flag is set, NMIWDRS at NMIWDPRD, cleared with the flags" {
    var ctl: reset_mod.Controller = .{};
    var nmi: Nmi = .{ .reset_controller = &ctl };
    try testing.expectEqual(std.math.maxInt(u64), nmi.cyclesUntilChange());
    nmi.write(offsetOf("NMIWDPRD"), 1000, .w16);
    nmi.write(offsetOf("NMIFLGFRC"), flg_clockfail, .w16);
    try testing.expectEqual(1000, nmi.cyclesUntilChange());
    nmi.tick(400);
    try testing.expectEqual(400, nmi.read(offsetOf("NMIWDCNT"), .w16));
    // Clearing the flags stops and clears the counter.
    nmi.write(offsetOf("NMIFLGCLR"), flg_clockfail, .w16);
    try testing.expectEqual(0, nmi.read(offsetOf("NMIWDCNT"), .w16));
    nmi.tick(5000);
    try testing.expectEqual(null, ctl.request);
    nmi.write(offsetOf("NMIFLGFRC"), flg_clockfail, .w16);
    nmi.tick(999);
    try testing.expectEqual(null, ctl.request);
    nmi.tick(1);
    try testing.expectEqual(.nmiwdrs, ctl.request);
    try testing.expectEqual(1000, nmi.read(offsetOf("NMIWDCNT"), .w16));
    // Warm reset keeps the shadow flags, power-on clears them.
    nmi.reset(.warm);
    try testing.expectEqual(0, nmi.read(offsetOf("NMIFLG"), .w16));
    try testing.expectEqual(flg_clockfail, nmi.read(offsetOf("NMISHDFLG"), .w16));
    try testing.expectEqual(0xFFFF, nmi.read(offsetOf("NMIWDPRD"), .w16));
    nmi.reset(.power_on);
    try testing.expectEqual(0, nmi.read(offsetOf("NMISHDFLG"), .w16));
}
