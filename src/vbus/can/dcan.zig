//! On-chip DCAN modules (CANA, CANB): the register adapter between firmware
//! and the virtual CAN bus, for devices with a Bosch D_CAN core (F28004x CANA
//! and CANB, F28P65x CANA next to its MCAN modules).
//!
//! The core holds 32 message objects in its message RAM. Firmware never
//! reaches them directly: it stages an object in an interface register set
//! (IF1 or IF2: mask, arbitration, message control, data) and writes the
//! command register (IFxCMD) with the object number, which copies the selected
//! parts to or from the object. IF3 is read-only, updated automatically from
//! the objects selected by IF3UPD when they receive a frame.
//!
//! Address map: the register layout is in bytes, and the C28x reaches it with
//! one word address per byte address (driverlib adds byte offsets to word
//! addresses). An access of 1, 2 or 4 bytes at offset `o` covers the register
//! bytes `o` up to `o + 1` or `o + 3`, little endian: 32-bit accesses
//! (`HWREG_BP`) hit a whole register, 16-bit accesses (`HWREGH`) a half,
//! byte accesses (driverlib's data register copies) one data byte.
//!
//! Firmware configures the core in initialization mode (CTL.INIT, CCE to
//! unlock the bit timing), sets up the message objects, then clears INIT.
//! From then on, the module:
//! * offers the lowest numbered object with a pending transmit request to the
//!   bus: a data frame for a transmit object (DIR = 1), a remote frame for a
//!   receive object; it retransmits failed frames unless CTL.DAR is set;
//! * filters received frames through the valid objects, lowest number first
//!   (identifier, UMASK / MSK / MXTD acceptance mask, frame format), skipping
//!   FIFO objects (EOB = 0) that hold unread data; overwritten unread data sets
//!   MSGLST; remote frames set the transmit request of a matching transmit
//!   object with RMTEN, or are stored like data frames (identifier and DLC) by
//!   one without RMTEN and with UMASK;
//! * keeps the error counters: 0 unless the bus reports errors (unacknowledged
//!   frames, injected transmit errors), with error passive, bus-off (INIT set)
//!   and recovery (128 x 11 bit times after firmware or auto-bus-on clears
//!   INIT).
//!
//! Frames are timed by the bus at its own bit rate; the bit time configured in
//! BTR (CAN clock from CLKSRCCTL2) only paces the bus-off recovery, the
//! auto-bus-on delay and the interface busy time.
//!
//! Interrupts: line INT0 carries the status interrupt (CTL.SIE / EIE) and the
//! message objects with INTPND set routed to it (IP_MUX21), INT1 the objects
//! routed to it; INT reports the highest-priority source of each (INTID).
//! CTL.IE0 / IE1 enable the lines. An active line sets its GLB_INT_FLG bit
//! when enabled in GLB_INT_EN, which interrupts the CPU through the line's
//! PIE channel; firmware clears it through GLB_INT_CLR, and a line still
//! active sets it, and interrupts, again. The lines are also published as
//! trace signals.
//!
//! Not modelled: loopback and external loopback test modes (frames still go to
//! the bus), direct message RAM access (TEST.RDA), parity, DMA requests, debug
//! suspend (INITDBG), error-passive transmit suspension.
//!
//! @date: 11.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("../../mmio.zig");
const clk = @import("../../clocks.zig");
const timebase = @import("../../timebase.zig");
const trace = @import("../../trace.zig");
const can = @import("bus.zig");
const pie = @import("../../pie.zig");

const Frame = can.Frame;

/// Register frame: core registers, IF1 to IF3.
pub const frame_words = 0x200;

pub const object_count = 32;

pub const Instance = enum { a, b };

// Register byte offsets.
pub const ctl_offset = 0x00;
pub const es_offset = 0x04;
pub const errc_offset = 0x08;
pub const btr_offset = 0x0C;
pub const int_offset = 0x10;
pub const test_offset = 0x14;
pub const perr_offset = 0x1C;
pub const ram_init_offset = 0x40;
pub const glb_int_en_offset = 0x50;
pub const glb_int_flg_offset = 0x54;
pub const glb_int_clr_offset = 0x58;
pub const abotr_offset = 0x80;
pub const txrq_x_offset = 0x84;
pub const txrq_21_offset = 0x88;
pub const ndat_x_offset = 0x98;
pub const ndat_21_offset = 0x9C;
pub const ipen_x_offset = 0xAC;
pub const ipen_21_offset = 0xB0;
pub const mval_x_offset = 0xC0;
pub const mval_21_offset = 0xC4;
pub const ip_mux21_offset = 0xD8;
/// IF1 and IF2 register sets, `if_stride` apart.
pub const if1_offset = 0x100;
pub const if_stride = 0x20;
pub const if3obs_offset = 0x140;
pub const if3_offset = 0x140;
pub const if3upd_offset = 0x160;

/// Offsets within an interface register set.
pub const if_cmd = 0x00;
pub const if_msk = 0x04;
pub const if_arb = 0x08;
pub const if_mctl = 0x0C;
pub const if_data = 0x10;
pub const if_datb = 0x14;

pub const ctl_init = 0x1;
pub const ctl_ie0 = 0x2;
pub const ctl_sie = 0x4;
pub const ctl_eie = 0x8;
pub const ctl_dar = 0x20;
pub const ctl_cce = 0x40;
pub const ctl_test = 0x80;
pub const ctl_abo = 0x200;
pub const ctl_swr = 0x8000;
pub const ctl_initdbg = 0x1_0000;
pub const ctl_ie1 = 0x2_0000;
/// Reset value: INIT, parity disabled (PMD = 0x5).
pub const ctl_reset = 0x1401;

pub const es_lec = 0x7;
pub const es_txok = 0x8;
pub const es_rxok = 0x10;
pub const es_epass = 0x20;
pub const es_ewarn = 0x40;
pub const es_boff = 0x80;
pub const es_per = 0x100;

pub const Lec = enum(u3) { none = 0, stuff = 1, form = 2, ack = 3, bit1 = 4, bit0 = 5, crc = 6, no_event = 7 };

pub const test_silent = 0x8;
pub const test_lback = 0x10;
pub const test_rx = 0x80;
const test_writable = 0x37F & ~@as(u32, test_rx);

pub const ram_init_key_mask = 0x000F;
/// Key written with RAMINIT (KEY3 | KEY1).
pub const ram_init_key = 0x000A;
pub const ram_init_raminit = 0x0010;
pub const ram_init_done = 0x0020;
/// Key bits read back once the initialization is done (KEY2 | KEY0).
pub const ram_init_done_key = 0x0005;

pub const cmd_msg_num = 0xFF;
pub const cmd_busy = 0x8000;
pub const cmd_data_b = 0x1_0000;
pub const cmd_data_a = 0x2_0000;
/// TXRQST on writes, NEWDAT clear on reads.
pub const cmd_txrqst = 0x4_0000;
pub const cmd_clrintpnd = 0x8_0000;
pub const cmd_control = 0x10_0000;
pub const cmd_arb = 0x20_0000;
pub const cmd_mask = 0x40_0000;
pub const cmd_dir = 0x80_0000;

pub const msk_mdir = 0x4000_0000;
pub const msk_mxtd = 0x8000_0000;

pub const arb_id = 0x1FFF_FFFF;
pub const arb_dir = 0x2000_0000;
pub const arb_xtd = 0x4000_0000;
pub const arb_msgval = 0x8000_0000;
/// Standard identifiers sit in ID[28:18].
pub const arb_std_shift = 18;
const std_id_bits = 0x1FFC_0000;

pub const mctl_dlc = 0xF;
pub const mctl_eob = 0x80;
pub const mctl_txrqst = 0x100;
pub const mctl_rmten = 0x200;
pub const mctl_rxie = 0x400;
pub const mctl_txie = 0x800;
pub const mctl_umask = 0x1000;
pub const mctl_intpnd = 0x2000;
pub const mctl_msglst = 0x4000;
pub const mctl_newdat = 0x8000;
const mctl_writable = 0xFF8F;

pub const if3obs_mask = 0x1;
pub const if3obs_arb = 0x2;
pub const if3obs_ctrl = 0x4;
pub const if3obs_data_a = 0x8;
pub const if3obs_data_b = 0x10;
/// Read pending flags (IF3SM .. IF3SDB), one per observed part.
const if3obs_status_shift = 8;
pub const if3obs_if3upd = 0x8000;

/// Status interrupt identifier in INT0ID.
pub const int_status = 0x8000;

/// Bus-off recovery: 128 sequences of 11 recessive bits.
const recovery_bits = 128 * 11;
/// Interface transfers keep BUSY set for this many CAN clock cycles.
const busy_clocks = 6;

/// A message object of the message RAM.
pub const MessageObject = struct {
    msk: u32 = 0,
    arb: u32 = 0,
    mctl: u32 = 0,
    /// Data A (bytes 0-3) and B (bytes 4-7), byte 0 in bits 7:0.
    data: [2]u32 = .{ 0, 0 },

    fn valid(self: *const MessageObject) bool {
        return self.arb & arb_msgval != 0;
    }

    fn transmitObject(self: *const MessageObject) bool {
        return self.arb & arb_dir != 0;
    }

    fn extended(self: *const MessageObject) bool {
        return self.arb & arb_xtd != 0;
    }

    fn byte(self: *const MessageObject, index: usize) u8 {
        return @truncate(self.data[index / 4] >> @intCast(8 * (index % 4)));
    }

    fn setByte(self: *MessageObject, index: usize, value: u8) void {
        const shift: u5 = @intCast(8 * (index % 4));
        const word = &self.data[index / 4];
        word.* = (word.* & ~(@as(u32, 0xFF) << shift)) | @as(u32, value) << shift;
    }

    /// Frame the object sends: a data frame from a transmit object, a remote
    /// frame from a receive object.
    fn frame(self: *const MessageObject) Frame {
        const is_extended = self.extended();
        var result: Frame = .{
            .id = if (is_extended) @intCast(self.arb & arb_id) else @intCast(self.arb >> arb_std_shift & 0x7FF),
            .extended = is_extended,
            .remote = !self.transmitObject(),
            .dlc = @intCast(self.mctl & mctl_dlc),
        };
        if (!result.remote) {
            for (0..result.len()) |i| result.data[i] = self.byte(i);
        }
        return result;
    }

    /// Whether `received` passes the identifier and format check of the
    /// object (acceptance mask with UMASK).
    fn accepts(self: *const MessageObject, received: *const Frame) bool {
        const field: u32 = if (received.extended) received.id else @as(u32, received.id & 0x7FF) << arb_std_shift;
        // Standard frames only compare ID[28:18].
        const id_bits: u32 = if (received.extended) arb_id else std_id_bits;
        if (self.mctl & mctl_umask != 0) {
            if (self.msk & msk_mxtd != 0 and self.extended() != received.extended) return false;
            return (field ^ self.arb) & self.msk & id_bits == 0;
        }
        if (self.extended() != received.extended) return false;
        return (field ^ self.arb) & id_bits == 0;
    }

    /// Stores the identifier, DLC and data of `received`; sets NEWDAT, and
    /// MSGLST when unread data is overwritten.
    fn store(self: *MessageObject, received: *const Frame, with_data: bool) void {
        const field: u32 = if (received.extended) received.id else @as(u32, received.id & 0x7FF) << arb_std_shift;
        self.arb = (self.arb & (arb_msgval | arb_dir)) | @as(u32, @intFromBool(received.extended)) << 30 | field;
        if (self.mctl & mctl_newdat != 0) self.mctl |= mctl_msglst;
        self.mctl = (self.mctl & ~@as(u32, mctl_dlc)) | received.dlc | mctl_newdat;
        if (with_data) {
            for (received.payload(), 0..) |value, i| self.setByte(i, value);
        }
        if (self.mctl & mctl_rxie != 0) self.mctl |= mctl_intpnd;
    }
};

/// IF1 / IF2 / IF3 register set.
pub const Interface = struct {
    cmd: u32 = 0,
    msk: u32 = 0xFFFF_FFFF,
    arb: u32 = 0,
    mctl: u32 = 0,
    data: [2]u32 = .{ 0, 0 },
};

pub const Controller = struct {
    /// CAN clock source and time base.
    clocks: *const clk.Clocks,
    instance: Instance,
    /// Set by `attachBus`. Null: nothing connected, nothing is ever sent or
    /// received.
    bus: ?*can.Bus = null,
    node: can.NodeId = 0,
    port: Port = undefined,
    ctl: u32 = ctl_reset,
    es: u32 = @intFromEnum(Lec.no_event),
    btr: u32 = 0x2301,
    test_reg: u32 = 0,
    ram_init: u32 = 0,
    glb_int_en: u32 = 0,
    glb_int_flg: u32 = 0,
    abotr: u32 = 0,
    ip_mux21: u32 = 0,
    if3obs: u32 = 0,
    if3upd: u32 = 0,
    /// IF1, IF2, then IF3.
    ifs: [3]Interface = @splat(.{}),
    objects: [object_count]MessageObject = @splat(.{}),
    /// Status interrupt pending (INT0ID = 0x8000), cleared by reading ES.
    status_interrupt: bool = false,
    /// CPU cycles the device was advanced by, for timing without a time base.
    elapsed: u64 = 0,
    /// Transmit error counter; above 255 means bus-off.
    tec: u16 = 0,
    rec: u8 = 0,
    bus_off: bool = false,
    /// End of the bus-off recovery in progress.
    recovery_end_ps: ?u64 = null,
    /// When the module last started taking part in bus traffic (INIT cleared,
    /// recovery done): transmit requests made before compete together.
    active_since_ps: u64 = 0,
    /// When auto-bus-on clears INIT after a bus-off.
    auto_bus_on_ps: ?u64 = null,
    /// End of the IF1 / IF2 transfer in progress (BUSY).
    busy_end_ps: [2]u64 = .{ 0, 0 },
    /// When each object's transmit request was set.
    requested_ps: [object_count]u64 = @splat(0),
    /// Object offered to the bus at the last arbitration, and its frame.
    tx_index: ?u5 = null,
    tx_frame: Frame = undefined,
    /// Interrupt lines, published on `trace` once connected.
    trace: ?*trace.Bus = null,
    line_signals: [2]trace.SignalId = .{ 0, 0 },
    lines: [2]bool = .{ false, false },
    /// PIE channels of CANx_0 and CANx_1, null when not wired.
    interrupts: [2]?pie.Line = .{ null, null },

    /// The module as a node of the CAN bus.
    pub const Port = struct {
        controller: *Controller,

        pub fn nextTx(self: *Port) ?can.TxRequest {
            return self.controller.nextTx();
        }

        pub fn onTxDone(self: *Port, now: can.Time, frame: *const Frame, acked: bool) void {
            self.controller.txDone(now, frame, acked);
        }

        pub fn onRx(self: *Port, now: can.Time, frame: *const Frame) void {
            self.controller.receive(now, frame);
        }

        pub fn acknowledges(self: *Port) bool {
            return self.controller.acknowledging();
        }
    };

    /// Connects the module to `bus`. The controller must not move afterwards.
    pub fn attachBus(self: *Controller, gpa: std.mem.Allocator, bus: *can.Bus) !void {
        self.port = .{ .controller = self };
        self.node = try bus.attach(gpa, .of(Port, &self.port));
        self.bus = bus;
    }

    /// Registers the interrupt lines `<scope>.INT0` and `<scope>.INT1` on `bus`.
    pub fn connect(self: *Controller, gpa: std.mem.Allocator, bus: *trace.Bus, scope: []const u8) !void {
        self.line_signals[0] = try bus.register(gpa, .{ .scope = scope, .name = "INT0", .initial = @intFromBool(self.lines[0]) });
        self.line_signals[1] = try bus.register(gpa, .{ .scope = scope, .name = "INT1", .initial = @intFromBool(self.lines[1]) });
        self.trace = bus;
    }

    pub fn read(self: *Controller, offset: mmio.Offset, width: mmio.Width) u32 {
        const shift: u6 = @intCast(8 * (offset & 3));
        const base = offset & ~@as(mmio.Offset, 3);
        var value: u64 = self.readRegister(base);
        // Accesses crossing a register boundary.
        if (@as(u32, offset & 3) + 2 * @as(u32, width.words()) > 4) value |= @as(u64, self.readRegister(base + 4)) << 32;
        return @truncate((value >> shift) & width.mask());
    }

    /// `read` without its side effects: ES and IF3 flags cleared by a read are
    /// left as they are.
    pub fn peek(self: *Controller, offset: mmio.Offset, width: mmio.Width) u32 {
        const shift: u6 = @intCast(8 * (offset & 3));
        const base = offset & ~@as(mmio.Offset, 3);
        var value: u64 = self.peekRegister(base);
        if (@as(u32, offset & 3) + 2 * @as(u32, width.words()) > 4) value |= @as(u64, self.peekRegister(base + 4)) << 32;
        return @truncate((value >> shift) & width.mask());
    }

    fn peekRegister(self: *Controller, offset: mmio.Offset) u32 {
        return switch (offset) {
            es_offset => self.es,
            if3_offset + if_msk => self.ifs[2].msk,
            if3_offset + if_arb => self.ifs[2].arb,
            if3_offset + if_mctl => self.ifs[2].mctl,
            if3_offset + if_data => self.ifs[2].data[0],
            if3_offset + if_datb => self.ifs[2].data[1],
            else => self.readRegister(offset),
        };
    }

    /// Only IFxCMD reads depend on time (BUSY); everything else changes at
    /// the times `cyclesUntilChange` reports. ES and IF3 reads clear flags
    /// without rescheduling anything.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        const base = offset & ~@as(mmio.Offset, 3);
        return base == if1_offset + if_cmd or base == if1_offset + if_stride + if_cmd;
    }

    pub fn write(self: *Controller, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        const shift: u6 = @intCast(8 * (offset & 3));
        const base = offset & ~@as(mmio.Offset, 3);
        const wide_value = @as(u64, value & width.mask()) << shift;
        const wide_mask = @as(u64, width.mask()) << shift;
        const now = self.timeNow();
        self.writeRegister(now, base, @truncate(wide_value), @truncate(wide_mask));
        if (wide_mask >> 32 != 0) self.writeRegister(now, base + 4, @truncate(wide_value >> 32), @truncate(wide_mask >> 32));
        self.updateLines(now);
    }

    pub fn tick(self: *Controller, cycles: u64) void {
        self.elapsed += cycles;
        const now = self.timeNow();
        if (self.bus) |bus| bus.advance(now);
        if (self.auto_bus_on_ps) |ps| {
            if (ps <= now.ps) {
                self.auto_bus_on_ps = null;
                self.writeControl(now, self.ctl & ~@as(u32, ctl_init));
            }
        }
        if (self.recovery_end_ps) |ps| {
            if (ps <= now.ps) self.endRecovery();
        }
        self.updateLines(now);
    }

    pub fn cyclesUntilChange(self: *const Controller) u64 {
        var next_ps: ?u64 = null;
        if (self.bus) |bus| {
            // Arbitrations are decided once time is past them.
            const bus_ps = bus.nextEventPs() orelse if (bus.nextStartPs()) |start_ps| start_ps + 1 else null;
            if (bus_ps) |ps| next_ps = ps;
            if (bus.nextDeliveryPs()) |ps| next_ps = @min(next_ps orelse ps, ps);
        }
        if (self.recovery_end_ps) |ps| next_ps = @min(next_ps orelse ps, ps);
        if (self.auto_bus_on_ps) |ps| next_ps = @min(next_ps orelse ps, ps);
        return self.cyclesUntil(next_ps orelse return std.math.maxInt(u64));
    }

    /// Device reset: module back to its reset state, message RAM cleared.
    pub fn reset(self: *Controller, kind: mmio.ResetKind) void {
        _ = kind;
        self.* = .{
            .clocks = self.clocks,
            .instance = self.instance,
            .bus = self.bus,
            .node = self.node,
            .port = self.port,
            .elapsed = self.elapsed,
            .trace = self.trace,
            .line_signals = self.line_signals,
            .lines = self.lines,
            .interrupts = self.interrupts,
        };
        self.updateLines(self.timeNow());
    }

    /// CAN clock, null when its source is not modelled (AUXCLKIN).
    pub fn clockHz(self: *const Controller) ?u64 {
        const shift: u5 = if (self.instance == .a) 2 else 4;
        const hz = switch (self.clocks.regs.get("CLKSRCCTL2") >> shift & 0x3) {
            0 => self.clocks.sysclkHz(),
            1 => self.clocks.xtal_hz,
            else => return null,
        };
        return if (hz == 0) null else hz;
    }

    /// Bit time from BTR. Falls back to the bus bit rate (500 kbit/s without a
    /// bus) when the CAN clock is unknown.
    pub fn bitTimePs(self: *const Controller) u64 {
        const prescaler: u64 = ((self.btr >> 16 & 0xF) << 6 | (self.btr & 0x3F)) + 1;
        const quanta: u64 = 1 + (self.btr >> 8 & 0xF) + 1 + (self.btr >> 12 & 0x7) + 1;
        if (self.clockHz()) |hz| return @intCast(@as(u128, prescaler * quanta) * timebase.ps_per_s / hz);
        const bit_rate: u64 = if (self.bus) |bus| bus.config.bit_rate else 500_000;
        return timebase.ps_per_s / bit_rate;
    }

    /// Objects with a pending transmit request, bit n for object n + 1.
    pub fn txRequests(self: *const Controller) u32 {
        return self.objectBits(mctl_txrqst);
    }

    // Time.

    fn timeNow(self: *const Controller) can.Time {
        if (self.clocks.time_base) |time| {
            const cycle = time.cycles.*;
            return .{ .cycle = cycle, .ps = time.psAt(cycle) };
        }
        const hz = @max(self.clocks.sysclk_hz, 1);
        return .{ .cycle = self.elapsed, .ps = @intCast(@as(u128, self.elapsed) * timebase.ps_per_s / hz) };
    }

    fn cyclesUntil(self: *const Controller, ps: u64) u64 {
        const now = self.timeNow();
        if (ps <= now.ps) return 1;
        if (self.clocks.time_base) |time| return @max(1, time.cycleAt(ps) -| now.cycle);
        const hz = @max(self.clocks.sysclk_hz, 1);
        const cycles = std.math.divCeil(u128, @as(u128, ps - now.ps) * hz, timebase.ps_per_s) catch unreachable;
        return std.math.cast(u64, cycles) orelse std.math.maxInt(u64);
    }

    /// Duration of `count` CAN clock cycles, 0 when the clock is unknown.
    fn clockCyclesPs(self: *const Controller, count: u64) u64 {
        const hz = self.clockHz() orelse return 0;
        return @intCast(@as(u128, count) * timebase.ps_per_s / hz);
    }

    // Registers.

    fn readRegister(self: *Controller, offset: mmio.Offset) u32 {
        if (offset >= if1_offset and offset < if1_offset + 2 * if_stride) {
            const index: u1 = @intCast((offset - if1_offset) / if_stride);
            const local = (offset - if1_offset) % if_stride;
            const set = &self.ifs[index];
            return switch (local) {
                if_cmd => (set.cmd & ~@as(u32, cmd_busy)) |
                    if (self.timeNow().ps < self.busy_end_ps[index]) @as(u32, cmd_busy) else 0,
                if_msk => set.msk,
                if_arb => set.arb,
                if_mctl => set.mctl,
                if_data => set.data[0],
                if_datb => set.data[1],
                else => 0,
            };
        }
        return switch (offset) {
            ctl_offset => self.ctl,
            es_offset => blk: {
                const value = self.es;
                // TXOK, RXOK and PER are cleared by reading, LEC reads 7
                // until the next bus event.
                self.es = (self.es & ~@as(u32, es_txok | es_rxok | es_per | es_lec)) | @intFromEnum(Lec.no_event);
                self.status_interrupt = false;
                break :blk value;
            },
            errc_offset => @as(u32, @intFromBool(self.rec >= 128)) << 15 | @as(u32, @min(self.rec, 127)) << 8 |
                @min(self.tec, 255),
            btr_offset => self.btr,
            int_offset => self.interruptIds(),
            // RX pin: bus idle, recessive.
            test_offset => self.test_reg | test_rx,
            ram_init_offset => self.ram_init,
            glb_int_en_offset => self.glb_int_en,
            glb_int_flg_offset => self.glb_int_flg,
            abotr_offset => self.abotr,
            txrq_x_offset => groupBits(self.objectBits(mctl_txrqst)),
            txrq_21_offset => self.objectBits(mctl_txrqst),
            ndat_x_offset => groupBits(self.objectBits(mctl_newdat)),
            ndat_21_offset => self.objectBits(mctl_newdat),
            ipen_x_offset => groupBits(self.objectBits(mctl_intpnd)),
            ipen_21_offset => self.objectBits(mctl_intpnd),
            mval_x_offset => groupBits(self.validBits()),
            mval_21_offset => self.validBits(),
            ip_mux21_offset => self.ip_mux21,
            if3obs_offset => self.if3obs,
            if3_offset + if_msk => self.readIf3(0, self.ifs[2].msk),
            if3_offset + if_arb => self.readIf3(1, self.ifs[2].arb),
            if3_offset + if_mctl => self.readIf3(2, self.ifs[2].mctl),
            if3_offset + if_data => self.readIf3(3, self.ifs[2].data[0]),
            if3_offset + if_datb => self.readIf3(4, self.ifs[2].data[1]),
            if3upd_offset => self.if3upd,
            else => 0,
        };
    }

    fn writeRegister(self: *Controller, now: can.Time, offset: mmio.Offset, value: u32, mask: u32) void {
        if (offset >= if1_offset and offset < if1_offset + 2 * if_stride) {
            const index: u1 = @intCast((offset - if1_offset) / if_stride);
            // Interface registers are locked during a transfer.
            if (now.ps < self.busy_end_ps[index]) return;
            const set = &self.ifs[index];
            switch ((offset - if1_offset) % if_stride) {
                if_cmd => {
                    set.cmd = merge(set.cmd, value, mask) & ~@as(u32, cmd_busy);
                    // The transfer starts with the write of the message number.
                    if (mask & cmd_msg_num != 0) self.transfer(now, index);
                },
                if_msk => set.msk = merge(set.msk, value, mask),
                if_arb => set.arb = merge(set.arb, value, mask),
                if_mctl => set.mctl = merge(set.mctl, value, mask) & 0xFFFF,
                if_data => set.data[0] = merge(set.data[0], value, mask),
                if_datb => set.data[1] = merge(set.data[1], value, mask),
                else => {},
            }
            return;
        }
        switch (offset) {
            ctl_offset => self.writeControl(now, merge(self.ctl, value, mask)),
            btr_offset => if (self.ctl & (ctl_init | ctl_cce) == ctl_init | ctl_cce) {
                self.btr = merge(self.btr, value, mask) & 0xF_7FFF;
            },
            test_offset => if (self.ctl & ctl_test != 0) {
                self.test_reg = merge(self.test_reg, value, mask) & test_writable;
            },
            ram_init_offset => {
                const next = merge(self.ram_init, value, mask) & 0x3F;
                if (next & ram_init_raminit != 0 and next & ram_init_key_mask == ram_init_key) {
                    // Completes at once: every message object cleared.
                    self.objects = @splat(.{});
                    self.ram_init = ram_init_done | ram_init_done_key;
                } else {
                    self.ram_init = next;
                }
            },
            glb_int_en_offset => self.glb_int_en = merge(self.glb_int_en, value, mask) & 0x3,
            glb_int_clr_offset => self.glb_int_flg &= ~(value & mask),
            abotr_offset => self.abotr = merge(self.abotr, value, mask),
            ip_mux21_offset => self.ip_mux21 = merge(self.ip_mux21, value, mask),
            if3obs_offset => self.if3obs = (self.if3obs & ~@as(u32, 0x1F)) | (merge(self.if3obs, value, mask) & 0x1F),
            if3upd_offset => self.if3upd = merge(self.if3upd, value, mask),
            else => {},
        }
    }

    fn merge(old: u32, value: u32, mask: u32) u32 {
        return (old & ~mask) | (value & mask);
    }

    /// IF3 register `part` (0 = MSK .. 4 = DATB): reading clears its read
    /// pending flag, and IF3UPD once every observed part is read.
    fn readIf3(self: *Controller, part: u3, value: u32) u32 {
        self.if3obs &= ~(@as(u32, 1) << (if3obs_status_shift + @as(u5, part)));
        if (self.if3obs & 0x1F00 == 0) self.if3obs &= ~@as(u32, if3obs_if3upd);
        return value;
    }

    /// Objects whose MCTL has `bit` set, bit n for object n + 1.
    fn objectBits(self: *const Controller, bit: u32) u32 {
        var bits: u32 = 0;
        for (self.objects, 0..) |object, i| {
            if (object.mctl & bit != 0) bits |= @as(u32, 1) << @intCast(i);
        }
        return bits;
    }

    fn validBits(self: *const Controller) u32 {
        var bits: u32 = 0;
        for (self.objects, 0..) |object, i| {
            if (object.valid()) bits |= @as(u32, 1) << @intCast(i);
        }
        return bits;
    }

    /// `_X` summary registers: bit n set when any of objects 8n + 1 .. 8n + 8
    /// has its bit set.
    fn groupBits(bits: u32) u32 {
        var groups: u32 = 0;
        for (0..4) |n| {
            if (bits >> @intCast(8 * n) & 0xFF != 0) groups |= @as(u32, 1) << @intCast(n);
        }
        return groups;
    }

    /// INT: INT0ID (status interrupt first, then the lowest pending object
    /// routed to line 0) and INT1ID (lowest pending object routed to line 1).
    fn interruptIds(self: *const Controller) u32 {
        const pending = self.objectBits(mctl_intpnd);
        const line0 = pending & ~self.ip_mux21;
        const line1 = pending & self.ip_mux21;
        const id0: u32 = if (self.status_interrupt) int_status else if (line0 != 0) @ctz(line0) + 1 else 0;
        const id1: u32 = if (line1 != 0) @ctz(line1) + 1 else 0;
        return id1 << 16 | id0;
    }

    /// Object index of message number `number` (0 stands for object 32,
    /// numbers above 32 wrap around).
    fn objectIndex(number: u32) u5 {
        return @intCast((number + object_count - 1) % object_count);
    }

    /// IF1 / IF2 command: copies the selected parts between the interface
    /// registers and the message object.
    fn transfer(self: *Controller, now: can.Time, index: u1) void {
        const set = &self.ifs[index];
        const cmd = set.cmd;
        const object_index = objectIndex(cmd & cmd_msg_num);
        const object = &self.objects[object_index];
        if (cmd & cmd_dir != 0) {
            const was_requested = object.mctl & mctl_txrqst != 0;
            if (cmd & cmd_mask != 0) object.msk = set.msk;
            if (cmd & cmd_arb != 0) object.arb = set.arb;
            if (cmd & cmd_control != 0) object.mctl = set.mctl & mctl_writable;
            if (cmd & cmd_data_a != 0) object.data[0] = set.data[0];
            if (cmd & cmd_data_b != 0) object.data[1] = set.data[1];
            if (cmd & cmd_txrqst != 0) object.mctl |= mctl_txrqst;
            if (!was_requested and object.mctl & mctl_txrqst != 0) self.requested_ps[object_index] = now.ps;
        } else {
            // The interface gets the flags as they were before clearing.
            if (cmd & cmd_mask != 0) set.msk = object.msk;
            if (cmd & cmd_arb != 0) set.arb = object.arb;
            if (cmd & cmd_control != 0) set.mctl = object.mctl;
            if (cmd & cmd_data_a != 0) set.data[0] = object.data[0];
            if (cmd & cmd_data_b != 0) set.data[1] = object.data[1];
            if (cmd & cmd_clrintpnd != 0) object.mctl &= ~@as(u32, mctl_intpnd);
            if (cmd & cmd_txrqst != 0) object.mctl &= ~@as(u32, mctl_newdat);
        }
        self.busy_end_ps[index] = now.ps + self.clockCyclesPs(busy_clocks);
    }

    /// IF3 automatic update from object `index`, after a reception.
    fn updateIf3(self: *Controller, index: u5) void {
        if (self.if3upd & @as(u32, 1) << index == 0) return;
        const object = &self.objects[index];
        const set = &self.ifs[2];
        const observed = self.if3obs & 0x1F;
        if (observed & if3obs_mask != 0) set.msk = object.msk;
        if (observed & if3obs_arb != 0) set.arb = object.arb;
        if (observed & if3obs_ctrl != 0) set.mctl = object.mctl;
        if (observed & if3obs_data_a != 0) set.data[0] = object.data[0];
        if (observed & if3obs_data_b != 0) set.data[1] = object.data[1];
        set.cmd = index + 1;
        self.if3obs = observed | observed << if3obs_status_shift | if3obs_if3upd;
    }

    // Control and error state.

    fn writeControl(self: *Controller, now: can.Time, value: u32) void {
        const old = self.ctl;
        // Software reset, from initialization mode only.
        if (value & ctl_swr != 0 and old & ctl_init != 0) return self.softwareReset();
        self.ctl = value & ~@as(u32, ctl_swr | ctl_initdbg);
        if (old & ctl_init != 0 and self.ctl & ctl_init == 0) {
            self.auto_bus_on_ps = null;
            if (self.bus_off) {
                self.recovery_end_ps = now.ps + recovery_bits * self.bitTimePs();
            } else {
                self.active_since_ps = now.ps;
            }
        }
        // Recovery only runs out of initialization mode.
        if (self.ctl & ctl_init != 0) self.recovery_end_ps = null;
    }

    /// CTL.SWR: registers back to their reset values, message objects kept.
    fn softwareReset(self: *Controller) void {
        const objects = self.objects;
        const ram_init = self.ram_init;
        self.reset(.warm);
        self.objects = objects;
        self.ram_init = ram_init;
    }

    fn endRecovery(self: *Controller) void {
        if (self.recovery_end_ps) |ps| self.active_since_ps = ps;
        self.recovery_end_ps = null;
        self.bus_off = false;
        self.tec = 0;
        self.rec = 0;
        self.updateErrorState();
    }

    /// Takes part in bus traffic: out of initialization mode, not bus-off.
    fn active(self: *const Controller) bool {
        return self.ctl & ctl_init == 0 and !self.bus_off;
    }

    fn silent(self: *const Controller) bool {
        return self.ctl & ctl_test != 0 and self.test_reg & test_silent != 0;
    }

    fn acknowledging(self: *const Controller) bool {
        return self.active() and !self.silent();
    }

    fn setLec(self: *Controller, lec: Lec) void {
        self.es = (self.es & ~@as(u32, es_lec)) | @intFromEnum(lec);
    }

    /// TXOK / RXOK / LEC change, status interrupt when enabled.
    fn busEvent(self: *Controller, ok_bit: u32, lec: Lec) void {
        self.es |= ok_bit;
        self.setLec(lec);
        if (self.ctl & ctl_sie != 0) self.status_interrupt = true;
    }

    /// ES error state from the counters; error interrupt on changes when
    /// enabled.
    fn updateErrorState(self: *Controller) void {
        var next = self.es & ~@as(u32, es_epass | es_ewarn | es_boff);
        if (self.tec >= 96 or self.rec >= 96) next |= es_ewarn;
        if (self.tec >= 128 or self.rec >= 128) next |= es_epass;
        if (self.bus_off) next |= es_boff;
        if (next != self.es and self.ctl & ctl_eie != 0) self.status_interrupt = true;
        self.es = next;
    }

    fn updateLines(self: *Controller, at: can.Time) void {
        const ids = self.interruptIds();
        const lines_now = [2]bool{ self.ctl & ctl_ie0 != 0 and ids & 0xFFFF != 0, self.ctl & ctl_ie1 != 0 and ids >> 16 != 0 };
        for (lines_now, self.interrupts, 0..) |level, interrupt, i| {
            const bit = self.glb_int_en & (@as(u32, 1) << @intCast(i));
            if (!level or bit == 0 or self.glb_int_flg & bit != 0) continue;
            self.glb_int_flg |= bit;
            if (interrupt) |out| out.raise();
        }
        for (lines_now, &self.lines, self.line_signals) |level, *line, signal| {
            if (level == line.*) continue;
            line.* = level;
            if (self.trace) |bus| bus.publishAt(signal, @intFromBool(level), at.cycle, at.ps);
        }
    }

    // Reception.

    fn receive(self: *Controller, end: can.Time, frame: *const Frame) void {
        if (!self.active() or frame.fd) return;
        defer self.updateLines(end);
        if (self.rec > 0) self.rec = if (self.rec > 127) 120 else self.rec - 1;
        self.busEvent(es_rxok, .none);
        self.updateErrorState();

        for (&self.objects, 0..) |*object, i| {
            if (!object.valid() or !object.accepts(frame)) continue;
            const index: u5 = @intCast(i);
            if (!frame.remote) {
                if (object.transmitObject()) continue;
                // FIFO buffers holding unread data pass the frame on.
                if (object.mctl & (mctl_newdat | mctl_eob) == mctl_newdat) continue;
                object.store(frame, true);
                object.mctl &= ~@as(u32, mctl_txrqst);
                self.updateIf3(index);
                return;
            }
            if (!object.transmitObject()) continue;
            if (object.mctl & mctl_rmten != 0) {
                // Answered with the object's data frame, object unchanged.
                if (object.mctl & mctl_txrqst == 0) self.requested_ps[index] = end.ps;
                object.mctl |= mctl_txrqst;
            } else if (object.mctl & mctl_umask != 0) {
                // Stored like a data frame: identifier, DLC, NEWDAT.
                object.store(frame, false);
                object.mctl &= ~@as(u32, mctl_txrqst);
                self.updateIf3(index);
            }
            return;
        }
    }

    // Transmission.

    fn transmitting(self: *const Controller) bool {
        return self.active() and !self.silent();
    }

    /// Lowest numbered object with a transmit request ready when the bus next
    /// becomes free.
    fn nextTx(self: *Controller) ?can.TxRequest {
        const bus = self.bus orelse return null;
        // Frame on the wire: the bus may still ask, nothing changes.
        if (bus.currentTransmitter() == self.node) {
            if (self.tx_index) |index| return .{ .frame = &self.tx_frame, .ready_ps = self.requested_ps[index] };
        }
        if (!self.transmitting()) return null;
        const candidates = self.objectBits(mctl_txrqst) & self.validBits();
        if (candidates == 0) return null;
        var earliest: u64 = std.math.maxInt(u64);
        var rest = candidates;
        while (rest != 0) : (rest &= rest - 1) earliest = @min(earliest, self.requested_ps[@ctz(rest)]);
        const start_ps = @max(earliest, bus.idle_at_ps, self.active_since_ps);
        rest = candidates;
        const winner: u5 = while (rest != 0) : (rest &= rest - 1) {
            const index: u5 = @intCast(@ctz(rest));
            if (self.requested_ps[index] <= start_ps) break index;
        } else unreachable;
        self.tx_index = winner;
        self.tx_frame = self.objects[winner].frame();
        return .{ .frame = &self.tx_frame, .ready_ps = self.requested_ps[winner] };
    }

    fn txDone(self: *Controller, end: can.Time, frame: *const Frame, acked: bool) void {
        _ = frame;
        const index = self.tx_index orelse return;
        self.tx_index = null;
        defer self.updateLines(end);
        const object = &self.objects[index];
        if (acked) {
            if (self.tec > 0) self.tec -= 1;
            const cleared: u32 = if (object.transmitObject()) mctl_txrqst | mctl_newdat else mctl_txrqst;
            object.mctl &= ~cleared;
            if (object.mctl & mctl_txie != 0) object.mctl |= mctl_intpnd;
            self.busEvent(es_txok, .none);
        } else {
            const bus = self.bus.?;
            if (bus.faultOf(self.node) == .tx_error) {
                self.busEvent(0, .bit1);
                self.tec += 8;
            } else {
                self.busEvent(0, .ack);
                // An error passive transmitter seeing no acknowledge keeps its
                // counter (ISO 11898-1 exception): a lone node never goes
                // bus-off.
                if (self.tec < 128) self.tec += 8;
            }
            if (self.ctl & ctl_dar != 0) object.mctl &= ~@as(u32, mctl_txrqst);
            if (self.tec > 255) {
                self.bus_off = true;
                self.ctl |= ctl_init;
                self.recovery_end_ps = null;
                if (self.ctl & ctl_abo != 0) self.auto_bus_on_ps = end.ps + self.clockCyclesPs(self.abotr);
            }
        }
        self.updateErrorState();
    }
};

const testing = std.testing;

/// Remote node: sends its queued frames in order from `ready_ps`, records what
/// it receives.
const Remote = struct {
    queue: []const Frame = &.{},
    ready_ps: u64 = 0,
    received: [16]struct { frame: Frame, end_ps: u64 } = undefined,
    received_len: usize = 0,

    pub fn nextTx(self: *Remote) ?can.TxRequest {
        if (self.queue.len == 0) return null;
        return .{ .frame = &self.queue[0], .ready_ps = self.ready_ps };
    }

    pub fn onTxDone(self: *Remote, _: can.Time, _: *const Frame, acked: bool) void {
        if (acked) self.queue = self.queue[1..];
    }

    pub fn onRx(self: *Remote, now: can.Time, frame: *const Frame) void {
        self.received[self.received_len] = .{ .frame = frame.*, .end_ps = now.ps };
        self.received_len += 1;
    }
};

/// Controller and a remote node on a 500 kbit/s bus, SYSCLK at its reset value
/// (2.5 MHz, 400 ns per cycle), CAN clock = SYSCLK, BTR set for 500 kbit/s.
/// The controller is left in initialization mode with CCE set.
const Fixture = struct {
    cycles: u64 = 0,
    time: timebase.TimeBase = undefined,
    clocks: clk.Clocks = .{},
    bus: can.Bus = .init("CANA", .{}),
    remote: Remote = .{},
    remote_id: can.NodeId = 0,
    ctl: Controller = undefined,

    const bit_ps = 2_000_000;

    fn init(f: *Fixture) !void {
        f.time = .init(&f.cycles, f.clocks.sysclkHz());
        f.clocks.time_base = &f.time;
        f.bus.time_base = &f.time;
        f.ctl = .{ .clocks = &f.clocks, .instance = .a };
        try f.ctl.attachBus(testing.allocator, &f.bus);
        f.remote_id = try f.bus.attach(testing.allocator, .of(Remote, &f.remote));
        f.set(ctl_offset, ctl_init | ctl_cce);
        // 1 + 2 + 2 quanta at 2.5 MHz.
        f.set(btr_offset, 0x1100);
        try testing.expectEqual(bit_ps, f.ctl.bitTimePs());
    }

    fn deinit(f: *Fixture) void {
        f.bus.deinit(testing.allocator);
    }

    fn set(f: *Fixture, offset: mmio.Offset, value: u32) void {
        f.ctl.write(offset, value, .w32);
    }

    fn get(f: *Fixture, offset: mmio.Offset) u32 {
        return f.ctl.read(offset, .w32);
    }

    /// IF1 write of `parts` (CMD bits) to object `number`.
    fn program(f: *Fixture, number: u32, msk: u32, arb: u32, mctl: u32, data: [2]u32, parts: u32) !void {
        try f.waitIdle(0);
        f.set(if1_offset + if_msk, msk);
        f.set(if1_offset + if_arb, arb);
        f.set(if1_offset + if_mctl, mctl);
        f.set(if1_offset + if_data, data[0]);
        f.set(if1_offset + if_datb, data[1]);
        f.set(if1_offset + if_cmd, cmd_dir | parts | number);
    }

    /// IF2 read of object `number` (every part, flags cleared as `extra` says).
    fn fetch(f: *Fixture, number: u32, extra: u32) !Interface {
        try f.waitIdle(1);
        const base = if1_offset + if_stride;
        f.set(base + if_cmd, cmd_mask | cmd_arb | cmd_control | cmd_data_a | cmd_data_b | extra | number);
        try f.waitIdle(1);
        return .{
            .msk = f.get(base + if_msk),
            .arb = f.get(base + if_arb),
            .mctl = f.get(base + if_mctl),
            .data = .{ f.get(base + if_data), f.get(base + if_datb) },
        };
    }

    fn waitIdle(f: *Fixture, index: u1) !void {
        var polls: usize = 0;
        while (f.ctl.read(if1_offset + @as(mmio.Offset, index) * if_stride, .w16) & cmd_busy != 0) : (polls += 1) {
            try testing.expect(polls < 100);
            f.cycles += 1;
            f.ctl.tick(1);
        }
    }

    /// Runs `ps` of emulated time, advancing the controller when it asks.
    fn run(f: *Fixture, ps: u64) void {
        const end = f.time.cycleAt(f.time.nowPs() + ps);
        while (f.cycles < end) {
            const step = @min(f.ctl.cyclesUntilChange(), end - f.cycles);
            f.cycles += step;
            f.ctl.tick(step);
        }
    }
};

const all_parts = cmd_mask | cmd_arb | cmd_control | cmd_data_a | cmd_data_b;

test "initialization, RAM init, software reset, byte-addressed accesses" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    // CAN_initRAM: done at once, message objects cleared.
    try f.program(3, 0, arb_msgval, 0, .{ 0, 0 }, cmd_arb);
    try testing.expectEqual(0b100, f.get(mval_21_offset));
    f.ctl.write(ram_init_offset, ram_init_raminit | ram_init_key, .w16);
    try testing.expectEqual(ram_init_done | ram_init_done_key, f.ctl.read(ram_init_offset, .w16) & 0x3F);
    try testing.expectEqual(0, f.get(mval_21_offset));

    // BTR needs INIT and CCE.
    f.set(ctl_offset, ctl_init);
    f.set(btr_offset, 0x2345);
    try testing.expectEqual(0x1100, f.get(btr_offset));

    // Software reset: registers back to reset values, objects kept.
    try f.program(4, 0, arb_msgval, 0, .{ 0, 0 }, cmd_arb);
    f.ctl.write(ctl_offset, f.ctl.read(ctl_offset, .w16) | ctl_swr, .w16);
    try testing.expectEqual(ctl_reset, f.get(ctl_offset));
    try testing.expectEqual(0x2301, f.get(btr_offset));
    try testing.expectEqual(0b1000, f.get(mval_21_offset));

    // Byte accesses reach one data byte, 16-bit accesses two, crossing
    // registers when unaligned.
    const data = if1_offset + if_data;
    for (0..8) |i| f.ctl.write(@intCast(data + i), @intCast(0xA0 + i), .w16);
    try testing.expectEqual(0xA3A2_A1A0, f.get(data));
    try testing.expectEqual(0xA7A6_A5A4, f.get(data + 4));
    try testing.expectEqual(0xA2A1, f.ctl.read(data + 1, .w16));
    try testing.expectEqual(0xA4A3, f.ctl.read(data + 3, .w16));
    try testing.expectEqual(0xA3A2, f.ctl.read(data + 2, .w16));
    // Reserved bytes past DATB read 0.
    try testing.expectEqual(0x00A7, f.ctl.read(data + 7, .w16));

    // Device reset clears the message RAM.
    f.ctl.reset(.warm);
    try testing.expectEqual(0, f.get(mval_21_offset));
    try testing.expectEqual(ctl_reset, f.get(ctl_offset));
}

test "interface transfers: busy handshake, partial transfers, flag clearing" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.program(5, 0x1FFF_0000, arb_msgval | 0x123 << arb_std_shift, mctl_eob | mctl_umask | 4, .{ 0x0403_0201, 0 }, all_parts);
    // BUSY for 6 CAN clocks; IF registers locked meanwhile.
    try testing.expect(f.ctl.read(if1_offset + if_cmd, .w16) & cmd_busy != 0);
    f.set(if1_offset + if_arb, 0);
    try testing.expectEqual(arb_msgval | 0x123 << arb_std_shift, f.get(if1_offset + if_arb));
    try f.waitIdle(0);
    try testing.expectEqual(6, f.cycles);

    var read_back = try f.fetch(5, 0);
    try testing.expectEqual(0x1FFF_0000, read_back.msk);
    try testing.expectEqual(mctl_eob | mctl_umask | 4, read_back.mctl);
    try testing.expectEqual(0x0403_0201, read_back.data[0]);

    // Data only, with a transmit request.
    try f.program(5, 0, 0, 0, .{ 0xAABB_CCDD, 0x1122 }, cmd_data_a | cmd_txrqst);
    read_back = try f.fetch(5, 0);
    try testing.expectEqual(mctl_eob | mctl_umask | mctl_txrqst | 4, read_back.mctl);
    try testing.expectEqual(0xAABB_CCDD, read_back.data[0]);
    try testing.expectEqual(0, read_back.data[1]);
    try testing.expectEqual(1 << 4, f.get(txrq_21_offset));
    try testing.expectEqual(0b1, f.get(txrq_x_offset));

    // Reads clear NEWDAT / INTPND, the interface shows them as they were.
    try f.program(5, 0, 0, mctl_newdat | mctl_intpnd | 4, .{ 0, 0 }, cmd_control);
    try testing.expectEqual(1 << 4, f.get(ndat_21_offset));
    try testing.expectEqual(5, f.get(int_offset));
    read_back = try f.fetch(5, cmd_txrqst | cmd_clrintpnd);
    try testing.expectEqual(mctl_newdat | mctl_intpnd | 4, read_back.mctl);
    try testing.expectEqual(0, f.get(ndat_21_offset));
    try testing.expectEqual(0, f.get(ipen_21_offset));
    try testing.expectEqual(0, f.get(int_offset));
}

test "reception: masks, frame format, FIFO, message lost, remote frames, IF3 update" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    // 1: standard 0x100..0x1FF, format checked. 2..3: FIFO, extended
    // 0x123456xx. 4: extended 0x18FF1234 exactly. 6: transmit 0x7E0,
    // answers remote frames. 7: transmit 0x7E1, stores remote frames.
    try f.program(1, msk_mxtd | 0x700 << arb_std_shift, arb_msgval | 0x100 << arb_std_shift, mctl_umask | mctl_eob | mctl_rxie, .{ 0, 0 }, all_parts);
    try f.program(2, msk_mxtd | 0x1FFF_FF00, arb_msgval | arb_xtd | 0x1234_5600, mctl_umask, .{ 0, 0 }, all_parts);
    try f.program(3, msk_mxtd | 0x1FFF_FF00, arb_msgval | arb_xtd | 0x1234_5600, mctl_umask | mctl_eob, .{ 0, 0 }, all_parts);
    try f.program(4, 0, arb_msgval | arb_xtd | 0x18FF_1234, mctl_eob, .{ 0, 0 }, all_parts);
    try f.program(6, 0, arb_msgval | arb_dir | 0x7E0 << arb_std_shift, mctl_rmten | mctl_eob | 2, .{ 0xBBAA, 0 }, all_parts);
    try f.program(7, 0, arb_msgval | arb_dir | 0x7E1 << arb_std_shift, mctl_umask | mctl_eob, .{ 0, 0 }, all_parts);
    f.set(if3obs_offset, if3obs_arb | if3obs_data_a);
    f.set(if3upd_offset, 1 << 2);
    f.set(ctl_offset, 0);

    const frames = [_]Frame{
        .classic(0x150, false, &.{ 1, 2, 3 }),
        // Extended with standard-looking bits: rejected by object 1 (MXTD).
        .classic(0x150 << 18, true, &.{}),
        .classic(0x1234_5601, true, &.{0x11}),
        .classic(0x1234_5602, true, &.{0x22}),
        .classic(0x1234_5603, true, &.{0x33}),
        .classic(0x18FF_1234, true, &.{ 9, 8, 7, 6, 5, 4, 3, 2 }),
        .classic(0x18FF_1235, true, &.{}),
        .{ .id = 0x7E0, .remote = true, .dlc = 2 },
        .{ .id = 0x7E1, .remote = true, .dlc = 5 },
    };
    f.remote.queue = &frames;
    f.run(2_000 * Fixture.bit_ps);
    try testing.expectEqual(0, f.remote.queue.len);

    try testing.expectEqual(0b100_1111, f.get(ndat_21_offset));
    var object = try f.fetch(1, cmd_txrqst | cmd_clrintpnd);
    try testing.expectEqual(arb_msgval | 0x150 << arb_std_shift, object.arb);
    try testing.expectEqual(mctl_newdat | mctl_intpnd | mctl_umask | mctl_eob | mctl_rxie | 3, object.mctl);
    try testing.expectEqual(0x03_0201, object.data[0] & 0xFF_FFFF);
    // FIFO: 01 then 02; 03 overwrote 02 in the last object (EOB).
    object = try f.fetch(2, cmd_txrqst);
    try testing.expectEqual(arb_msgval | arb_xtd | 0x1234_5601, object.arb);
    object = try f.fetch(3, cmd_txrqst);
    try testing.expectEqual(arb_msgval | arb_xtd | 0x1234_5603, object.arb);
    try testing.expectEqual(mctl_msglst, object.mctl & mctl_msglst);
    // IF3 follows object 3: arbitration and data A, read pending flags.
    try testing.expectEqual(if3obs_if3upd | 0x0A00 | if3obs_arb | if3obs_data_a, f.get(if3obs_offset));
    try testing.expectEqual(arb_msgval | arb_xtd | 0x1234_5603, f.get(if3_offset + if_arb));
    try testing.expectEqual(0x33, f.get(if3_offset + if_data) & 0xFF);
    try testing.expectEqual(if3obs_arb | if3obs_data_a, f.get(if3obs_offset));
    object = try f.fetch(4, cmd_txrqst);
    try testing.expectEqual(0x0607_0809, object.data[0]);
    try testing.expectEqual(0x0203_0405, object.data[1]);

    // Remote 0x7E0 answered by object 6 with its data; remote 0x7E1 stored
    // in object 7 (UMASK, MDIR = 0) with its DLC.
    try testing.expectEqual(1, f.remote.received_len);
    const answer = f.remote.received[0].frame;
    try testing.expectEqual(0x7E0, answer.id);
    try testing.expect(!answer.remote);
    try testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB }, answer.payload());
    object = try f.fetch(7, cmd_txrqst);
    try testing.expectEqual(mctl_newdat | mctl_umask | mctl_eob | 5, object.mctl);
    try testing.expectEqual(es_txok | es_rxok, f.get(es_offset) & (es_txok | es_rxok | es_lec));
    try testing.expectEqual(@intFromEnum(Lec.no_event), f.get(es_offset) & es_lec);
}

test "transmission: object priority, remote requests, retransmission, bus-off, recovery" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try f.program(9, 0, arb_msgval | arb_dir | 0x100 << arb_std_shift, mctl_eob | mctl_txie | 1, .{ 0x99, 0 }, all_parts);
    try f.program(3, 0, arb_msgval | arb_dir | 0x700 << arb_std_shift, mctl_eob | 1, .{ 0x33, 0 }, all_parts);
    // Receive object: requests a remote frame.
    try f.program(5, 0, arb_msgval | arb_xtd | 0x1ABC_DEF0, mctl_eob | 4, .{ 0, 0 }, all_parts);
    f.set(ip_mux21_offset, 1 << 8);
    // Requested in initialization mode: they compete when INIT is cleared.
    try f.program(9, 0, 0, 0, .{ 0, 0 }, cmd_txrqst);
    try f.program(3, 0, 0, 0, .{ 0, 0 }, cmd_txrqst);
    try f.program(5, 0, 0, 0, .{ 0, 0 }, cmd_txrqst);
    f.run(100 * Fixture.bit_ps);
    try testing.expectEqual(0, f.remote.received_len);
    f.set(ctl_offset, ctl_ie1);
    f.run(1_000 * Fixture.bit_ps);

    // Lowest object number first, whatever the identifier.
    try testing.expectEqual(3, f.remote.received_len);
    for ([_]u29{ 0x700, 0x1ABC_DEF0, 0x100 }, f.remote.received[0..3]) |id, received| {
        try testing.expectEqual(id, received.frame.id);
    }
    try testing.expect(f.remote.received[1].frame.remote);
    try testing.expectEqual(4, f.remote.received[1].frame.dlc);
    try testing.expectEqual(0, f.get(txrq_21_offset));
    // Object 9 interrupt on line 1.
    try testing.expectEqual(1 << 8, f.get(ipen_21_offset));
    try testing.expectEqual(9 << 16, f.get(int_offset));
    try testing.expectEqual(.{ false, true }, f.ctl.lines);

    // TXOK until ES is read.
    try testing.expectEqual(es_txok, f.get(es_offset) & (es_txok | es_lec));
    try testing.expectEqual(@intFromEnum(Lec.no_event), f.get(es_offset) & (es_txok | es_lec));

    // Unacknowledged: retransmitted, error passive at 128, never bus-off.
    f.bus.setFault(f.remote_id, .no_ack);
    try f.program(3, 0, 0, 0, .{ 0, 0 }, cmd_txrqst);
    f.run(20_000 * Fixture.bit_ps);
    try testing.expectEqual(128, f.get(errc_offset) & 0xFF);
    try testing.expectEqual(es_epass | es_ewarn | @as(u32, @intFromEnum(Lec.ack)), f.get(es_offset) & 0xFF);
    f.bus.setFault(f.remote_id, .none);
    f.run(200 * Fixture.bit_ps);
    try testing.expectEqual(127, f.get(errc_offset) & 0xFF);
    try testing.expectEqual(4, f.remote.received_len);

    // DAR: a failed frame is not sent again.
    f.set(ctl_offset, ctl_dar);
    f.bus.setFault(f.remote_id, .no_ack);
    try f.program(3, 0, 0, 0, .{ 0, 0 }, cmd_txrqst);
    f.run(200 * Fixture.bit_ps);
    try testing.expectEqual(0, f.get(txrq_21_offset));
    f.bus.setFault(f.remote_id, .none);

    // Transmit errors: bus-off once TEC exceeds 255, INIT set.
    f.set(ctl_offset, 0);
    f.bus.setFault(f.ctl.node, .tx_error);
    try f.program(3, 0, 0, 0, .{ 0, 0 }, cmd_txrqst);
    f.run(20_000 * Fixture.bit_ps);
    try testing.expectEqual(es_boff | es_epass | es_ewarn, f.get(es_offset) & (es_boff | es_epass | es_ewarn));
    try testing.expectEqual(ctl_init, f.get(ctl_offset) & ctl_init);

    // Recovery: 128 x 11 bit times after INIT is cleared.
    f.bus.setFault(f.ctl.node, .none);
    f.set(ctl_offset, 0);
    f.run((recovery_bits - 1) * Fixture.bit_ps);
    try testing.expectEqual(es_boff, f.get(es_offset) & es_boff);
    f.run(2 * Fixture.bit_ps);
    try testing.expectEqual(0, f.get(es_offset) & (es_boff | es_epass | es_ewarn));
    try testing.expectEqual(0, f.get(errc_offset));
    // The pending frame goes out.
    f.run(200 * Fixture.bit_ps);
    try testing.expectEqual(5, f.remote.received_len);
    try testing.expectEqual(0, f.get(txrq_21_offset));

    // Auto-bus-on: INIT cleared ABOTR clocks after bus-off, then recovery.
    f.set(abotr_offset, 1000);
    f.set(ctl_offset, ctl_abo);
    f.bus.setFault(f.ctl.node, .tx_error);
    try f.program(3, 0, 0, 0, .{ 0, 0 }, cmd_txrqst);
    f.run(20_000 * Fixture.bit_ps);
    f.bus.setFault(f.ctl.node, .none);
    f.run((recovery_bits + 400) * Fixture.bit_ps);
    try testing.expectEqual(0, f.get(es_offset) & es_boff);
    try testing.expectEqual(6, f.remote.received_len);
}

const devices = @import("../../device/root.zig");

/// Runs `dcan_echo` (or its interrupt-driven variant, `isr`) on `device`
/// against a scripted node; checks every accepted frame is echoed with ID + 1
/// and the remote frame answered.
fn expectDcanEcho(elf_bytes: []const u8, device: *const devices.Device, sysclk_hz: u64, isr: bool) !void {
    const elf_mod = @import("../../elf.zig");
    const loader = @import("../../loader.zig");
    const memory = @import("../../memory.zig");
    const peripherals = @import("../../peripherals.zig");
    const board = @import("../../board/root.zig");
    const scripted = @import("scripted.zig");
    const Cpu = @import("../../cpu.zig").Cpu;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, elf_bytes);
    var mem = try memory.Memory.init(arena, device.regions);
    var periph: peripherals.Peripherals = .{};
    try periph.attach(&mem, arena, &device.peripherals);
    periph.clocks.xtal_hz = board.presetByName(device.default_preset).?.xtal_hz;
    _ = try loader.load(&mem, &elf);
    var cpu = Cpu.init(&mem, try loader.entryPoint(&elf, .auto, device.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    cpu.lpmcr = device.peripherals.lpmcr;
    var time: timebase.TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;

    // Accepted: standard range (object 1), extended FIFO burst (objects 2..4,
    // read before the FIFO wraps), extended exact ID (object 5).
    // Rejected: standard outside the range, extended outside the masks,
    // extended frame with a standard-range identifier. 7E0#R is answered by
    // object 6 with the echo count, 4 bytes.
    var error_line: usize = 0;
    var node: scripted.ScriptedNode = try .parse(arena,
        \\(0.010000) can0 150#DEADBEEF
        \\(0.010000) can0 18FF1234#0102030405060708
        \\(0.010000) can0 250#AA
        \\(0.010000) can0 18FF1236#AA
        \\(0.010000) can0 00000150#AA
        \\(0.012000) can0 12345600#00
        \\(0.012000) can0 123456A2#0101
        \\(0.012000) can0 123456FE#020202
        \\(0.016000) can0 1FF#
        \\(0.018000) can0 7E0#R
    , .{}, &error_line);
    var bus: can.Bus = .init("CANA", .{});
    bus.time_base = &time;
    _ = try bus.attach(arena, .of(scripted.ScriptedNode, &node));
    const module = &periph.dcans()[0];
    try module.attachBus(arena, &bus);

    const accepted = [_]usize{ 0, 1, 5, 6, 7, 8 };
    // 50 ms at most.
    const max_cycles = sysclk_hz / 20;
    while (!node.isDone() or node.received.items.len < accepted.len + 1) {
        try testing.expectEqual(.none, try cpu.run(cpu.cycles + 100_000));
        try testing.expect(cpu.cycles < max_cycles);
    }
    try testing.expectEqual(sysclk_hz, periph.clocks.sysclkHz());
    try testing.expectEqual(2_000_000, module.bitTimePs());

    try testing.expectEqual(accepted.len + 1, node.received.items.len);
    for (accepted) |i| {
        const request = &node.script[i].frame;
        const echo = for (node.received.items) |received| {
            if (received.frame.id == request.id + 1 and received.frame.extended == request.extended) break received;
        } else return error.TestMissingEcho;
        try testing.expectEqualSlices(u8, request.payload(), echo.frame.payload());
    }
    const answer = node.received.items[node.received.items.len - 1].frame;
    try testing.expectEqual(0x7E0, answer.id);
    try testing.expect(!answer.remote);
    try testing.expectEqualSlices(u8, &.{ accepted.len, 0, 0, 0 }, answer.payload());

    const symbol = struct {
        fn address(e: *const elf_mod.Elf, name: []const u8) memory.Address {
            return @intCast(e.findSymbol(name).?.value);
        }
    };
    try testing.expectEqual(accepted.len, try mem.read32(symbol.address(&elf, "rxCount")));
    try testing.expectEqual(accepted.len, try mem.read32(symbol.address(&elf, "txCount")));
    try testing.expectEqual(0, try mem.read32(symbol.address(&elf, "busOffCount")));
    try testing.expectEqual(0, try mem.read32(symbol.address(&elf, "txErrCount")));
    try testing.expectEqual(0x1FF, try mem.read32(symbol.address(&elf, "lastRxId")));
    try testing.expectEqual(0, try mem.read16(symbol.address(&elf, "lastRxExtended")));
    try testing.expectEqual(0, module.txRequests() & ~@as(u32, 1 << 5));
    if (isr) {
        // One interrupt per received frame, the CPU asleep in between.
        try testing.expectEqual(accepted.len, try mem.read32(symbol.address(&elf, "isrCount")));
        try testing.expect(cpu.instructions < cpu.cycles / 10);
        try testing.expectEqual(0, module.glb_int_flg);
    }
}

test "dcan_echo on F28P65x CANA: masks, FIFO, extended and standard IDs, remote frame answer" {
    try expectDcanEcho(@embedFile("dcan_echo_elf"), &devices.f28p65x, 200_000_000, false);
}

test "dcan_echo on F28004x CANA" {
    try expectDcanEcho(@embedFile("dcan_echo_f28004x_elf"), &devices.f280049, 100_000_000, false);
}

test "dcan_echo_isr on F28P65x CANA: same echoes from the receive object interrupts" {
    try expectDcanEcho(@embedFile("dcan_echo_isr_elf"), &devices.f28p65x, 200_000_000, true);
}

test "dcan_echo_isr on F28004x CANA" {
    try expectDcanEcho(@embedFile("dcan_echo_isr_f28004x_elf"), &devices.f280049, 100_000_000, true);
}

test "interrupts: GLB_INT_FLG set by an enabled active line raises the PIE, again after GLB_INT_CLR while active" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var p: pie.Pie = .{};
    p.channel_enables[8] = 0x30;
    f.ctl.interrupts = .{
        .ofRoute(&p, .{ .source = .{ .dcan0 = 0 }, .group = 9, .channel = 5 }),
        .ofRoute(&p, .{ .source = .{ .dcan1 = 0 }, .group = 9, .channel = 6 }),
    };
    f.set(ctl_offset, ctl_init | ctl_cce | ctl_ie0);
    // Object 3 interrupt pending, line 0: no global enable yet.
    try f.program(3, 0, 0, mctl_intpnd, .{ 0, 0 }, cmd_control);
    try testing.expectEqual(3, f.get(int_offset));
    try testing.expectEqual(.{ true, false }, f.ctl.lines);
    try testing.expectEqual(0, f.get(glb_int_flg_offset));
    try testing.expectEqual(0, p.flags[8]);
    f.set(glb_int_en_offset, 0x3);
    try testing.expectEqual(1, f.get(glb_int_flg_offset));
    try testing.expectEqual(0x10, p.flags[8]);
    // Cleared while the object is still pending: set and raised again.
    p.flags[8] = 0;
    f.set(glb_int_clr_offset, 1);
    try testing.expectEqual(1, f.get(glb_int_flg_offset));
    try testing.expectEqual(0x10, p.flags[8]);
    // INTPND cleared through IF2 first: the flag stays clear.
    p.flags[8] = 0;
    _ = try f.fetch(3, cmd_clrintpnd);
    f.set(glb_int_clr_offset, 1);
    try testing.expectEqual(0, f.get(glb_int_flg_offset));
    try testing.expectEqual(0, p.flags[8]);
    try testing.expectEqual(.{ false, false }, f.ctl.lines);
}
