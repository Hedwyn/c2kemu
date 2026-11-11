//! Flash bank 0 wrapper registers: read wait states, prefetch and data cache
//! enables (FLASH0CTRL frame), and the ECC enable (FLASH0ECC frame). Also the
//! flash pump semaphore (IPC FLASHCTLSEM), claimed by a CPU before programming.
//! The wrapper register tables differ between devices (`Variant`).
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

pub const frdcntl_rwait = 0xF00;
pub const frd_intf_ctrl_prefetch_en = 0x1;
pub const frd_intf_ctrl_data_cache_en = 0x2;
pub const ecc_enable_key = 0xA;
/// FBPRDY: BANK0RDY, BANK1RDY, PUMPRDY.
pub const fbprdy_ready = 0x8003;

/// Register tables of the FLASH0CTRL and FLASH0ECC frames.
pub const Layout = enum {
    /// FLASH0CTRL: FRDCNTL, FLPROT, FRD_INTF_CTRL. FLASH0ECC: ECC_ENABLE.
    f28p65x,
    /// FLASH0CTRL: FRDCNTL, bank and pump power control (FBAC, FBFALLBACK,
    /// FBPRDY, FPAC1, FPAC2), FMSTAT, FRD_INTF_CTRL. FLASH0ECC: ECC_ENABLE.
    f28004x,
};

/// Flash wrapper as implemented by a device.
pub const Variant = struct {
    layout: Layout,

    pub const f28p65x: Variant = .{ .layout = .f28p65x };
    pub const f28004x: Variant = .{ .layout = .f28004x };
};

/// FLASH0CTRL frame. Offsets between the registers are reserved.
pub const Ctrl = struct {
    /// Defaults to the F28P65x; `init` sets it from a variant.
    regs: Regs = .init(.f28p65x),

    pub const Regs = mmio.LayoutRegisterFile(Layout, .{
        .f28p65x = &.{
            .{ .name = "FRDCNTL", .offset = 0x0, .width = .w32, .reset = frdcntl_rwait },
            .{ .name = "FLPROT", .offset = 0x4, .width = .w32 },
            .{ .name = "FRD_INTF_CTRL", .offset = 0x180, .width = .w32 },
        },
        // Power modes are storage: banks and pump always read ready (FBPRDY),
        // the flash state machine is idle (FMSTAT).
        .f28004x = &.{
            .{ .name = "FRDCNTL", .offset = 0x0, .width = .w32, .reset = frdcntl_rwait },
            .{ .name = "FBAC", .offset = 0x1E, .width = .w32 },
            .{ .name = "FBFALLBACK", .offset = 0x20, .width = .w32 },
            .{ .name = "FBPRDY", .offset = 0x22, .width = .w32, .reset = fbprdy_ready, .read_only = 0xFFFF_FFFF },
            .{ .name = "FPAC1", .offset = 0x24, .width = .w32 },
            .{ .name = "FPAC2", .offset = 0x26, .width = .w32 },
            .{ .name = "FMSTAT", .offset = 0x2A, .width = .w32, .read_only = 0xFFFF_FFFF },
            .{ .name = "FRD_INTF_CTRL", .offset = 0x180, .width = .w32 },
        },
    });

    pub fn init(variant: Variant) Ctrl {
        return .{ .regs = .init(variant.layout) };
    }

    pub fn frameWords(self: *const Ctrl) mmio.Offset {
        return Regs.frameWords(self.regs.layout);
    }

    pub fn read(self: *Ctrl, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    pub fn write(self: *Ctrl, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.regs.write(offset, value, width);
    }

    pub fn reset(self: *Ctrl, kind: mmio.ResetKind) void {
        _ = kind;
        self.regs = .init(self.regs.layout);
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

/// FLASH0ECC frame. Error reporting registers are not modelled: the frame
/// ends after the last modelled register, the rest stays plain storage.
pub const Ecc = struct {
    /// Defaults to the F28P65x; `init` sets it from a variant.
    regs: Regs = .init(.f28p65x),

    pub const Regs = mmio.LayoutRegisterFile(Layout, .{
        .f28p65x = &.{
            .{ .name = "ECC_ENABLE", .offset = 0x0, .width = .w32, .reset = ecc_enable_key },
        },
        .f28004x = &.{
            .{ .name = "ECC_ENABLE", .offset = 0x0, .width = .w32, .reset = ecc_enable_key },
        },
    });

    pub fn init(variant: Variant) Ecc {
        return .{ .regs = .init(variant.layout) };
    }

    pub fn frameWords(self: *const Ecc) mmio.Offset {
        return Regs.frameWords(self.regs.layout);
    }

    pub fn read(self: *Ecc, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.regs.read(offset, width);
    }

    pub fn write(self: *Ecc, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.regs.write(offset, value, width);
    }

    pub fn reset(self: *Ecc, kind: mmio.ResetKind) void {
        _ = kind;
        self.regs = .init(self.regs.layout);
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

/// Flash wrapper variants of the emulated devices.
const test_variants = blk: {
    const devices = @import("device/root.zig").all;
    var list: [devices.len]Variant = undefined;
    for (devices, &list) |device, *variant| variant.* = device.peripherals.variants.flash;
    break :blk list;
};

test "reset values" {
    for (test_variants) |variant| {
        const ctrl: Ctrl = .init(variant);
        const ecc: Ecc = .init(variant);
        try testing.expectEqual(0xF, ctrl.waitStates());
        try testing.expect(!ctrl.prefetchEnabled() and !ctrl.cacheEnabled());
        try testing.expect(ecc.enabled());
    }
}

test "Flash_initModule register sequence" {
    for (test_variants) |variant| {
        var ctrl: Ctrl = .init(variant);
        var ecc: Ecc = .init(variant);
        const intf = Ctrl.Regs.offsetOf("FRD_INTF_CTRL");
        const frdcntl = Ctrl.Regs.offsetOf("FRDCNTL");
        // Flash_disableCache, Flash_disablePrefetch, Flash_setWaitstates(4).
        ctrl.write(intf, ctrl.read(intf, .w32) & ~@as(u32, frd_intf_ctrl_data_cache_en), .w32);
        ctrl.write(intf, ctrl.read(intf, .w32) & ~@as(u32, frd_intf_ctrl_prefetch_en), .w32);
        ctrl.write(frdcntl, (ctrl.read(frdcntl, .w32) & ~@as(u32, frdcntl_rwait)) | 4 << 8, .w32);
        // Flash_enableCache, Flash_enablePrefetch, Flash_enableECC.
        ctrl.write(intf, ctrl.read(intf, .w32) | frd_intf_ctrl_data_cache_en, .w32);
        ctrl.write(intf, ctrl.read(intf, .w32) | frd_intf_ctrl_prefetch_en, .w32);
        const ecc_enable = Ecc.Regs.offsetOf("ECC_ENABLE");
        ecc.write(ecc_enable, (ecc.read(ecc_enable, .w32) & ~@as(u32, 0xF)) | ecc_enable_key, .w32);
        try testing.expectEqual(4, ctrl.waitStates());
        try testing.expect(ctrl.prefetchEnabled() and ctrl.cacheEnabled());
        try testing.expect(ecc.enabled());
    }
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
