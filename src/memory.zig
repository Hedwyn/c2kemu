//! Emulated address space of the F28P65x CPU1.
//!
//! The C28x is word-addressable: every address designates a 16-bit word, and the
//! address bus is 22 bits wide. Backing storage is a flat array covering the whole
//! space; the region table below only decides which addresses exist (RAM, flash,
//! ROM, OTP, peripheral frames) and is used to reject accesses to unmapped space.
//!
//! Device models (see `mmio`) can be attached to address ranges: accesses there
//! are routed to the device, and the backing storage is left untouched. Mapped
//! addresses without a device, including unmodelled peripheral registers, behave
//! as plain storage.
//!
//! Flash, OTP and ROM are read-only for the CPU: its writes there are ignored,
//! counted, and reported on the trace bus (`memory.ignored_writes`, with the
//! address in `memory.ignored_write_addr`). The loader and flash programming
//! models write them through `program16`. Other protections (EALLOW, DCSM zones)
//! are not modelled.
//!
//! A device reset (`reset`) brings attached devices back to their reset state;
//! RAM is only cleared by a power-on reset.
//!
//! Devices are not advanced after every instruction: a device state only changes
//! on its own at the time the device announced, or on an access. CPU cycles are
//! accumulated until the earliest announced change, and passed on to every device
//! then, or before any device access.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

const std = @import("std");
const mmio = @import("mmio.zig");
const trace = @import("trace.zig");

/// 22-bit word address.
pub const Address = u22;

pub const address_space_words: usize = 1 << 22;

pub const RegionKind = enum {
    ram,
    flash,
    rom,
    otp,
    peripheral,

    /// Whether CPU writes reach the region.
    pub fn cpuWritable(kind: RegionKind) bool {
        return switch (kind) {
            .ram, .peripheral => true,
            .flash, .rom, .otp => false,
        };
    }
};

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

pub const AttachError = error{ UnmappedAddress, DeviceOverlap, TooManyDevices } ||
    std.mem.Allocator.Error;

/// Device attached to an address range.
pub const Mapping = struct {
    start: Address,
    /// Length in 16-bit words.
    len: u23,
    device: mmio.Device,
    /// `Memory.elapsed` when the device was last advanced.
    synced_at: u64 = 0,
    /// `Memory.elapsed` at the device's next state change, `maxInt(u64)` when
    /// none is expected.
    due_at: u64 = std.math.maxInt(u64),

    pub fn contains(self: Mapping, addr: Address) bool {
        return addr >= self.start and addr - self.start < self.len;
    }
};

const no_device: u8 = 0xFF;
/// Several devices share the page: lookups scan the whole device list.
const multi_device: u8 = 0xFE;

pub const Memory = struct {
    regions: []const Region,
    words: []u16,
    /// Region index for each page, or `no_region`.
    page_region: *[page_count]u8,
    devices: std.ArrayList(Mapping),
    /// Device index for each page, `no_device` or `multi_device`.
    page_device: *[page_count]u8,
    /// CPU cycles accounted for by `advance` since `init`.
    elapsed: u64 = 0,
    /// Earliest `Mapping.due_at`: when devices must next be advanced.
    next_change_at: u64 = 0,
    /// CPU writes to flash, OTP or ROM, ignored.
    ignored_writes: u32 = 0,
    /// Bus ignored writes are reported on, and their signals.
    trace: ?*trace.Bus = null,
    ignored_writes_signal: trace.SignalId = 0,
    ignored_addr_signal: trace.SignalId = 0,

    /// Flash and OTP start erased (0xFFFF, as on a fresh device), the rest of
    /// mapped memory zeroed, with no device attached.
    pub fn init(gpa: std.mem.Allocator, regions: []const Region) std.mem.Allocator.Error!Memory {
        const words = try gpa.alloc(u16, address_space_words);
        errdefer gpa.free(words);
        @memset(words, 0);
        for (regions) |region| switch (region.kind) {
            .flash, .otp => @memset(words[region.start..region.end()], 0xFFFF),
            else => {},
        };

        const page_region = try gpa.create([page_count]u8);
        errdefer gpa.destroy(page_region);
        @memset(page_region, no_region);
        for (regions, 0..) |region, i| {
            const first = region.start / page_words;
            const last = region.end() / page_words;
            @memset(page_region[first..last], @intCast(i));
        }

        const page_device = try gpa.create([page_count]u8);
        @memset(page_device, no_device);

        return .{
            .regions = regions,
            .words = words,
            .page_region = page_region,
            .devices = .empty,
            .page_device = page_device,
        };
    }

    pub fn deinit(self: *Memory, gpa: std.mem.Allocator) void {
        gpa.free(self.words);
        gpa.destroy(self.page_region);
        self.devices.deinit(gpa);
        gpa.destroy(self.page_device);
        self.* = undefined;
    }

    /// Routes accesses to `[start, start + len)` to `device`. The range must be
    /// even-aligned, so that 32-bit accesses never straddle a device boundary, and
    /// lie within one mapped region.
    pub fn attach(self: *Memory, gpa: std.mem.Allocator, start: Address, len: u23, device: mmio.Device) AttachError!void {
        std.debug.assert(start % 2 == 0 and len % 2 == 0 and len > 0);
        const region = self.regionAt(start) orelse return error.UnmappedAddress;
        if (@as(u23, start) + len > region.end()) return error.UnmappedAddress;
        const mapping: Mapping = .{ .start = start, .len = len, .device = device, .synced_at = self.elapsed };
        for (self.devices.items) |other| {
            if (start < @as(u23, other.start) + other.len and other.start < @as(u23, start) + len)
                return error.DeviceOverlap;
        }
        if (self.devices.items.len >= multi_device) return error.TooManyDevices;

        const index: u8 = @intCast(self.devices.items.len);
        try self.devices.append(gpa, mapping);
        const first = start / page_words;
        const last = (@as(u23, start) + len - 1) / page_words;
        for (self.page_device[first .. last + 1]) |*slot| {
            slot.* = if (slot.* == no_device) index else multi_device;
        }
    }

    /// Accounts for `cycles` CPU cycles, spent by the last instruction. Devices
    /// are advanced once a device state change is due.
    pub fn advance(self: *Memory, cycles: u64) void {
        self.elapsed += cycles;
        if (self.elapsed >= self.next_change_at) self.syncDevices();
    }

    /// Devices are advanced, and their next state change found again, at the
    /// next `advance`: for device inputs coming from outside the emulation
    /// (e.g. frames received from a host CAN interface between two runs).
    pub fn requestSync(self: *Memory) void {
        self.next_change_at = self.elapsed;
    }

    /// Advances every device up to `elapsed`, then finds out when the next
    /// device state change is due.
    fn syncDevices(self: *Memory) void {
        @branchHint(.cold);
        for (self.devices.items) |*mapping| self.syncDevice(mapping);
        for (self.devices.items) |*mapping| scheduleDevice(mapping, self.elapsed);
        self.updateNextChange();
    }

    /// Advances one device up to `elapsed`. Devices are advanced separately:
    /// those not due yet do not change state, so they can be left behind.
    fn syncDevice(self: *Memory, mapping: *Mapping) void {
        const cycles = self.elapsed - mapping.synced_at;
        mapping.synced_at = self.elapsed;
        if (cycles == 0) return;
        if (mapping.device.vtable.tick) |tick| tick(mapping.device.ctx, cycles);
    }

    fn scheduleDevice(mapping: *Mapping, now: u64) void {
        const until = mapping.device.vtable.cycles_until_change orelse return;
        mapping.due_at = now +| until(mapping.device.ctx);
    }

    fn updateNextChange(self: *Memory) void {
        var next: u64 = std.math.maxInt(u64);
        for (self.devices.items) |mapping| next = @min(next, mapping.due_at);
        self.next_change_at = next;
    }

    /// Device reset: every attached device back to its reset state, storage of
    /// peripheral frames without a device back to 0 as after `init`. A power-on
    /// reset also zeroes RAM; flash, OTP and ROM keep their contents.
    /// Cycles not yet passed on to devices are dropped.
    pub fn reset(self: *Memory, kind: mmio.ResetKind) void {
        for (self.regions) |region| {
            const cleared = switch (region.kind) {
                .peripheral => true,
                .ram => kind == .power_on,
                .flash, .rom, .otp => false,
            };
            if (cleared) @memset(self.words[region.start..region.end()], 0);
        }
        for (self.devices.items) |*mapping| {
            mapping.synced_at = self.elapsed;
            if (mapping.device.vtable.reset) |reset_fn| reset_fn(mapping.device.ctx, kind);
        }
        for (self.devices.items) |*mapping| scheduleDevice(mapping, self.elapsed);
        self.updateNextChange();
    }

    /// Reads see the device up to date, unless the device reports the register
    /// read does not need it. They only affect the device read, which is
    /// rescheduled alone: the hot path of firmware polling a status register.
    fn deviceRead(self: *Memory, m: *Mapping, offset: mmio.Offset, width: mmio.Width) u32 {
        @branchHint(.cold);
        if (m.device.vtable.read_needs_sync) |needs_sync| {
            if (!needs_sync(offset)) return m.device.read(offset, width);
        }
        self.syncDevice(m);
        defer {
            scheduleDevice(m, self.elapsed);
            self.updateNextChange();
        }
        return m.device.read(offset, width);
    }

    /// Writes see every device up to date: a write may reconfigure other
    /// devices (e.g. clock settings, registers forwarded to another device), so
    /// all of them are rescheduled.
    fn deviceWrite(self: *Memory, m: *const Mapping, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        @branchHint(.cold);
        self.syncDevices();
        m.device.write(offset, value, width);
        for (self.devices.items) |*mapping| scheduleDevice(mapping, self.elapsed);
        self.updateNextChange();
    }

    /// Registers `memory.ignored_write_addr` and `memory.ignored_writes` on `bus`
    /// and reports ignored writes there.
    pub fn connect(self: *Memory, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        self.ignored_addr_signal = try bus.register(gpa, .{ .scope = "memory", .name = "ignored_write_addr", .width = @bitSizeOf(Address) });
        self.ignored_writes_signal = try bus.register(gpa, .{ .scope = "memory", .name = "ignored_writes", .width = 32 });
        self.trace = bus;
    }

    pub fn regionAt(self: *const Memory, addr: Address) ?*const Region {
        const index = self.page_region[addr / page_words];
        if (index == no_region) return null;
        return &self.regions[index];
    }

    pub fn deviceAt(self: *const Memory, addr: Address) ?*Mapping {
        const index = self.page_device[addr / page_words];
        if (index == no_device) return null;
        if (index != multi_device) {
            const mapping = &self.devices.items[index];
            return if (mapping.contains(addr)) mapping else null;
        }
        for (self.devices.items) |*mapping| {
            if (mapping.contains(addr)) return mapping;
        }
        return null;
    }

    fn check(self: *const Memory, addr: Address) Error!void {
        if (self.page_region[addr / page_words] == no_region) return error.UnmappedAddress;
    }

    /// Like `check`, for CPU writes: false when the write must be ignored.
    fn checkWrite(self: *Memory, addr: Address) Error!bool {
        const index = self.page_region[addr / page_words];
        if (index == no_region) return error.UnmappedAddress;
        if (self.regions[index].kind.cpuWritable()) return true;
        self.ignored_writes +%= 1;
        if (self.trace) |bus| {
            bus.publish(self.ignored_addr_signal, addr);
            bus.publish(self.ignored_writes_signal, self.ignored_writes);
        }
        return false;
    }

    /// Writes backing storage whatever the region kind, bypassing devices: how
    /// the loader and flash programming put data into flash, OTP or ROM.
    pub fn program16(self: *Memory, addr: Address, value: u16) Error!void {
        try self.check(addr);
        self.words[addr] = value;
    }

    /// Backing words of the `len` words at `addr` when they all lie in mapped
    /// memory with no device and, for `.write`, CPU-writable: block copies may
    /// then bypass the per-word accessors. Null otherwise.
    pub fn plainWords(self: *Memory, addr: Address, len: usize, comptime access: enum { read, write }) ?[]u16 {
        if (@as(usize, addr) + len > address_space_words) return null;
        var page = addr / page_words;
        const last = (@as(usize, addr) + len - 1) / page_words;
        while (page <= last) : (page += 1) {
            const index = self.page_region[page];
            if (self.page_device[page] != no_device or index == no_region) return null;
            if (access == .write and !self.regions[index].kind.cpuWritable()) return null;
        }
        return self.words[addr..][0..len];
    }

    /// Instruction fetch: the word at `addr` and the next one, read as by
    /// `read16`, the next one 0 when unmapped (one-word instructions may end a
    /// region). Code in plain memory skips the device lookup.
    pub fn fetch(self: *Memory, addr: Address) Error![2]u16 {
        const page = addr / page_words;
        const next = addr +% 1;
        if (self.page_device[page] == no_device and self.page_region[page] != no_region and next / page_words == page)
            return .{ self.words[addr], self.words[next] };
        return .{ try self.read16(addr), self.read16(next) catch 0 };
    }

    pub inline fn read16(self: *Memory, addr: Address) Error!u16 {
        const page = addr / page_words;
        if (self.page_device[page] == no_device and self.page_region[page] != no_region) return self.words[addr];
        return self.read16Slow(addr);
    }

    fn read16Slow(self: *Memory, addr: Address) Error!u16 {
        @branchHint(.cold);
        try self.check(addr);
        if (self.deviceAt(addr)) |m| return @truncate(self.deviceRead(m, addr - m.start, .w16));
        return self.words[addr];
    }

    pub inline fn write16(self: *Memory, addr: Address, value: u16) Error!void {
        const page = addr / page_words;
        const index = self.page_region[page];
        if (self.page_device[page] == no_device and index != no_region and self.regions[index].kind.cpuWritable()) {
            self.words[addr] = value;
            return;
        }
        return self.write16Slow(addr, value);
    }

    fn write16Slow(self: *Memory, addr: Address, value: u16) Error!void {
        @branchHint(.cold);
        if (!try self.checkWrite(addr)) return;
        if (self.deviceAt(addr)) |m| return self.deviceWrite(m, addr - m.start, value, .w16);
        self.words[addr] = value;
    }

    /// 32-bit accesses are aligned by the C28x: the address LSB is ignored, the low
    /// half lives at the even address.
    pub inline fn read32(self: *Memory, addr: Address) Error!u32 {
        const lo_addr = addr & ~@as(Address, 1);
        const page = lo_addr / page_words;
        if (self.page_device[page] == no_device and self.page_region[page] != no_region)
            return @as(u32, self.words[lo_addr + 1]) << 16 | self.words[lo_addr];
        return self.read32Slow(lo_addr);
    }

    fn read32Slow(self: *Memory, lo_addr: Address) Error!u32 {
        @branchHint(.cold);
        try self.check(lo_addr);
        if (self.deviceAt(lo_addr)) |m| return self.deviceRead(m, lo_addr - m.start, .w32);
        return @as(u32, self.words[lo_addr + 1]) << 16 | self.words[lo_addr];
    }

    pub inline fn write32(self: *Memory, addr: Address, value: u32) Error!void {
        const lo_addr = addr & ~@as(Address, 1);
        const page = lo_addr / page_words;
        const index = self.page_region[page];
        if (self.page_device[page] == no_device and index != no_region and self.regions[index].kind.cpuWritable()) {
            self.words[lo_addr] = @truncate(value);
            self.words[lo_addr + 1] = @truncate(value >> 16);
            return;
        }
        return self.write32Slow(lo_addr, value);
    }

    fn write32Slow(self: *Memory, lo_addr: Address, value: u32) Error!void {
        @branchHint(.cold);
        if (!try self.checkWrite(lo_addr)) return;
        if (self.deviceAt(lo_addr)) |m| return self.deviceWrite(m, lo_addr - m.start, value, .w32);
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

test "CPU writes to flash, OTP and ROM are ignored and counted; programming writes" {
    var mem = try Memory.init(std.testing.allocator, &f28p65x_cpu1);
    defer mem.deinit(std.testing.allocator);

    try mem.program16(0x080000, 0x1234);
    try mem.write16(0x080000, 0xFFFF);
    try mem.write32(0x078000, 0);
    try mem.write16(0x3FFFC0, 0xFFFF);
    try std.testing.expectEqual(0x1234, try mem.read16(0x080000));
    // OTP starts erased.
    try std.testing.expectEqual(0xFFFF_FFFF, try mem.read32(0x078000));
    try std.testing.expectEqual(0, try mem.read16(0x3FFFC0));
    try std.testing.expectEqual(3, mem.ignored_writes);
    try mem.write16(0x8000, 1);
    try std.testing.expectEqual(3, mem.ignored_writes);
}

test "reset: warm keeps RAM, power-on clears it, flash kept, peripheral storage cleared" {
    var mem = try Memory.init(std.testing.allocator, &f28p65x_cpu1);
    defer mem.deinit(std.testing.allocator);

    try mem.write16(0xB000, 0x1234);
    try mem.program16(0x080000, 0x5678);
    try mem.write16(0x05D300, 0x9ABC);
    mem.reset(.warm);
    try std.testing.expectEqual(0x1234, try mem.read16(0xB000));
    try std.testing.expectEqual(0x5678, try mem.read16(0x080000));
    try std.testing.expectEqual(0, try mem.read16(0x05D300));
    mem.reset(.power_on);
    try std.testing.expectEqual(0, try mem.read16(0xB000));
    try std.testing.expectEqual(0x5678, try mem.read16(0x080000));
}
