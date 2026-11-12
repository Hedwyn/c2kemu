//! Model of the F28004x Flash API (F021 v1.56, `F021_API_F28004x_FPU32[_EABI]`),
//! the counterpart of `flash_api.zig` for F28004x firmware that erases and
//! programs its own flash.
//!
//! The library's `Fapi_*` functions are hooked (`hooks.zig`) and replaced by
//! the handlers below, which check arguments as the library does and issue
//! commands to the flash state machine model (`flash_fsm.zig`). What differs
//! from the F28P65x v3 library:
//!
//! * programming goes through `Fapi_issueProgrammingCommand`: at most one
//!   128-bit flash row (8 words) per command, data within that row, with a
//!   mode (auto ECC, data only, ECC only, data and ECC);
//! * the library enables every sector of the bank before each command
//!   (`Fapi_setupBankSectorEnable`, no user-facing protection);
//! * `Fapi_getFsmStatus` returns FMSTAT: 0 after a successful command, BUSY
//!   (bit 8) meanwhile;
//! * the library does not check that the FSM is ready before a command: a
//!   command issued while the FSM is busy returns success and is assumed to be
//!   ignored by the FSM (`Model.busy_commands`);
//! * no flash pump semaphore (single-core device).
//!
//! The ROM build of the library (`F021_ROM_API_F28004x_FPU32.lib`, boot ROM
//! entry points) is COFF-only and cannot be linked by EABI firmware.
//!
//! Not modelled: ECC (ECC buffers and `Fapi_EccOnly` commands leave the flash
//! data untouched), OTP programming, bank erase (reported as not available, as
//! by the library), FSM suspend, FMSTAT error bits (commands always pass), the
//! CPU time of blank check and verify.
//!
//! @date: 11.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const memory = @import("memory.zig");
const hooks = @import("hooks.zig");
const flash_fsm = @import("flash_fsm.zig");
const flash_api = @import("flash_api.zig");
const device = @import("device/root.zig");

const Address = memory.Address;
const Call = hooks.Call;
const Status = flash_api.Status;
const Command = flash_api.Command;
const setStatus = flash_api.setStatus;

/// 128-bit flash row: the most one program command writes, in 16-bit words.
pub const row_words = 8;
/// ECC bytes of a row: one per 64 data bits.
pub const row_ecc_bytes = 2;

/// FMSTAT bit set while the FSM runs a command.
pub const fmstat_busy = 0x100;

/// `Fapi_FlashProgrammingCommandsType`.
pub const ProgramMode = enum(u16) {
    auto_ecc_generation = 0,
    data_only = 1,
    ecc_only = 2,
    data_and_ecc = 3,
    _,
};

/// `Fapi_getLibraryInfo` result: 1.56.02, technology type 4, compiled with
/// CGT 18.12.0.
pub const library_info: flash_api.LibraryInfo = .{ .version = .{ 1, 56, 2 }, .technology_type = 4, .compiler_version = 18_012_000 };

pub const Model = struct {
    fsm: flash_fsm.Fsm,
    /// FMC registers base, set by `Fapi_initializeAPI`.
    fmc_base: ?Address = null,
    active_bank: u16 = 0,
    /// Commands issued while the FSM was busy, not executed.
    busy_commands: u32 = 0,

    pub const function_count = 12;

    /// Hooks on every modelled `Fapi_*` function, optional as images only link
    /// the functions they call.
    pub fn specs(self: *Model) [function_count]hooks.Spec {
        return .{
            spec(self, "Fapi_initializeAPI", initializeApi),
            spec(self, "Fapi_setActiveFlashBank", setActiveFlashBank),
            spec(self, "Fapi_setupBankSectorEnable", setupBankSectorEnable),
            spec(self, "Fapi_issueAsyncCommandWithAddress", issueAsyncCommandWithAddress),
            spec(self, "Fapi_issueAsyncCommand", issueAsyncCommand),
            spec(self, "Fapi_issueProgrammingCommand", issueProgrammingCommand),
            spec(self, "Fapi_checkFsmForReady", checkFsmForReady),
            spec(self, "Fapi_getFsmStatus", getFsmStatus),
            spec(self, "Fapi_doBlankCheck", doBlankCheck),
            spec(self, "Fapi_doVerify", doVerify),
            spec(self, "Fapi_flushPipeline", flushPipeline),
            spec(self, "Fapi_getLibraryInfo", getLibraryInfo),
        };
    }

    fn spec(self: *Model, comptime symbol: []const u8, comptime func: fn (*Model, *Call) anyerror!void) hooks.Spec {
        return .{ .symbol = symbol, .handler = .bind(self, func), .optional = true };
    }

    // Fapi_StatusType Fapi_initializeAPI(Fapi_FmcRegistersType *, uint32 u32HclkFrequency /* MHz */)
    // The library derives the FMC wait states from the frequency and checks
    // nothing.
    fn initializeApi(self: *Model, call: *Call) anyerror!void {
        const fmc, _ = try call.args(&.{ .ptr, .u32 });
        self.fmc_base = fmc;
        setStatus(call, .success);
    }

    // Fapi_StatusType Fapi_setActiveFlashBank(Fapi_FlashBankType)
    fn setActiveFlashBank(self: *Model, call: *Call) anyerror!void {
        const bank = (try call.args(&.{.u16}))[0];
        if (bank >= self.fsm.geometry.bank_count) return setStatus(call, .error_invalid_bank);
        self.active_bank = bank;
        setStatus(call, .success);
    }

    // Fapi_StatusType Fapi_setupBankSectorEnable(void): enables every sector,
    // as the library does before each erase/program command.
    fn setupBankSectorEnable(self: *Model, call: *Call) anyerror!void {
        self.fsm.setProtection(0, 0);
        setStatus(call, .success);
    }

    // Fapi_StatusType Fapi_issueAsyncCommandWithAddress(Fapi_FlashStateCommandsType, uint32 *)
    fn issueAsyncCommandWithAddress(self: *Model, call: *Call) anyerror!void {
        const command, const address = try call.args(&.{ .u16, .ptr });
        if (self.fmc_base == null) return setStatus(call, .error_fail);
        switch (@as(Command, @enumFromInt(command))) {
            .erase_sector => {},
            .erase_bank => return setStatus(call, .error_feature_not_available),
            else => return setStatus(call, .error_fail),
        }
        if (!self.fsm.geometry.contains(address)) return setStatus(call, .error_invalid_address);
        if (self.ready(call)) {
            self.fsm.setProtection(0, 0);
            try self.fsm.eraseSector(call.cpu.mem, call.cpu.cycles, address);
        }
        setStatus(call, .success);
    }

    // Fapi_StatusType Fapi_issueAsyncCommand(Fapi_FlashStateCommandsType)
    fn issueAsyncCommand(self: *Model, call: *Call) anyerror!void {
        const command = (try call.args(&.{.u16}))[0];
        if (self.fmc_base == null or @as(Command, @enumFromInt(command)) != .clear_status) return setStatus(call, .error_fail);
        if (self.ready(call)) self.fsm.clearStatus();
        setStatus(call, .success);
    }

    // Fapi_StatusType Fapi_issueProgrammingCommand(uint32 *, uint16 *pu16DataBuffer,
    //     uint16 u16DataBufferSizeInWords, uint16 *pu16EccBuffer, uint16 u16EccBufferSizeInBytes,
    //     Fapi_FlashProgrammingCommandsType)
    fn issueProgrammingCommand(self: *Model, call: *Call) anyerror!void {
        const address, const data, const words, _, const ecc_bytes, const mode_value = try call.args(&.{ .ptr, .ptr, .u16, .ptr, .u16, .u16 });
        if (self.fmc_base == null) return setStatus(call, .error_fail);
        const mode: ProgramMode = @enumFromInt(mode_value);
        // The library checks lengths in bytes, against the 16-byte row.
        const offset_bytes = address % row_words * 2;
        const data_bytes = @as(u32, words) * 2;
        switch (mode) {
            .auto_ecc_generation, .data_only, .ecc_only, .data_and_ecc => {},
            _ => return setStatus(call, .error_fail),
        }
        if (mode != .ecc_only and (data_bytes == 0 or offset_bytes + data_bytes > 2 * row_words)) return setStatus(call, .error_async_incorrect_data_buffer_length);
        if ((mode == .ecc_only or mode == .data_and_ecc) and (ecc_bytes == 0 or offset_bytes / 8 + ecc_bytes > row_ecc_bytes)) return setStatus(call, .error_async_incorrect_ecc_buffer_length);
        // As in the library: only checked for data lengths that are not a
        // multiple of 64 bits.
        if (mode == .data_and_ecc and data_bytes % 8 != 0 and ecc_bytes != data_bytes / 8) return setStatus(call, .error_async_data_ecc_buffer_length_mismatch);
        // OTP programming is not modelled.
        if (!self.fsm.geometry.contains(address)) return setStatus(call, .error_invalid_address);
        if (self.ready(call)) {
            self.fsm.setProtection(0, 0);
            const data_words: u16 = if (mode == .ecc_only) 0 else words;
            try self.fsm.program(call.cpu.mem, call.cpu.cycles, address, data, data_words);
        }
        setStatus(call, .success);
    }

    /// Whether the FSM takes a command now, counting the ones issued while
    /// it is busy.
    fn ready(self: *Model, call: *const Call) bool {
        if (!self.fsm.busy(call.cpu.cycles)) return true;
        self.busy_commands += 1;
        return false;
    }

    // Fapi_StatusType Fapi_checkFsmForReady(void)
    fn checkFsmForReady(self: *Model, call: *Call) anyerror!void {
        setStatus(call, if (self.fsm.busy(call.cpu.cycles)) .fsm_busy else .fsm_ready);
    }

    // Fapi_FlashStatusType Fapi_getFsmStatus(void): FMSTAT.
    fn getFsmStatus(self: *Model, call: *Call) anyerror!void {
        call.setReturn(.u32, if (self.fsm.busy(call.cpu.cycles)) fmstat_busy else 0);
    }

    // Fapi_StatusType Fapi_doBlankCheck(uint32 *, uint32 u32Length /* 32-bit words */, Fapi_FlashStatusWordType *)
    fn doBlankCheck(self: *Model, call: *Call) anyerror!void {
        const address, const length, const status_word = try call.args(&.{ .ptr, .u32, .ptr });
        setStatus(call, try flash_api.compare(self.fsm.geometry, call.cpu.mem, address, length, null, status_word));
    }

    // Fapi_StatusType Fapi_doVerify(uint32 *, uint32 u32Length /* 32-bit words */, uint32 *pu32CheckValueBuffer,
    //     Fapi_FlashStatusWordType *)
    fn doVerify(self: *Model, call: *Call) anyerror!void {
        const address, const length, const expected, const status_word = try call.args(&.{ .ptr, .u32, .ptr, .ptr });
        setStatus(call, try flash_api.compare(self.fsm.geometry, call.cpu.mem, address, length, expected, status_word));
    }

    // void Fapi_flushPipeline(void): flash reads are not buffered.
    fn flushPipeline(_: *Model, _: *Call) anyerror!void {}

    // Fapi_LibraryInfoType Fapi_getLibraryInfo(void)
    fn getLibraryInfo(_: *Model, call: *Call) anyerror!void {
        try flash_api.writeLibraryInfo(call, library_info);
    }
};

// Tests.

const testing = std.testing;
const Cpu = @import("cpu.zig").Cpu;
const Peripherals = @import("peripherals.zig").Peripherals;

/// Devices whose firmware links this library.
const test_devices = blk: {
    var list: []const *const device.Device = &.{};
    for (device.all) |dev| {
        if (dev.flash_api == .f28004x_f021) list = list ++ .{dev};
    }
    break :blk list;
};

/// The device's address space with the Flash API model, handlers called
/// directly.
const Fixture = struct {
    dev: *const device.Device,
    mem: memory.Memory,
    periph: Peripherals,
    cpu: Cpu,
    model: Model,
    /// Last sector of the last bank, outside the boot sector.
    sector: Address,

    /// F021_CPU0_BASE_ADDRESS.
    const fmc_base: Address = 0x05F800;
    /// RAMLS5.
    const buffer: Address = 0x00A800;

    fn create(arena: std.mem.Allocator, dev: *const device.Device) !*Fixture {
        const self = try arena.create(Fixture);
        self.dev = dev;
        self.sector = @intCast(dev.flash.end() - dev.flash.sector_words);
        self.mem = try .init(arena, dev.regions);
        self.periph = .{};
        try self.periph.attach(&self.mem, arena, &dev.peripherals);
        self.cpu = .init(&self.mem, 0);
        self.cpu.sp = 0x400;
        self.model = .{ .fsm = .init(dev, &self.periph.clocks, self.periph.flashSemaphore()) };
        self.cpu.xar[4] = fmc_base;
        self.cpu.acc = 100;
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

    fn eraseSector(self: *Fixture) !u16 {
        self.cpu.setAl(@intFromEnum(Command.erase_sector));
        self.cpu.xar[4] = self.sector;
        return self.invoke(Model.issueAsyncCommandWithAddress);
    }

    /// `Fapi_issueProgrammingCommand(address, buffer, words, NULL, ecc_bytes, mode)`.
    fn program(self: *Fixture, address: Address, words: u16, ecc_bytes: u16, mode: ProgramMode) !u16 {
        self.cpu.xar[4] = address;
        self.cpu.xar[5] = buffer;
        self.cpu.setAl(words);
        self.cpu.setAh(ecc_bytes);
        // Stack arguments: ECC buffer (32-bit), then the mode.
        try self.mem.write32(self.cpu.sp - 4, 0);
        try self.mem.write16(self.cpu.sp - 5, @intFromEnum(mode));
        return self.invoke(Model.issueProgrammingCommand);
    }

    fn fsmStatus(self: *Fixture) !u32 {
        _ = try self.invoke(Model.getFsmStatus);
        return self.cpu.acc;
    }
};

test "erase then program rows: flash content, FMSTAT, busy for the device's durations" {
    for (test_devices) |dev| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const fx = try Fixture.create(arena_state.allocator(), dev);
        try fx.mem.program16(fx.sector + dev.flash.sector_words - 1, 0x1234);
        for (0..row_words) |k| try fx.mem.write16(Fixture.buffer + @as(Address, @intCast(k)), 0xA5A5);

        // No sector to enable first: the library enables them all.
        try testing.expectEqual(@intFromEnum(Status.success), try fx.eraseSector());
        try testing.expectEqual(fmstat_busy, try fx.fsmStatus());
        try testing.expectEqual(0xFFFF, try fx.mem.read16(fx.sector + dev.flash.sector_words - 1));
        const erase_cycles = fx.model.fsm.cyclesFor(dev.flash_timing.erase_sector_ps);
        fx.cpu.cycles = erase_cycles - 1;
        try testing.expectEqual(@intFromEnum(Status.fsm_busy), try fx.invoke(Model.checkFsmForReady));
        fx.cpu.cycles = erase_cycles;
        try testing.expectEqual(@intFromEnum(Status.fsm_ready), try fx.invoke(Model.checkFsmForReady));
        try testing.expectEqual(0, try fx.fsmStatus());

        // Full row, then half a row at its second 64 bits over 0x0FF0: AND.
        try testing.expectEqual(@intFromEnum(Status.success), try fx.program(fx.sector, row_words, 0, .auto_ecc_generation));
        try testing.expectEqual(0xA5A5, try fx.mem.read16(fx.sector + row_words - 1));
        try testing.expectEqual(0xFFFF, try fx.mem.read16(fx.sector + row_words));
        try testing.expectEqual(fx.model.fsm.cyclesFor(dev.flash_timing.program_granule_ps), fx.model.fsm.busy_until - erase_cycles);
        // Issued while busy: success, but not executed.
        try testing.expectEqual(@intFromEnum(Status.success), try fx.program(fx.sector + row_words, row_words, 0, .data_only));
        try testing.expectEqual(0xFFFF, try fx.mem.read16(fx.sector + row_words));
        try testing.expectEqual(1, fx.model.busy_commands);

        fx.cpu.cycles = fx.model.fsm.busy_until;
        try fx.mem.program16(fx.sector + row_words + 4, 0x0FF0);
        try testing.expectEqual(@intFromEnum(Status.success), try fx.program(fx.sector + row_words + 4, 4, 0, .data_only));
        try testing.expectEqual(0x05A0, try fx.mem.read16(fx.sector + row_words + 4));
        try testing.expectEqual(0xFFFF, try fx.mem.read16(fx.sector + row_words + 3));
        try testing.expectEqual(0, fx.mem.ignored_writes);
    }
}

test "program argument checks" {
    for (test_devices) |dev| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const fx = try Fixture.create(arena_state.allocator(), dev);
        const s = fx.sector;
        const data_length: u16 = @intFromEnum(Status.error_async_incorrect_data_buffer_length);
        const ecc_length: u16 = @intFromEnum(Status.error_async_incorrect_ecc_buffer_length);
        // Data beyond the 128-bit row, or empty.
        try testing.expectEqual(data_length, try fx.program(s, row_words + 1, 0, .data_only));
        try testing.expectEqual(data_length, try fx.program(s + 2, row_words, 0, .auto_ecc_generation));
        try testing.expectEqual(data_length, try fx.program(s, 0, 0, .data_only));
        // ECC length: one byte per 64 bits of the row.
        try testing.expectEqual(ecc_length, try fx.program(s, row_words, 0, .data_and_ecc));
        try testing.expectEqual(ecc_length, try fx.program(s + 4, 0, 2, .ecc_only));
        try testing.expectEqual(@intFromEnum(Status.error_async_data_ecc_buffer_length_mismatch), try fx.program(s, 2, 2, .data_and_ecc));
        // Outside flash (OTP), unknown mode.
        try testing.expectEqual(@intFromEnum(Status.error_invalid_address), try fx.program(0x078000, row_words, 0, .data_only));
        try testing.expectEqual(@intFromEnum(Status.error_fail), try fx.program(s, row_words, 0, @enumFromInt(4)));
        try testing.expect(!fx.model.fsm.busy(fx.cpu.cycles));

        // ECC only: data untouched.
        try fx.mem.program16(s, 0x1234);
        try testing.expectEqual(@intFromEnum(Status.success), try fx.program(s, 0, 2, .ecc_only));
        try testing.expectEqual(0x1234, try fx.mem.read16(s));
        try testing.expectEqual(@intFromEnum(Status.success), try fx.program(s, row_words, 2, .data_and_ecc));
    }
}

test "commands, banks, library info" {
    for (test_devices) |dev| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const fx = try Fixture.create(arena_state.allocator(), dev);
        fx.cpu.setAl(@intFromEnum(Command.erase_bank));
        fx.cpu.xar[4] = fx.sector;
        try testing.expectEqual(@intFromEnum(Status.error_feature_not_available), try fx.invoke(Model.issueAsyncCommandWithAddress));
        fx.cpu.setAl(@intFromEnum(Command.clear_status));
        try testing.expectEqual(@intFromEnum(Status.success), try fx.invoke(Model.issueAsyncCommand));
        try testing.expectEqual(@intFromEnum(Status.success), try fx.invoke(Model.setupBankSectorEnable));

        fx.cpu.setAl(dev.flash.bank_count);
        try testing.expectEqual(@intFromEnum(Status.error_invalid_bank), try fx.invoke(Model.setActiveFlashBank));
        fx.cpu.setAl(dev.flash.bank_count - 1);
        try testing.expectEqual(@intFromEnum(Status.success), try fx.invoke(Model.setActiveFlashBank));

        const info: Address = 0xB000;
        fx.cpu.xar[6] = info;
        _ = try fx.invoke(Model.getLibraryInfo);
        try testing.expectEqual(1, try fx.mem.read16(info));
        try testing.expectEqual(56, try fx.mem.read16(info + 1));
        try testing.expectEqual(flash_api.production_status, try fx.mem.read16(info + 3));
        try testing.expectEqual(flash_api.low_byte_first, try fx.mem.read16(info + 8));
    }
}

test "flash_program (F28004x build): erases, programs and verifies sector 0 of bank 1" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try @import("elf.zig").Elf.parse(arena, @embedFile("flash_program_f28004x_elf"));
    try expectFlashProgramRun(arena, &elf);
}

/// Runs the F28004x `flash_program` image to its last step, Flash API hooked,
/// and checks the erased and programmed sector.
fn expectFlashProgramRun(arena: std.mem.Allocator, elf: *@import("elf.zig").Elf) !void {
    const test_device = &device.f280049;
    const sector_words = test_device.flash.sector_words;
    const block_words = 32;
    const loader = @import("loader.zig");
    const TimeBase = @import("timebase.zig").TimeBase;

    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    // LAUNCHXL-F280049C crystal.
    periph.clocks.xtal_hz = 20_000_000;
    _ = try loader.load(&mem, elf);
    var cpu = Cpu.init(&mem, try loader.entryPoint(elf, .auto, test_device.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    var time: TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;

    // Leftover content, cleared by the erase.
    const sector = test_device.flash.start + test_device.flash.bankWords();
    for (0..sector_words) |k| try mem.program16(sector + @as(Address, @intCast(k)), 0x1234);

    var model: Model = .{ .fsm = .init(test_device, &periph.clocks, periph.flashSemaphore()) };
    var table: hooks.Table = .{};
    const fapi_specs = model.specs();
    try table.addSymbols(arena, elf, &fapi_specs);
    // All but Fapi_getLibraryInfo.
    try testing.expectEqual(Model.function_count - 1, table.hooks.items.len);
    try table.add(arena, .{ .name = "Device_cal", .address = test_device.device_cal, .handler = hooks.return_at_once });
    cpu.attachHooks(&table);

    // flash_result: step, failed, then the Fapi status and FSM status fields.
    const result: Address = @intCast(elf.findSymbol("flash_result").?.value);
    const step_done = 7;
    while (try mem.read16(result) != step_done) {
        try testing.expectEqual(0, try mem.read16(result + 1));
        try testing.expectEqual(.none, try cpu.run(cpu.cycles + 1_000_000));
        try testing.expect(cpu.cycles < 20_000_000);
    }
    try testing.expectEqual(0, try mem.read16(result + 1));
    // FMSTAT after erase and after the last program command.
    try testing.expectEqual(0, try mem.read32(result + 6));
    try testing.expectEqual(0, try mem.read32(result + 14));
    try testing.expectEqual(0, try mem.read16(result + 20));

    for (0..sector_words) |k| {
        const expected: u16 = if (k < block_words) 0xA500 | @as(u16, @intCast(k)) else 0xFFFF;
        try testing.expectEqual(expected, try mem.read16(sector + @as(Address, @intCast(k))));
    }
    // Erase then 4 row programs at 100 MHz, the FSM polled until ready.
    try testing.expectEqual(100_000_000, periph.clocks.sysclkHz());
    try testing.expect(time.nowPs() > test_device.flash_timing.erase_sector_ps + 4 * test_device.flash_timing.program_granule_ps);
    try testing.expectEqual(0, model.busy_commands);
    try testing.expectEqual(0, mem.ignored_writes);
}

test "flash_program (F28004x COFF build): runs to its end as the EABI build" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try @import("coff.zig").parse(arena, @embedFile("flash_program_f28004x_coff"));
    try expectFlashProgramRun(arena, &elf);
}

test "flash_program (F28004x COFF build): hooks install by C name" {
    const test_device = &device.f280049;
    const coff = @import("coff.zig");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try coff.parse(arena, @embedFile("flash_program_f28004x_coff"));
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    var model: Model = .{ .fsm = .init(test_device, &periph.clocks, periph.flashSemaphore()) };
    var table: hooks.Table = .{};
    const fapi_specs = model.specs();
    try table.addSymbols(arena, &elf, &fapi_specs);
    // All but Fapi_getLibraryInfo, at the address of their `_`-prefixed COFF symbol.
    try testing.expectEqual(Model.function_count - 1, table.hooks.items.len);
    for (table.hooks.items) |hook| {
        try testing.expectEqual('_', elf.findSymbol(hook.name).?.name[0]);
        try testing.expectEqual(elf.findSymbol(hook.name).?.value, hook.address);
    }
}
