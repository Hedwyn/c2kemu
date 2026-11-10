//! DCAN controller stub (CANA on F28P65x).
//!
//! Firmware may set up a DCAN module it never transmits on (e.g. board
//! initialization code shared by several builds). driverlib's `CAN_initModule`
//! then waits for the message RAM initialization to complete, which hangs on
//! plain storage. This stub lets that sequence finish: no frame is ever sent or
//! received, the module is not connected to any CAN bus.
//!
//! Every register is plain storage, except:
//! * RAM_INIT: writing RAMINIT with the key completes at once (DONE set).
//! * CTL: SWR (software reset) clears itself.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");

pub const base_cana: memory.Address = 0x048000;
/// Register frame, IF3 registers included.
pub const frame_words = 0x200;

pub const ctl_offset = 0x00;
pub const ram_init_offset = 0x40;

pub const ctl_init = 0x0001;
pub const ctl_swr = 0x8000;
pub const ram_init_key_mask = 0x000F;
/// Key written with RAMINIT (KEY3 | KEY1).
pub const ram_init_key = 0x000A;
pub const ram_init_raminit = 0x0010;
pub const ram_init_done = 0x0020;
/// Key bits read back once the initialization is done (KEY2 | KEY0).
pub const ram_init_done_key = 0x0005;

pub const Dcan = struct {
    words: [frame_words]u16 = reset_words,

    const reset_words = blk: {
        var words: [frame_words]u16 = @splat(0);
        // Initialization mode after reset.
        words[ctl_offset] = ctl_init;
        break :blk words;
    };

    pub fn read(self: *Dcan, offset: mmio.Offset, width: mmio.Width) u32 {
        const lo = self.words[offset];
        return switch (width) {
            .w16 => lo,
            .w32 => @as(u32, self.words[offset + 1]) << 16 | lo,
        };
    }

    pub fn write(self: *Dcan, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.write16(offset, @truncate(value));
        if (width == .w32) self.write16(offset + 1, @truncate(value >> 16));
    }

    fn write16(self: *Dcan, offset: mmio.Offset, value: u16) void {
        self.words[offset] = switch (offset) {
            ctl_offset => value & ~@as(u16, ctl_swr),
            ram_init_offset => if (value & ram_init_raminit != 0 and value & ram_init_key_mask == ram_init_key)
                ram_init_done | ram_init_done_key
            else
                value,
            else => value,
        };
    }

    pub fn reset(self: *Dcan, kind: mmio.ResetKind) void {
        _ = kind;
        self.words = reset_words;
    }
};

test "CAN_initModule sequence completes" {
    var can: Dcan = .{};
    can.write(ctl_offset, can.read(ctl_offset, .w16) | ctl_init, .w16);
    can.write(ram_init_offset, ram_init_raminit | ram_init_key, .w16);
    try std.testing.expectEqual(ram_init_done | ram_init_done_key, can.read(ram_init_offset, .w16) & 0x3F);
    can.write(ctl_offset, can.read(ctl_offset, .w16) | ctl_swr, .w16);
    try std.testing.expectEqual(0, can.read(ctl_offset, .w16) & ctl_swr);
    // Plain storage elsewhere, 32-bit accesses included.
    can.write(0x0C, 0x0001_2345, .w32);
    try std.testing.expectEqual(0x0001_2345, can.read(0x0C, .w32));
}
