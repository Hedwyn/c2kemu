//! TI OTP: the factory-programmed block of the device, holding the ADC trims
//! that drivers copy into the converters, and the `Device_cal` routine that
//! does the same.
//!
//! Without it, a driver reading its trims finds erased words, and a call into
//! the OTP code runs into erased memory. The OTP region is read-only memory
//! filled at start with representative trims (`Trims`, not those of a given
//! silicon), which a board file may override. TI's code is not emulated:
//! `Device_cal` is a hooked function (`hooks.zig`) writing the ADC trim
//! registers as the routine does, and execution reaching any other address of
//! the region stops with `error.TiOtpRoutineNotModelled`.
//!
//! @date: 26.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const memory = @import("memory.zig");
const hooks = @import("hooks.zig");

const Address = memory.Address;

/// ADC modules with trims in the OTP (ADCA to ADCC).
pub const adc_count = 3;

/// Where the trims sit in the OTP of a device, and what they are used for.
pub const Layout = struct {
    /// Word holding `key` on a trimmed device; drivers and `Device_cal` skip
    /// the INL trims otherwise.
    key_address: Address,
    key: u16,
    /// Offset trim of ADCA, one word per module `stride` words apart: the
    /// trim for the internal 3.3 V reference in the upper byte, for the
    /// other references in the lower byte. Older driver releases read the
    /// same words at `legacy_offset_address`, on the parts whose OTP reaches it.
    offset_address: Address,
    legacy_offset_address: ?Address = null,
    /// INL trim of ADCA: four words copied to `INLTRIM2` and `INLTRIM3` (most
    /// significant word first), `stride` words apart for the next module.
    inl_address: Address,
    stride: Address = 6,
};

/// Trims of one ADC module.
pub const AdcTrims = struct {
    /// Offset trim word, see `Layout.offset_address`.
    offset: u16,
    /// Values of the `INLTRIM2` and `INLTRIM3` registers.
    inl2: u32,
    inl3: u32,
};

/// Contents of the OTP words that are modelled.
pub const Trims = struct {
    key: u16,
    adc: [adc_count]AdcTrims,

    /// Representative values: the key of a trimmed device and arbitrary
    /// non-zero trims, different for each module.
    pub fn factory(layout: Layout) Trims {
        return .{
            .key = layout.key,
            .adc = .{
                .{ .offset = 0x1C0E, .inl2 = 0x0003_0001, .inl3 = 0x0002_0004 },
                .{ .offset = 0x1D0F, .inl2 = 0x0004_0002, .inl3 = 0x0001_0003 },
                .{ .offset = 0x1B0D, .inl2 = 0x0002_0003, .inl3 = 0x0003_0002 },
            },
        };
    }
};

/// Board file overrides of the trims (`[otp]`).
pub const Overrides = struct {
    key: ?u16 = null,
    offset: [adc_count]?u16 = @splat(null),
    inl2: [adc_count]?u32 = @splat(null),
    inl3: [adc_count]?u32 = @splat(null),

    pub fn apply(self: Overrides, trims: Trims) Trims {
        var result = trims;
        if (self.key) |key| result.key = key;
        for (&result.adc, self.offset, self.inl2, self.inl3) |*adc, offset, inl2, inl3| {
            if (offset) |value| adc.offset = value;
            if (inl2) |value| adc.inl2 = value;
            if (inl3) |value| adc.inl3 = value;
        }
        return result;
    }
};

/// Writes `trims` into the OTP of `layout`, bypassing the read-only region.
pub fn program(mem: *memory.Memory, layout: Layout, trims: Trims) memory.Error!void {
    try mem.program16(layout.key_address, trims.key);
    for (trims.adc, 0..) |adc, module| {
        const step: Address = @intCast(module * layout.stride);
        try mem.program16(layout.offset_address + step, adc.offset);
        if (layout.legacy_offset_address) |legacy| try mem.program16(legacy + step, adc.offset);
        const inl = layout.inl_address + step;
        try mem.program16(inl, @truncate(adc.inl2 >> 16));
        try mem.program16(inl + 1, @truncate(adc.inl2));
        try mem.program16(inl + 2, @truncate(adc.inl3 >> 16));
        try mem.program16(inl + 3, @truncate(adc.inl3));
    }
}

/// The TI OTP region of `regions`, if any.
pub fn region(regions: []const memory.Region) ?memory.Region {
    for (regions) |entry| {
        if (std.mem.eql(u8, entry.name, "TI_OTP")) return entry;
    }
    return null;
}

/// Offsets of the ADC trim registers in the module frame.
const offset_trim_register = 0x3B;
const inl2_register = 0x72;
const inl3_register = 0x74;

/// Behaviour of `Device_cal`: loads the trims of every ADC module from the OTP
/// into the module registers, as the routine does after reset (internal 3.3 V
/// reference, the reset state of the reference selection). The INL trims are
/// only loaded on a trimmed device (key present).
pub const DeviceCal = struct {
    layout: Layout,
    /// Base addresses of the ADC modules, in trim order.
    adc_bases: []const Address,

    pub fn handler(self: *DeviceCal) hooks.Handler {
        return .bind(self, call);
    }

    fn call(self: *DeviceCal, call_info: *hooks.Call) anyerror!void {
        const mem = call_info.cpu.mem;
        const layout = self.layout;
        const trimmed = try mem.read16(layout.key_address) == layout.key;
        for (self.adc_bases[0..@min(self.adc_bases.len, adc_count)], 0..) |base, module| {
            const step: Address = @intCast(module * layout.stride);
            const offset = try mem.read16(layout.offset_address + step);
            try mem.write16(base + offset_trim_register, (offset >> 8) & 0xFF);
            if (!trimmed) continue;
            const inl = layout.inl_address + step;
            const inl2 = @as(u32, try mem.read16(inl)) << 16 | try mem.read16(inl + 1);
            const inl3 = @as(u32, try mem.read16(inl + 2)) << 16 | try mem.read16(inl + 3);
            try mem.write32(base + inl2_register, inl2);
            try mem.write32(base + inl3_register, inl3);
        }
    }
};

// Tests.

const testing = std.testing;

const test_layout: Layout = .{
    .key_address = 0x70280,
    .key = 0x7700,
    .offset_address = 0x70194,
    .legacy_offset_address = 0x70594,
    .inl_address = 0x701BF,
};

test "program: trims land at the driver's addresses, overrides apply" {
    const regions = [_]memory.Region{memory.mapRegion("TI_OTP", 0x70000, 0x800, .otp)};
    var mem: memory.Memory = try .init(testing.allocator, &regions);
    defer mem.deinit(testing.allocator);
    const overrides: Overrides = .{ .offset = .{ null, 0x1234, null }, .inl3 = .{ null, null, 0xAABB_CCDD } };
    try program(&mem, test_layout, overrides.apply(.factory(test_layout)));
    try testing.expectEqual(0x7700, try mem.read16(0x70280));
    try testing.expectEqual(0x1C0E, try mem.read16(0x70194));
    try testing.expectEqual(0x1234, try mem.read16(0x70194 + 6));
    try testing.expectEqual(0x1234, try mem.read16(0x70594 + 6));
    try testing.expectEqual(0x0003, try mem.read16(0x701BF));
    try testing.expectEqual(0x0001, try mem.read16(0x701C0));
    try testing.expectEqual(0xAABB, try mem.read16(0x701BF + 12 + 2));
    try testing.expectEqual(0xCCDD, try mem.read16(0x701BF + 12 + 3));
}

test "every device layout fits the OTP of its device" {
    const device_table = @import("device/root.zig").all;
    for (device_table) |device| {
        const layout = device.ti_otp orelse continue;
        var mem: memory.Memory = try .init(testing.allocator, device.regions);
        defer mem.deinit(testing.allocator);
        program(&mem, layout, .factory(layout)) catch |err| {
            std.debug.print("{s}: TI OTP layout faults at 0x{x:0>6} ({t})\n", .{ device.name, mem.fault_address, err });
            return err;
        };
        try testing.expect(region(device.regions).?.contains(device.device_cal));
    }
}

test "legacy ADC trim read does not fault on any device" {
    const device_table = @import("device/root.zig").all;
    for (device_table) |device| {
        if (device.ti_otp == null) continue;
        var mem: memory.Memory = try .init(testing.allocator, device.regions);
        defer mem.deinit(testing.allocator);
        try program(&mem, device.ti_otp.?, .factory(device.ti_otp.?));
        var addr: Address = 0x070594;
        while (addr <= 0x0705A0) : (addr += 1) _ = try mem.read16(addr);
    }
}

test "region finds the TI OTP" {
    const regions = [_]memory.Region{
        memory.mapRegion("RAMM0", 0, 0x400, .ram),
        memory.mapRegion("TI_OTP", 0x70000, 0x800, .otp),
    };
    try testing.expectEqual(0x70000, region(&regions).?.start);
    try testing.expectEqual(null, region(regions[0..1]));
}

const cpu_mod = @import("cpu.zig");

const call_regions = [_]memory.Region{
    memory.mapRegion("RAMSTACK", 0x400, 0x400, .ram),
    memory.mapRegion("PERIPH", 0x7000, 0x1000, .peripheral),
    memory.mapRegion("RAM", 0x8000, 0x1000, .ram),
    memory.mapRegion("TI_OTP", 0x70000, 0x800, .otp),
};

/// Memory with a TI OTP at 0x70000, one peripheral frame standing for an ADC
/// at 0x7000 (plain storage) and `LCR #target ; NOP` at 0x8000.
fn callRig(arena: std.mem.Allocator, target: Address) !memory.Memory {
    var mem: memory.Memory = try .init(arena, &call_regions);
    try mem.write16(0x8000, 0x7640 | @as(u16, @intCast(target >> 16)));
    try mem.write16(0x8001, @truncate(target));
    try mem.write16(0x8002, 0x7700);
    return mem;
}

test "Device_cal loads the trims into the ADC registers, INL only with the key" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ true, false }) |trimmed| {
        var mem = try callRig(arena, 0x70282);
        try program(&mem, test_layout, (Overrides{ .key = if (trimmed) null else 0xFFFF }).apply(.factory(test_layout)));
        var cpu: cpu_mod.Cpu = .init(&mem, 0x8000);
        cpu.ti_otp_region = region(&call_regions);
        var device_cal: DeviceCal = .{ .layout = test_layout, .adc_bases = &.{0x7000} };
        var table: hooks.Table = .{};
        try table.add(arena, .{ .name = "Device_cal", .address = 0x70282, .handler = device_cal.handler() });
        cpu.attachHooks(&table);
        _ = try cpu.step();
        _ = try cpu.step();
        try testing.expectEqual(0x8002, cpu.pc);
        try testing.expectEqual(1, table.hooks.items[0].calls);
        try testing.expectEqual(0x1C, try mem.read16(0x7000 + 0x3B));
        try testing.expectEqual(@as(u32, if (trimmed) 0x0003_0001 else 0), try mem.read32(0x7000 + 0x72));
        try testing.expectEqual(@as(u32, if (trimmed) 0x0002_0004 else 0), try mem.read32(0x7000 + 0x74));
    }
}

test "execution in an unhooked TI OTP address fails" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var mem = try callRig(arena, 0x70300);
    var cpu: cpu_mod.Cpu = .init(&mem, 0x8000);
    cpu.ti_otp_region = region(&call_regions);
    var table: hooks.Table = .{};
    try table.add(arena, .{ .name = "Device_cal", .address = 0x70282, .handler = hooks.return_at_once });
    cpu.attachHooks(&table);
    _ = try cpu.step();
    try testing.expectEqual(0x70300, cpu.pc);
    try testing.expectError(error.TiOtpRoutineNotModelled, cpu.step());
    try testing.expectEqual(0x70300, cpu.pc);
}
