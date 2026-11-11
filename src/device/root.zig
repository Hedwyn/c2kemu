//! Emulated devices: what differs from one C2000 part to another outside the
//! CPU core, gathered in one descriptor per device (memory map, flash geometry,
//! flash entry point, default board preset).
//!
//! The device is selected once at start (board file `device` key) and its
//! descriptor handed to the parts built from it: memory, loader, Flash API
//! model.
//!
//! @date: 11.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const memory = @import("../memory.zig");

const Address = memory.Address;

pub const f28p65x = @import("f28p65x.zig").device;

/// Main flash array layout, as seen by the flash programming model: `bank_count`
/// banks of `sectors_per_bank` sectors, contiguous from `start`.
pub const FlashGeometry = struct {
    start: Address,
    bank_count: u16,
    sectors_per_bank: u32,
    sector_words: Address,

    pub fn bankWords(self: FlashGeometry) Address {
        return @intCast(self.sectors_per_bank * self.sector_words);
    }

    /// Exclusive end address.
    pub fn end(self: FlashGeometry) u23 {
        return @as(u23, self.start) + @as(u23, self.bank_count) * self.bankWords();
    }

    pub fn contains(self: FlashGeometry, addr: Address) bool {
        return addr >= self.start and addr < self.end();
    }

    /// Index of the sector holding `addr` within its bank; `addr` in flash.
    pub fn sectorInBank(self: FlashGeometry, addr: Address) u32 {
        return (addr - self.start) % self.bankWords() / self.sector_words;
    }

    /// First address of the sector holding `addr`; `addr` in flash.
    pub fn sectorStart(self: FlashGeometry, addr: Address) Address {
        return addr - (addr - self.start) % self.sector_words;
    }
};

pub const Device = struct {
    /// Name used in board files (`device = "F28P65x"`) and reports.
    name: []const u8,
    /// Memory map of the emulated CPU, sorted by address.
    regions: []const memory.Region,
    flash: FlashGeometry,
    /// Where the boot ROM branches to in "boot to flash" mode.
    flash_entry: Address,
    /// Board preset (`board.presets`) applied when no board file is given.
    default_preset: []const u8,
};

/// Devices selectable by name.
pub const all = [_]*const Device{&f28p65x};

/// Device used when the board file does not name one.
pub const default: *const Device = &f28p65x;

/// Device named `name`, ignoring case.
pub fn byName(name: []const u8) ?*const Device {
    for (all) |device| {
        if (std.ascii.eqlIgnoreCase(device.name, name)) return device;
    }
    return null;
}

/// Comma-separated device names, for diagnostics.
pub const NameList = struct {
    pub fn format(_: NameList, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (all, 0..) |device, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.writeAll(device.name);
        }
    }
};

const testing = std.testing;

test "lookup by name" {
    try testing.expectEqual(&f28p65x, byName("F28P65x").?);
    try testing.expectEqual(&f28p65x, byName("f28p65X").?);
    try testing.expectEqual(null, byName("F28004x"));
}

test "F28P65x flash geometry matches its memory map" {
    const geometry = f28p65x.flash;
    try testing.expectEqual(0x080000, geometry.start);
    try testing.expectEqual(0x20000, geometry.bankWords());
    try testing.expectEqual(0x120000, geometry.end());
    try testing.expectEqual(f28p65x.flash_entry, geometry.start);
    var flash_words: u32 = 0;
    for (f28p65x.regions) |entry| {
        if (entry.kind != .flash) continue;
        try testing.expect(geometry.contains(entry.start));
        flash_words += entry.len;
    }
    try testing.expectEqual(geometry.end() - geometry.start, flash_words);
    try testing.expectEqual(32, geometry.sectorInBank(0x0A0000 + 32 * 0x400 + 5));
    try testing.expectEqual(0x0A8000, geometry.sectorStart(0x0A83FF));
}
