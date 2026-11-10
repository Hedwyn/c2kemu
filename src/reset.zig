//! Device reset sources and reset cause registers (RESC, RESCCLR, SIMRESET of
//! the CPU system control frame).
//!
//! Firmware relies on resets to recover from faults (watchdog) and on the reset
//! cause to tell a cold start from a recovery, often keeping state in RAM across
//! warm resets. Reset sources (watchdog, SIMRESET writes, the emulator itself)
//! request a reset here; the CPU applies it at the end of the current
//! instruction (`Cpu.reset`), which resets devices and RAM according to the
//! reset kind, then records the cause:
//! * power-on reset (POR): RAM cleared, RESC holds POR only.
//! * warm resets (XRSn, watchdog, NMI watchdog, simulated resets): RAM kept,
//!   the cause is added to the sticky RESC flags.
//!
//! Each reset is published on the trace bus as a pulse of the `cpu.reset`
//! signal, holding the `Cause` code during the first instruction after the reset
//! and 0 otherwise.
//!
//! The boot ROM is not run: it does not move POR and XRSn from RESC to its
//! status word in RAM (address 0x0002), RESC keeps them until firmware clears
//! them. No NMI watchdog model requests NMIWDRS yet.
//!
//! @date: 04.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");
const trace = @import("trace.zig");

/// CPUSYS frame base (CPU1).
pub const cpusys_base: memory.Address = 0x05D300;
/// The controller is attached from SIMRESET (CPUSYS + 0x60) to RESC.
pub const base: memory.Address = cpusys_base + 0x60;
pub const frame_words = Controller.Regs.len;
/// TMR2CLKCTL (CPU Timer2 clock control), inside the controller frame.
pub const tmr2clkctl_offset: mmio.Offset = 0x12;

pub const resc_por = 0x1;
pub const resc_xrsn = 0x2;
pub const resc_wdrsn = 0x4;
pub const resc_nmiwdrsn = 0x8;
pub const resc_simreset_cpu1rsn = 0x400;
pub const resc_simreset_xrsn = 0x800;
/// Live level of the XRSn pin, high outside of resets.
pub const resc_xrsn_pin_status = 0x4000_0000;
/// Cause flags, as cleared through RESCCLR.
pub const resc_causes = 0x0000_0FFF;

pub const simreset_cpu1rsn = 0x1;
pub const simreset_xrsn = 0x2;
pub const simreset_key: mmio.Key = .{ .mask = 0xFFFF_0000, .value = 0xA5A5_0000 };

/// Reset causes, by `cpu.reset` signal code.
pub const Cause = enum(u4) {
    /// Power-on reset.
    por = 1,
    /// External reset pin.
    xrs = 2,
    /// Watchdog reset.
    wdrs = 3,
    /// NMI watchdog reset.
    nmiwdrs = 4,
    /// SIMRESET.CPU1RSn write.
    simreset_cpu1rsn = 5,
    /// SIMRESET.XRSn write.
    simreset_xrsn = 6,

    pub fn kind(self: Cause) mmio.ResetKind {
        return if (self == .por) .power_on else .warm;
    }

    /// RESC flag of the cause.
    pub fn rescFlag(self: Cause) u32 {
        return switch (self) {
            .por => resc_por,
            .xrs => resc_xrsn,
            .wdrs => resc_wdrsn,
            .nmiwdrs => resc_nmiwdrsn,
            .simreset_cpu1rsn => resc_simreset_cpu1rsn,
            .simreset_xrsn => resc_simreset_xrsn,
        };
    }
};

pub const Controller = struct {
    regs: Regs = .init,
    /// Reset requested by a reset source, applied by the CPU at the end of the
    /// current instruction.
    request: ?Cause = null,
    /// Resets applied since the start of the run, the initial power-on excluded.
    reset_count: u32 = 0,
    /// Bus resets are published on, and the `cpu.reset` signal.
    trace: ?*trace.Bus = null,
    reset_signal: trace.SignalId = 0,
    /// `cpu.reset` is high: cleared on the next device advance.
    pulse_high: bool = false,
    /// Owner of TMR2CLKCTL, which lies in this frame but belongs to the CPU
    /// timers: accesses to its word pair, and device resets, are forwarded
    /// there. Without it, TMR2CLKCTL reads 0 and ignores writes.
    timer2_clock_ctl: ?mmio.Device = null,

    // Offsets from SIMRESET.
    pub const Regs = mmio.RegisterFile(&.{
        .{ .name = "SIMRESET", .offset = 0x00, .width = .w32, .key = simreset_key, .write_only = simreset_cpu1rsn | simreset_xrsn },
        .{ .name = "RESCCLR", .offset = 0x14, .width = .w32, .write_only = resc_causes },
        // Starts with the device: power-on reset.
        .{ .name = "RESC", .offset = 0x16, .width = .w32, .reset = resc_por | resc_xrsn_pin_status, .read_only = 0xFFFF_FFFF },
    });

    /// Registers `cpu.reset` on `bus` and publishes resets there.
    pub fn connect(self: *Controller, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        self.reset_signal = try bus.register(gpa, .{ .scope = "cpu", .name = "reset", .width = @bitSizeOf(Cause) });
        self.trace = bus;
    }

    pub fn read(self: *Controller, offset: mmio.Offset, width: mmio.Width) u32 {
        if (self.forwarded(offset)) |device| return device.read(offset - tmr2clkctl_offset, width);
        return self.regs.read(offset, width);
    }

    /// Time only ends the `cpu.reset` pulse, which no register shows.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        _ = offset;
        return false;
    }

    pub fn write(self: *Controller, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        if (self.forwarded(offset)) |device| return device.write(offset - tmr2clkctl_offset, value, width);
        self.regs.write(offset, value, width);
        if (offset == Regs.offsetOf("RESCCLR")) {
            self.regs.set("RESC", self.regs.get("RESC") & ~self.regs.get("RESCCLR"));
            self.regs.set("RESCCLR", 0);
        } else if (offset == Regs.offsetOf("SIMRESET")) {
            const simreset = self.regs.get("SIMRESET");
            self.regs.set("SIMRESET", 0);
            if (simreset & simreset_xrsn != 0) {
                self.requestReset(.simreset_xrsn);
            } else if (simreset & simreset_cpu1rsn != 0) {
                self.requestReset(.simreset_cpu1rsn);
            }
        }
    }

    pub fn tick(self: *Controller, cycles: u64) void {
        _ = cycles;
        if (!self.pulse_high) return;
        self.pulse_high = false;
        if (self.trace) |bus| bus.publish(self.reset_signal, 0);
    }

    pub fn cyclesUntilChange(self: *const Controller) u64 {
        return if (self.pulse_high) 1 else std.math.maxInt(u64);
    }

    /// Device reset hook: drops any pending request. RESC is updated by `record`.
    pub fn reset(self: *Controller, kind: mmio.ResetKind) void {
        self.request = null;
        if (self.timer2_clock_ctl) |device| {
            if (device.vtable.reset) |reset_fn| reset_fn(device.ctx, kind);
        }
    }

    fn forwarded(self: *const Controller, offset: mmio.Offset) ?mmio.Device {
        if (offset != tmr2clkctl_offset and offset != tmr2clkctl_offset + 1) return null;
        return self.timer2_clock_ctl;
    }

    /// Requests a device reset. A power-on reset request wins over a warm one.
    pub fn requestReset(self: *Controller, cause: Cause) void {
        if (self.request == .por) return;
        self.request = cause;
    }

    /// Records a reset that was just applied: RESC flags and `cpu.reset` pulse.
    pub fn record(self: *Controller, cause: Cause) void {
        const resc = switch (cause.kind()) {
            .power_on => resc_xrsn_pin_status,
            .warm => self.regs.get("RESC"),
        };
        self.regs.set("RESC", resc | cause.rescFlag());
        self.reset_count += 1;
        self.pulse_high = true;
        if (self.trace) |bus| bus.publish(self.reset_signal, @intFromEnum(cause));
    }
};

const testing = std.testing;

test "RESC: sticky causes, cleared by RESCCLR, POR replaces them" {
    var ctl: Controller = .{};
    const resc = Controller.Regs.offsetOf("RESC");
    const rescclr = Controller.Regs.offsetOf("RESCCLR");
    try testing.expectEqual(resc_por | resc_xrsn_pin_status, ctl.read(resc, .w32));
    // Read-only.
    ctl.write(resc, 0, .w32);
    try testing.expectEqual(resc_por | resc_xrsn_pin_status, ctl.read(resc, .w32));
    ctl.record(.wdrs);
    try testing.expectEqual(resc_por | resc_wdrsn | resc_xrsn_pin_status, ctl.read(resc, .w32));
    ctl.write(rescclr, resc_por, .w32);
    try testing.expectEqual(resc_wdrsn | resc_xrsn_pin_status, ctl.read(resc, .w32));
    try testing.expectEqual(0, ctl.read(rescclr, .w32));
    ctl.record(.simreset_xrsn);
    try testing.expectEqual(resc_wdrsn | resc_simreset_xrsn | resc_xrsn_pin_status, ctl.read(resc, .w32));
    ctl.record(.por);
    try testing.expectEqual(resc_por | resc_xrsn_pin_status, ctl.read(resc, .w32));
    try testing.expectEqual(3, ctl.reset_count);
}

test "SIMRESET requests a reset only with its key" {
    var ctl: Controller = .{};
    const simreset = Controller.Regs.offsetOf("SIMRESET");
    ctl.write(simreset, simreset_cpu1rsn, .w32);
    try testing.expectEqual(null, ctl.request);
    ctl.write(simreset, simreset_key.value | simreset_cpu1rsn, .w32);
    try testing.expectEqual(.simreset_cpu1rsn, ctl.request);
    ctl.write(simreset, simreset_key.value | simreset_xrsn, .w32);
    try testing.expectEqual(.simreset_xrsn, ctl.request);
    try testing.expectEqual(0, ctl.read(simreset, .w32));
    // POR is not overridden by a warm request.
    ctl.requestReset(.por);
    ctl.requestReset(.wdrs);
    try testing.expectEqual(.por, ctl.request);
    ctl.reset(.power_on);
    try testing.expectEqual(null, ctl.request);
}
