//! Flash state machine (FSM) of the flash module controller, as seen through
//! TI's Flash API libraries: what erase and program commands do to the
//! emulated flash, how long the FSM stays busy, which sectors are protected.
//!
//! The FMC is only driven through closed-source libraries, so it is modelled
//! below the API: each library's front-end (e.g. `flash_api.zig` for the
//! F28P65x v3 library) hooks its `Fapi_*` functions, checks their arguments and
//! issues the commands here.
//!
//! * sector erase sets the sector to 0xFFFF; programming ANDs the data into
//!   the flash words (programming without erasing clears bits only);
//! * commands only reach unprotected sectors (CMDWEPROTA: one bit per sector
//!   for sectors 0 to 31 of a bank, CMDWEPROTB: one bit per group of 8
//!   sectors from sector 32), and every command sets the protection back;
//! * the FSM stays busy for the device's typical command duration
//!   (`device.FlashTiming`); the flash content changes when the command is
//!   issued (the device forbids reading the bank meanwhile);
//! * on devices with a flash pump semaphore (`flash.FlashSemaphore`), commands
//!   are ignored while CPU1 does not hold it, as FMC writes are on the device.
//!
//! The FSM state survives device resets; firmware initializes the library
//! again anyway.
//!
//! @date: 11.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const memory = @import("memory.zig");
const flash = @import("flash.zig");
const clocks_mod = @import("clocks.zig");
const device = @import("device/root.zig");

const Address = memory.Address;

/// CMDWEPROTx value with every sector protected, the state after each command.
pub const all_protected: u32 = 0xFFFF_FFFF;

/// FSM command status (STATCMD). A successful erase or program reads
/// `statcmd_done | statcmd_pass` (3).
pub const statcmd_done = 0x1;
pub const statcmd_pass = 0x2;
pub const statcmd_in_progress = 0x4;
pub const statcmd_fail_weprot = 0x10;

pub const Fsm = struct {
    /// Main flash array of the device.
    geometry: device.FlashGeometry,
    timing: device.FlashTiming,
    clocks: *const clocks_mod.Clocks,
    /// Flash pump semaphore; null on devices without one, commands are then
    /// never gated.
    semaphore: ?*const flash.FlashSemaphore,
    weprot_a: u32 = all_protected,
    weprot_b: u32 = all_protected,
    /// STATCMD once the current command is done.
    status: u32 = 0,
    /// CPU cycle at which the FSM is ready again.
    busy_until: u64 = 0,
    /// Erase/program/clear commands ignored for want of the flash semaphore.
    ignored_commands: u32 = 0,

    pub fn init(dev: *const device.Device, clocks: *const clocks_mod.Clocks, semaphore: ?*const flash.FlashSemaphore) Fsm {
        return .{ .geometry = dev.flash, .timing = dev.flash_timing, .clocks = clocks, .semaphore = semaphore };
    }

    pub fn busy(self: *const Fsm, cycles: u64) bool {
        return cycles < self.busy_until;
    }

    /// STATCMD at CPU cycle `cycles`.
    pub fn statcmd(self: *const Fsm, cycles: u64) u32 {
        return if (self.busy(cycles)) statcmd_in_progress else self.status;
    }

    /// CPU cycles taking `ps` at the current SYSCLK.
    pub fn cyclesFor(self: *const Fsm, ps: u64) u64 {
        return ps * self.clocks.sysclkHz() / 1_000_000_000_000;
    }

    /// Busy time of a program command of `words` words.
    pub fn programPs(self: *const Fsm, words: u64) u64 {
        const granules = std.math.divCeil(u64, words, self.timing.program_granule_words) catch unreachable;
        return granules * self.timing.program_granule_ps;
    }

    pub fn setProtection(self: *Fsm, weprot_a: u32, weprot_b: u32) void {
        self.weprot_a = weprot_a;
        self.weprot_b = weprot_b;
    }

    /// Erases the sector holding `address`, in flash. The FSM must be ready.
    pub fn eraseSector(self: *Fsm, mem: *memory.Memory, cycles: u64, address: Address) memory.Error!void {
        if (!self.accepts()) return;
        const sector = self.geometry.sectorStart(address);
        if (self.protected(sector)) return self.complete(cycles, statcmd_done | statcmd_fail_weprot, 0);
        for (0..self.geometry.sector_words) |k| try mem.program16(sector + @as(Address, @intCast(k)), 0xFFFF);
        self.complete(cycles, statcmd_done | statcmd_pass, self.timing.erase_sector_ps);
    }

    /// Programs `words` words of the buffer at `data` into flash at `address`,
    /// all in one sector. The FSM must be ready.
    pub fn program(self: *Fsm, mem: *memory.Memory, cycles: u64, address: Address, data: Address, words: u16) memory.Error!void {
        if (!self.accepts()) return;
        if (self.protected(address)) return self.complete(cycles, statcmd_done | statcmd_fail_weprot, 0);
        for (0..words) |k| {
            const offset: Address = @intCast(k);
            try mem.program16(address + offset, try mem.read16(address + offset) & try mem.read16(data + offset));
        }
        self.complete(cycles, statcmd_done | statcmd_pass, self.programPs(words));
    }

    /// Clears STATCMD. The FSM must be ready.
    pub fn clearStatus(self: *Fsm) void {
        if (self.accepts()) self.status = 0;
    }

    /// Whether the FSM takes a command, counting the ignored ones.
    fn accepts(self: *Fsm) bool {
        const semaphore = self.semaphore orelse return true;
        if (semaphore.owner == .cpu1) return true;
        self.ignored_commands += 1;
        return false;
    }

    /// Whether the sector at `address` is protected.
    fn protected(self: *const Fsm, address: Address) bool {
        const sector = self.geometry.sectorInBank(address);
        if (sector < 32) return self.weprot_a >> @intCast(sector) & 1 != 0;
        return self.weprot_b >> @intCast((sector - 32) / 8) & 1 != 0;
    }

    /// Starts a command lasting `ps` and ending with `status`; the FSM sets
    /// the protection back.
    fn complete(self: *Fsm, cycles: u64, status: u32, ps: u64) void {
        self.status = status;
        self.busy_until = cycles + self.cyclesFor(ps);
        self.setProtection(all_protected, all_protected);
    }
};

/// First mismatch found by `compare`.
pub const Mismatch = struct { address: Address, actual: u32, expected: u32 };

/// Compares `length` 32-bit words of flash at `address` with the buffer at
/// `expected`, or with 0xFFFFFFFF (blank) when null. The range must be in
/// flash.
pub fn compare(mem: *memory.Memory, address: Address, length: u32, expected: ?Address) memory.Error!?Mismatch {
    for (0..length) |k| {
        const offset: Address = @intCast(2 * k);
        const actual = try mem.read32(address + offset);
        const wanted = if (expected) |buffer| try mem.read32(buffer + offset) else 0xFFFF_FFFF;
        if (actual != wanted) return .{ .address = address + offset, .actual = actual, .expected = wanted };
    }
    return null;
}

// Tests: the FSM driven directly, for every device.

const testing = std.testing;
const Peripherals = @import("peripherals.zig").Peripherals;

/// Emulated memory and peripherals of `dev`, the FSM claiming the flash
/// semaphore when the device has one.
const Fixture = struct {
    mem: memory.Memory,
    periph: Peripherals,
    fsm: Fsm,

    fn create(arena: std.mem.Allocator, dev: *const device.Device) !*Fixture {
        const self = try arena.create(Fixture);
        self.mem = try .init(arena, dev.regions);
        self.periph = .{};
        try self.periph.attach(&self.mem, arena, &dev.peripherals);
        self.fsm = .init(dev, &self.periph.clocks, self.periph.flashSemaphore());
        self.periph.flash_semaphore.owner = .cpu1;
        return self;
    }

    /// First sector of the last bank, outside the boot sectors.
    fn sector(self: *const Fixture) Address {
        const geometry = self.fsm.geometry;
        return geometry.start + (geometry.bank_count - 1) * geometry.bankWords();
    }
};

test "erase sets the sector, program ANDs the data, busy for the device's durations" {
    for (device.all) |dev| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const fx = try Fixture.create(arena_state.allocator(), dev);
        const sector = fx.sector();
        // RAMM0.
        const data: Address = 0x0000;
        for (0..4) |k| try fx.mem.write16(data + @as(Address, @intCast(k)), 0xA5A5);
        try fx.mem.program16(sector + 1, 0x0FF0);

        fx.fsm.setProtection(~@as(u32, 1), all_protected);
        try fx.fsm.eraseSector(&fx.mem, 0, sector + 5);
        try testing.expectEqual(0xFFFF, try fx.mem.read16(sector + 1));
        try testing.expectEqual(0xFFFF, try fx.mem.read16(sector + dev.flash.sector_words - 1));
        const erase_cycles = fx.fsm.cyclesFor(dev.flash_timing.erase_sector_ps);
        try testing.expect(fx.fsm.busy(erase_cycles - 1));
        try testing.expectEqual(statcmd_in_progress, fx.fsm.statcmd(erase_cycles - 1));
        try testing.expectEqual(statcmd_done | statcmd_pass, fx.fsm.statcmd(erase_cycles));
        try testing.expectEqual(all_protected, fx.fsm.weprot_a);

        try fx.mem.program16(sector + 1, 0x0FF0);
        fx.fsm.setProtection(~@as(u32, 1), all_protected);
        try fx.fsm.program(&fx.mem, erase_cycles, sector, data, 4);
        try testing.expectEqual(0xA5A5, try fx.mem.read16(sector));
        try testing.expectEqual(0x05A0, try fx.mem.read16(sector + 1));
        try testing.expectEqual(0xFFFF, try fx.mem.read16(sector + 4));
        try testing.expectEqual(fx.fsm.cyclesFor(dev.flash_timing.program_granule_ps), fx.fsm.busy_until - erase_cycles);
        try testing.expectEqual(0, fx.mem.ignored_writes);
    }
}

test "protected sectors: one bit per sector, then per group of 8 sectors" {
    for (device.all) |dev| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const fx = try Fixture.create(arena_state.allocator(), dev);
        const sector = fx.sector();
        try fx.mem.program16(sector, 0x1234);
        // Sector 0 protected.
        fx.fsm.setProtection(1, 0);
        try fx.fsm.eraseSector(&fx.mem, 0, sector);
        try testing.expectEqual(statcmd_done | statcmd_fail_weprot, fx.fsm.statcmd(0));
        try testing.expectEqual(0x1234, try fx.mem.read16(sector));
        try testing.expect(!fx.fsm.busy(0));

        if (dev.flash.sectors_per_bank <= 40) continue;
        // Sectors 32 to 39 behind CMDWEPROTB bit 0.
        const sector_39 = sector + 39 * dev.flash.sector_words;
        try fx.mem.program16(sector_39, 0x1234);
        fx.fsm.setProtection(0, 1);
        try fx.fsm.eraseSector(&fx.mem, 0, sector_39);
        try testing.expectEqual(0x1234, try fx.mem.read16(sector_39));
        fx.fsm.setProtection(0, ~@as(u32, 1));
        try fx.fsm.eraseSector(&fx.mem, 0, sector_39);
        try testing.expectEqual(0xFFFF, try fx.mem.read16(sector_39));
    }
}

test "commands ignored without the flash semaphore" {
    for (device.all) |dev| {
        if (dev.peripherals.flash_semaphore == null) continue;
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const fx = try Fixture.create(arena_state.allocator(), dev);
        fx.periph.flash_semaphore.owner = .none;
        const sector = fx.sector();
        try fx.mem.program16(sector, 0x1234);
        fx.fsm.setProtection(0, 0);
        try fx.fsm.eraseSector(&fx.mem, 0, sector);
        fx.fsm.clearStatus();
        try testing.expectEqual(0x1234, try fx.mem.read16(sector));
        try testing.expectEqual(0, fx.fsm.statcmd(0));
        try testing.expectEqual(2, fx.fsm.ignored_commands);
    }
}

test "compare reports the first mismatch" {
    for (device.all) |dev| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const fx = try Fixture.create(arena_state.allocator(), dev);
        const sector = fx.sector();
        for (0..8) |k| try fx.mem.program16(sector + @as(Address, @intCast(k)), 0xFFFF);
        try fx.mem.program16(sector + 5, 0x00FF);
        try testing.expectEqual(null, try compare(&fx.mem, sector, 2, null));
        try testing.expectEqual(Mismatch{ .address = sector + 4, .actual = 0x00FF_FFFF, .expected = 0xFFFF_FFFF }, (try compare(&fx.mem, sector, 4, null)).?);
    }
}
