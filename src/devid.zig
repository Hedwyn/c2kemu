//! Device identification: the read-only registers firmware reads to find out
//! which part it runs on (`SysCtl_getDeviceParametric()`, device revision,
//! unique ID). Firmware deriving the package from them (pin count) otherwise
//! sees zeros and mis-configures pins.
//!
//! Registers of the device configuration frame (PARTIDL, PARTIDH, REVID, and
//! DC21 where the device has it) and the unique ID are constant words; the
//! device descriptor gives their defaults (`Identity`) and the board file may
//! override package, qualification, silicon revision and unique ID
//! (`Overrides`).
//!
//! @date: 18.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");

const Address = memory.Address;

/// Offsets in the device configuration frame.
const partidl_offset = 0x8;
const partidh_offset = 0xA;
const revid_offset = 0xC;
const dc21_offset = 0x3A;
/// PARTIDL, PARTIDH and REVID are contiguous, two words each.
pub const id_words = 6;

/// Qualification status (PARTIDL.QUAL).
pub const Qualification = enum(u2) {
    tmx = 0,
    tmp = 1,
    tms = 2,

    pub fn byName(name: []const u8) ?Qualification {
        inline for (.{ Qualification.tmx, Qualification.tmp, Qualification.tms }) |value| {
            if (std.ascii.eqlIgnoreCase(@tagName(value), name)) return value;
        }
        return null;
    }
};

/// Package of a device: board file name and PARTIDL.PIN_COUNT encoding.
pub const Package = struct {
    name: []const u8,
    pin_count: u3,
};

/// Location of the unique ID (read-only words, low word first).
pub const Uid = struct {
    address: Address,
    words: u3,
};

/// Identification of a device, as the descriptor gives it.
pub const Identity = struct {
    /// Device configuration frame (DEVCFG).
    devcfg: Address,
    class_id: u8,
    family: u8,
    /// PARTIDH.PARTNO.
    part_no: u8,
    /// PARTIDL.FLASH_SIZE encoding.
    flash_size: u8,
    /// PARTIDL bits other than FLASH_SIZE, PIN_COUNT and QUAL (InstaSPIN).
    partidl_extra: u32 = 0,
    packages: []const Package,
    /// Index in `packages`.
    default_package: usize,
    default_qualification: Qualification = .tms,
    default_revid: u16,
    /// DC21 (CLB presence), for devices having it.
    dc21: ?u32 = null,
    uid: Uid,

    /// Unique ID of a board without one: a fixed number derived from the part.
    pub fn defaultUid(self: Identity) u64 {
        return std.hash.Wyhash.hash(0, &.{ self.class_id, self.family, self.part_no });
    }

    pub fn packageByName(self: Identity, name: []const u8) ?usize {
        for (self.packages, 0..) |package, i| {
            if (std.ascii.eqlIgnoreCase(package.name, name)) return i;
        }
        return null;
    }
};

/// Board file overrides of the identity.
pub const Overrides = struct {
    /// Index in `Identity.packages`.
    package: ?usize = null,
    qualification: ?Qualification = null,
    revid: ?u16 = null,
    uid: ?u64 = null,
};

/// Read-only words at consecutive addresses; writes are ignored.
pub fn ReadOnlyWords(comptime len: usize) type {
    return struct {
        const Self = @This();

        words: [len]u16 = @splat(0),

        pub fn read(self: *const Self, offset: mmio.Offset, width: mmio.Width) u32 {
            if (offset >= len) return 0;
            const low: u32 = self.words[offset];
            return switch (width) {
                .w16 => low,
                .w32 => if (offset + 1 < len) low | @as(u32, self.words[offset + 1]) << 16 else low,
            };
        }

        pub fn write(_: *Self, _: mmio.Offset, _: u32, _: mmio.Width) void {}

        pub fn reset(_: *Self, _: mmio.ResetKind) void {}
    };
}

/// Identification registers of a device.
pub const Registers = struct {
    /// PARTIDL, PARTIDH, REVID.
    id: ReadOnlyWords(id_words) = .{},
    /// DC21 (two words), present when `Identity.dc21` is set.
    dc21: ReadOnlyWords(2) = .{},
    uid: ReadOnlyWords(4) = .{},

    /// Register values of `identity` with `overrides` applied.
    pub fn init(identity: Identity, overrides: Overrides) Registers {
        const package = identity.packages[overrides.package orelse identity.default_package];
        const qualification = overrides.qualification orelse identity.default_qualification;
        const partidl: u32 = identity.partidl_extra |
            @as(u32, identity.flash_size) << 16 |
            @as(u32, package.pin_count) << 8 |
            @as(u32, @intFromEnum(qualification)) << 6;
        const partidh: u32 = @as(u32, identity.class_id) << 24 |
            @as(u32, identity.part_no) << 16 |
            @as(u32, identity.family) << 8;
        var regs: Registers = .{};
        setLong(regs.id.words[0..2], partidl);
        setLong(regs.id.words[2..4], partidh);
        regs.id.words[4] = overrides.revid orelse identity.default_revid;
        setLong(regs.dc21.words[0..2], identity.dc21 orelse 0);
        const uid = overrides.uid orelse identity.defaultUid();
        for (regs.uid.words[0..identity.uid.words], 0..) |*word, i| {
            word.* = @truncate(uid >> @intCast(16 * i));
        }
        return regs;
    }

    fn setLong(words: *[2]u16, value: u32) void {
        words[0] = @truncate(value);
        words[1] = @truncate(value >> 16);
    }

    /// Attaches the registers of `identity` to `mem`.
    pub fn attach(self: *Registers, mem: *memory.Memory, gpa: std.mem.Allocator, identity: Identity) memory.AttachError!void {
        try mem.attach(gpa, identity.devcfg + partidl_offset, id_words, mmio.Device.of(@TypeOf(self.id), &self.id));
        if (identity.dc21 != null) {
            try mem.attach(gpa, identity.devcfg + dc21_offset, 2, mmio.Device.of(@TypeOf(self.dc21), &self.dc21));
        }
        try mem.attach(gpa, identity.uid.address, @as(u23, identity.uid.words), mmio.Device.of(@TypeOf(self.uid), &self.uid));
    }
};

comptime {
    std.debug.assert(partidl_offset + 2 == partidh_offset and partidh_offset + 2 == revid_offset);
}

const testing = std.testing;

const test_identity: Identity = .{
    .devcfg = 0x5D000,
    .class_id = 1,
    .family = 5,
    .part_no = 0xFF,
    .flash_size = 6,
    .partidl_extra = 2 << 13,
    .packages = &.{ .{ .name = "LQFP64", .pin_count = 2 }, .{ .name = "LQFP100", .pin_count = 5 } },
    .default_package = 1,
    .default_revid = 2,
    .uid = .{ .address = 0x703CC, .words = 2 },
};

test "registers from the identity" {
    const regs: Registers = .init(test_identity, .{});
    try testing.expectEqual(@as(u32, 0x0006_4580), regs.id.read(0, .w32));
    try testing.expectEqual(@as(u32, 0x01FF_0500), regs.id.read(2, .w32));
    try testing.expectEqual(@as(u32, 2), regs.id.read(4, .w32));
}

test "overrides: package, qualification, revision, uid" {
    const regs: Registers = .init(test_identity, .{ .package = 0, .qualification = .tmx, .revid = 4, .uid = 0x1122_3344_5566_7788 });
    const partidl = regs.id.read(0, .w32);
    try testing.expectEqual(@as(u32, 2), partidl >> 8 & 7);
    try testing.expectEqual(@as(u32, 0), partidl >> 6 & 3);
    try testing.expectEqual(@as(u32, 4), regs.id.read(4, .w16));
    // Two-word UID keeps the low 32 bits.
    try testing.expectEqual(@as(u32, 0x5566_7788), regs.uid.read(0, .w32));
}

test "default uid is stable and part dependent" {
    var other = test_identity;
    other.part_no = 0xF7;
    try testing.expectEqual(test_identity.defaultUid(), test_identity.defaultUid());
    try testing.expect(test_identity.defaultUid() != other.defaultUid());
}
