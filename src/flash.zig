//! Flash bank 0 wrapper registers: read wait states, prefetch and data cache
//! enables (FLASH0CTRL frame), and the ECC enable (FLASH0ECC frame).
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

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");

pub const ctrl_base: memory.Address = 0x05F800;
pub const ecc_base: memory.Address = 0x05FB00;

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
