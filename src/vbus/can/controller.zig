//! On-chip MCAN modules (MCANA, MCANB): the register adapter between firmware
//! and the virtual CAN bus. Each module is the MCAN subsystem wrapper (MCANSS)
//! around a Bosch M_CAN core and its message RAM; this model covers classic CAN
//! operation of the core.
//!
//! Address map: the M_CAN register and message RAM layouts are in bytes, and
//! the C28x reaches them with one word address per byte address (driverlib
//! adds M_CAN byte offsets to word addresses, 32-bit accesses only). A 32-bit
//! access at offset `o` hits the 32-bit word at byte address `o & ~3`; a 16-bit
//! access hits the half `(o >> 1) & 1` of it (unverified on silicon).
//!
//! Firmware configures the core in initialization mode (CCCR.INIT, then CCE to
//! unlock the protected registers), lays out the message RAM (filters, RX FIFOs,
//! dedicated RX buffers, TX buffers and FIFO/queue, TX event FIFO), then leaves
//! INIT. From then on, the module:
//! * offers its highest priority pending TX buffer to the bus (dedicated
//!   buffers and the FIFO head, or every queue buffer, lowest identifier
//!   first), and retransmits failed frames unless CCCR.DAR is set;
//! * filters received frames (standard / extended filter lists, XIDAM, GFC) into
//!   RX FIFO 0/1 (blocking or overwrite mode) or dedicated RX buffers (NDAT);
//! * stamps frames at their start of frame with the timestamp counter (TSCC,
//!   in nominal bit times), runs the timeout counter (TOCC/TOCV);
//! * keeps the error counters: 0 unless the bus reports errors (unacknowledged
//!   frames, injected transmit errors), with error passive, bus-off (INIT set)
//!   and recovery (128 x 11 bit times after firmware clears INIT).
//!
//! Frames are timed by the bus at its own bit rate; the bit time configured in
//! NBTP (MCAN clock from CLKSRCCTL2 / AUXCLKDIVSEL) only paces the timestamp
//! and timeout counters and the bus-off recovery.
//!
//! Interrupts: IR flags enabled in IE drive line INT0 or INT1 (ILS, ILE); the
//! lines are published as trace signals and interrupt the CPU through their
//! PIE channels on a rising edge. Writing the line number + 1 to MCANSS_EOI
//! (1 for INT0, 2 for INT1, as driverlib's ISRs do) raises the line's PIE
//! channel again if it is still active, so flags left set by an ISR are not
//! lost. The MCANSS external timestamp interrupt registers (IE, IES, IECS,
//! IRS, ICS) hold their enable and raw status, the interrupt itself is not
//! delivered (no external timestamp counter).
//!
//! Not modelled: CAN FD operation (FD frames are carried when CCCR.FDOE is set,
//! and dropped on reception otherwise), test and loopback modes, clock stop
//! beyond the CSR/CSA handshake, the external timestamp counter (TSCC.TSS = 2
//! reads 0), the message RAM watchdog, ECC (the ECC aggregator reads 0), debug
//! message handling of RX buffers, error-passive transmit suspension.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("../../mmio.zig");
const memory = @import("../../memory.zig");
const clk = @import("../../clocks.zig");
const timebase = @import("../../timebase.zig");
const trace = @import("../../trace.zig");
const can = @import("bus.zig");
const pie = @import("../../pie.zig");

const Frame = can.Frame;

/// Message RAM, MCANSS, M_CAN core and ECC aggregator, up to the next frame
/// (IPC_CPUXTOCPUX at 0x5CE00 after MCANB).
pub const frame_words = 0x1E00;

/// Device offsets of the module parts.
pub const msg_ram_bytes = 0x1400;
pub const mcanss_offset = 0x1400;
pub const core_offset = 0x1600;
pub const ecc_offset = 0x1800;

pub const Instance = enum { a, b };

pub const mcanss_stat_mem_init_done = 0x2;

pub const cccr_init = 0x1;
pub const cccr_cce = 0x2;
pub const cccr_asm = 0x4;
pub const cccr_csa = 0x8;
pub const cccr_csr = 0x10;
pub const cccr_mon = 0x20;
pub const cccr_dar = 0x40;
pub const cccr_test = 0x80;
pub const cccr_fdoe = 0x100;
pub const cccr_brse = 0x200;
pub const cccr_pxhd = 0x1000;
pub const cccr_efbi = 0x2000;
pub const cccr_txp = 0x4000;
pub const cccr_niso = 0x8000;
/// Bits only written with CCE set.
const cccr_config = cccr_asm | cccr_mon | cccr_dar | cccr_test | cccr_fdoe | cccr_brse | cccr_pxhd |
    cccr_efbi | cccr_txp | cccr_niso;

pub const psr_lec = 0x7;
pub const psr_act = 0x18;
pub const psr_ep = 0x20;
pub const psr_ew = 0x40;
pub const psr_bo = 0x80;
pub const psr_dlec = 0x700;

/// PSR.LEC codes.
pub const Lec = enum(u3) { none = 0, stuff = 1, form = 2, ack = 3, bit1 = 4, bit0 = 5, crc = 6, no_change = 7 };

pub const ir_rf0n = 0x1;
pub const ir_rf0w = 0x2;
pub const ir_rf0f = 0x4;
pub const ir_rf0l = 0x8;
pub const ir_rf1n = 0x10;
pub const ir_rf1w = 0x20;
pub const ir_rf1f = 0x40;
pub const ir_rf1l = 0x80;
pub const ir_hpm = 0x100;
pub const ir_tc = 0x200;
pub const ir_tcf = 0x400;
pub const ir_tfe = 0x800;
pub const ir_tefn = 0x1000;
pub const ir_tefw = 0x2000;
pub const ir_teff = 0x4000;
pub const ir_tefl = 0x8000;
pub const ir_tsw = 0x10000;
pub const ir_too = 0x40000;
pub const ir_drx = 0x80000;
pub const ir_elo = 0x400000;
pub const ir_ep = 0x800000;
pub const ir_ew = 0x1000000;
pub const ir_bo = 0x2000000;
pub const ir_pea = 0x8000000;
const ir_all = 0x3FFF_FFFF;

/// RXFnS and TXEFS share their layout.
const fifo_status_full = 0x100_0000;
const fifo_status_lost = 0x200_0000;
const txfqs_tfqf = 0x20_0000;

/// Data field sizes selected by RXESC / TXESC.
const data_sizes = [8]u32{ 8, 12, 16, 20, 24, 32, 48, 64 };

/// Bit times of a bus-off recovery: 128 occurrences of 11 recessive bits.
const recovery_bits = 128 * 11;

/// M_CAN core register at byte offset `byte_offset`, as a register file entry
/// (register files count offsets in 16-bit words).
fn reg(comptime name: []const u8, comptime byte_offset: u16, comptime fields: struct {
    reset: u32 = 0,
    read_only: u32 = 0,
    w1c: u32 = 0,
}) mmio.Register {
    return .{
        .name = name,
        .offset = byte_offset / 2,
        .width = .w32,
        .reset = fields.reset,
        .read_only = fields.read_only,
        .w1c = fields.w1c,
    };
}

pub const Controller = struct {
    /// MCAN clock source and time base.
    clocks: *const clk.Clocks,
    instance: Instance,
    /// Set by `attachBus`. Null: nothing connected, nothing is ever sent or
    /// received.
    bus: ?*can.Bus = null,
    node: can.NodeId = 0,
    port: Port = undefined,
    regs: Regs = .init,
    ss_regs: SsRegs = .init,
    ram: [msg_ram_bytes / 4]u32 = @splat(0),
    /// CPU cycles the device was advanced by, for timestamps without a time base.
    elapsed: u64 = 0,
    /// Transmit error counter; above 255 means bus-off.
    tec: u16 = 0,
    rec: u8 = 0,
    bus_off: bool = false,
    /// End of the bus-off recovery in progress.
    recovery_end_ps: ?u64 = null,
    /// When each TX buffer transmission was requested.
    requested_ps: [32]u64 = @splat(0),
    /// TX FIFO get and put indices (buffer numbers, FIFO mode).
    fifo_get: u5 = 0,
    fifo_put: u5 = 0,
    /// TX buffer offered to the bus at the last arbitration, and its frame.
    tx_index: ?u5 = null,
    tx_frame: Frame = undefined,
    /// Origin of the timestamp counter.
    tsc_origin_ps: u64 = 0,
    /// Timestamp counter wrap-arounds already reported (IR.TSW).
    tsc_wraps: u64 = 0,
    /// Start of the timeout counter down-count, null while held at TOP.
    toc_origin_ps: ?u64 = null,
    toc_expired: bool = false,
    /// Interrupt lines, published on `trace` once connected.
    trace: ?*trace.Bus = null,
    line_signals: [2]trace.SignalId = .{ 0, 0 },
    lines: [2]bool = .{ false, false },
    /// PIE channels of INT0 and INT1, null when not wired.
    interrupts: [2]?pie.Line = .{ null, null },

    pub const Regs = mmio.RegisterFile(&.{
        reg("CREL", 0x00, .{ .reset = 0x3233_0000, .read_only = 0xFFFF_FFFF }),
        reg("ENDN", 0x04, .{ .reset = 0x8765_4321, .read_only = 0xFFFF_FFFF }),
        reg("CUST", 0x08, .{}),
        reg("DBTP", 0x0C, .{ .reset = 0x0000_0A33 }),
        // RX: bus level, recessive.
        reg("TEST", 0x10, .{ .reset = 0x80, .read_only = 0xFFFF_FF80 }),
        reg("RWD", 0x14, .{ .read_only = 0xFF00 }),
        reg("CCCR", 0x18, .{ .reset = cccr_init, .read_only = cccr_csa }),
        reg("NBTP", 0x1C, .{ .reset = 0x0600_0A03 }),
        reg("TSCC", 0x20, .{}),
        reg("TSCV", 0x24, .{ .read_only = 0xFFFF_FFFF }),
        reg("TOCC", 0x28, .{ .reset = 0xFFFF_0000 }),
        reg("TOCV", 0x2C, .{ .reset = 0xFFFF, .read_only = 0xFFFF_FFFF }),
        reg("ECR", 0x40, .{ .read_only = 0xFFFF_FFFF }),
        reg("PSR", 0x44, .{ .reset = 0x707, .read_only = 0xFFFF_FFFF }),
        reg("TDCR", 0x48, .{}),
        reg("IR", 0x50, .{ .read_only = ~@as(u32, ir_all), .w1c = ir_all }),
        reg("IE", 0x54, .{}),
        reg("ILS", 0x58, .{}),
        reg("ILE", 0x5C, .{}),
        reg("GFC", 0x80, .{}),
        reg("SIDFC", 0x84, .{}),
        reg("XIDFC", 0x88, .{}),
        reg("XIDAM", 0x90, .{ .reset = 0x1FFF_FFFF }),
        reg("HPMS", 0x94, .{ .read_only = 0xFFFF_FFFF }),
        reg("NDAT1", 0x98, .{ .w1c = 0xFFFF_FFFF }),
        reg("NDAT2", 0x9C, .{ .w1c = 0xFFFF_FFFF }),
        reg("RXF0C", 0xA0, .{}),
        reg("RXF0S", 0xA4, .{ .read_only = 0xFFFF_FFFF }),
        reg("RXF0A", 0xA8, .{}),
        reg("RXBC", 0xAC, .{}),
        reg("RXF1C", 0xB0, .{}),
        reg("RXF1S", 0xB4, .{ .read_only = 0xFFFF_FFFF }),
        reg("RXF1A", 0xB8, .{}),
        reg("RXESC", 0xBC, .{}),
        reg("TXBC", 0xC0, .{}),
        reg("TXFQS", 0xC4, .{ .read_only = 0xFFFF_FFFF }),
        reg("TXESC", 0xC8, .{}),
        reg("TXBRP", 0xCC, .{ .read_only = 0xFFFF_FFFF }),
        reg("TXBAR", 0xD0, .{}),
        reg("TXBCR", 0xD4, .{}),
        reg("TXBTO", 0xD8, .{ .read_only = 0xFFFF_FFFF }),
        reg("TXBCF", 0xDC, .{ .read_only = 0xFFFF_FFFF }),
        reg("TXBTIE", 0xE0, .{}),
        reg("TXBCIE", 0xE4, .{}),
        reg("TXEFC", 0xF0, .{}),
        reg("TXEFS", 0xF4, .{ .read_only = 0xFFFF_FFFF }),
        reg("TXEFA", 0xF8, .{}),
    });

    /// MCANSS wrapper registers, from `mcanss_offset`. Message RAM
    /// initialization is instantaneous: MEM_INIT_DONE is set from reset.
    pub const SsRegs = mmio.RegisterFile(&.{
        reg("PID", 0x00, .{ .read_only = 0xFFFF_FFFF }),
        reg("CTRL", 0x04, .{}),
        reg("STAT", 0x08, .{ .reset = mcanss_stat_mem_init_done, .read_only = 0xFFFF_FFFF }),
        reg("ICS", 0x0C, .{}),
        reg("IRS", 0x10, .{}),
        reg("IECS", 0x14, .{}),
        reg("IE", 0x18, .{}),
        reg("IES", 0x1C, .{}),
        reg("EOI", 0x20, .{}),
        reg("EXT_TS_PRESCALER", 0x24, .{}),
        reg("EXT_TS_UNSERVICED_INTR_CNTR", 0x28, .{}),
    });

    /// Writable only with CCCR.INIT and CCCR.CCE set.
    const protected = [_][]const u8{
        "DBTP",  "TEST",  "RWD",   "NBTP", "TSCC",  "TOCC",  "TDCR", "GFC",   "SIDFC",
        "XIDFC", "XIDAM", "RXF0C", "RXBC", "RXF1C", "RXESC", "TXBC", "TXESC", "TXEFC",
    };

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

    /// Device offset of the M_CAN core register `name`.
    pub fn coreOffset(comptime name: []const u8) mmio.Offset {
        return core_offset + Regs.offsetOf(name) * 2;
    }

    /// Device offset of the MCANSS register `name`.
    pub fn ssOffset(comptime name: []const u8) mmio.Offset {
        return mcanss_offset + SsRegs.offsetOf(name) * 2;
    }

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
        if (offset < msg_ram_bytes) {
            const word = self.ram[offset >> 2];
            return switch (width) {
                .w32 => word,
                .w16 => if (offset & 2 != 0) word >> 16 else word & 0xFFFF,
            };
        }
        if (offset < core_offset) {
            const local = (offset - mcanss_offset) >> 1;
            return switch (local & ~@as(mmio.Offset, 1)) {
                SsRegs.offsetOf("IES"), SsRegs.offsetOf("IECS") => self.ss_regs.read(SsRegs.offsetOf("IE") | (local & 1), width),
                SsRegs.offsetOf("ICS") => self.ss_regs.read(SsRegs.offsetOf("IRS") | (local & 1), width),
                else => self.ss_regs.read(local, width),
            };
        }
        if (offset >= ecc_offset) return 0;
        const local = (offset - core_offset) >> 1;
        switch (local & ~@as(mmio.Offset, 1)) {
            Regs.offsetOf("TSCV") => self.regs.set("TSCV", self.timestampAt(self.timeNow().ps)),
            Regs.offsetOf("TOCV") => self.regs.set("TOCV", self.timeoutValue(self.timeNow().ps)),
            Regs.offsetOf("PSR") => {
                const value = self.regs.read(local, width);
                // LEC and DLEC read as "no change" once read.
                self.regs.set("PSR", self.regs.get("PSR") | psr_lec | psr_dlec);
                return value;
            },
            Regs.offsetOf("ECR") => {
                const value = self.regs.read(local, width);
                // CEL is cleared by reading it.
                self.regs.set("ECR", self.regs.get("ECR") & ~@as(u32, 0xFF_0000));
                return value;
            },
            else => {},
        }
        return self.regs.read(local, width);
    }

    /// `read` without its side effects: PSR and ECR fields cleared by a read
    /// are left as they are. Other reads have none (TSCV and TOCV only refresh
    /// the stored copy of a value computed from time).
    pub fn peek(self: *Controller, offset: mmio.Offset, width: mmio.Width) u32 {
        if (offset >= core_offset and offset < ecc_offset) {
            const local = (offset - core_offset) >> 1;
            switch (local & ~@as(mmio.Offset, 1)) {
                Regs.offsetOf("PSR"), Regs.offsetOf("ECR") => return self.regs.read(local, width),
                else => {},
            }
        }
        return self.read(offset, width);
    }

    /// Counters are computed from elapsed time; everything else only changes at
    /// the times `cyclesUntilChange` reports. PSR and ECR reads clear fields
    /// without rescheduling anything.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        if (offset < core_offset or offset >= ecc_offset) return false;
        return switch ((offset - core_offset) >> 1 & ~@as(mmio.Offset, 1)) {
            Regs.offsetOf("TSCV"), Regs.offsetOf("TOCV") => true,
            else => false,
        };
    }

    pub fn write(self: *Controller, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        if (offset < msg_ram_bytes) {
            const word = &self.ram[offset >> 2];
            switch (width) {
                .w32 => word.* = value,
                .w16 => if (offset & 2 != 0) {
                    word.* = (word.* & 0xFFFF) | (value & 0xFFFF) << 16;
                } else {
                    word.* = (word.* & 0xFFFF_0000) | (value & 0xFFFF);
                },
            }
            return;
        }
        if (offset < core_offset) return self.writeSs((offset - mcanss_offset) >> 1, value, width);
        if (offset >= ecc_offset) return;
        const local = (offset - core_offset) >> 1;
        const now = self.timeNow();
        const cccr = self.regs.get("CCCR");
        const unlocked = cccr & (cccr_init | cccr_cce) == cccr_init | cccr_cce;
        inline for (protected) |name| {
            if (local & ~@as(mmio.Offset, 1) == Regs.offsetOf(name) and !unlocked) return;
        }
        switch (local & ~@as(mmio.Offset, 1)) {
            Regs.offsetOf("CCCR") => self.writeControl(now, self.written("CCCR", local, value, width)),
            Regs.offsetOf("TXBAR") => if (cccr & cccr_cce == 0) {
                self.addRequests(now, self.written("TXBAR", local, value, width) & lanes(local, width));
            },
            Regs.offsetOf("TXBCR") => self.cancelRequests(now, self.written("TXBCR", local, value, width) & lanes(local, width)),
            Regs.offsetOf("TSCV") => {
                self.tsc_origin_ps = now.ps;
                self.tsc_wraps = 0;
            },
            Regs.offsetOf("TOCV") => if (self.timeoutSource() == .continuous and self.timeoutEnabled() and cccr & cccr_init == 0) {
                self.toc_origin_ps = now.ps;
                self.toc_expired = false;
            },
            Regs.offsetOf("RXF0A") => {
                self.regs.write(local, value, width);
                self.ackRxFifo(0, self.regs.get("RXF0A") & 0x3F);
            },
            Regs.offsetOf("RXF1A") => {
                self.regs.write(local, value, width);
                self.ackRxFifo(1, self.regs.get("RXF1A") & 0x3F);
            },
            Regs.offsetOf("TXEFA") => {
                self.regs.write(local, value, width);
                self.ackTxEventFifo(self.regs.get("TXEFA") & 0x1F);
            },
            Regs.offsetOf("TXBC") => {
                self.regs.write(local, value, width);
                self.resetTxFifo();
            },
            Regs.offsetOf("TOCC") => {
                self.regs.write(local, value, width);
                self.toc_origin_ps = null;
                self.toc_expired = false;
            },
            else => self.regs.write(local, value, width),
        }
        self.updateLines(now);
    }

    pub fn tick(self: *Controller, cycles: u64) void {
        self.elapsed += cycles;
        const now = self.timeNow();
        if (self.bus) |bus| bus.advance(now);
        if (self.recovery_end_ps) |end_ps| {
            if (end_ps <= now.ps) self.endRecovery();
        }
        if (self.timeoutExpiryPs()) |expiry_ps| {
            if (expiry_ps <= now.ps) {
                self.toc_origin_ps = null;
                self.toc_expired = true;
                self.setIr(ir_too);
            }
        }
        if (self.timestampRunning()) {
            const wraps = self.timestampTicks(now.ps) >> 16;
            if (wraps > self.tsc_wraps) {
                self.tsc_wraps = wraps;
                self.setIr(ir_tsw);
            }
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
        if (self.timeoutExpiryPs()) |ps| next_ps = @min(next_ps orelse ps, ps);
        if (self.timestampRunning()) {
            const tick_ps = self.timestampTickPs();
            const ps = self.tsc_origin_ps + (self.tsc_wraps + 1) * 0x10000 * tick_ps;
            next_ps = @min(next_ps orelse ps, ps);
        }
        return self.cyclesUntil(next_ps orelse return std.math.maxInt(u64));
    }

    /// Device reset: module back to its reset state, message RAM cleared.
    pub fn reset(self: *Controller, kind: mmio.ResetKind) void {
        _ = kind;
        const now = self.timeNow();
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
            .tsc_origin_ps = now.ps,
        };
        self.updateLines(now);
    }

    /// MCAN bit clock, null when its source is not modelled (AUXPLL, AUXCLKIN).
    pub fn clockHz(self: *const Controller) ?u64 {
        const select_shift: u5 = if (self.instance == .a) 10 else 12;
        const source: u64 = switch (self.clocks.regs.get("CLKSRCCTL2") >> select_shift & 0x3) {
            0 => self.clocks.sysclkHz(),
            3 => self.clocks.pllRawHz(),
            else => return null,
        };
        const div_shift: u5 = if (self.instance == .a) 8 else 13;
        const hz = source / ((self.clocks.regs.get("AUXCLKDIVSEL") >> div_shift & 0x1F) + 1);
        return if (hz == 0) null else hz;
    }

    /// Nominal bit time from NBTP. Falls back to the bus bit rate (500 kbit/s
    /// without a bus) when the MCAN clock is unknown.
    pub fn bitTimePs(self: *const Controller) u64 {
        const nbtp = self.regs.get("NBTP");
        const prescaler: u64 = (nbtp >> 16 & 0x1FF) + 1;
        const quanta: u64 = 1 + (nbtp >> 8 & 0xFF) + 1 + (nbtp & 0x7F) + 1;
        if (self.clockHz()) |hz| return @intCast(@as(u128, prescaler * quanta) * timebase.ps_per_s / hz);
        const bit_rate: u64 = if (self.bus) |bus| bus.config.bit_rate else 500_000;
        return timebase.ps_per_s / bit_rate;
    }

    /// TX FIFO (or queue) free level.
    pub fn txFifoFree(self: *const Controller) u32 {
        return self.regs.get("TXFQS") & 0x3F;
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

    /// Timestamp counter period: TSCC.TCP + 1 bit times. Also the timeout
    /// counter period.
    fn timestampTickPs(self: *const Controller) u64 {
        return @max(1, self.bitTimePs() * ((self.regs.get("TSCC") >> 16 & 0xF) + 1));
    }

    fn timestampRunning(self: *const Controller) bool {
        return self.regs.get("TSCC") & 0x3 == 1;
    }

    fn timestampTicks(self: *const Controller, ps: u64) u64 {
        return (ps -| self.tsc_origin_ps) / self.timestampTickPs();
    }

    /// Timestamp counter value at `ps`.
    fn timestampAt(self: *const Controller, ps: u64) u16 {
        if (!self.timestampRunning()) return 0;
        return @truncate(self.timestampTicks(ps));
    }

    const TimeoutSource = enum { continuous, tx_event_fifo, rx_fifo0, rx_fifo1 };

    fn timeoutSource(self: *const Controller) TimeoutSource {
        return @enumFromInt(self.regs.get("TOCC") >> 1 & 0x3);
    }

    fn timeoutEnabled(self: *const Controller) bool {
        return self.regs.get("TOCC") & 0x1 != 0;
    }

    fn timeoutPeriod(self: *const Controller) u64 {
        return self.regs.get("TOCC") >> 16;
    }

    fn timeoutValue(self: *const Controller, ps: u64) u32 {
        if (self.toc_expired) return 0;
        const origin = self.toc_origin_ps orelse return @intCast(self.timeoutPeriod());
        return @intCast(self.timeoutPeriod() -| (ps -| origin) / self.timestampTickPs());
    }

    fn timeoutExpiryPs(self: *const Controller) ?u64 {
        const origin = self.toc_origin_ps orelse return null;
        return origin + self.timeoutPeriod() * self.timestampTickPs();
    }

    /// FIFO-controlled timeout: counts down while the FIFO holds elements.
    fn fifoTimeout(self: *Controller, source: TimeoutSource, at_ps: u64, fill: u32) void {
        if (!self.timeoutEnabled() or self.timeoutSource() != source) return;
        if (fill == 0) {
            self.toc_origin_ps = null;
            self.toc_expired = false;
        } else if (self.toc_origin_ps == null and !self.toc_expired) {
            self.toc_origin_ps = at_ps;
        }
    }

    // Control and error state.

    /// Value of register `name` after a CPU write, without storing it.
    fn written(self: *const Controller, comptime name: []const u8, local: mmio.Offset, value: u32, width: mmio.Width) u32 {
        const mask = lanes(local, width);
        const shifted = if (width == .w16 and local & 1 != 0) value << 16 else value;
        return (self.regs.get(name) & ~mask) | (shifted & mask);
    }

    fn lanes(local: mmio.Offset, width: mmio.Width) u32 {
        if (width == .w32) return 0xFFFF_FFFF;
        return if (local & 1 != 0) 0xFFFF_0000 else 0x0000_FFFF;
    }

    fn writeControl(self: *Controller, now: can.Time, value: u32) void {
        const old = self.regs.get("CCCR");
        var next = old;
        // Configuration and CCE need INIT set beforehand (CCE as well for the
        // configuration).
        if (old & cccr_init != 0) {
            if (old & cccr_cce != 0) next = (next & ~@as(u32, cccr_config)) | (value & cccr_config);
            next = (next & ~@as(u32, cccr_cce)) | (value & cccr_cce);
        }
        next = (next & ~@as(u32, cccr_init | cccr_csr | cccr_csa)) | (value & (cccr_init | cccr_csr));
        // Clock stop: acknowledged at once, from initialization mode.
        if (next & cccr_csr != 0) next |= cccr_init | cccr_csa;
        if (next & cccr_init == 0) next &= ~@as(u32, cccr_cce);
        self.regs.set("CCCR", next);

        if (old & cccr_cce == 0 and next & cccr_cce != 0) self.resetStatus();
        if (old & cccr_init != 0 and next & cccr_init == 0) {
            if (self.bus_off) self.recovery_end_ps = now.ps + recovery_bits * self.bitTimePs();
            if (self.timeoutEnabled() and self.timeoutSource() == .continuous) {
                self.toc_origin_ps = now.ps;
                self.toc_expired = false;
            }
        }
        // Recovery only runs out of initialization mode.
        if (next & cccr_init != 0) self.recovery_end_ps = null;
    }

    /// Status reset by setting CCE: HPMS, RXF0S, RXF1S, TXFQS, TXBRP, TXBTO,
    /// TXBCF, TXEFS.
    fn resetStatus(self: *Controller) void {
        inline for (.{ "HPMS", "RXF0S", "RXF1S", "TXBRP", "TXBTO", "TXBCF", "TXEFS", "TXBCR" }) |name| {
            self.regs.set(name, 0);
        }
        self.resetTxFifo();
    }

    fn endRecovery(self: *Controller) void {
        self.recovery_end_ps = null;
        self.bus_off = false;
        self.tec = 0;
        self.rec = 0;
        self.updateErrorState();
    }

    /// Takes part in bus traffic: out of initialization mode, not bus-off.
    fn active(self: *const Controller) bool {
        return self.regs.get("CCCR") & cccr_init == 0 and !self.bus_off;
    }

    fn acknowledging(self: *const Controller) bool {
        return self.active() and self.regs.get("CCCR") & cccr_mon == 0;
    }

    fn transmitting(self: *const Controller) bool {
        return self.active() and self.regs.get("CCCR") & (cccr_mon | cccr_asm) == 0;
    }

    fn setIr(self: *Controller, bits: u32) void {
        self.regs.set("IR", self.regs.get("IR") | bits);
    }

    fn setLec(self: *Controller, lec: Lec) void {
        self.regs.set("PSR", (self.regs.get("PSR") & ~@as(u32, psr_lec)) | @intFromEnum(lec));
    }

    fn countError(self: *Controller) void {
        const ecr = self.regs.get("ECR");
        const cel = ecr >> 16 & 0xFF;
        if (cel == 0xFF) self.setIr(ir_elo);
        self.regs.set("ECR", (ecr & ~@as(u32, 0xFF_0000)) | ((cel + 1) & 0xFF) << 16);
    }

    /// ECR and PSR error state from the counters, with the IR flags of the
    /// changes.
    fn updateErrorState(self: *Controller) void {
        const ecr = self.regs.get("ECR");
        const rp: u32 = @intFromBool(self.rec >= 128);
        self.regs.set("ECR", (ecr & 0xFF_0000) | rp << 15 | @as(u32, self.rec) << 8 | @min(self.tec, 255));
        const psr = self.regs.get("PSR");
        var next = psr & ~@as(u32, psr_ep | psr_ew | psr_bo);
        if (self.tec >= 96 or self.rec >= 96) next |= psr_ew;
        if (self.tec >= 128 or self.rec >= 128) next |= psr_ep;
        if (self.bus_off) next |= psr_bo;
        const changed = psr ^ next;
        if (changed & psr_ew != 0) self.setIr(ir_ew);
        if (changed & psr_ep != 0) self.setIr(ir_ep);
        if (changed & psr_bo != 0) self.setIr(ir_bo);
        self.regs.set("PSR", next);
    }

    fn updateLines(self: *Controller, at: can.Time) void {
        const flags = self.regs.get("IR") & self.regs.get("IE");
        const ils = self.regs.get("ILS");
        const ile = self.regs.get("ILE");
        const lines_now = [2]bool{ ile & 1 != 0 and flags & ~ils != 0, ile & 2 != 0 and flags & ils != 0 };
        for (lines_now, &self.lines, self.line_signals, self.interrupts) |level, *line, signal, interrupt| {
            if (level == line.*) continue;
            line.* = level;
            if (self.trace) |bus| bus.publishAt(signal, @intFromBool(level), at.cycle, at.ps);
            if (level) if (interrupt) |out| out.raise();
        }
    }

    /// MCANSS register write: set / clear forms of the external timestamp
    /// interrupt enable and raw status, end of interrupt.
    fn writeSs(self: *Controller, local: mmio.Offset, value: u32, width: mmio.Width) void {
        const ext_ts: u32 = 0x1;
        switch (local & ~@as(mmio.Offset, 1)) {
            SsRegs.offsetOf("IES") => self.ss_regs.set("IE", self.ss_regs.get("IE") | (value & ext_ts)),
            SsRegs.offsetOf("IECS") => self.ss_regs.set("IE", self.ss_regs.get("IE") & ~(value & ext_ts)),
            SsRegs.offsetOf("IRS") => self.ss_regs.set("IRS", self.ss_regs.get("IRS") | (value & ext_ts)),
            SsRegs.offsetOf("ICS") => self.ss_regs.set("IRS", self.ss_regs.get("IRS") & ~(value & ext_ts)),
            SsRegs.offsetOf("EOI") => {
                self.ss_regs.write(local, value, width);
                const line: usize = switch (self.ss_regs.get("EOI") & 0xFF) {
                    1 => 0,
                    2 => 1,
                    else => return,
                };
                if (self.lines[line]) if (self.interrupts[line]) |out| out.raise();
            },
            else => self.ss_regs.write(local, value, width),
        }
    }

    // Message RAM.

    fn ramRead(self: *const Controller, address: u32) u32 {
        const index = address >> 2;
        return if (index < self.ram.len) self.ram[index] else 0;
    }

    fn ramWrite(self: *Controller, address: u32, value: u32) void {
        const index = address >> 2;
        if (index < self.ram.len) self.ram[index] = value;
    }

    /// Element size in bytes for a data size code.
    fn elementBytes(code: u32) u32 {
        return 8 + data_sizes[code & 0x7];
    }

    /// Writes `frame` as an RX buffer / FIFO element at `address`.
    fn writeRxElement(self: *Controller, address: u32, data_size: u32, frame: *const Frame, rxts: u16, fidx: u7, anmf: bool) void {
        self.ramWrite(address, header(frame));
        self.ramWrite(address + 4, @as(u32, @intFromBool(anmf)) << 31 | @as(u32, fidx) << 24 |
            @as(u32, @intFromBool(frame.fd)) << 21 | @as(u32, @intFromBool(frame.bit_rate_switch)) << 20 |
            @as(u32, frame.dlc) << 16 | rxts);
        const payload = frame.payload();
        var i: u32 = 0;
        while (i < data_size) : (i += 4) {
            var word: u32 = 0;
            for (0..4) |k| {
                const at = i + k;
                if (at < payload.len) word |= @as(u32, payload[at]) << @intCast(8 * k);
            }
            self.ramWrite(address + 8 + i, word);
        }
    }

    /// First word of RX, TX and TX event elements.
    fn header(frame: *const Frame) u32 {
        const id: u32 = if (frame.extended) frame.id else @as(u32, frame.id & 0x7FF) << 18;
        return @as(u32, @intFromBool(frame.error_state_indicator)) << 31 | @as(u32, @intFromBool(frame.extended)) << 30 |
            @as(u32, @intFromBool(frame.remote)) << 29 | id;
    }

    // Reception.

    const FifoStatus = struct {
        fill: u32,
        get: u32,
        put: u32,
        full: bool,
        lost: bool,

        fn decode(value: u32) FifoStatus {
            return .{
                .fill = value & 0x7F,
                .get = value >> 8 & 0x3F,
                .put = value >> 16 & 0x3F,
                .full = value & fifo_status_full != 0,
                .lost = value & fifo_status_lost != 0,
            };
        }

        fn encode(self: FifoStatus) u32 {
            return self.fill | self.get << 8 | self.put << 16 | @as(u32, @intFromBool(self.full)) << 24 |
                @as(u32, @intFromBool(self.lost)) << 25;
        }
    };

    const Destination = union(enum) {
        reject,
        fifo: u1,
        buffer: u6,
    };

    const Match = struct {
        /// Filter element configuration (SFEC / EFEC).
        config: u3,
        index: u7,
        /// RX buffer index, for `config` = 7.
        buffer: u6,
    };

    fn receive(self: *Controller, end: can.Time, frame: *const Frame) void {
        if (!self.active()) return;
        if (frame.fd and self.regs.get("CCCR") & cccr_fdoe == 0) return;
        defer self.updateLines(end);
        if (self.rec > 0) self.rec = if (self.rec > 127) 120 else self.rec - 1;
        self.setLec(.none);
        self.updateErrorState();

        const bus = self.bus.?;
        const rxts = self.timestampAt(end.ps -| bus.frameDurationPs(frame));
        const gfc = self.regs.get("GFC");
        const reject_remote: u32 = if (frame.extended) 0x1 else 0x2;
        if (frame.remote and gfc & reject_remote != 0) return;

        const match = if (frame.extended) self.filterExtended(frame.id) else self.filterStandard(@intCast(frame.id & 0x7FF));
        const m = match orelse {
            const non_matching = if (frame.extended) gfc >> 2 & 0x3 else gfc >> 4 & 0x3;
            if (non_matching < 2) _ = self.storeInFifo(@intCast(non_matching), end.ps, frame, rxts, 0, true);
            return;
        };
        const destination: Destination = switch (m.config) {
            0, 3, 4 => .reject,
            1, 5 => .{ .fifo = 0 },
            2, 6 => .{ .fifo = 1 },
            7 => .{ .buffer = m.buffer },
        };
        var stored: ?u32 = null;
        switch (destination) {
            .reject => {},
            .fifo => |n| stored = self.storeInFifo(n, end.ps, frame, rxts, m.index, false),
            .buffer => |index| self.storeInBuffer(index, frame, rxts, m.index),
        }
        if (m.config >= 4 and m.config <= 6) {
            // High priority message: where it went (no FIFO, lost, FIFO 0/1).
            const msi: u32 = switch (destination) {
                .fifo => |n| if (stored == null) 1 else 2 + @as(u32, n),
                else => 0,
            };
            self.regs.set("HPMS", @as(u32, @intFromBool(frame.extended)) << 15 | @as(u32, m.index) << 8 | msi << 6 |
                (stored orelse 0));
            self.setIr(ir_hpm);
        }
    }

    fn filterStandard(self: *const Controller, id: u11) ?Match {
        const sidfc = self.regs.get("SIDFC");
        const start = sidfc & 0xFFFC;
        const count = @min(sidfc >> 16 & 0xFF, 128);
        for (0..count) |i| {
            const element = self.ramRead(start + 4 * @as(u32, @intCast(i)));
            const kind = element >> 30;
            const config: u3 = @intCast(element >> 27 & 0x7);
            const id1 = element >> 16 & 0x7FF;
            const id2 = element & 0x7FF;
            if (config == 0) continue;
            const matched = if (config == 7) id == id1 else switch (kind) {
                0 => id1 <= id and id <= id2,
                1 => id == id1 or id == id2,
                2 => id & id2 == id1 & id2,
                else => false,
            };
            if (matched) return .{ .config = config, .index = @intCast(i), .buffer = @truncate(id2) };
        }
        return null;
    }

    fn filterExtended(self: *const Controller, id: u29) ?Match {
        const xidfc = self.regs.get("XIDFC");
        const start = xidfc & 0xFFFC;
        const count = @min(xidfc >> 16 & 0x7F, 64);
        const masked = id & self.regs.get("XIDAM");
        for (0..count) |i| {
            const address = start + 8 * @as(u32, @intCast(i));
            const f0 = self.ramRead(address);
            const f1 = self.ramRead(address + 4);
            const config: u3 = @intCast(f0 >> 29);
            const id1 = f0 & 0x1FFF_FFFF;
            const id2 = f1 & 0x1FFF_FFFF;
            if (config == 0) continue;
            const matched = if (config == 7) masked == id1 else switch (f1 >> 30) {
                0 => id1 <= masked and masked <= id2,
                1 => masked == id1 or masked == id2,
                2 => masked & id2 == id1 & id2,
                // Range without XIDAM.
                else => id1 <= id and id <= id2,
            };
            if (matched) return .{ .config = config, .index = @intCast(i), .buffer = @truncate(id2) };
        }
        return null;
    }

    /// Stores a frame in RX FIFO `n`; returns its index, null when lost.
    fn storeInFifo(self: *Controller, n: u1, at_ps: u64, frame: *const Frame, rxts: u16, fidx: u7, anmf: bool) ?u32 {
        const config = if (n == 0) self.regs.get("RXF0C") else self.regs.get("RXF1C");
        const shift: u5 = 4 * @as(u5, n);
        const size = config >> 16 & 0x7F;
        if (size == 0) return null;
        const watermark = config >> 24 & 0x7F;
        const overwrite = config & 0x8000_0000 != 0;
        var status = FifoStatus.decode(if (n == 0) self.regs.get("RXF0S") else self.regs.get("RXF1S"));
        if (status.fill >= size and !overwrite) {
            status.lost = true;
            self.setRxFifoStatus(n, status);
            self.setIr(@as(u32, ir_rf0l) << shift);
            return null;
        }
        const index = status.put;
        const data_size = data_sizes[self.regs.get("RXESC") >> shift & 0x7];
        self.writeRxElement((config & 0xFFFC) + index * (8 + data_size), data_size, frame, rxts, fidx, anmf);
        status.put = (status.put + 1) % size;
        if (status.fill >= size) {
            // Overwrite mode: the oldest element is gone.
            status.get = (status.get + 1) % size;
        } else {
            status.fill += 1;
        }
        status.full = status.fill == size;
        var flags: u32 = ir_rf0n;
        if (status.full) flags |= ir_rf0f;
        if (watermark != 0 and status.fill == watermark) flags |= ir_rf0w;
        self.setIr(flags << shift);
        self.setRxFifoStatus(n, status);
        self.fifoTimeout(if (n == 0) .rx_fifo0 else .rx_fifo1, at_ps, status.fill);
        return index;
    }

    fn setRxFifoStatus(self: *Controller, n: u1, status: FifoStatus) void {
        if (n == 0) self.regs.set("RXF0S", status.encode()) else self.regs.set("RXF1S", status.encode());
    }

    /// RXFnA write: elements up to `index` read.
    fn ackRxFifo(self: *Controller, n: u1, index: u32) void {
        const config = if (n == 0) self.regs.get("RXF0C") else self.regs.get("RXF1C");
        const size = config >> 16 & 0x7F;
        var status = FifoStatus.decode(if (n == 0) self.regs.get("RXF0S") else self.regs.get("RXF1S"));
        if (size == 0 or status.fill == 0 or index >= size) return;
        const count = (index + size - status.get) % size + 1;
        if (count > status.fill) return;
        status.fill -= count;
        status.get = (index + 1) % size;
        status.full = false;
        self.setRxFifoStatus(n, status);
        self.fifoTimeout(if (n == 0) .rx_fifo0 else .rx_fifo1, self.timeNow().ps, status.fill);
    }

    /// Dedicated RX buffer; locked while its new data flag is set.
    fn storeInBuffer(self: *Controller, index: u6, frame: *const Frame, rxts: u16, fidx: u7) void {
        const bit = @as(u32, 1) << @intCast(index % 32);
        const flags = if (index < 32) self.regs.get("NDAT1") else self.regs.get("NDAT2");
        if (flags & bit != 0) return;
        const data_size = data_sizes[self.regs.get("RXESC") >> 8 & 0x7];
        const address = (self.regs.get("RXBC") & 0xFFFC) + @as(u32, index) * (8 + data_size);
        self.writeRxElement(address, data_size, frame, rxts, fidx, false);
        if (index < 32) self.regs.set("NDAT1", flags | bit) else self.regs.set("NDAT2", flags | bit);
        self.setIr(ir_drx);
    }

    // Transmission.

    const TxConfig = struct {
        start: u32,
        dedicated: u32,
        fifo_size: u32,
        queue: bool,
        element_bytes: u32,

        fn total(self: TxConfig) u32 {
            return @min(self.dedicated + self.fifo_size, 32);
        }

        fn mask(self: TxConfig) u32 {
            return bitsBelow(self.total());
        }

        /// FIFO / queue buffers.
        fn fifoMask(self: TxConfig) u32 {
            return self.mask() & ~bitsBelow(self.dedicated);
        }

        fn bitsBelow(n: u32) u32 {
            return if (n >= 32) 0xFFFF_FFFF else (@as(u32, 1) << @intCast(n)) - 1;
        }
    };

    fn txConfig(self: *const Controller) TxConfig {
        const txbc = self.regs.get("TXBC");
        return .{
            .start = txbc & 0xFFFC,
            .dedicated = @min(txbc >> 16 & 0x3F, 32),
            .fifo_size = @min(txbc >> 24 & 0x3F, 32),
            .queue = txbc & 0x4000_0000 != 0,
            .element_bytes = elementBytes(self.regs.get("TXESC")),
        };
    }

    fn resetTxFifo(self: *Controller) void {
        const config = self.txConfig();
        self.fifo_get = @intCast(@min(config.dedicated, 31));
        self.fifo_put = self.fifo_get;
        self.updateTxFifoStatus();
    }

    /// Next FIFO buffer number after `index`.
    fn nextInFifo(config: TxConfig, index: u5) u5 {
        const next = @as(u32, index) + 1;
        return @intCast(if (next >= config.total()) config.dedicated else next);
    }

    fn updateTxFifoStatus(self: *Controller) void {
        const config = self.txConfig();
        if (config.fifo_size == 0) return self.regs.set("TXFQS", 0);
        const free_mask = config.fifoMask() & ~self.regs.get("TXBRP");
        const free: u32 = @popCount(free_mask);
        var status: u32 = free;
        if (config.queue) {
            // Put index: first free queue buffer.
            if (free_mask != 0) status |= @as(u32, @ctz(free_mask)) << 16;
        } else {
            status |= @as(u32, self.fifo_get) << 8 | @as(u32, self.fifo_put) << 16;
        }
        if (free == 0) status |= txfqs_tfqf;
        self.regs.set("TXFQS", status);
    }

    fn addRequests(self: *Controller, now: can.Time, requested: u32) void {
        const config = self.txConfig();
        const bits = requested & config.mask() & ~self.regs.get("TXBRP");
        if (bits == 0) return;
        var rest = bits;
        while (rest != 0) : (rest &= rest - 1) self.requested_ps[@ctz(rest)] = now.ps;
        self.regs.set("TXBTO", self.regs.get("TXBTO") & ~bits);
        self.regs.set("TXBCF", self.regs.get("TXBCF") & ~bits);
        self.regs.set("TXBRP", self.regs.get("TXBRP") | bits);
        if (!config.queue) {
            for (0..@popCount(bits & config.fifoMask())) |_| self.fifo_put = nextInFifo(config, self.fifo_put);
        }
        self.updateTxFifoStatus();
    }

    fn cancelRequests(self: *Controller, now: can.Time, requested: u32) void {
        var rest = requested & self.regs.get("TXBRP");
        while (rest != 0) : (rest &= rest - 1) {
            const index: u5 = @intCast(@ctz(rest));
            const in_flight = if (self.bus) |bus| bus.currentTransmitter() == self.node and self.tx_index == index else false;
            if (in_flight) {
                // Decided at the end of the transmission.
                self.regs.set("TXBCR", self.regs.get("TXBCR") | @as(u32, 1) << index);
            } else {
                self.finishCancel(index);
            }
        }
        self.updateTxFifoStatus();
        self.updateLines(now);
    }

    fn finishCancel(self: *Controller, index: u5) void {
        const bit = @as(u32, 1) << index;
        self.regs.set("TXBRP", self.regs.get("TXBRP") & ~bit);
        self.regs.set("TXBCR", self.regs.get("TXBCR") & ~bit);
        self.regs.set("TXBCF", self.regs.get("TXBCF") | bit);
        if (self.regs.get("TXBCIE") & bit != 0) self.setIr(ir_tcf);
        self.txBufferDone(index);
    }

    /// A TX buffer left the pending set: FIFO get index moves past it.
    fn txBufferDone(self: *Controller, index: u5) void {
        const config = self.txConfig();
        if (config.queue or config.fifoMask() & @as(u32, 1) << index == 0) return;
        const pending = self.regs.get("TXBRP") & config.fifoMask();
        if (pending == 0) {
            self.fifo_get = self.fifo_put;
            self.setIr(ir_tfe);
            return;
        }
        while (pending & @as(u32, 1) << self.fifo_get == 0) self.fifo_get = nextInFifo(config, self.fifo_get);
    }

    fn readTxFrame(self: *const Controller, config: TxConfig, index: u5) Frame {
        const address = config.start + @as(u32, index) * config.element_bytes;
        const t0 = self.ramRead(address);
        const t1 = self.ramRead(address + 4);
        const cccr = self.regs.get("CCCR");
        const fd = t1 >> 21 & 1 != 0 and cccr & cccr_fdoe != 0;
        const extended = t0 >> 30 & 1 != 0;
        var frame: Frame = .{
            .id = if (extended) @intCast(t0 & 0x1FFF_FFFF) else @intCast(t0 >> 18 & 0x7FF),
            .extended = extended,
            .remote = t0 >> 29 & 1 != 0 and !fd,
            .fd = fd,
            .bit_rate_switch = fd and t1 >> 20 & 1 != 0 and cccr & cccr_brse != 0,
            .error_state_indicator = fd and t0 >> 31 != 0,
            .dlc = @intCast(t1 >> 16 & 0xF),
        };
        const len = @min(frame.len(), config.element_bytes - 8);
        for (0..len) |i| {
            const word = self.ramRead(address + 8 + @as(u32, @intCast(i / 4)) * 4);
            frame.data[i] = @truncate(word >> @intCast(8 * (i % 4)));
        }
        return frame;
    }

    /// Highest priority pending buffer ready when the bus next becomes free.
    fn nextTx(self: *Controller) ?can.TxRequest {
        const bus = self.bus orelse return null;
        // Frame on the wire: the bus may still ask, nothing changes.
        if (bus.currentTransmitter() == self.node) {
            if (self.tx_index) |index| return .{ .frame = &self.tx_frame, .ready_ps = self.requested_ps[index] };
        }
        if (!self.transmitting()) return null;
        const config = self.txConfig();
        const pending = self.regs.get("TXBRP");
        var candidates = pending & ~config.fifoMask();
        if (config.queue) {
            candidates |= pending & config.fifoMask();
        } else if (pending & @as(u32, 1) << self.fifo_get != 0) {
            candidates |= @as(u32, 1) << self.fifo_get;
        }
        candidates &= ~self.regs.get("TXBCR");
        if (candidates == 0) return null;

        var earliest: u64 = std.math.maxInt(u64);
        var rest = candidates;
        while (rest != 0) : (rest &= rest - 1) earliest = @min(earliest, self.requested_ps[@ctz(rest)]);
        const start_ps = @max(earliest, bus.idle_at_ps);
        var best: ?struct { index: u5, key: u32, frame: Frame } = null;
        rest = candidates;
        while (rest != 0) : (rest &= rest - 1) {
            const index: u5 = @intCast(@ctz(rest));
            if (self.requested_ps[index] > start_ps) continue;
            const frame = self.readTxFrame(config, index);
            const key = frame.arbitrationKey();
            if (best) |b| {
                if (key >= b.key) continue;
            }
            best = .{ .index = index, .key = key, .frame = frame };
        }
        const winner = best.?;
        self.tx_index = winner.index;
        self.tx_frame = winner.frame;
        return .{ .frame = &self.tx_frame, .ready_ps = self.requested_ps[winner.index] };
    }

    fn txDone(self: *Controller, end: can.Time, frame: *const Frame, acked: bool) void {
        const index = self.tx_index orelse return;
        self.tx_index = null;
        defer self.updateLines(end);
        const bit = @as(u32, 1) << index;
        const cancel = self.regs.get("TXBCR") & bit != 0;
        if (acked) {
            if (self.tec > 0) self.tec -= 1;
            self.setLec(.none);
            self.regs.set("TXBRP", self.regs.get("TXBRP") & ~bit);
            self.regs.set("TXBCR", self.regs.get("TXBCR") & ~bit);
            self.regs.set("TXBTO", self.regs.get("TXBTO") | bit);
            if (self.regs.get("TXBTIE") & bit != 0) self.setIr(ir_tc);
            const config = self.txConfig();
            const t1 = self.ramRead(config.start + @as(u32, index) * config.element_bytes + 4);
            if (t1 & 0x80_0000 != 0) {
                const sof_ps = end.ps -| self.bus.?.frameDurationPs(frame);
                self.storeTxEvent(end.ps, frame, self.timestampAt(sof_ps), t1 >> 24, if (cancel) 2 else 1);
            }
            self.txBufferDone(index);
        } else {
            const bus = self.bus.?;
            if (bus.faultOf(self.node) == .tx_error) {
                self.setLec(.bit1);
                self.tec += 8;
            } else {
                self.setLec(.ack);
                // An error passive transmitter seeing no acknowledge keeps its
                // counter (ISO 11898-1 exception): a lone node never goes
                // bus-off.
                if (self.tec < 128) self.tec += 8;
            }
            self.countError();
            self.setIr(ir_pea);
            if (cancel or self.regs.get("CCCR") & cccr_dar != 0) self.finishCancel(index);
            if (self.tec > 255) {
                self.bus_off = true;
                self.regs.set("CCCR", (self.regs.get("CCCR") | cccr_init) & ~@as(u32, cccr_cce));
            }
        }
        self.updateErrorState();
        self.updateTxFifoStatus();
    }

    /// TX event FIFO element: header, timestamp, DLC, flags, event type and
    /// message marker.
    fn storeTxEvent(self: *Controller, at_ps: u64, frame: *const Frame, txts: u16, marker: u32, event_type: u32) void {
        const config = self.regs.get("TXEFC");
        const size = @min(config >> 16 & 0x3F, 32);
        if (size == 0) return;
        const watermark = config >> 24 & 0x3F;
        var status = FifoStatus.decode(self.regs.get("TXEFS"));
        status.fill &= 0x3F;
        status.get &= 0x1F;
        if (status.fill >= size) {
            status.lost = true;
            self.regs.set("TXEFS", status.encode());
            self.setIr(ir_tefl);
            return;
        }
        const address = (config & 0xFFFC) + status.put * 8;
        self.ramWrite(address, header(frame));
        self.ramWrite(address + 4, (marker & 0xFF) << 24 | event_type << 22 | @as(u32, @intFromBool(frame.fd)) << 21 |
            @as(u32, @intFromBool(frame.bit_rate_switch)) << 20 | @as(u32, frame.dlc) << 16 | txts);
        status.put = (status.put + 1) % size;
        status.fill += 1;
        status.full = status.fill == size;
        var flags: u32 = ir_tefn;
        if (status.full) flags |= ir_teff;
        if (watermark != 0 and status.fill == watermark) flags |= ir_tefw;
        self.setIr(flags);
        self.regs.set("TXEFS", status.encode());
        self.fifoTimeout(.tx_event_fifo, at_ps, status.fill);
    }

    fn ackTxEventFifo(self: *Controller, index: u32) void {
        const size = @min(self.regs.get("TXEFC") >> 16 & 0x3F, 32);
        var status = FifoStatus.decode(self.regs.get("TXEFS"));
        status.fill &= 0x3F;
        status.get &= 0x1F;
        if (size == 0 or status.fill == 0 or index >= size) return;
        const count = (index + size - status.get) % size + 1;
        if (count > status.fill) return;
        status.fill -= count;
        status.get = (index + 1) % size;
        status.full = false;
        self.regs.set("TXEFS", status.encode());
        self.fifoTimeout(.tx_event_fifo, self.timeNow().ps, status.fill);
    }
};

const testing = std.testing;

/// Remote node: sends its queued frames in order from `ready_ps`, records what
/// it receives with the start of each frame.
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
/// (2.5 MHz, 400 ns per cycle), MCAN clock = SYSCLK, NBTP set for 500 kbit/s.
/// The controller is left in initialization mode with CCE set.
const Fixture = struct {
    cycles: u64 = 0,
    time: timebase.TimeBase = undefined,
    clocks: clk.Clocks = .{},
    bus: can.Bus = .init("MCANA", .{}),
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
        f.set("CCCR", cccr_init | cccr_cce);
        // 1 + 2 + 2 quanta at 2.5 MHz.
        f.set("NBTP", 0x0101);
        try testing.expectEqual(bit_ps, f.ctl.bitTimePs());
    }

    fn deinit(f: *Fixture) void {
        f.bus.deinit(testing.allocator);
    }

    fn set(f: *Fixture, comptime name: []const u8, value: u32) void {
        f.ctl.write(Controller.coreOffset(name), value, .w32);
    }

    fn get(f: *Fixture, comptime name: []const u8) u32 {
        return f.ctl.read(Controller.coreOffset(name), .w32);
    }

    fn ramSet(f: *Fixture, address: u32, words: []const u32) void {
        for (words, 0..) |word, i| f.ctl.write(@intCast(address + 4 * i), word, .w32);
    }

    fn ramGet(f: *Fixture, address: u32) u32 {
        return f.ctl.read(@intCast(address), .w32);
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

    fn expectIr(f: *Fixture, bits: u32) !void {
        try testing.expectEqual(bits, f.get("IR") & bits);
        f.set("IR", bits);
    }
};

test "initialization handshake, protected registers, message RAM init" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    try testing.expectEqual(mcanss_stat_mem_init_done, f.ctl.read(Controller.ssOffset("STAT"), .w32));
    try testing.expectEqual(0x8765_4321, f.get("ENDN"));

    // Out of initialization mode: CCE cleared, protected registers locked.
    f.set("CCCR", cccr_cce);
    try testing.expectEqual(0, f.get("CCCR"));
    f.set("NBTP", 0x0202);
    try testing.expectEqual(0x0101, f.get("NBTP"));
    // CCE and configuration bits need INIT set beforehand.
    f.set("CCCR", cccr_init | cccr_cce | cccr_dar);
    try testing.expectEqual(cccr_init, f.get("CCCR"));
    f.set("CCCR", cccr_init | cccr_cce | cccr_dar);
    try testing.expectEqual(cccr_init | cccr_cce, f.get("CCCR"));
    f.set("CCCR", cccr_init | cccr_cce | cccr_dar);
    try testing.expectEqual(cccr_init | cccr_cce | cccr_dar, f.get("CCCR"));

    // 16-bit accesses reach the halves of a register.
    f.ctl.write(Controller.coreOffset("XIDAM") + 2, 0x0000, .w16);
    try testing.expectEqual(0x0000_FFFF, f.get("XIDAM"));
    try testing.expectEqual(0xFFFF, f.ctl.read(Controller.coreOffset("XIDAM"), .w16));
    f.ramSet(0x10, &.{0xDEAD_BEEF});
    try testing.expectEqual(0xDEAD, f.ctl.read(0x12, .w16));

    f.ctl.reset(.warm);
    try testing.expectEqual(0, f.ramGet(0x10));
    try testing.expectEqual(cccr_init, f.get("CCCR"));
}

test "reception: filters, FIFO blocking and overwrite modes, dedicated buffers, timestamps" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    // Standard: range 0x100..0x1FF to FIFO 0, ID 0x050 to RX buffer 3.
    f.ramSet(0x00, &.{ 0 << 30 | 1 << 27 | 0x100 << 16 | 0x1FF, 7 << 27 | 0x050 << 16 | 3 });
    f.set("SIDFC", 2 << 16 | 0x00);
    // Extended: dual ID 0x1000 / 0x2000 to FIFO 1.
    f.ramSet(0x10, &.{ 2 << 29 | 0x1000, 1 << 30 | 0x2000 });
    f.set("XIDFC", 1 << 16 | 0x10);
    // Non-matching: standard rejected, extended to FIFO 1.
    f.set("GFC", 2 << 4 | 1 << 2);
    // FIFO 0: 2 elements, blocking, watermark 2. FIFO 1: 2 elements, overwrite.
    f.set("RXF0C", 2 << 24 | 2 << 16 | 0x40);
    f.set("RXF1C", 0x8000_0000 | 2 << 16 | 0x80);
    f.set("RXBC", 0x100);
    // Timestamp counter: one tick per bit time.
    f.set("TSCC", 1);
    f.set("CCCR", 0);

    const frames = [_]Frame{
        .classic(0x150, false, &.{ 1, 2, 3, 4, 5 }),
        .classic(0x151, false, &.{}),
        .classic(0x152, false, &.{}),
        .classic(0x050, false, &.{0xAA}),
        .classic(0x300, false, &.{}),
        .classic(0x1000, true, &.{}),
        .classic(0x5555, true, &.{}),
        .classic(0x2000, true, &.{}),
    };
    f.remote.queue = &frames;
    f.run(2_000 * Fixture.bit_ps);
    try testing.expectEqual(0, f.remote.queue.len);

    // FIFO 0: two frames, the third one lost.
    try testing.expectEqual(2 | 0 << 8 | 0 << 16 | fifo_status_full | fifo_status_lost, f.get("RXF0S"));
    try f.expectIr(ir_rf0n | ir_rf0w | ir_rf0f | ir_rf0l | ir_drx | ir_rf1n | ir_rf1f);
    try testing.expectEqual(0x150 << 18, f.ramGet(0x40));
    // First frame from 0: 0x150 with 5 bytes, filter 0, timestamp 0.
    try testing.expectEqual(0 << 24 | 5 << 16 | 0, f.ramGet(0x44));
    try testing.expectEqual(0x0403_0201, f.ramGet(0x48));
    try testing.expectEqual(0x0000_0005, f.ramGet(0x4C));
    // Second frame starts after the first one (90 bits) and the intermission.
    const second_sof = f.bus.frameDurationPs(&frames[0]) / Fixture.bit_ps + 3;
    try testing.expectEqual(second_sof, f.ramGet(0x54) & 0xFFFF);
    // Reading frees elements up to the acknowledged index.
    f.set("RXF0A", 0);
    try testing.expectEqual(1 | 1 << 8 | 0 << 16 | fifo_status_lost, f.get("RXF0S"));

    // RX buffer 3, filter 1.
    try testing.expectEqual(1 << 3, f.get("NDAT1"));
    try testing.expectEqual(0x050 << 18, f.ramGet(0x100 + 3 * 16));
    try testing.expectEqual(1 << 24 | 1 << 16, f.ramGet(0x100 + 3 * 16 + 4) & 0xFFFF_0000);
    try testing.expectEqual(0xAA, f.ramGet(0x100 + 3 * 16 + 8));

    // FIFO 1, overwrite mode: 0x1000 overwritten by 0x2000, 0x5555 non-matching.
    try testing.expectEqual(2 | 1 << 8 | 1 << 16 | fifo_status_full, f.get("RXF1S"));
    try testing.expectEqual(1 << 30 | 0x2000, f.ramGet(0x80));
    try testing.expectEqual(1 << 30 | 0x5555, f.ramGet(0x90));
    try testing.expectEqual(0x8000_0000, f.ramGet(0x94) & 0x8000_0000);
}

test "transmission: buffer priority, FIFO order, TX event FIFO, cancellation" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    // 2 dedicated buffers, then a 3-element FIFO, 8-byte elements, from 0x200.
    f.set("TXBC", 3 << 24 | 2 << 16 | 0x200);
    f.set("TXEFC", 4 << 16 | 0x300);
    f.set("TSCC", 1);
    f.set("TXBTIE", 0xF);
    f.set("CCCR", 0);
    try testing.expectEqual(3 | 2 << 8 | 2 << 16, f.get("TXFQS"));

    // Buffer 1 stores a TX event with message marker 0x42.
    f.ramSet(0x200, &.{ 0x300 << 18, 0 });
    f.ramSet(0x210, &.{ 0x100 << 18, 0x42 << 24 | 1 << 23 | 2 << 16, 0xBBAA });
    f.ramSet(0x220, &.{ 0x050 << 18, 0 });
    f.ramSet(0x230, &.{ 0x020 << 18, 0 });
    f.set("TXBAR", 0xF);
    try testing.expectEqual(0, f.get("TXBAR"));
    try testing.expectEqual(0xF, f.get("TXBRP"));
    try testing.expectEqual(1 | 2 << 8 | 4 << 16, f.get("TXFQS"));
    f.run(1_000 * Fixture.bit_ps);

    // FIFO head first (0x050 beats the dedicated buffers), then the next FIFO
    // element, then the dedicated buffers by identifier.
    try testing.expectEqual(4, f.remote.received_len);
    for ([_]u29{ 0x050, 0x020, 0x100, 0x300 }, f.remote.received[0..4]) |id, received| {
        try testing.expectEqual(id, received.frame.id);
    }
    try testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB }, f.remote.received[2].frame.payload());
    try testing.expectEqual(0, f.get("TXBRP"));
    try testing.expectEqual(0xF, f.get("TXBTO"));
    try testing.expectEqual(3 | 4 << 8 | 4 << 16, f.get("TXFQS"));
    try f.expectIr(ir_tc | ir_tfe | ir_tefn);
    // TX event: header, marker, event type 1, DLC, timestamp at start of frame.
    try testing.expectEqual(1 | 1 << 16, f.get("TXEFS"));
    try testing.expectEqual(0x100 << 18, f.ramGet(0x300));
    const sof_bits = (f.remote.received[2].end_ps - f.bus.frameDurationPs(&f.remote.received[2].frame)) / Fixture.bit_ps;
    try testing.expectEqual(0x42 << 24 | 1 << 22 | 2 << 16 | sof_bits, f.ramGet(0x304));
    f.set("TXEFA", 0);
    try testing.expectEqual(1 << 8 | 1 << 16, f.get("TXEFS"));

    // Unacknowledged: retransmitted until cancelled, cancellation decided at the
    // end of the frame on the wire.
    f.bus.setFault(f.remote_id, .absent);
    f.set("TXBAR", 0x1);
    f.run(10 * Fixture.bit_ps);
    try testing.expect(f.bus.isBusy(f.time.nowPs()));
    f.set("TXBCR", 0x1);
    try testing.expectEqual(0x1, f.get("TXBRP"));
    f.run(200 * Fixture.bit_ps);
    try testing.expectEqual(0, f.get("TXBRP"));
    try testing.expectEqual(0x1, f.get("TXBCF"));
    try testing.expectEqual(0xE, f.get("TXBTO"));
    try testing.expectEqual(8, f.get("ECR") & 0xFF);
    try testing.expectEqual(@intFromEnum(Lec.ack), f.get("PSR") & psr_lec);
    // Read: no change since.
    try testing.expectEqual(@intFromEnum(Lec.no_change), f.get("PSR") & psr_lec);
}

test "errors: error passive without acknowledge, bus-off on transmit errors, recovery" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.set("TXBC", 1 << 16 | 0x200);
    f.ramSet(0x200, &.{ 0x123 << 18, 1 << 16, 0x55 });

    // In initialization mode, the controller does not acknowledge.
    const frames = [_]Frame{.classic(0x7FF, false, &.{})};
    f.remote.queue = &frames;
    f.run(500 * Fixture.bit_ps);
    try testing.expectEqual(1, f.remote.queue.len);
    f.set("CCCR", 0);
    f.run(500 * Fixture.bit_ps);
    try testing.expectEqual(0, f.remote.queue.len);

    // Without acknowledge: error passive at 128, never bus-off.
    f.bus.setFault(f.remote_id, .no_ack);
    f.set("TXBAR", 0x1);
    f.run(20_000 * Fixture.bit_ps);
    try testing.expectEqual(128, f.get("ECR") & 0xFF);
    try testing.expectEqual(psr_ep | psr_ew, f.get("PSR") & (psr_ep | psr_ew | psr_bo));
    try f.expectIr(ir_ep | ir_ew | ir_pea);
    f.bus.setFault(f.remote_id, .none);
    f.run(200 * Fixture.bit_ps);
    try testing.expectEqual(127, f.get("ECR") & 0xFF);
    try testing.expectEqual(1, f.remote.received_len);
    try f.expectIr(ir_ep);

    // Transmit errors: bus-off once TEC exceeds 255, INIT set.
    f.bus.setFault(f.ctl.node, .tx_error);
    f.set("TXBAR", 0x1);
    f.run(20_000 * Fixture.bit_ps);
    try testing.expectEqual(psr_bo | psr_ep | psr_ew, f.get("PSR") & (psr_ep | psr_ew | psr_bo));
    try testing.expectEqual(cccr_init, f.get("CCCR"));
    try f.expectIr(ir_bo);
    try testing.expectEqual(1, f.remote.received_len);

    // Recovery: 128 x 11 bit times after INIT is cleared.
    f.bus.setFault(f.ctl.node, .none);
    f.set("CCCR", 0);
    f.run((recovery_bits - 1) * Fixture.bit_ps);
    try testing.expectEqual(psr_bo, f.get("PSR") & psr_bo);
    f.run(2 * Fixture.bit_ps);
    try testing.expectEqual(0, f.get("PSR") & (psr_ep | psr_ew | psr_bo));
    try testing.expectEqual(0, f.get("ECR") & 0xFFFF);
    try f.expectIr(ir_bo | ir_ep | ir_ew);
    // The pending frame goes out.
    f.run(200 * Fixture.bit_ps);
    try testing.expectEqual(2, f.remote.received_len);
    try testing.expectEqual(0, f.get("TXBRP"));
}

test "timeout counter, timestamp counter, interrupt lines" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    // Prescaler 4 bit times; continuous timeout of 10 ticks.
    f.set("TSCC", 3 << 16 | 1);
    f.set("TOCC", 10 << 16 | 1);
    f.set("IE", ir_too | ir_tsw);
    f.set("ILS", ir_tsw);
    f.set("ILE", 0x3);
    f.run(100 * Fixture.bit_ps);
    try testing.expectEqual(10, f.get("TOCV"));
    try testing.expectEqual(25, f.get("TSCV"));

    // Starts counting when INIT is cleared.
    f.set("CCCR", 0);
    f.run(4 * 4 * Fixture.bit_ps);
    try testing.expectEqual(6, f.get("TOCV"));
    try testing.expectEqual(.{ false, false }, f.ctl.lines);
    f.run(6 * 4 * Fixture.bit_ps);
    try testing.expectEqual(0, f.get("TOCV"));
    try testing.expectEqual(ir_too, f.get("IR") & ir_too);
    try testing.expectEqual(.{ true, false }, f.ctl.lines);
    // Rearmed by a TOCV write.
    f.set("IR", ir_too);
    try testing.expectEqual(.{ false, false }, f.ctl.lines);
    f.set("TOCV", 0);
    try testing.expectEqual(10, f.get("TOCV"));

    // Timestamp counter: cleared by a TSCV write, wraps after 0x10000 ticks.
    f.set("TSCV", 0);
    try testing.expectEqual(0, f.get("TSCV"));
    f.set("IE", ir_tsw);
    f.run(0x10000 * 4 * Fixture.bit_ps);
    try testing.expectEqual(ir_tsw, f.get("IR") & ir_tsw);
    try testing.expectEqual(.{ false, true }, f.ctl.lines);
}

/// Records the start of every frame.
const StartTap = struct {
    starts: [64]struct { id: u29, ps: u64 } = undefined,
    len: usize = 0,

    pub fn onEvent(self: *StartTap, now: can.Time, event: *const can.Event) void {
        const start = switch (event.*) {
            .frame_start => |start| start,
            .frame_end => return,
        };
        self.starts[self.len] = .{ .id = start.frame.id, .ps = now.ps };
        self.len += 1;
    }

    fn startOf(self: *const StartTap, id: u29) ?u64 {
        for (self.starts[0..self.len]) |start| {
            if (start.id == id) return start.ps;
        }
        return null;
    }
};

const test_device = &@import("../../device/root.zig").f28p65x;

test "mcan_echo: filtered frames echoed with ID + 1 through the TX FIFO, timestamps at start of frame" {
    try checkMcanEcho(@embedFile("mcan_echo_elf"), false);
}

test "mcan_echo_isr: same echoes from the RX FIFO 0 interrupt, main loop in IDLE" {
    try checkMcanEcho(@embedFile("mcan_echo_isr_elf"), true);
}

/// Runs mcan_echo or its interrupt-driven variant (`isr`) against a scripted
/// node and checks the echoes, counters and last received frame.
fn checkMcanEcho(image: []const u8, isr: bool) !void {
    const elf_mod = @import("../../elf.zig");
    const loader = @import("../../loader.zig");
    const peripherals = @import("../../peripherals.zig");
    const scripted = @import("scripted.zig");
    const Cpu = @import("../../cpu.zig").Cpu;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var elf = try elf_mod.Elf.parse(arena, image);
    var mem = try memory.Memory.init(arena, test_device.regions);
    var periph: peripherals.Peripherals = .{};
    try periph.attach(&mem, arena, &test_device.peripherals);
    _ = try loader.load(&mem, &elf);
    var cpu = Cpu.init(&mem, try loader.entryPoint(&elf, .auto, test_device.flash_entry));
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    cpu.lpmcr = test_device.peripherals.lpmcr;
    var time: timebase.TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;

    // Accepted: range filter, mask filter, then a burst in the range filter.
    // Rejected: outside the filters, standard identifier, remote frame. The
    // echo of 18FF1234 loses arbitration against every 1234xxxx frame and
    // holds the TX FIFO head until the bus is free: the burst comes later.
    // Burst identifiers are even, echoes odd.
    var error_line: usize = 0;
    var node: scripted.ScriptedNode = try .parse(arena,
        \\(0.010000) can0 12345678#DEADBEEF
        \\(0.010000) can0 18FF1234#0102030405060708
        \\(0.010000) can0 12345700#AA
        \\(0.010000) can0 123#AA
        \\(0.010000) can0 12345600#R
        \\(0.013000) can0 123456A0#00
        \\(0.013000) can0 123456A2#0101
        \\(0.013000) can0 123456A4#020202
        \\(0.013000) can0 123456A6#03030303
        \\(0.013000) can0 123456A8#0404040404
        \\(0.013000) can0 123456AA#050505050505
        \\(0.013000) can0 123456AC#07070707070707
        \\(0.013000) can0 123456AE#0808080808080808
        \\(0.013000) can0 123456B0#09
        \\(0.013000) can0 123456B2#0A
    , .{}, &error_line);
    var bus: can.Bus = .init("MCANA", .{});
    bus.time_base = &time;
    _ = try bus.attach(arena, .of(scripted.ScriptedNode, &node));
    try periph.mcans()[0].attachBus(arena, &bus);
    var tap: StartTap = .{};
    try bus.attachTap(arena, .of(StartTap, &tap));

    const accepted = [_]usize{ 0, 1, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 };
    // 50 ms at most.
    while (!node.isDone() or node.received.items.len < accepted.len) {
        try testing.expectEqual(.none, try cpu.run(cpu.cycles + 100_000));
        try testing.expect(cpu.cycles < 10_000_000);
    }
    // 500 kbit/s from SYSCLK / 5 = 40 MHz.
    try testing.expectEqual(40_000_000, periph.mcans()[0].clockHz());
    try testing.expectEqual(2_000_000, periph.mcans()[0].bitTimePs());

    // Every accepted frame echoed once, with the same data, after its own end.
    try testing.expectEqual(accepted.len, node.received.items.len);
    for (accepted) |i| {
        const request = &node.script[i].frame;
        const echo = for (node.received.items) |received| {
            if (received.frame.id == request.id + 1) break received;
        } else return error.TestMissingEcho;
        try testing.expect(echo.frame.extended);
        try testing.expectEqualSlices(u8, request.payload(), echo.frame.payload());
        const request_end = tap.startOf(request.id).? + bus.frameDurationPs(request);
        try testing.expect(tap.startOf(echo.frame.id).? > request_end);
        try testing.expectEqual(tap.startOf(echo.frame.id).? + bus.frameDurationPs(&echo.frame), echo.time.ps);
    }

    const symbol = struct {
        fn address(e: *const elf_mod.Elf, name: []const u8) memory.Address {
            return @intCast(e.findSymbol(name).?.value);
        }
    };
    try testing.expectEqual(accepted.len, try mem.read32(symbol.address(&elf, "rxCount")));
    try testing.expectEqual(accepted.len, try mem.read32(symbol.address(&elf, "txCount")));
    try testing.expectEqual(0, try mem.read32(symbol.address(&elf, "txDropped")));
    try testing.expectEqual(0, try mem.read32(symbol.address(&elf, "rxLost")));
    try testing.expectEqual(0, try mem.read32(symbol.address(&elf, "busOffCount")));
    try testing.expectEqual(0, try mem.read32(symbol.address(&elf, "txErrCount")));
    // TX FIFO drained.
    try testing.expectEqual(8, periph.mcans()[0].txFifoFree());
    try testing.expectEqual(0, periph.mcans()[0].regs.get("TXBRP"));

    // Last received frame (MCAN_RxBufElement: id, rtr, xtd, esi, rxts, dlc,
    // ..., data): RXTS counts 15 bit times per tick from reset.
    const last_rx = symbol.address(&elf, "lastRx");
    try testing.expectEqual(0x123456B2, try mem.read32(last_rx));
    try testing.expectEqual(1, try mem.read32(last_rx + 4));
    try testing.expectEqual(1, try mem.read32(last_rx + 10));
    try testing.expectEqual(0x0A, try mem.read16(last_rx + 20));
    const expected_rxts = tap.startOf(0x123456B2).? / (15 * 2_000_000);
    try testing.expectEqual(expected_rxts, try mem.read32(last_rx + 8));

    if (isr) {
        // At least one interrupt per burst, at most one per frame; the CPU
        // sleeps in between.
        const interrupts = try mem.read32(symbol.address(&elf, "isrCount"));
        try testing.expect(interrupts >= 3 and interrupts <= accepted.len);
        try testing.expect(cpu.instructions < cpu.cycles / 10);
    }
}

test "interrupt lines raise their PIE channels, MCANSS EOI re-raises an active line" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var p: pie.Pie = .{};
    p.channel_enables[8] = 0x300;
    f.ctl.interrupts = .{
        .ofRoute(&p, .{ .source = .{ .mcan0 = 0 }, .group = 9, .channel = 9 }),
        .ofRoute(&p, .{ .source = .{ .mcan1 = 0 }, .group = 9, .channel = 10 }),
    };
    f.set("IE", ir_too | ir_tsw);
    f.set("ILS", ir_tsw);
    f.set("ILE", 0x3);
    f.set("TOCC", 10 << 16 | 1);
    f.set("CCCR", 0);
    f.run(20 * Fixture.bit_ps);
    try testing.expectEqual(.{ true, false }, f.ctl.lines);
    try testing.expectEqual(0x100, p.flags[8]);
    try testing.expectEqual(0x100, p.takeRequests());
    // Vector fetched, flag still set in IR: EOI for INT0 latches it again.
    _ = p.acknowledge(9);
    try testing.expectEqual(0, p.flags[8]);
    f.ctl.write(Controller.ssOffset("EOI"), 2, .w32);
    try testing.expectEqual(0, p.flags[8]);
    f.ctl.write(Controller.ssOffset("EOI"), 1, .w32);
    try testing.expectEqual(0x100, p.flags[8]);
    // Cleared flag: line low, EOI does nothing.
    _ = p.acknowledge(9);
    f.set("IR", ir_too);
    f.ctl.write(Controller.ssOffset("EOI"), 1, .w32);
    try testing.expectEqual(0, p.flags[8]);
}

test "MCANSS external timestamp interrupt enable and raw status: set and clear forms" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.ctl.write(Controller.ssOffset("IES"), 1, .w32);
    try testing.expectEqual(1, f.ctl.read(Controller.ssOffset("IE"), .w32));
    f.ctl.write(Controller.ssOffset("IECS"), 1, .w32);
    try testing.expectEqual(0, f.ctl.read(Controller.ssOffset("IE"), .w32));
    f.ctl.write(Controller.ssOffset("IRS"), 1, .w32);
    try testing.expectEqual(1, f.ctl.read(Controller.ssOffset("ICS"), .w32));
    f.ctl.write(Controller.ssOffset("ICS"), 1, .w32);
    try testing.expectEqual(0, f.ctl.read(Controller.ssOffset("IRS"), .w32));
}
