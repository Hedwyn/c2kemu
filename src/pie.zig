//! Peripheral interrupt expansion (PIE): multiplexes the peripheral interrupt
//! sources onto the 12 CPU interrupt lines INT1 to INT12, and holds the
//! interrupt vector table.
//!
//! Sources are arranged in 12 groups of 16 channels. A rising edge on a source
//! line latches its flag (PIEIFRx.y). A group with a flag both set and enabled
//! (PIEIERx.y) and its PIEACKx bit clear requests CPU interrupt INTx (IFR bit
//! x - 1) and sets PIEACKx: further requests of the group are held until
//! firmware clears PIEACKx by writing 1 to it. When the CPU fetches the vector
//! of INTx (`acknowledge`), the highest-priority flag set and enabled in the
//! group (lowest channel number) is cleared and its vector used.
//!
//! INT13, INT14, DLOGINT and RTOSINT do not go through the PIE groups: their
//! sources (`CpuLine`) request the CPU directly. Requests are collected by the
//! CPU after an instruction during which a device ran or was accessed
//! (`takeRequests`); a request posted by a device access the memory does not
//! count as activity (a read with side effects) flags it itself (`mem`).
//!
//! The vector table (0x0D00 to 0x0EFF) holds the 32 CPU vectors, then the
//! vectors of channels 1 to 8 of every group, then those of channels 9 to 16.
//! It is cleared by any device reset, like the PIE registers. EALLOW protection
//! of the table is not modelled.
//!
//! Which peripheral source drives which channel differs between devices: the
//! device descriptor lists the routes of the sources that have a model
//! (`Route`).
//!
//! The group requests are published on the trace bus as `pie.INT1` to
//! `pie.INT12`: 1 from the request sent to the CPU until its vector fetch.
//!
//! @date: 11.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const memory = @import("memory.zig");
const trace = @import("trace.zig");

const Address = memory.Address;

/// PIECTRL, the first register of the frame. Same address on every device.
pub const base: Address = 0x000CE0;
pub const vector_table: Address = 0x000D00;
/// Words of the control registers (0x0CE0 to 0x0CFF), then of the vector table.
const control_words = vector_table - base;
const table_words = 0x200;
pub const frame_words = control_words + table_words;

pub const group_count = 12;
pub const channel_count = 16;

/// Vector of PIE channel 1.1, after the 32 CPU vectors.
const first_channel_vector = 32;
/// Vector of PIE channel 1.9: channels 9 to 16 follow the first half.
const second_half_vector = 128;

pub const piectrl_enpie: u16 = 0x1;
pub const piectrl_pievect: u16 = 0xFFFE;
/// PIEACK bits of groups 1 to 12.
const ack_mask: u16 = (1 << group_count) - 1;

/// Word offsets of the control registers.
pub const piectrl_offset: mmio.Offset = 0x0;
pub const pieack_offset: mmio.Offset = 0x1;

/// Offset of PIEIERx, `group` from 1 to 12. PIEIFRx follows it.
pub fn pieierOffset(group: u4) mmio.Offset {
    return 0x2 + 2 * @as(mmio.Offset, group - 1);
}

/// Offset of PIEIFRx, `group` from 1 to 12.
pub fn pieifrOffset(group: u4) mmio.Offset {
    return pieierOffset(group) + 1;
}

/// Address of CPU vector `vector` (0 to 31: reset, INT1 to INT14, DLOGINT,
/// RTOSINT, the reserved slot, NMI, ILLEGAL, USER1 to USER12).
pub fn cpuVectorAddress(vector: u5) Address {
    return vector_table + 2 * @as(Address, vector);
}

/// Address of the vector of PIE channel `group`.`channel`, both from 1.
pub fn channelVectorAddress(group: u4, channel: u5) Address {
    std.debug.assert(group >= 1 and group <= group_count and channel >= 1 and channel <= channel_count);
    const in_half = 8 * @as(Address, group - 1) + (channel - 1) % 8;
    const first: Address = if (channel <= 8) first_channel_vector else second_half_vector;
    return vector_table + 2 * (first + in_half);
}

/// PIEIER / PIEIFR bit of `channel` (1 to 16).
fn channelBit(channel: u5) u16 {
    return @as(u16, 1) << @intCast(channel - 1);
}

/// CPU interrupt lines bypassing the PIE groups, by IFR bit.
pub const CpuLine = enum(u4) {
    int13 = 12,
    int14 = 13,
    dlogint = 14,
    rtosint = 15,

    fn mask(line: CpuLine) u16 {
        return @as(u16, 1) << @intFromEnum(line);
    }
};

/// Peripheral interrupt sources with a model. The payload of instance sources
/// is the index of the instance in its list of the peripheral set.
pub const Source = union(enum) {
    /// CPU Timer 0 (TINT0).
    timer0,
    /// Watchdog interrupt (WDINT) and low-power mode wakeup.
    wake,
    /// I2C basic interrupts (I2CxINT1A).
    i2c: u8,
    /// I2C FIFO interrupts (I2CxINT2A).
    i2c_fifo: u8,
    /// MCAN interrupt lines 0 and 1.
    mcan0: u8,
    mcan1: u8,
    /// DCAN interrupt lines 0 and 1.
    dcan0: u8,
    dcan1: u8,
    /// ePWM module interrupt (EPWMxINT).
    epwm: u8,
    /// ePWM trip zone interrupt (EPWMx_TZINT).
    epwm_tz: u8,
    /// ADC interrupt ADCINT1 to ADCINT4 (`int` 0 to 3) of an ADC module.
    adc: struct { module: u8, int: u2 },
};

/// PIE channel driven by a source.
pub const Route = struct {
    source: Source,
    /// 1 to 12.
    group: u4,
    /// 1 to 16.
    channel: u5,
};

/// Interrupt output of a peripheral, wired to a PIE channel or to a CPU line
/// bypassing the groups. Peripherals hold an optional `Line`: null while the
/// source is not wired (device without a route, unit tests without a PIE).
pub const Line = struct {
    pie: *Pie,
    target: union(enum) {
        channel: struct { group: u4, channel: u5 },
        cpu: CpuLine,
    },

    /// Line of PIE channel `route`.
    pub fn ofRoute(p: *Pie, route: Route) Line {
        return .{ .pie = p, .target = .{ .channel = .{ .group = route.group, .channel = route.channel } } };
    }

    /// Line of CPU interrupt `line`.
    pub fn ofCpu(p: *Pie, line: CpuLine) Line {
        return .{ .pie = p, .target = .{ .cpu = line } };
    }

    /// Interrupt pulse: latches the channel flag (or requests the CPU line),
    /// whatever the current line level.
    pub fn raise(self: Line) void {
        switch (self.target) {
            .channel => |c| self.pie.raise(c.group, c.channel),
            .cpu => |line| self.pie.raiseCpu(line),
        }
    }

    /// Level of the line: a rising edge raises the interrupt.
    pub fn set(self: Line, level: bool) void {
        switch (self.target) {
            .channel => |c| self.pie.setLine(c.group, c.channel, level),
            .cpu => |line| self.pie.setCpuLine(line, level),
        }
    }
};

/// Line of `source` on `p`, null when `routes` does not wire it.
pub fn lineOf(p: *Pie, routes: []const Route, source: Source) ?Line {
    return Line.ofRoute(p, findRoute(routes, source) orelse return null);
}

/// Route of `source` in `routes`, null when the source is not wired.
pub fn findRoute(routes: []const Route, source: Source) ?Route {
    for (routes) |route| {
        if (std.meta.eql(route.source, source)) return route;
    }
    return null;
}

/// Comptime checks of a route table: channels in range, each channel and each
/// source routed once.
pub fn assertValidRoutes(comptime routes: []const Route) void {
    @setEvalBranchQuota(100 * routes.len * routes.len + 1000);
    for (routes, 0..) |route, i| {
        std.debug.assert(route.group >= 1 and route.group <= group_count);
        std.debug.assert(route.channel >= 1 and route.channel <= channel_count);
        for (routes[0..i]) |other| {
            std.debug.assert(other.group != route.group or other.channel != route.channel);
            std.debug.assert(!std.meta.eql(other.source, route.source));
        }
    }
}

pub const Pie = struct {
    /// PIECTRL.ENPIE.
    enabled: bool = false,
    /// PIECTRL.PIEVECT: address of the last vector fetched through the PIE.
    last_vector: u16 = 0,
    /// PIEACK, bit x - 1 for group x.
    ack: u16 = 0,
    /// PIEIER1 to PIEIER12.
    channel_enables: [group_count]u16 = @splat(0),
    /// PIEIFR1 to PIEIFR12.
    flags: [group_count]u16 = @splat(0),
    /// Level of each source line, for edge detection (`setLine`).
    lines: [group_count]u16 = @splat(0),
    /// Level of the `CpuLine` sources, by IFR bit.
    cpu_lines: u16 = 0,
    /// IFR bits requested since the CPU last collected them.
    requests: u16 = 0,
    /// NMI requested by the NMI module, until the CPU takes it. The NMI does
    /// not go through the PIE; the PIE only carries the request to the CPU.
    nmi_request: bool = false,
    /// Memory whose device activity flag a new request sets, ending the
    /// running CPU block so that the request is collected at once.
    mem: ?*memory.Memory = null,
    /// Groups whose request is waiting for its vector fetch (`pie.INTx`).
    requesting: u16 = 0,
    vectors: [table_words]u16 = @splat(0),
    /// Bus group requests are published on, and their signals.
    trace: ?*trace.Bus = null,
    int_signals: [group_count]trace.SignalId = @splat(0),

    /// Registers `INT1` to `INT12` under `pie` on `bus` and publishes the group
    /// requests there.
    pub fn connect(self: *Pie, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        inline for (&self.int_signals, 0..) |*signal, i| {
            signal.* = try bus.register(gpa, .{
                .scope = "pie",
                .name = std.fmt.comptimePrint("INT{d}", .{i + 1}),
                .initial = self.requesting >> i & 1,
            });
        }
        self.trace = bus;
    }

    /// Source of channel `group`.`channel` signalling an interrupt: latches its
    /// flag.
    pub fn raise(self: *Pie, group: u4, channel: u5) void {
        std.debug.assert(group >= 1 and group <= group_count and channel >= 1 and channel <= channel_count);
        self.flags[group - 1] |= channelBit(channel);
        self.update();
    }

    /// Level of the source line of channel `group`.`channel`: a rising edge
    /// latches its flag.
    pub fn setLine(self: *Pie, group: u4, channel: u5, level: bool) void {
        const bit = channelBit(channel);
        const line = &self.lines[group - 1];
        const rising = level and line.* & bit == 0;
        line.* = if (level) line.* | bit else line.* & ~bit;
        if (rising) self.raise(group, channel);
    }

    /// Source of `line` signalling an interrupt: requested from the CPU.
    pub fn raiseCpu(self: *Pie, line: CpuLine) void {
        self.request(line.mask());
    }

    /// Non-maskable interrupt request, see `nmi_request`.
    pub fn raiseNmi(self: *Pie) void {
        self.nmi_request = true;
        self.request(0);
    }

    /// Whether an NMI is requested; the request is consumed.
    pub fn takeNmi(self: *Pie) bool {
        defer self.nmi_request = false;
        return self.nmi_request;
    }

    fn request(self: *Pie, bits: u16) void {
        self.requests |= bits;
        if (self.mem) |m| {
            m.device_activity = true;
            m.exit_at = 0;
        }
    }

    /// Level of the source of `line`: a rising edge requests the interrupt.
    pub fn setCpuLine(self: *Pie, line: CpuLine, level: bool) void {
        const rising = level and self.cpu_lines & line.mask() == 0;
        self.cpu_lines = if (level) self.cpu_lines | line.mask() else self.cpu_lines & ~line.mask();
        if (rising) self.raiseCpu(line);
    }

    /// IFR bits requested since the last call, to be set in the CPU's IFR.
    pub fn takeRequests(self: *Pie) u16 {
        const taken = self.requests;
        self.requests = 0;
        return taken;
    }

    /// Vector fetch of INT`group` by the CPU: clears the highest-priority
    /// flag set and enabled in the group and returns the address of its
    /// vector, also latched in PIECTRL.PIEVECT. PIEACKx stays set.
    ///
    /// With no flag set and enabled any more (flag or enable cleared after the
    /// request), the vector of channel 1 of the group is used.
    pub fn acknowledge(self: *Pie, group: u4) Address {
        std.debug.assert(group >= 1 and group <= group_count);
        const i = group - 1;
        const pending = self.flags[i] & self.channel_enables[i];
        const channel: u5 = if (pending != 0) @ctz(pending) + 1 else 1;
        self.flags[i] &= ~channelBit(channel);
        const addr = channelVectorAddress(group, channel);
        self.last_vector = @truncate(addr & piectrl_pievect);
        self.setRequesting(i, false);
        return addr;
    }

    pub fn read(self: *Pie, offset: mmio.Offset, width: mmio.Width) u32 {
        return switch (width) {
            .w16 => self.read16(offset),
            .w32 => @as(u32, self.read16(offset + 1)) << 16 | self.read16(offset),
        };
    }

    pub fn write(self: *Pie, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        self.write16(offset, @truncate(value));
        if (width == .w32) self.write16(offset + 1, @truncate(value >> 16));
        self.update();
    }

    /// Back to the reset state: PIE disabled, registers and vector table
    /// cleared, no request pending.
    pub fn reset(self: *Pie, _: mmio.ResetKind) void {
        for (0..group_count) |i| self.setRequesting(i, false);
        self.* = .{ .trace = self.trace, .int_signals = self.int_signals, .mem = self.mem };
    }

    fn read16(self: *const Pie, offset: mmio.Offset) u16 {
        if (offset >= control_words) return self.vectors[offset - control_words];
        return switch (offset) {
            piectrl_offset => self.last_vector | @intFromBool(self.enabled),
            pieack_offset => self.ack,
            pieierOffset(1)...pieifrOffset(group_count) => {
                const i = (offset - pieierOffset(1)) / 2;
                return if ((offset - pieierOffset(1)) % 2 == 0) self.channel_enables[i] else self.flags[i];
            },
            else => 0,
        };
    }

    fn write16(self: *Pie, offset: mmio.Offset, value: u16) void {
        if (offset >= control_words) {
            self.vectors[offset - control_words] = value;
            return;
        }
        switch (offset) {
            piectrl_offset => self.enabled = value & piectrl_enpie != 0,
            pieack_offset => self.ack &= ~(value & ack_mask),
            pieierOffset(1)...pieifrOffset(group_count) => {
                const i = (offset - pieierOffset(1)) / 2;
                if ((offset - pieierOffset(1)) % 2 == 0) self.channel_enables[i] = value else self.flags[i] = value;
            },
            else => {},
        }
    }

    /// Requests the CPU interrupt of every group with a flag set and enabled
    /// and its PIEACK bit clear, and sets that bit.
    fn update(self: *Pie) void {
        for (0..group_count) |i| {
            const bit = @as(u16, 1) << @intCast(i);
            if (self.ack & bit != 0 or self.flags[i] & self.channel_enables[i] == 0) continue;
            self.ack |= bit;
            self.request(bit);
            self.setRequesting(i, true);
        }
    }

    fn setRequesting(self: *Pie, i: usize, level: bool) void {
        const bit = @as(u16, 1) << @intCast(i);
        if ((self.requesting & bit != 0) == level) return;
        self.requesting ^= bit;
        if (self.trace) |bus| bus.publish(self.int_signals[i], @intFromBool(level));
    }
};

const testing = std.testing;

test "vector addresses of CPU vectors and PIE channels" {
    try testing.expectEqual(0x0D00, cpuVectorAddress(0));
    try testing.expectEqual(0x0D1A, cpuVectorAddress(13));
    try testing.expectEqual(0x0D3E, cpuVectorAddress(31));
    try testing.expectEqual(0x0D40, channelVectorAddress(1, 1));
    // INT_TIMER0 (vector 38), INT_I2CA (vector 0x58), INT_CANA0 (vector 0x64).
    try testing.expectEqual(vector_table + 2 * 38, channelVectorAddress(1, 7));
    try testing.expectEqual(vector_table + 2 * 0x58, channelVectorAddress(8, 1));
    try testing.expectEqual(vector_table + 2 * 0x64, channelVectorAddress(9, 5));
    try testing.expectEqual(0x0DFE, channelVectorAddress(12, 8));
    // INT_I2CA_HIGH (1.9, vector 0x80), INT_MCANA_0 (9.9, vector 0xC0),
    // INT_MCANB_1 (11.10, vector 0xD1).
    try testing.expectEqual(0x0E00, channelVectorAddress(1, 9));
    try testing.expectEqual(vector_table + 2 * 0xC0, channelVectorAddress(9, 9));
    try testing.expectEqual(vector_table + 2 * 0xD1, channelVectorAddress(11, 10));
    try testing.expectEqual(0x0EBE, channelVectorAddress(12, 16));
}

test "rising edges latch flags" {
    var pie: Pie = .{};
    pie.setLine(1, 7, true);
    try testing.expectEqual(0x40, pie.read(pieifrOffset(1), .w16));
    // Flag cleared while the line stays high: no new edge.
    pie.write(pieifrOffset(1), 0, .w16);
    pie.setLine(1, 7, true);
    try testing.expectEqual(0, pie.read(pieifrOffset(1), .w16));
    pie.setLine(1, 7, false);
    try testing.expectEqual(0, pie.read(pieifrOffset(1), .w16));
    pie.setLine(1, 7, true);
    try testing.expectEqual(0x40, pie.read(pieifrOffset(1), .w16));
    // Flags latch with or without the PIE enabled; nothing requested while
    // the channel is disabled.
    try testing.expectEqual(0, pie.takeRequests());
}

test "PIEIER masks channel requests" {
    var pie: Pie = .{};
    pie.raise(8, 2);
    try testing.expectEqual(0, pie.takeRequests());
    try testing.expectEqual(0, pie.read(pieack_offset, .w16));
    pie.write(pieierOffset(8), 0x1, .w16);
    try testing.expectEqual(0, pie.takeRequests());
    // Enabling a channel with its flag set requests at once.
    pie.write(pieierOffset(8), 0x3, .w16);
    try testing.expectEqual(0x80, pie.takeRequests());
    try testing.expectEqual(0x80, pie.read(pieack_offset, .w16));
    try testing.expectEqual(0, pie.takeRequests());
}

test "PIEACK holds a second request of the group until cleared" {
    var pie: Pie = .{};
    pie.write(pieierOffset(1), 0xFFFF, .w16);
    pie.write(pieierOffset(2), 0xFFFF, .w16);
    pie.raise(1, 7);
    try testing.expectEqual(0x1, pie.takeRequests());
    _ = pie.acknowledge(1);
    pie.raise(1, 8);
    try testing.expectEqual(0, pie.takeRequests());
    // Other groups are not held.
    pie.raise(2, 1);
    try testing.expectEqual(0x2, pie.takeRequests());
    // Writing 0 leaves PIEACK as is, writing 1 clears and releases the held
    // request.
    pie.write(pieack_offset, 0x0, .w16);
    try testing.expectEqual(0, pie.takeRequests());
    pie.write(pieack_offset, 0x1, .w16);
    try testing.expectEqual(0x1, pie.takeRequests());
    try testing.expectEqual(0x3, pie.read(pieack_offset, .w16));
}

test "acknowledge picks the lowest enabled channel and clears its flag" {
    var pie: Pie = .{};
    pie.write(pieierOffset(9), 0x0F30, .w16);
    pie.raise(9, 9);
    pie.raise(9, 6);
    // Channel 2: flagged but disabled.
    pie.raise(9, 2);
    try testing.expectEqual(0x100, pie.takeRequests());
    try testing.expectEqual(channelVectorAddress(9, 6), pie.acknowledge(9));
    try testing.expectEqual(0x0102, pie.read(pieifrOffset(9), .w16));
    try testing.expectEqual(channelVectorAddress(9, 6) & piectrl_pievect, pie.read(piectrl_offset, .w16));
    pie.write(pieack_offset, 0x100, .w16);
    try testing.expectEqual(0x100, pie.takeRequests());
    try testing.expectEqual(channelVectorAddress(9, 9), pie.acknowledge(9));
    try testing.expectEqual(0x0002, pie.read(pieifrOffset(9), .w16));
    // Nothing left enabled: channel 1.
    try testing.expectEqual(channelVectorAddress(9, 1), pie.acknowledge(9));
}

test "CPU lines bypass the groups" {
    var pie: Pie = .{};
    pie.setCpuLine(.int13, true);
    pie.setCpuLine(.int13, true);
    pie.raiseCpu(.rtosint);
    try testing.expectEqual(0x9000, pie.takeRequests());
    pie.setCpuLine(.int13, false);
    pie.setCpuLine(.int13, true);
    try testing.expectEqual(0x1000, pie.takeRequests());
    try testing.expectEqual(0, pie.read(pieack_offset, .w16));
}

test "control registers, vector table and reset" {
    var pie: Pie = .{};
    // PIEVECT is read-only.
    pie.write(piectrl_offset, 0xFFFF, .w16);
    try testing.expectEqual(0x1, pie.read(piectrl_offset, .w16));
    try testing.expect(pie.enabled);
    pie.write(pieierOffset(12), 0xFFFF, .w16);
    pie.raise(12, 16);
    try testing.expectEqual(0x800, pie.read(pieack_offset, .w16));
    try testing.expectEqual(0x8000, pie.read(pieifrOffset(12), .w16));
    // Reserved words after PIEIFR12.
    try testing.expectEqual(0, pie.read(pieifrOffset(12) + 1, .w16));

    const timer0 = channelVectorAddress(1, 7) - base;
    pie.write(timer0, 0x0008_1234, .w32);
    try testing.expectEqual(0x0008_1234, pie.read(timer0, .w32));
    try testing.expectEqual(0x0008, pie.read(timer0 + 1, .w16));
    try testing.expectEqual(0, pie.read(frame_words - 1, .w16));

    pie.reset(.warm);
    try testing.expectEqual(0, pie.read(timer0, .w32));
    try testing.expectEqual(0, pie.read(piectrl_offset, .w16));
    try testing.expectEqual(0, pie.read(pieack_offset, .w16));
    try testing.expectEqual(0, pie.read(pieifrOffset(12), .w16));
    try testing.expectEqual(0, pie.read(pieierOffset(12), .w16));
    try testing.expectEqual(0, pie.takeRequests());
}

test "group requests published on the trace bus" {
    const TimeBase = @import("timebase.zig").TimeBase;
    var cycles: u64 = 0;
    var time: TimeBase = .init(&cycles, 100_000_000);
    var bus: trace.Bus = .init(&time);
    defer bus.deinit(testing.allocator);
    var pie: Pie = .{};
    try pie.connect(testing.allocator, &bus);
    var buffer: [16]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(testing.allocator, .{ .ring = &ring });
    try bus.begin(testing.allocator);

    pie.write(pieierOffset(1), 0x40, .w16);
    pie.write(pieierOffset(3), 0x1, .w16);
    pie.raise(1, 7);
    pie.raise(3, 1);
    _ = pie.acknowledge(1);
    pie.reset(.warm);

    const expected = [_]struct { trace.SignalId, u64 }{
        .{ pie.int_signals[0], 1 },
        .{ pie.int_signals[2], 1 },
        .{ pie.int_signals[0], 0 },
        .{ pie.int_signals[2], 0 },
    };
    const events = ring.readable();
    try testing.expectEqual(expected.len, events.len);
    for (expected, events) |e, event| {
        try testing.expectEqual(e[0], event.signal);
        try testing.expectEqual(e[1], event.value);
    }
}
