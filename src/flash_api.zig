//! Model of the F28P65x Flash API (`FAPI_F28P65x_EABI_v3`), for firmware that
//! erases and programs its own flash (bootloaders, firmware updaters, parameter
//! stores).
//!
//! The flash module controller (FMC) and its state machine (FSM) are only
//! driven through TI's closed-source library, so they are modelled at the API
//! level: the library's `Fapi_*` functions are hooked (`hooks.zig`) and
//! replaced by the handlers below, which act on the emulated flash directly.
//!
//! Flash semantics:
//! * sector erase sets the sector to 0xFFFF; programming ANDs the data
//!   into the flash words (programming without erasing clears bits only);
//! * erase/program commands only reach sectors unprotected by
//!   `Fapi_setupBankSectorEnable` (CMDWEPROTA/B), and the protection is set
//!   back after every command;
//! * the FSM stays busy for the datasheet's typical duration of the command;
//!   the flash content changes when the command is issued (the device forbids
//!   reading the bank meanwhile);
//! * on devices with a flash pump semaphore (`flash.FlashSemaphore`), commands
//!   are ignored while CPU1 does not hold it, as FMC writes are on the device.
//!
//! Not modelled: ECC (`Fapi_calculateEcc` returns 0, ECC buffers are ignored),
//! OTP programming, bank erase, FSM suspend, the CPU time of blank check and
//! verify (charged as the default hook cost), the bank allocation to CPU1
//! (`SysCtl_allocateFlashBank`, plain storage). The FSM state survives device
//! resets; firmware calls `Fapi_initializeAPI` again anyway.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const memory = @import("memory.zig");
const hooks = @import("hooks.zig");
const flash = @import("flash.zig");
const clocks_mod = @import("clocks.zig");
const device = @import("device/root.zig");

const Address = memory.Address;
const Call = hooks.Call;

/// 512-bit program unit, the most one program command writes.
pub const block_words = 32;
/// 128-bit program granule: the alignment of a program command address.
pub const granule_words = 8;

/// FMC register offsets accepted by `Fapi_setupBankSectorEnable`, from the
/// FMC base given to `Fapi_initializeAPI`.
pub const cmdweprota_offset = 0x11D0;
pub const cmdweprotb_offset = 0x11D4;
pub const cmdweprot_uo_offset = 0x1210;
/// CMDWEPROTx value with every sector protected, the state after each command.
pub const all_protected: u32 = 0xFFFF_FFFF;

/// FSM command status (STATCMD), as returned by `Fapi_getFsmStatus`. A
/// successful erase or program reads `statcmd_done | statcmd_pass` (3).
pub const statcmd_done = 0x1;
pub const statcmd_pass = 0x2;
pub const statcmd_in_progress = 0x4;
pub const statcmd_fail_weprot = 0x10;

/// Typical command durations at 200 MHz, from the F28P65x datasheet (flash
/// parameters): 62.5 µs per 128 data bits programmed, 15 ms per sector erase
/// (fewer than 25 write/erase cycles).
pub const program_granule_ps: u64 = 62_500_000;
pub const erase_sector_ps: u64 = 15_000_000_000;

/// `Fapi_StatusType`.
pub const Status = enum(u16) {
    success = 0,
    fsm_busy = 1,
    fsm_ready = 2,
    error_fail = 500,
    error_invalid_hclk_value = 504,
    error_invalid_bank = 506,
    error_invalid_address = 507,
    error_async_incorrect_data_buffer_length = 509,
    error_async_data_ecc_buffer_length_mismatch = 511,
};

/// `Fapi_FlashStateCommandsType`.
pub const Command = enum(u16) {
    program_data = 0x2,
    erase_sector = 0x6,
    erase_bank = 0x8,
    clear_status = 0x10,
    _,
};

/// Version reported by `Fapi_getLibraryInfo`: 3.00.02, production.
pub const library_version = [3]u16{ 3, 0, 2 };
const production_status = 4;
/// `LOW_BYTE_FIRST`: the C28x is little-endian.
const low_byte_first = 1;

pub const Model = struct {
    /// Main flash array of the device.
    geometry: device.FlashGeometry,
    clocks: *const clocks_mod.Clocks,
    /// Flash pump semaphore; null on devices without one, commands are then
    /// never gated.
    semaphore: ?*const flash.FlashSemaphore,
    /// FMC registers base, set by `Fapi_initializeAPI`.
    fmc_base: ?Address = null,
    active_bank: u16 = 0,
    weprot_a: u32 = all_protected,
    weprot_b: u32 = all_protected,
    /// STATCMD once the current command is done.
    status: u32 = 0,
    /// CPU cycle at which the FSM is ready again.
    busy_until: u64 = 0,
    /// Erase/program/clear commands ignored for want of the flash semaphore.
    ignored_commands: u32 = 0,

    pub const function_count = 14;

    /// Hooks on every modelled `Fapi_*` function, optional as images only link
    /// the functions they call.
    pub fn specs(self: *Model) [function_count]hooks.Spec {
        return .{
            spec(self, "Fapi_initializeAPI", initializeApi),
            spec(self, "Fapi_setActiveFlashBank", setActiveFlashBank),
            spec(self, "Fapi_setupBankSectorEnable", setupBankSectorEnable),
            spec(self, "Fapi_issueAsyncCommandWithAddress", issueAsyncCommandWithAddress),
            spec(self, "Fapi_issueAsyncCommand", issueAsyncCommand),
            spec(self, "Fapi_issueAutoEcc512ProgrammingCommand", issueAutoEcc512ProgrammingCommand),
            spec(self, "Fapi_issueDataAndEcc512ProgrammingCommand", issueDataAndEcc512ProgrammingCommand),
            spec(self, "Fapi_checkFsmForReady", checkFsmForReady),
            spec(self, "Fapi_getFsmStatus", getFsmStatus),
            spec(self, "Fapi_doBlankCheck", doBlankCheck),
            spec(self, "Fapi_doVerify", doVerify),
            spec(self, "Fapi_flushPipeline", flushPipeline),
            spec(self, "Fapi_calculateEcc", calculateEcc),
            spec(self, "Fapi_getLibraryInfo", getLibraryInfo),
        };
    }

    fn spec(self: *Model, comptime symbol: []const u8, comptime func: fn (*Model, *Call) anyerror!void) hooks.Spec {
        return .{ .symbol = symbol, .handler = .bind(self, func), .optional = true };
    }

    pub fn busy(self: *const Model, cycles: u64) bool {
        return cycles < self.busy_until;
    }

    /// CPU cycles taking `ps` at the current SYSCLK.
    pub fn cyclesFor(self: *const Model, ps: u64) u64 {
        return ps * self.clocks.sysclkHz() / 1_000_000_000_000;
    }

    // Fapi_StatusType Fapi_initializeAPI(Fapi_FmcRegistersType *, uint32 u32HclkFrequency /* MHz */)
    fn initializeApi(self: *Model, call: *Call) anyerror!void {
        const fmc, const hclk_mhz = try call.args(&.{ .ptr, .u32 });
        if (hclk_mhz == 0 or hclk_mhz > 200) return setStatus(call, .error_invalid_hclk_value);
        self.fmc_base = fmc;
        setStatus(call, .success);
    }

    // Fapi_StatusType Fapi_setActiveFlashBank(Fapi_FlashBankType)
    fn setActiveFlashBank(self: *Model, call: *Call) anyerror!void {
        const bank = (try call.args(&.{.u16}))[0];
        if (bank >= self.geometry.bank_count) return setStatus(call, .error_invalid_bank);
        self.active_bank = bank;
        setStatus(call, .success);
    }

    // Fapi_StatusType Fapi_setupBankSectorEnable(uint32_t reg_address, uint32_t value)
    fn setupBankSectorEnable(self: *Model, call: *Call) anyerror!void {
        const reg_address, const value = try call.args(&.{ .u32, .u32 });
        const base = self.fmc_base orelse return setStatus(call, .error_fail);
        switch (reg_address -% base) {
            cmdweprota_offset => self.weprot_a = value,
            cmdweprotb_offset => self.weprot_b = value,
            // OTP protection: OTP programming is not modelled.
            cmdweprot_uo_offset => {},
            else => return setStatus(call, .error_invalid_address),
        }
        setStatus(call, .success);
    }

    // Fapi_StatusType Fapi_issueAsyncCommandWithAddress(Fapi_FlashStateCommandsType, uint32 *)
    fn issueAsyncCommandWithAddress(self: *Model, call: *Call) anyerror!void {
        const command, const address = try call.args(&.{ .u16, .ptr });
        if (self.fmc_base == null or @as(Command, @enumFromInt(command)) != .erase_sector) return setStatus(call, .error_fail);
        if (!self.geometry.contains(address)) return setStatus(call, .error_invalid_address);
        if (self.busy(call.cpu.cycles)) return setStatus(call, .fsm_busy);
        if (self.accepts()) {
            const sector = self.geometry.sectorStart(address);
            if (self.protected(sector)) {
                self.complete(call.cpu.cycles, statcmd_done | statcmd_fail_weprot, 0);
            } else {
                for (0..self.geometry.sector_words) |k| try call.cpu.mem.program16(sector + @as(Address, @intCast(k)), 0xFFFF);
                self.complete(call.cpu.cycles, statcmd_done | statcmd_pass, erase_sector_ps);
            }
        }
        setStatus(call, .success);
    }

    // Fapi_StatusType Fapi_issueAsyncCommand(Fapi_FlashStateCommandsType)
    fn issueAsyncCommand(self: *Model, call: *Call) anyerror!void {
        const command = (try call.args(&.{.u16}))[0];
        if (self.fmc_base == null or @as(Command, @enumFromInt(command)) != .clear_status) return setStatus(call, .error_fail);
        if (self.busy(call.cpu.cycles)) return setStatus(call, .fsm_busy);
        if (self.accepts()) self.status = 0;
        setStatus(call, .success);
    }

    // Fapi_StatusType Fapi_issueAutoEcc512ProgrammingCommand(uint32 *, uint16 *pu16DataBuffer, uint16 u16DataBufferSizeInWords)
    fn issueAutoEcc512ProgrammingCommand(self: *Model, call: *Call) anyerror!void {
        const address, const data, const words = try call.args(&.{ .ptr, .ptr, .u16 });
        setStatus(call, try self.program(call, address, data, words));
    }

    // Fapi_StatusType Fapi_issueDataAndEcc512ProgrammingCommand(uint32 *, uint16 *pu16DataBuffer,
    //     uint16 u16DataBufferSizeInWords, uint16 *pu16EccBuffer, uint16 u16EccBufferSizeInBytes)
    fn issueDataAndEcc512ProgrammingCommand(self: *Model, call: *Call) anyerror!void {
        const address, const data, const words, _, const ecc_bytes = try call.args(&.{ .ptr, .ptr, .u16, .ptr, .u16 });
        // One ECC byte per 64 data bits.
        if (words % 4 != 0 or ecc_bytes != words / 4) return setStatus(call, .error_async_data_ecc_buffer_length_mismatch);
        setStatus(call, try self.program(call, address, data, words));
    }

    /// Programs `words` words of `data` at `address`, within one 512-bit block
    /// and from a 128-bit boundary.
    fn program(self: *Model, call: *Call, address: Address, data: Address, words: u16) memory.Error!Status {
        if (self.fmc_base == null) return .error_fail;
        if (words == 0 or words > block_words) return .error_async_incorrect_data_buffer_length;
        if (!self.geometry.contains(address) or address % granule_words != 0 or address % block_words + words > block_words) return .error_invalid_address;
        if (self.busy(call.cpu.cycles)) return .fsm_busy;
        if (!self.accepts()) return .success;
        if (self.protected(address)) {
            self.complete(call.cpu.cycles, statcmd_done | statcmd_fail_weprot, 0);
            return .success;
        }
        const mem = call.cpu.mem;
        for (0..words) |k| {
            const offset: Address = @intCast(k);
            try mem.program16(address + offset, try mem.read16(address + offset) & try mem.read16(data + offset));
        }
        const granules = std.math.divCeil(u64, words, granule_words) catch unreachable;
        self.complete(call.cpu.cycles, statcmd_done | statcmd_pass, granules * program_granule_ps);
        return .success;
    }

    // Fapi_StatusType Fapi_checkFsmForReady(void)
    fn checkFsmForReady(self: *Model, call: *Call) anyerror!void {
        setStatus(call, if (self.busy(call.cpu.cycles)) .fsm_busy else .fsm_ready);
    }

    // Fapi_FlashStatusType Fapi_getFsmStatus(void)
    fn getFsmStatus(self: *Model, call: *Call) anyerror!void {
        call.setReturn(.u32, if (self.busy(call.cpu.cycles)) statcmd_in_progress else self.status);
    }

    // Fapi_StatusType Fapi_doBlankCheck(uint32 *, uint32 u32Length /* 32-bit words */, Fapi_FlashStatusWordType *)
    fn doBlankCheck(self: *Model, call: *Call) anyerror!void {
        const address, const length, const status_word = try call.args(&.{ .ptr, .u32, .ptr });
        setStatus(call, try compare(self.geometry, call.cpu.mem, address, length, null, status_word));
    }

    // Fapi_StatusType Fapi_doVerify(uint32 *, uint32 u32Length /* 32-bit words */, uint32 *pu32CheckValueBuffer,
    //     Fapi_FlashStatusWordType *)
    fn doVerify(self: *Model, call: *Call) anyerror!void {
        const address, const length, const expected, const status_word = try call.args(&.{ .ptr, .u32, .ptr, .ptr });
        setStatus(call, try compare(self.geometry, call.cpu.mem, address, length, expected, status_word));
    }

    // void Fapi_flushPipeline(void): flash reads are not buffered.
    fn flushPipeline(_: *Model, _: *Call) anyerror!void {}

    // uint8 Fapi_calculateEcc(uint32 u32Address, uint64 u64Data)
    fn calculateEcc(_: *Model, call: *Call) anyerror!void {
        call.setReturn(.u16, 0);
    }

    // Fapi_LibraryInfoType Fapi_getLibraryInfo(void): returned in the structure at XAR6.
    fn getLibraryInfo(_: *Model, call: *Call) anyerror!void {
        const out: Address = @truncate(call.cpu.xar[6]);
        if (out == 0) return;
        const mem = call.cpu.mem;
        for (library_version, 0..) |value, k| try mem.write16(out + @as(Address, @intCast(k)), value);
        try mem.write16(out + 3, production_status);
        // u32ApiBuildNumber, u8ApiTechnologyType, u8ApiTechnologyRevision.
        try mem.write32(out + 4, 0);
        try mem.write16(out + 6, 0);
        try mem.write16(out + 7, 0);
        try mem.write16(out + 8, low_byte_first);
        // u32ApiCompilerVersion, 32-bit aligned.
        try mem.write32(out + 10, 0);
    }

    /// Whether the FSM takes a command, counting the ignored ones.
    fn accepts(self: *Model) bool {
        const semaphore = self.semaphore orelse return true;
        if (semaphore.owner == .cpu1) return true;
        self.ignored_commands += 1;
        return false;
    }

    /// Whether the sector at `address` is protected. CMDWEPROTA has one bit
    /// per sector for sectors 0..31 of the bank, CMDWEPROTB one bit per group
    /// of 8 sectors from sector 32.
    fn protected(self: *const Model, address: Address) bool {
        const sector = self.geometry.sectorInBank(address);
        if (sector < 32) return self.weprot_a >> @intCast(sector) & 1 != 0;
        return self.weprot_b >> @intCast((sector - 32) / 8) & 1 != 0;
    }

    /// Starts a command lasting `ps` and ending with `status`; the FSM sets
    /// the protection back.
    fn complete(self: *Model, cycles: u64, status: u32, ps: u64) void {
        self.status = status;
        self.busy_until = cycles + self.cyclesFor(ps);
        self.weprot_a = all_protected;
        self.weprot_b = all_protected;
    }
};

fn setStatus(call: *Call, status: Status) void {
    call.setReturn(.u16, @intFromEnum(status));
}

/// Compares `length` 32-bit words at `address` with the buffer at `expected`,
/// or with 0xFFFFFFFF when null. On the first mismatch, the status word gets
/// its address, the flash value and the expected value.
fn compare(geometry: device.FlashGeometry, mem: *memory.Memory, address: Address, length: u32, expected: ?Address, status_word: Address) memory.Error!Status {
    if (length == 0) return .success;
    const last = @as(u64, address) + 2 * @as(u64, length) - 1;
    if (!geometry.contains(address) or last >= geometry.end()) return .error_invalid_address;
    for (0..length) |k| {
        const offset: Address = @intCast(2 * k);
        const actual = try mem.read32(address + offset);
        const wanted = if (expected) |buffer| try mem.read32(buffer + offset) else 0xFFFF_FFFF;
        if (actual == wanted) continue;
        try mem.write32(status_word, address + offset);
        try mem.write32(status_word + 2, actual);
        try mem.write32(status_word + 4, wanted);
        return .error_fail;
    }
    return .success;
}

// Tests.

const testing = std.testing;
const Cpu = @import("cpu.zig").Cpu;
const Peripherals = @import("peripherals.zig").Peripherals;

const test_device = &device.f28p65x;
const sector_words = test_device.flash.sector_words;

/// CPU1 address space with the Flash API model, handlers called directly.
const Fixture = struct {
    mem: memory.Memory,
    periph: Peripherals,
    cpu: Cpu,
    model: Model,

    const fmc_base: Address = 0x057000;
    const sector: Address = 0x0C0000;
    const buffer: Address = 0x00A800;

    fn create(arena: std.mem.Allocator) !*Fixture {
        const self = try arena.create(Fixture);
        self.mem = try .init(arena, test_device.regions);
        self.periph = .{};
        try self.periph.attach(&self.mem, arena, &test_device.peripherals);
        self.cpu = .init(&self.mem, 0);
        self.cpu.sp = 0x400;
        self.model = .{ .geometry = test_device.flash, .clocks = &self.periph.clocks, .semaphore = self.periph.flashSemaphore() };
        self.periph.flash_semaphore.owner = .cpu1;
        self.cpu.xar[4] = fmc_base;
        self.cpu.acc = 200;
        try testing.expectEqual(0, try self.invoke(Model.initializeApi));
        return self;
    }

    /// Calls `handler` with the CPU registers as arguments, returns AL.
    fn invoke(self: *Fixture, comptime handler: fn (*Model, *Call) anyerror!void) !u16 {
        const hook: hooks.Hook = .{ .name = "test", .address = 0, .handler = undefined };
        var call: Call = .{ .cpu = &self.cpu, .hook = &hook, .cycles = hooks.default_cycles };
        try handler(&self.model, &call);
        return self.cpu.al();
    }

    fn unprotect(self: *Fixture, weprot_a: u32) !void {
        self.cpu.acc = fmc_base + cmdweprota_offset;
        try self.mem.write32(self.cpu.sp - 4, weprot_a);
        try testing.expectEqual(0, try self.invoke(Model.setupBankSectorEnable));
    }

    fn eraseSector(self: *Fixture) !u16 {
        self.cpu.setAl(@intFromEnum(Command.erase_sector));
        self.cpu.xar[4] = sector;
        return self.invoke(Model.issueAsyncCommandWithAddress);
    }

    fn fsmStatus(self: *Fixture) !u32 {
        _ = try self.invoke(Model.getFsmStatus);
        return self.cpu.acc;
    }
};

test "program without erase ANDs the data into flash, FSM busy for the program time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const fx = try Fixture.create(arena_state.allocator());
    for (0..block_words) |k| {
        const offset: Address = @intCast(k);
        try fx.mem.program16(Fixture.sector + offset, 0x0FF0);
        try fx.mem.write16(Fixture.buffer + offset, 0xA5A5);
    }

    try fx.unprotect(~@as(u32, 1));
    fx.cpu.xar[4] = Fixture.sector;
    fx.cpu.xar[5] = Fixture.buffer;
    fx.cpu.setAl(block_words);
    try testing.expectEqual(@intFromEnum(Status.success), try fx.invoke(Model.issueAutoEcc512ProgrammingCommand));
    for (0..block_words) |k| try testing.expectEqual(0x05A0, try fx.mem.read16(Fixture.sector + @as(Address, @intCast(k))));
    // CPU writes do not reach flash: the model writes it.
    try testing.expectEqual(0, fx.mem.ignored_writes);

    // 4 x 128 bits.
    const duration = fx.model.cyclesFor(4 * program_granule_ps);
    try testing.expect(duration > 0);
    fx.cpu.cycles += duration - 1;
    try testing.expectEqual(@intFromEnum(Status.fsm_busy), try fx.invoke(Model.checkFsmForReady));
    try testing.expectEqual(statcmd_in_progress, try fx.fsmStatus());
    // Second command while busy.
    try testing.expectEqual(@intFromEnum(Status.fsm_busy), try fx.eraseSector());
    fx.cpu.cycles += 1;
    try testing.expectEqual(@intFromEnum(Status.fsm_ready), try fx.invoke(Model.checkFsmForReady));
    try testing.expectEqual(statcmd_done | statcmd_pass, try fx.fsmStatus());

    // Misaligned or crossing a 512-bit block.
    fx.cpu.xar[4] = Fixture.sector + 4;
    fx.cpu.setAl(8);
    try testing.expectEqual(@intFromEnum(Status.error_invalid_address), try fx.invoke(Model.issueAutoEcc512ProgrammingCommand));
    fx.cpu.xar[4] = Fixture.sector + 24;
    fx.cpu.setAl(16);
    try testing.expectEqual(@intFromEnum(Status.error_invalid_address), try fx.invoke(Model.issueAutoEcc512ProgrammingCommand));
}

test "erase: protected sector rejected, protection set back after each command" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const fx = try Fixture.create(arena_state.allocator());
    try fx.mem.program16(Fixture.sector + sector_words - 1, 0x1234);

    try testing.expectEqual(@intFromEnum(Status.success), try fx.eraseSector());
    try testing.expectEqual(statcmd_done | statcmd_fail_weprot, try fx.fsmStatus());
    try testing.expectEqual(0x1234, try fx.mem.read16(Fixture.sector + sector_words - 1));

    try fx.unprotect(~@as(u32, 1));
    try testing.expectEqual(@intFromEnum(Status.success), try fx.eraseSector());
    try testing.expectEqual(statcmd_in_progress, try fx.fsmStatus());
    fx.cpu.cycles += fx.model.cyclesFor(erase_sector_ps);
    try testing.expectEqual(statcmd_done | statcmd_pass, try fx.fsmStatus());
    for (0..sector_words) |k| try testing.expectEqual(0xFFFF, try fx.mem.read16(Fixture.sector + @as(Address, @intCast(k))));

    try testing.expectEqual(all_protected, fx.model.weprot_a);
    try testing.expectEqual(@intFromEnum(Status.success), try fx.eraseSector());
    try testing.expectEqual(statcmd_done | statcmd_fail_weprot, try fx.fsmStatus());

    // Clear status.
    fx.cpu.setAl(@intFromEnum(Command.clear_status));
    try testing.expectEqual(@intFromEnum(Status.success), try fx.invoke(Model.issueAsyncCommand));
    try testing.expectEqual(0, try fx.fsmStatus());
}

test "commands ignored without the flash semaphore" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const fx = try Fixture.create(arena_state.allocator());
    fx.periph.flash_semaphore.owner = .none;
    try fx.mem.program16(Fixture.sector, 0x1234);

    try fx.unprotect(~@as(u32, 1));
    try testing.expectEqual(@intFromEnum(Status.success), try fx.eraseSector());
    try testing.expectEqual(0, try fx.fsmStatus());
    try testing.expectEqual(@intFromEnum(Status.fsm_ready), try fx.invoke(Model.checkFsmForReady));
    try testing.expectEqual(0x1234, try fx.mem.read16(Fixture.sector));
    try testing.expectEqual(1, fx.model.ignored_commands);
}

test "blank check and verify report the first mismatch" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const fx = try Fixture.create(arena_state.allocator());
    const status_word: Address = 0xB000;
    for (0..16) |k| {
        const offset: Address = @intCast(k);
        try fx.mem.program16(Fixture.sector + offset, 0xFFFF);
        try fx.mem.write16(Fixture.buffer + offset, 0xFFFF);
    }
    try fx.mem.program16(Fixture.sector + 7, 0x00FF);

    // Arguments: XAR4, ACC, XAR5, stack.
    fx.cpu.xar[4] = Fixture.sector;
    fx.cpu.acc = 3;
    fx.cpu.xar[5] = status_word;
    try testing.expectEqual(@intFromEnum(Status.success), try fx.invoke(Model.doBlankCheck));
    fx.cpu.acc = 8;
    try testing.expectEqual(@intFromEnum(Status.error_fail), try fx.invoke(Model.doBlankCheck));
    try testing.expectEqual(Fixture.sector + 6, try fx.mem.read32(status_word));
    try testing.expectEqual(0x00FF_FFFF, try fx.mem.read32(status_word + 2));
    try testing.expectEqual(0xFFFF_FFFF, try fx.mem.read32(status_word + 4));

    // The status returned in AL overwrites the length.
    fx.cpu.xar[4] = Fixture.sector;
    fx.cpu.xar[5] = Fixture.buffer;
    try fx.mem.write32(fx.cpu.sp - 4, status_word);
    try fx.mem.write16(Fixture.buffer + 7, 0x00FF);
    fx.cpu.acc = 8;
    try testing.expectEqual(@intFromEnum(Status.success), try fx.invoke(Model.doVerify));
    try fx.mem.write16(Fixture.buffer + 10, 0);
    fx.cpu.acc = 8;
    try testing.expectEqual(@intFromEnum(Status.error_fail), try fx.invoke(Model.doVerify));
    try testing.expectEqual(Fixture.sector + 10, try fx.mem.read32(status_word));
    try testing.expectEqual(0xFFFF_FFFF, try fx.mem.read32(status_word + 2));
    try testing.expectEqual(0xFFFF_0000, try fx.mem.read32(status_word + 4));

    // Outside flash.
    fx.cpu.xar[4] = Fixture.buffer;
    fx.cpu.acc = 8;
    try testing.expectEqual(@intFromEnum(Status.error_invalid_address), try fx.invoke(Model.doVerify));
}

test "initialization checks, library info" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const fx = try Fixture.create(arena_state.allocator());
    fx.cpu.acc = 300;
    try testing.expectEqual(@intFromEnum(Status.error_invalid_hclk_value), try fx.invoke(Model.initializeApi));
    fx.cpu.setAl(5);
    try testing.expectEqual(@intFromEnum(Status.error_invalid_bank), try fx.invoke(Model.setActiveFlashBank));
    fx.cpu.setAl(0);
    try testing.expectEqual(@intFromEnum(Status.success), try fx.invoke(Model.setActiveFlashBank));

    const info: Address = 0xB000;
    fx.cpu.xar[6] = info;
    _ = try fx.invoke(Model.getLibraryInfo);
    try testing.expectEqual(3, try fx.mem.read16(info));
    try testing.expectEqual(2, try fx.mem.read16(info + 2));
    try testing.expectEqual(production_status, try fx.mem.read16(info + 3));
    try testing.expectEqual(low_byte_first, try fx.mem.read16(info + 8));
}

test "flash_program: erases, programs and verifies sector 0 of bank 2" {
    const elf_mod = @import("elf.zig");
    const loader = @import("loader.zig");
    const TimeBase = @import("timebase.zig").TimeBase;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, @embedFile("flash_program_elf"));
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    _ = try loader.load(&mem, &elf);
    var cpu = Cpu.init(&mem, try loader.entryPoint(&elf, .auto, test_device.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;

    // Leftover content, cleared by the erase.
    const sector = Fixture.sector;
    for (0..sector_words) |k| try mem.program16(sector + @as(Address, @intCast(k)), 0x1234);

    var model: Model = .{ .geometry = test_device.flash, .clocks = &periph.clocks, .semaphore = periph.flashSemaphore() };
    var table: hooks.Table = .{};
    const fapi_specs = model.specs();
    try table.addSymbols(arena, &elf, &fapi_specs);
    // Linked by the example: all but calculateEcc, getLibraryInfo, the data and ECC program command.
    try testing.expectEqual(function_count_linked, table.hooks.items.len);
    cpu.attachHooks(&table);

    // flash_result: step, failed, then the Fapi status and FSM status fields.
    const result: Address = @intCast(elf.findSymbol("flash_result").?.value);
    const step_done = 7;
    while (try mem.read16(result) != step_done) {
        try testing.expectEqual(0, try mem.read16(result + 1));
        try testing.expectEqual(.none, try cpu.run(cpu.cycles + 1_000_000));
        try testing.expect(cpu.cycles < 50_000_000);
    }
    try testing.expectEqual(0, try mem.read16(result + 1));
    try testing.expectEqual(statcmd_done | statcmd_pass, try mem.read32(result + 6));
    try testing.expectEqual(statcmd_done | statcmd_pass, try mem.read32(result + 14));
    try testing.expectEqual(0, try mem.read16(result + 20));

    for (0..sector_words) |k| {
        const expected: u16 = if (k < block_words) 0xA500 | @as(u16, @intCast(k)) else 0xFFFF;
        try testing.expectEqual(expected, try mem.read16(sector + @as(Address, @intCast(k))));
    }
    // Erase then program at 200 MHz, the FSM polled until ready.
    try testing.expect(time.nowPs() > erase_sector_ps + 4 * program_granule_ps);
    const ready_hook = table.find(@intCast(elf.findSymbol("Fapi_checkFsmForReady").?.value)).?;
    try testing.expect(table.hooks.items[ready_hook].calls > 100);
    try testing.expectEqual(0, model.ignored_commands);
    try testing.expectEqual(0, mem.ignored_writes);

    // Semaphore released after programming.
    while (periph.flash_semaphore.owner != .none) {
        _ = try cpu.step();
        try testing.expect(cpu.cycles < 50_000_000);
    }
}

const function_count_linked = Model.function_count - 3;
