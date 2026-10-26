//! Emulated address space of the F28P65x CPU1.
//!
//! The C28x is word-addressable: every address designates a 16-bit word, and the
//! address bus is 22 bits wide. Backing storage is a flat array covering the whole
//! space; the region table below only decides which addresses exist (RAM, flash,
//! ROM, OTP, peripheral frames) and is used to reject accesses to unmapped space.
//!
//! Peripheral frames are plain storage for now: registers read back what was
//! written, until device models take over their address ranges. No protection is
//! modelled (EALLOW, DCSM zones, write-ignore on flash/ROM).
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");

/// 22-bit word address.
pub const Address = u22;

pub const address_space_words: usize = 1 << 22;

pub const RegionKind = enum { ram, flash, rom, otp, peripheral };

pub const Region = struct {
    name: []const u8,
    start: Address,
    /// Length in 16-bit words.
    len: u23,
    kind: RegionKind,

    /// Exclusive end address.
    pub fn end(self: Region) u23 {
        return @as(u23, self.start) + self.len;
    }

    pub fn contains(self: Region, addr: Address) bool {
        return addr >= self.start and addr < self.end();
    }
};

fn r(name: []const u8, start: Address, len: u23, kind: RegionKind) Region {
    return .{ .name = name, .start = start, .len = len, .kind = kind };
}

/// F28P65x CPU1 memory map, sorted by address.
///
/// RAM and flash blocks follow the device linker command files. Peripheral frames
/// are the union of the register blocks declared in C2000Ware's
/// `f28p65x_headers_nonBIOS_cpu1.cmd`, rounded out to `page_words` granularity.
pub const f28p65x_cpu1 = [_]Region{
    r("RAMM0", 0x000000, 0x400, .ram),
    r("RAMM1", 0x000400, 0x400, .ram),
    // ADC results, CPU timers, PIE control and vector table, DMA, CLA1 registers.
    r("PERIPH_0800", 0x000800, 0xC80, .peripheral),
    // CLA1 to CPU and CPU to CLA1 message RAMs.
    r("CLA1_MSGRAM", 0x001480, 0x100, .ram),
    // CLA1 to DMA and DMA to CLA1 message RAMs.
    r("CLA1_DMA_MSGRAM", 0x001680, 0x100, .ram),
    // CLB, ePWM, eQEP, eCAP, CMPSS, DAC, SDFM, SPI, FSI, LIN, watchdog, SCI, I2C,
    // ADC, XBARs, GPIO.
    r("PERIPH_2000", 0x002000, 0x6000, .peripheral),
    r("RAMLS0", 0x008000, 0x800, .ram),
    r("RAMLS1", 0x008800, 0x800, .ram),
    r("RAMLS2", 0x009000, 0x800, .ram),
    r("RAMLS3", 0x009800, 0x800, .ram),
    r("RAMLS4", 0x00A000, 0x800, .ram),
    r("RAMLS5", 0x00A800, 0x800, .ram),
    r("RAMLS6", 0x00B000, 0x800, .ram),
    r("RAMLS7", 0x00B800, 0x800, .ram),
    r("RAMD0", 0x00C000, 0x2000, .ram),
    r("RAMD1", 0x00E000, 0x2000, .ram),
    r("RAMGS0", 0x010000, 0x2000, .ram),
    r("RAMGS1", 0x012000, 0x2000, .ram),
    r("RAMGS2", 0x014000, 0x2000, .ram),
    r("RAMGS3", 0x016000, 0x2000, .ram),
    r("RAMGS4", 0x018000, 0x2000, .ram),
    r("RAMD2", 0x01A000, 0x2000, .ram),
    r("RAMD3", 0x01C000, 0x2000, .ram),
    r("RAMD4", 0x01E000, 0x2000, .ram),
    r("RAMD5", 0x020000, 0x2000, .ram),
    r("RAMLS8", 0x022000, 0x2000, .ram),
    r("RAMLS9", 0x024000, 0x2000, .ram),
    r("CPU1TOCPU2_MSGRAM", 0x03A000, 0x400, .ram),
    r("CPU2TOCPU1_MSGRAM", 0x03B000, 0x400, .ram),
    // AES.
    r("PERIPH_42000", 0x042000, 0x1000, .peripheral),
    // EMIF1, DCAN A registers, CAN message RAMs.
    r("PERIPH_47000", 0x047000, 0x5000, .peripheral),
    // EtherCAT SS, MCAN A/B, IPC, system control, DCC, ERAD, DCSM, memory config,
    // flash controller.
    r("PERIPH_57E00", 0x057E00, 0x8800, .peripheral),
    // UART A/B.
    r("PERIPH_6A000", 0x06A000, 0x1000, .peripheral),
    // TI OTP, holds the device UID.
    r("TI_OTP", 0x072000, 0x600, .otp),
    // DCSM user OTP, zones 1 and 2.
    r("DCSM_OTP", 0x078000, 0x400, .otp),
    r("FLASH_BANK0", 0x080000, 0x20000, .flash),
    r("FLASH_BANK1", 0x0A0000, 0x20000, .flash),
    r("FLASH_BANK2", 0x0C0000, 0x20000, .flash),
    r("FLASH_BANK3", 0x0E0000, 0x20000, .flash),
    r("FLASH_BANK4", 0x100000, 0x20000, .flash),
    // Secure ROM + boot ROM; holds the reset vector at 0x3FFFC0. Contents not emulated yet.
    r("BOOT_ROM", 0x3F0000, 0x10000, .rom),
};

/// Granularity of the address-to-region lookup table. Every region boundary must
/// be a multiple of it.
pub const page_words: usize = 0x40;
const page_count = address_space_words / page_words;
const no_region: u8 = 0xFF;

comptime {
    std.debug.assert(f28p65x_cpu1.len < no_region);
    for (f28p65x_cpu1, 0..) |region, i| {
        std.debug.assert(region.start % page_words == 0);
        std.debug.assert(region.len % page_words == 0);
        std.debug.assert(region.end() <= address_space_words);
        if (i > 0) std.debug.assert(f28p65x_cpu1[i - 1].end() <= region.start);
    }
}

pub const Error = error{UnmappedAddress};

pub const Memory = struct {
    regions: []const Region,
    words: []u16,
    /// Region index for each page, or `no_region`.
    page_region: *[page_count]u8,

    /// All mapped memory starts zeroed.
    pub fn init(gpa: std.mem.Allocator, regions: []const Region) std.mem.Allocator.Error!Memory {
        const words = try gpa.alloc(u16, address_space_words);
        errdefer gpa.free(words);
        @memset(words, 0);

        const page_region = try gpa.create([page_count]u8);
        @memset(page_region, no_region);
        for (regions, 0..) |region, i| {
            const first = region.start / page_words;
            const last = region.end() / page_words;
            @memset(page_region[first..last], @intCast(i));
        }

        return .{ .regions = regions, .words = words, .page_region = page_region };
    }

    pub fn deinit(self: *Memory, gpa: std.mem.Allocator) void {
        gpa.free(self.words);
        gpa.destroy(self.page_region);
        self.* = undefined;
    }

    pub fn regionAt(self: *const Memory, addr: Address) ?*const Region {
        const index = self.page_region[addr / page_words];
        if (index == no_region) return null;
        return &self.regions[index];
    }

    fn check(self: *const Memory, addr: Address) Error!void {
        if (self.page_region[addr / page_words] == no_region) return error.UnmappedAddress;
    }

    pub fn read16(self: *const Memory, addr: Address) Error!u16 {
        try self.check(addr);
        return self.words[addr];
    }

    pub fn write16(self: *Memory, addr: Address, value: u16) Error!void {
        try self.check(addr);
        self.words[addr] = value;
    }

    /// 32-bit accesses are aligned by the C28x: the address LSB is ignored, the low
    /// half lives at the even address.
    pub fn read32(self: *const Memory, addr: Address) Error!u32 {
        const lo_addr = addr & ~@as(Address, 1);
        try self.check(lo_addr);
        return @as(u32, self.words[lo_addr + 1]) << 16 | self.words[lo_addr];
    }

    pub fn write32(self: *Memory, addr: Address, value: u32) Error!void {
        const lo_addr = addr & ~@as(Address, 1);
        try self.check(lo_addr);
        self.words[lo_addr] = @truncate(value);
        self.words[lo_addr + 1] = @truncate(value >> 16);
    }
};

test "region lookup" {
    var mem = try Memory.init(std.testing.allocator, &f28p65x_cpu1);
    defer mem.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("RAMM0", mem.regionAt(0x0000).?.name);
    try std.testing.expectEqualStrings("RAMM1", mem.regionAt(0x07FF).?.name);
    try std.testing.expectEqualStrings("PERIPH_2000", mem.regionAt(0x7F80).?.name);
    try std.testing.expectEqualStrings("FLASH_BANK4", mem.regionAt(0x11FFFF).?.name);
    try std.testing.expectEqual(RegionKind.rom, mem.regionAt(0x3FFFC0).?.kind);
    try std.testing.expectEqual(null, mem.regionAt(0x1580));
    try std.testing.expectEqual(null, mem.regionAt(0x026000));
    try std.testing.expectError(error.UnmappedAddress, mem.read16(0x026000));
    try std.testing.expectError(error.UnmappedAddress, mem.write16(0x026000, 1));
}

test "32-bit accesses are even-aligned, low word first" {
    var mem = try Memory.init(std.testing.allocator, &f28p65x_cpu1);
    defer mem.deinit(std.testing.allocator);

    try mem.write32(0x8001, 0xDEADBEEF);
    try std.testing.expectEqual(0xBEEF, try mem.read16(0x8000));
    try std.testing.expectEqual(0xDEAD, try mem.read16(0x8001));
    try std.testing.expectEqual(0xDEADBEEF, try mem.read32(0x8000));
    try std.testing.expectEqual(0xDEADBEEF, try mem.read32(0x8001));
}
