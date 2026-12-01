//! Register map of the emulated peripherals, for debugger views: which
//! instances the device has, at which address, and the register tables the
//! models use (name, offset, width, reset value, access masks).
//!
//! Only the peripherals built on a plain register table are listed (ePWM,
//! CPU timers, DCC, NMI, I2C, SPI, FSI, MCAN); the others (clocks, watchdog,
//! flash, reset, PIE, GPIO, ADC, CMPSS, DAC, DCAN) have no table reachable by
//! address yet.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("../mmio.zig");
const device = @import("../device/root.zig");
const epwm = @import("../epwm.zig");
const cpu_timers = @import("../cpu_timers.zig");
const dcc = @import("../dcc.zig");
const nmi = @import("../nmi.zig");
const spi = @import("../spi.zig");
const fsi = @import("../fsi.zig");
const i2c = @import("../vbus/i2c/controller.zig");
const can = @import("../vbus/can/controller.zig");

pub const Group = struct {
    /// Kind of peripheral (`EPWM`, `SPI`...).
    peripheral: []const u8,
    /// Instance name (`EPWM1`, `SPIA`).
    instance: []const u8,
    /// Word address of the register frame.
    base: u32,
    registers: []const mmio.Register,
};

fn listInstances(arena: std.mem.Allocator, out: *std.ArrayList(Group), peripheral: []const u8, instances: []const device.Instance, registers: []const mmio.Register) !void {
    for (instances) |entry| try out.append(arena, .{ .peripheral = peripheral, .instance = entry.name, .base = entry.base, .registers = registers });
}

/// The groups of `set`, in the order of the device description. Names are allocated in `arena`.
pub fn groups(arena: std.mem.Allocator, set: *const device.PeripheralSet) std.mem.Allocator.Error![]const Group {
    var out: std.ArrayList(Group) = .empty;
    try listInstances(arena, &out, "EPWM", set.epwm.modules, &epwm.Regs.registers);
    for (set.cpu_timers, 0..) |base, index| try out.append(arena, .{
        .peripheral = "CPUTIMER",
        .instance = try std.fmt.allocPrint(arena, "TIMER{d}", .{index}),
        .base = base,
        .registers = &cpu_timers.CpuTimer.Regs.registers,
    });
    for (set.dccs, 0..) |base, index| try out.append(arena, .{
        .peripheral = "DCC",
        .instance = try std.fmt.allocPrint(arena, "DCC{d}", .{index}),
        .base = base,
        .registers = &dcc.Dcc.Regs.registers,
    });
    try out.append(arena, .{ .peripheral = "NMI", .instance = "NMI", .base = nmi.base, .registers = &nmi.Nmi.Regs.registers });
    try listInstances(arena, &out, "I2C", set.i2c, &i2c.Controller.Regs.registers);
    try listInstances(arena, &out, "SPI", set.spi, &spi.Spi.Regs.registers);
    try listInstances(arena, &out, "FSITX", set.fsi_tx, &fsi.Tx.Regs.registers);
    try listInstances(arena, &out, "FSIRX", set.fsi_rx, &fsi.Rx.Regs.registers);
    try listInstances(arena, &out, "MCAN", set.mcan, &can.Controller.Regs.registers);
    return out.items;
}

/// The group named `instance` (case-insensitive).
pub fn find(list: []const Group, instance: []const u8) ?Group {
    for (list) |group| if (std.ascii.eqlIgnoreCase(group.instance, instance)) return group;
    return null;
}

const testing = std.testing;

test "groups lists the instances of the F28P65x with their tables" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const list = try groups(arena_state.allocator(), &device.f28p65x.peripherals);
    const pwm = find(list, "epwm1").?;
    try testing.expectEqualStrings("EPWM", pwm.peripheral);
    try testing.expect(pwm.registers.len > 20);
    try testing.expect(find(list, "SPIA") != null);
    try testing.expect(find(list, "TIMER2") != null);
    try testing.expect(find(list, "nothing") == null);
    for (list) |group| try testing.expect(group.registers.len > 0);
}
