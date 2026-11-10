//! Flash bank 0 wrapper registers: read wait states, prefetch and data cache
//! enables (FLASH0CTRL frame), and the ECC enable (FLASH0ECC frame). Also the
//! flash pump semaphore (IPC FLASHCTLSEM), claimed by a CPU before programming.
//!
//! Firmware running from flash sets these early, from RAM, with driverlib's
//! `Flash_initModule`: cache and prefetch off, wait states for the target
//! SYSCLK, then cache and prefetch back on. The registers hold their reset
//! values and accept these writes; fetches are not timed from them (flash
//! accesses stay zero wait state).
//!
//! Reset values: RWAIT at its maximum (0xF), prefetch and cache disabled, ECC
//! enabled (key 0xA).
//!
//! @date: 04.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");

pub const ctrl_base: memory.Address = 0x05F800;
pub const ecc_base: memory.Address = 0x05FB00;
/// FLASHCTLSEM, in the IPC_CPUXTOCPUX frame (0x5CE00).
pub const semaphore_base: memory.Address = 0x05CE24;

pub const frdcntl_rwait = 0xF00;
pub const frd_intf_ctrl_prefetch_en = 0x1;
pub const frd_intf_ctrl_data_cache_en = 0x2;
pub const ecc_enable_key = 0xA;

/// FLASH0CTRL frame. Offsets between FLPROT and FRD_INTF_CTRL are reserved.
pub const Ctrl = struct {
    regs: Regs = .init,

    pub const Regs = mmio.RegisterFile(&.{
        .{ .name = "FRDCNTL", .offset = 0x0, .width = .w32, .reset = frdcntl_rwait },
        .{ .name = "FLPROT", .offset = 0x4, .width = .w32 },
        .{ .name = "FRD_INTF_CTRL", .offset = 0x180, .width = .w32 },
    });

    pub const frame_words = Regs.len;

    pub fn read(self: *Ctrl, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    pub fn write(self: *Ctrl, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.regs.write(offset, value, width);
    }

    pub fn reset(self: *Ctrl, kind: mmio.ResetKind) void {
        _ = kind;
        self.regs = .init;
    }

    pub fn waitStates(self: *const Ctrl) u4 {
        return @truncate((self.regs.get("FRDCNTL") & frdcntl_rwait) >> 8);
    }

    pub fn prefetchEnabled(self: *const Ctrl) bool {
        return self.regs.get("FRD_INTF_CTRL") & frd_intf_ctrl_prefetch_en != 0;
    }

    pub fn cacheEnabled(self: *const Ctrl) bool {
        return self.regs.get("FRD_INTF_CTRL") & frd_intf_ctrl_data_cache_en != 0;
    }
};

/// FLASH0ECC frame, ECC_ENABLE only; the other ECC registers stay plain storage.
pub const Ecc = struct {
    regs: Regs = .init,

    pub const Regs = mmio.RegisterFile(&.{
        .{ .name = "ECC_ENABLE", .offset = 0x0, .width = .w32, .reset = ecc_enable_key },
    });

    pub const frame_words = Regs.len;

    pub fn read(self: *Ecc, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    pub fn write(self: *Ecc, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.regs.write(offset, value, width);
    }

    pub fn reset(self: *Ecc, kind: mmio.ResetKind) void {
        _ = kind;
        self.regs = .init;
    }

    /// ECC is enabled while ENABLE holds the key; any other value disables it.
    pub fn enabled(self: *const Ecc) bool {
        return self.regs.get("ECC_ENABLE") & 0xF == ecc_enable_key;
    }
};

/// Owner of the flash pump and flash module controller, `FLASHCTLSEM.SEM`.
pub const SemOwner = enum(u2) { none = 0, cpu1 = 1, cpu2 = 2, _ };

/// FLASHCTLSEM: SEM (bits 1:0) changes on 32-bit writes carrying key 0x5A5A in
/// bits 31:16 (driverlib's `IPC_claimFlashSemaphore`/`IPC_releaseFlashSemaphore`).
/// A claim is only granted while the semaphore is free; writing 0 releases it.
/// The key reads as 0.
pub const FlashSemaphore = struct {
    owner: SemOwner = .none,

    pub const frame_words = 2;
    pub const key = 0x5A5A;

    pub fn read(self: *FlashSemaphore, offset: mmio.Offset, width: mmio.Width) u32 {
        _ = width;
        return if (offset == 0) @intFromEnum(self.owner) else 0;
    }

    pub fn write(self: *FlashSemaphore, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        if (offset != 0 or width != .w32 or value >> 16 != key) return;
        const owner: SemOwner = @enumFromInt(@as(u2, @truncate(value)));
        if (owner == .none or self.owner == .none) self.owner = owner;
    }

    pub fn reset(self: *FlashSemaphore, kind: mmio.ResetKind) void {
        _ = kind;
        self.owner = .none;
    }
};

const testing = std.testing;

test "reset values" {
    const ctrl: Ctrl = .{};
    const ecc: Ecc = .{};
    try testing.expectEqual(0xF, ctrl.waitStates());
    try testing.expect(!ctrl.prefetchEnabled() and !ctrl.cacheEnabled());
    try testing.expect(ecc.enabled());
}

test "Flash_initModule register sequence" {
    var ctrl: Ctrl = .{};
    var ecc: Ecc = .{};
    const intf = Ctrl.Regs.offsetOf("FRD_INTF_CTRL");
    const frdcntl = Ctrl.Regs.offsetOf("FRDCNTL");
    // Flash_disableCache, Flash_disablePrefetch, Flash_setWaitstates(4).
    ctrl.write(intf, ctrl.read(intf, .w32) & ~@as(u32, frd_intf_ctrl_data_cache_en), .w32);
    ctrl.write(intf, ctrl.read(intf, .w32) & ~@as(u32, frd_intf_ctrl_prefetch_en), .w32);
    ctrl.write(frdcntl, (ctrl.read(frdcntl, .w32) & ~@as(u32, frdcntl_rwait)) | 4 << 8, .w32);
    // Flash_enableCache, Flash_enablePrefetch, Flash_enableECC.
    ctrl.write(intf, ctrl.read(intf, .w32) | frd_intf_ctrl_data_cache_en, .w32);
    ctrl.write(intf, ctrl.read(intf, .w32) | frd_intf_ctrl_prefetch_en, .w32);
    ecc.write(0, (ecc.read(0, .w32) & ~@as(u32, 0xF)) | ecc_enable_key, .w32);
    try testing.expectEqual(4, ctrl.waitStates());
    try testing.expect(ctrl.prefetchEnabled() and ctrl.cacheEnabled());
    try testing.expect(ecc.enabled());
}

test "flash semaphore: keyed claim while free, release" {
    var sem: FlashSemaphore = .{};
    // No key, or 16-bit write: ignored.
    sem.write(0, 1, .w32);
    sem.write(0, 1, .w16);
    try testing.expectEqual(0, sem.read(0, .w32));
    sem.write(0, 0x5A5A_0001, .w32);
    try testing.expectEqual(1, sem.read(0, .w32));
    // CPU2 cannot take it from CPU1.
    sem.write(0, 0x5A5A_0002, .w32);
    try testing.expectEqual(.cpu1, sem.owner);
    sem.write(0, 0x5A5A_0000, .w32);
    try testing.expectEqual(.none, sem.owner);
}
