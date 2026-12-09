//! On-chip I2C modules (I2CA, I2CB) in controller mode: the register adapter
//! turning firmware register sequences into transactions on the virtual I2C bus.
//!
//! Firmware drives the module through MDR (start, stop, direction, count mode),
//! CNT, SAR, DXR/DRR and polls STR. The module plays the transfer on the bus one
//! step at a time, each taking its time on the wire: start and address byte with
//! ACK (10 bit times), data bytes with ACK (9 bit times each), stop (1 bit time).
//! The bus is called when a step ends, with the time it ends. Steps are not
//! simulated bit by bit: the device is advanced when the current step ends
//! (`cyclesUntilChange`), and STR changes then.
//!
//! The bit time follows the TRM formula from PSC, CLKL and CLKH, in SYSCLK
//! cycles: (PSC + 1) * (CLKL + CLKH + 2d), d = 7, 6, 5 for PSC = 0, 1, > 1.
//!
//! Transfer sequence (non-repeat mode, RM = 0): STT starts a transfer of CNT
//! bytes (0 = 65536) towards SAR in the TRX direction. When the count is
//! exhausted, STP set ends it with a stop (SCD, BB and MST cleared); STP clear
//! leaves the bus held with ARDY set, for a repeated start or a later STP. In
//! repeat mode (RM = 1), bytes go on until STP is set; a transmitter then still
//! sends the data already written to DXR (or the FIFO) before the stop. ARDY clears when the
//! next transfer starts. STT set during a transfer stays pending (set in MDR):
//! the repeated start goes out once the bytes in flight are done, i.e. when a
//! write runs out of data, after the current byte of a read, or when the count
//! runs out. Its direction is TRX at that time. A NACK (address or
//! written byte) sets NACK and ARDY (firmware polling a busy target waits for
//! it) and ends with a stop if STP is set, holds the bus otherwise. The controller NACKs the last byte of a read ending with a stop.
//!
//! Repeat mode flags (CNT unused): STT starts the address phase; with no data
//! written, ARDY is set when it ends and the clock is held (XSMT clear) until
//! DXR is written, which clears ARDY and sets XSMT. ARDY is set again at the end
//! of every byte, sent or received (a transmitter without queued data also
//! clears XSMT); a received byte also sets RRDY. ARDY stays set until firmware
//! clears it or the module uses new DXR data. STP on a transmitter without
//! data stops at once, otherwise after the queued byte; STP on a receiver NACKs
//! the byte in flight (NACKSNT set) and stops after it. STT while a write is
//! held (after the address phase or an underflow) is a repeated start, with the
//! direction TRX holds then. STT and STP written together in repeat mode are a
//! reserved combination: ignored. NACKMOD NACKs the next received byte and
//! clears itself. SCD and BB: set and cleared with the stop, as in non-repeat
//! mode. Clearing IRS in mid-transfer drops the transaction without a stop
//! (targets see none; the bus log shows it as abandoned).
//!
//! A received byte with no room in DRR (RRDY still set, RSFULL) holds the clock
//! before its ACK slot: NACKMOD/STP written until firmware reads DRR apply to
//! that byte, and the ACK slot follows one bit time after the read. RRDY left
//! set by a previous transaction is cleared when a new one starts (FIFO off).
//!
//! Data path, FIFO off: DXR is copied to the transmit shift register when the
//! previous byte is out (XRDY set), a received byte lands in DRR (RRDY set).
//! FIFO on (FFTX.I2CFFEN): 16-byte transmit and receive FIFOs with their level
//! interrupt flags (TXFFINT when TXFFST <= TXFFIL, RXFFINT when
//! RXFFST >= RXFFIL); XRDY and RRDY are then left alone. Without data to send,
//! or without room for a received byte (RSFULL), the clock is held: the
//! transfer resumes as soon as firmware writes or reads data.
//!
//! Interrupts: I2CINT1 (basic) is active while a STR flag enabled in IER is
//! set (ARBL, NACK, ARDY, RRDY, XRDY, SCD, AAS, in decreasing priority). ISRC
//! reads return the code of the highest-priority one and clear its flag,
//! except ARDY, RRDY and XRDY which are cleared by servicing them; a source
//! still pending after the read interrupts again. I2CINT2 (FIFO) is active
//! while TXFFINT or RXFFINT is set with its enable (TXFFIENA, RXFFIENA);
//! writing INTCLR while the level condition still holds interrupts again. Both
//! interrupt through their PIE channels on a rising edge.
//!
//! Not modelled: target mode, 10-bit addressing (SAR's low 7 bits are used),
//! bit counts other than 8, loopback, arbitration loss. A warm or power-on
//! device reset resets the module and the bus (`Bus.reset`, which resets the
//! targets).
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("../../mmio.zig");
const clk = @import("../../clocks.zig");
const i2c = @import("bus.zig");
const pie = @import("../../pie.zig");

pub const frame_words = 0x40;

pub const mdr_irs = 0x20;
pub const mdr_rm = 0x80;
pub const mdr_trx = 0x200;
pub const mdr_mst = 0x400;
pub const mdr_stp = 0x800;
pub const mdr_stt = 0x2000;
pub const mdr_nackmod = 0x8000;

pub const str_arbl = 0x1;
pub const str_nack = 0x2;
pub const str_ardy = 0x4;
pub const str_rrdy = 0x8;
pub const str_xrdy = 0x10;
pub const str_scd = 0x20;
pub const str_bytesent = 0x40;
pub const str_ad0 = 0x100;
pub const str_aat = 0x200;
pub const str_xsmt = 0x400;
pub const str_rsfull = 0x800;
pub const str_bb = 0x1000;
pub const str_nacksnt = 0x2000;
pub const str_sdir = 0x4000;
pub const str_reset = str_xsmt | str_xrdy;

/// IER bits, in ISRC priority order (interrupt code - 1), and the STR flag of
/// each.
pub const ier_arbl = 0x1;
pub const ier_nack = 0x2;
pub const ier_ardy = 0x4;
pub const ier_rrdy = 0x8;
pub const ier_xrdy = 0x10;
pub const ier_scd = 0x20;
pub const ier_aas = 0x40;
const interrupt_flags = [_]u32{ str_arbl, str_nack, str_ardy, str_rrdy, str_xrdy, str_scd, str_aat };
/// Flags an ISRC read leaves set: cleared by servicing the data path or ARDY.
const serviced_flags: u32 = str_ardy | str_rrdy | str_xrdy;

/// FFTX and FFRX share their layout.
pub const ff_level = 0x1F;
pub const ff_ienable = 0x20;
pub const ff_intclr = 0x40;
pub const ff_int = 0x80;
pub const ff_status = 0x1F00;
pub const ff_reset = 0x2000;
/// FFTX only.
pub const fftx_i2cffen = 0x4000;
pub const fifo_depth = 16;

pub const Controller = struct {
    regs: Regs = .init,
    /// Time base source, for bus timestamps.
    clocks: *const clk.Clocks,
    /// Bus of the off-chip parts. Null: nothing connected, every address is
    /// NACKed.
    bus: ?*i2c.Bus = null,
    /// CPU cycles the device was advanced by, for timestamps without a time base.
    elapsed: u64 = 0,
    step: Step = .idle,
    /// CPU cycles until the current timed step ends.
    step_cycles: u64 = 0,
    direction: i2c.Direction = .write,
    /// Bytes left in the transfer (non-repeat mode).
    remaining: u32 = 0,
    /// Transmit shift register: next byte to send.
    tx_shift: ?u8 = null,
    tx_fifo: Fifo = .{},
    rx_fifo: Fifo = .{},
    /// PIE channels of I2CINT1 (basic) and I2CINT2 (FIFO), null when not wired.
    interrupts: [2]?pie.Line = .{ null, null },
    /// Levels of I2CINT1 and I2CINT2.
    lines: [2]bool = .{ false, false },

    pub const Regs = mmio.RegisterFile(&.{
        .{ .name = "OAR", .offset = 0x00 },
        .{ .name = "IER", .offset = 0x01 },
        .{
            .name = "STR",
            .offset = 0x02,
            .reset = str_reset,
            .w1c = str_arbl | str_nack | str_ardy | str_rrdy | str_scd | str_bytesent | str_nacksnt | str_sdir,
            .read_only = str_xrdy | str_ad0 | str_aat | str_xsmt | str_rsfull | str_bb,
        },
        .{ .name = "CLKL", .offset = 0x03 },
        .{ .name = "CLKH", .offset = 0x04 },
        .{ .name = "CNT", .offset = 0x05 },
        .{ .name = "DRR", .offset = 0x06, .read_only = 0xFFFF },
        .{ .name = "SAR", .offset = 0x07, .reset = 0x3FF },
        .{ .name = "DXR", .offset = 0x08 },
        .{ .name = "MDR", .offset = 0x09 },
        .{ .name = "ISRC", .offset = 0x0A, .read_only = 0xFFFF },
        .{ .name = "EMDR", .offset = 0x0B, .reset = 0x1 },
        .{ .name = "PSC", .offset = 0x0C },
        .{ .name = "FFTX", .offset = 0x20, .read_only = ff_int | ff_status, .write_only = ff_intclr },
        .{ .name = "FFRX", .offset = 0x21, .read_only = ff_int | ff_status, .write_only = ff_intclr },
    });

    const Step = enum {
        idle,
        /// Start (or repeated start), address byte and its ACK.
        address,
        /// Data byte and its ACK.
        byte,
        /// Clock held: no data to send, or no room for the received byte.
        stalled,
        /// Clock held after the count ran out without STP, or after a NACK
        /// without STP: waiting for a repeated start or a stop.
        hold,
        stop,
        /// Bus held by a target: nothing completes until a reset.
        stuck,
    };

    const Fifo = struct {
        items: [fifo_depth]u8 = undefined,
        head: u8 = 0,
        len: u8 = 0,

        fn push(self: *Fifo, value: u8) bool {
            if (self.len == fifo_depth) return false;
            self.items[(self.head + self.len) % fifo_depth] = value;
            self.len += 1;
            return true;
        }

        fn pop(self: *Fifo) ?u8 {
            if (self.len == 0) return null;
            defer {
                self.head = (self.head + 1) % fifo_depth;
                self.len -= 1;
            }
            return self.items[self.head];
        }
    };

    pub fn read(self: *Controller, offset: mmio.Offset, width: mmio.Width) u32 {
        if (width == .w32) return self.read(offset, .w16) | self.read(offset + 1, .w16) << 16;
        switch (offset) {
            Regs.offsetOf("DRR") => {
                const value = self.readData();
                self.updateInterrupts();
                return value;
            },
            Regs.offsetOf("ISRC") => return self.readSource(),
            else => return self.regs.read(offset, .w16),
        }
    }

    /// `read` without its side effects: DRR shows the value a read would
    /// return (the FIFO head, when the FIFO holds data), ISRC the pending
    /// source.
    pub fn peek(self: *const Controller, offset: mmio.Offset, width: mmio.Width) u32 {
        if (width == .w32) return self.peek(offset, .w16) | self.peek(offset + 1, .w16) << 16;
        switch (offset) {
            Regs.offsetOf("DRR") => {
                if (self.fifoEnabled() and self.rx_fifo.len != 0) return self.rx_fifo.items[self.rx_fifo.head];
                return self.regs.get("DRR");
            },
            Regs.offsetOf("ISRC") => return self.pendingSource(),
            else => return self.regs.read(offset, .w16),
        }
    }

    /// Only DRR and ISRC reads change the device state; status registers
    /// change when a step ends, at the times `cyclesUntilChange` reports.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        inline for (.{ Regs.offsetOf("DRR"), Regs.offsetOf("ISRC") }) |at| {
            if (offset == at or offset + 1 == at) return true;
        }
        return false;
    }

    pub fn write(self: *Controller, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        if (width == .w32) {
            self.write(offset, value & 0xFFFF, .w16);
            self.write(offset + 1, value >> 16, .w16);
            return;
        }
        switch (offset) {
            Regs.offsetOf("MDR") => self.writeMode(value),
            Regs.offsetOf("DXR") => {
                self.regs.write(offset, value & 0xFF, .w16);
                if (self.txFifoOn()) {
                    _ = self.tx_fifo.push(@truncate(value));
                    self.updateFifoStatus();
                } else {
                    self.setStatus(str_xrdy, false);
                }
                self.continueTransfer();
            },
            // Interrupt flags follow the FIFO levels: INTCLR only clears them
            // when the level condition no longer holds.
            Regs.offsetOf("FFTX") => {
                self.regs.write(offset, value, .w16);
                self.regs.set("FFTX", self.regs.get("FFTX") & ~@as(u32, ff_intclr));
                if (self.regs.get("FFTX") & ff_reset == 0) self.tx_fifo = .{};
                self.updateFifoStatus();
                self.continueTransfer();
            },
            Regs.offsetOf("FFRX") => {
                self.regs.write(offset, value, .w16);
                self.regs.set("FFRX", self.regs.get("FFRX") & ~@as(u32, ff_intclr));
                if (self.regs.get("FFRX") & ff_reset == 0) self.rx_fifo = .{};
                self.updateFifoStatus();
                self.continueTransfer();
            },
            Regs.offsetOf("STR") => {
                self.regs.write(offset, value, .w16);
                self.continueTransfer();
            },
            else => self.regs.write(offset, value, .w16),
        }
        const fifo_line = self.lines[1];
        self.updateInterrupts();
        // INTCLR with the level condition still true sets the flag again.
        const fifo_regs = offset == Regs.offsetOf("FFTX") or offset == Regs.offsetOf("FFRX");
        if (fifo_regs and value & ff_intclr != 0 and fifo_line and self.lines[1]) {
            if (self.interrupts[1]) |out| out.raise();
        }
    }

    /// Code (1 to 7) of the highest-priority flag set and enabled, 0 for none.
    fn pendingSource(self: *const Controller) u3 {
        const status = self.regs.get("STR");
        const enables = self.regs.get("IER");
        for (interrupt_flags, 0..) |flag, i| {
            if (status & flag != 0 and (enables >> @intCast(i)) & 1 != 0) return @intCast(i + 1);
        }
        return 0;
    }

    /// ISRC read: code of the highest-priority pending source, whose flag is
    /// cleared unless it is cleared by servicing. A source still pending
    /// afterwards interrupts again.
    fn readSource(self: *Controller) u32 {
        const code = self.pendingSource();
        if (code != 0) {
            const flag = interrupt_flags[code - 1];
            if (flag & serviced_flags == 0) self.setStatus(flag, false);
        }
        self.updateInterrupts();
        if (code != 0 and self.lines[0]) if (self.interrupts[0]) |out| out.raise();
        return code;
    }

    fn fifoInterrupt(self: *const Controller) bool {
        if (!self.fifoEnabled()) return false;
        const enabled_int = ff_int | ff_ienable;
        return self.regs.get("FFTX") & enabled_int == enabled_int or self.regs.get("FFRX") & enabled_int == enabled_int;
    }

    /// Interrupt line levels, the PIE raised on a rising edge.
    fn updateInterrupts(self: *Controller) void {
        const levels = [2]bool{ self.pendingSource() != 0, self.fifoInterrupt() };
        for (levels, &self.lines, self.interrupts) |level, *line, out| {
            if (level and !line.*) if (out) |o| o.raise();
            line.* = level;
        }
    }

    pub fn tick(self: *Controller, cycles: u64) void {
        self.elapsed += cycles;
        var left = cycles;
        while (self.timed() and left >= self.step_cycles) {
            left -= self.step_cycles;
            self.step_cycles = 0;
            self.endStep(left);
        }
        if (self.timed()) self.step_cycles -= left;
        self.updateInterrupts();
    }

    pub fn cyclesUntilChange(self: *const Controller) u64 {
        return if (self.timed()) self.step_cycles else std.math.maxInt(u64);
    }

    /// Device reset: module back to its reset state, bus freed.
    pub fn reset(self: *Controller, kind: mmio.ResetKind) void {
        if (self.bus) |bus| bus.reset(self.timeAt(0), kind);
        self.* = .{ .clocks = self.clocks, .bus = self.bus, .elapsed = self.elapsed, .interrupts = self.interrupts };
    }

    /// SCL period, in SYSCLK (CPU) cycles.
    pub fn bitCycles(self: *const Controller) u64 {
        const psc: u64 = self.regs.get("PSC") & 0xFF;
        const d: u64 = switch (psc) {
            0 => 7,
            1 => 6,
            else => 5,
        };
        return (psc + 1) * (self.regs.get("CLKL") + self.regs.get("CLKH") + 2 * d);
    }

    fn timed(self: *const Controller) bool {
        return switch (self.step) {
            .address, .byte, .stop => true,
            .idle, .stalled, .hold, .stuck => false,
        };
    }

    fn writeMode(self: *Controller, value: u32) void {
        const before = self.regs.get("MDR");
        self.regs.write(Regs.offsetOf("MDR"), value, .w16);
        const mdr = self.regs.get("MDR");
        if (mdr & mdr_irs == 0) return self.moduleReset();
        // Repeat mode with STT and STP written together: reserved, no activity.
        const start_stop: u32 = mdr_stt | mdr_stp;
        if (mdr & mdr_rm != 0 and value & start_stop == start_stop and before & start_stop == 0) {
            return self.regs.set("MDR", mdr & ~start_stop);
        }
        if (value & mdr_stt != 0) {
            // Target mode is not modelled.
            if (mdr & mdr_mst == 0) return self.regs.set("MDR", mdr & ~@as(u32, mdr_stt));
            switch (self.step) {
                .idle, .hold => self.repeatedStart(),
                // Pending until the bytes in flight are done.
                .address, .byte => {},
                .stalled => self.continueTransfer(),
                .stop, .stuck => self.regs.set("MDR", mdr & ~@as(u32, mdr_stt)),
            }
        } else if (value & mdr_stp != 0) {
            switch (self.step) {
                .hold => self.beginStop(),
                // Nothing to stop.
                .idle => self.regs.set("MDR", mdr & ~@as(u32, mdr_stp)),
                // Repeat mode transmitter waiting for data: nothing left to send.
                .stalled => if (mdr & mdr_rm != 0 and self.direction == .write) self.beginStop(),
                // Taken into account when the count runs out (or once the
                // pending data is out in repeat mode).
                .address, .byte, .stop, .stuck => {},
            }
        }
    }

    /// IRS cleared: transfer abandoned (no stop goes out), status back to its
    /// reset value.
    fn moduleReset(self: *Controller) void {
        if (self.step != .idle and self.step != .stuck) self.busAbandon(0, .module_reset);
        self.regs.set("STR", str_reset);
        self.regs.set("MDR", self.regs.get("MDR") & ~@as(u32, mdr_stt | mdr_stp));
        self.step = .idle;
        self.tx_shift = null;
    }

    fn beginTransfer(self: *Controller) void {
        const mdr = self.regs.get("MDR");
        self.direction = if (mdr & mdr_trx != 0) .write else .read;
        const count = self.regs.get("CNT");
        self.remaining = if (count == 0) 0x10000 else count;
        // A byte left unread by the previous transaction is dropped.
        if (self.regs.get("STR") & str_bb == 0 and !self.fifoEnabled()) self.setStatus(str_rrdy, false);
        self.setStatus(str_bb, true);
        self.setStatus(str_ardy, false);
        // The transmit shift register is loaded as the start goes out.
        if (self.direction == .write and self.tx_shift == null) self.tx_shift = self.takeTxData();
        self.startStep(.address, 10);
    }

    fn startStep(self: *Controller, step: Step, bits: u64) void {
        self.step = step;
        self.step_cycles = @max(1, bits * self.bitCycles());
    }

    /// Ends the current timed step, `lag` cycles ago.
    fn endStep(self: *Controller, lag: u64) void {
        switch (self.step) {
            .address => {
                const address: i2c.Address = @truncate(self.regs.get("SAR"));
                switch (self.busStart(lag, address)) {
                    .ack => self.nextByte(),
                    .nack => self.nacked(),
                    .stuck => self.step = .stuck,
                }
            },
            .byte => switch (self.direction) {
                .write => {
                    const response = self.busWrite(lag, self.tx_shift.?);
                    self.tx_shift = null;
                    self.setStatus(str_bytesent, true);
                    switch (response) {
                        .ack => self.byteDone(),
                        .nack => self.nacked(),
                        .stuck => self.step = .stuck,
                    }
                },
                .read => {
                    // Without room for the byte the clock is held before the
                    // ACK slot, so NACKMOD/STP written until firmware frees
                    // DRR still apply to this byte.
                    if (!self.canReceive()) {
                        self.setStatus(str_rsfull, true);
                        self.step = .stalled;
                        return;
                    }
                    const mdr = self.regs.get("MDR");
                    // STP in repeat mode NACKs the byte in flight, in non-repeat
                    // mode the last one of the count.
                    const stopping = mdr & mdr_stp != 0;
                    const last = stopping and (mdr & mdr_rm != 0 or self.remaining == 1);
                    const controller_ack = !last and mdr & mdr_nackmod == 0;
                    const value = self.busRead(lag, controller_ack) orelse {
                        self.step = .stuck;
                        return;
                    };
                    if (!controller_ack) {
                        self.setStatus(str_nacksnt, true);
                        self.regs.set("MDR", mdr & ~@as(u32, mdr_nackmod));
                    }
                    _ = self.receive(value);
                    self.byteDone();
                },
            },
            .stop => {
                self.busStop(lag);
                const mdr = self.regs.get("MDR");
                self.regs.set("MDR", mdr & ~@as(u32, mdr_stp | mdr_mst));
                self.setStatus(str_bb, false);
                self.setStatus(str_scd, true);
                self.tx_shift = null;
                self.step = .idle;
            },
            .idle, .stalled, .hold, .stuck => unreachable,
        }
    }

    /// Next data byte, or the end of the transfer when the count ran out.
    fn byteDone(self: *Controller) void {
        const mdr = self.regs.get("MDR");
        if (mdr & mdr_rm == 0) {
            self.remaining -= 1;
            if (self.remaining == 0) {
                if (mdr & mdr_stp != 0) return self.beginStop();
                if (self.startPending()) return self.repeatedStart();
                self.setStatus(str_ardy, true);
                self.step = .hold;
                return;
            }
        } else {
            // Repeat mode: ARDY at the end of each byte.
            self.setStatus(str_ardy, true);
            if (mdr & mdr_stp != 0) {
                // A transmitter first sends the data already written (DXR or
                // FIFO), a receiver stops after the current byte.
                if (self.direction == .read) return self.beginStop();
                if (self.tx_shift == null) self.tx_shift = self.takeTxData();
                if (self.tx_shift == null) return self.beginStop();
            }
        }
        self.nextByte();
    }

    fn nextByte(self: *Controller) void {
        if (self.direction == .write) {
            if (self.tx_shift == null) self.tx_shift = self.takeTxData();
            if (self.tx_shift == null) {
                if (self.startPending()) return self.repeatedStart();
                // Repeat mode: registers ready, also after the address phase
                // (only when the wait begins: firmware may have cleared ARDY).
                if (self.step != .stalled and self.regs.get("MDR") & mdr_rm != 0) self.setStatus(str_ardy, true);
                self.setStatus(str_xsmt, false);
                self.step = .stalled;
                return;
            }
            self.setStatus(str_xsmt, true);
            self.setStatus(str_ardy, false);
        } else if (self.startPending()) {
            return self.repeatedStart();
        }
        self.startStep(.byte, 9);
    }

    fn startPending(self: *const Controller) bool {
        return self.regs.get("MDR") & mdr_stt != 0;
    }

    /// Start, or repeated start, of a transfer in the direction TRX selects.
    fn repeatedStart(self: *Controller) void {
        self.regs.set("MDR", self.regs.get("MDR") & ~@as(u32, mdr_stt));
        self.beginTransfer();
    }

    fn nacked(self: *Controller) void {
        self.setStatus(str_nack, true);
        // The registers are free again after a NACK: firmware polling ARDY to retry
        // (EEPROM acknowledge polling during a write cycle) relies on it.
        self.setStatus(str_ardy, true);
        if (self.regs.get("MDR") & mdr_stp != 0) return self.beginStop();
        self.step = .hold;
    }

    fn beginStop(self: *Controller) void {
        self.startStep(.stop, 1);
    }

    /// Resumes a stalled transfer once firmware provided data or room.
    fn continueTransfer(self: *Controller) void {
        if (self.step != .stalled) return;
        switch (self.direction) {
            .write => self.nextByte(),
            .read => {
                if (!self.canReceive()) return;
                self.setStatus(str_rsfull, false);
                // The ACK slot of the held byte.
                self.startStep(.byte, 1);
            },
        }
    }

    /// Next byte to send, from DXR or the transmit FIFO.
    fn takeTxData(self: *Controller) ?u8 {
        if (self.fifoEnabled()) {
            const value = self.tx_fifo.pop();
            self.updateFifoStatus();
            return value;
        }
        if (self.regs.get("STR") & str_xrdy != 0) return null;
        self.setStatus(str_xrdy, true);
        return @truncate(self.regs.get("DXR"));
    }

    fn canReceive(self: *const Controller) bool {
        if (self.fifoEnabled()) return self.regs.get("FFRX") & ff_reset != 0 and self.rx_fifo.len < fifo_depth;
        return self.regs.get("STR") & str_rrdy == 0;
    }

    /// Stores a received byte in DRR or the receive FIFO; false when full.
    fn receive(self: *Controller, value: u8) bool {
        if (self.fifoEnabled()) {
            if (self.regs.get("FFRX") & ff_reset == 0 or !self.rx_fifo.push(value)) return false;
            self.updateFifoStatus();
            return true;
        }
        if (self.regs.get("STR") & str_rrdy != 0) return false;
        self.regs.set("DRR", value);
        self.setStatus(str_rrdy, true);
        return true;
    }

    fn readData(self: *Controller) u32 {
        if (self.fifoEnabled()) {
            if (self.rx_fifo.pop()) |value| self.regs.set("DRR", value);
            self.updateFifoStatus();
        } else {
            self.setStatus(str_rrdy, false);
        }
        const value = self.regs.get("DRR");
        self.continueTransfer();
        return value;
    }

    fn fifoEnabled(self: *const Controller) bool {
        return self.regs.get("FFTX") & fftx_i2cffen != 0;
    }

    fn txFifoOn(self: *const Controller) bool {
        return self.fifoEnabled() and self.regs.get("FFTX") & ff_reset != 0;
    }

    /// FIFO levels and level interrupt flags.
    fn updateFifoStatus(self: *Controller) void {
        const fftx = self.regs.get("FFTX");
        const tx_len: u32 = self.tx_fifo.len;
        const tx_int: u32 = if (tx_len <= fftx & ff_level) ff_int else 0;
        self.regs.set("FFTX", (fftx & ~@as(u32, ff_status | ff_int)) | tx_len << 8 | tx_int);
        const ffrx = self.regs.get("FFRX");
        const rx_len: u32 = self.rx_fifo.len;
        const rx_int: u32 = if (rx_len >= ffrx & ff_level) ff_int else 0;
        self.regs.set("FFRX", (ffrx & ~@as(u32, ff_status | ff_int)) | rx_len << 8 | rx_int);
    }

    fn setStatus(self: *Controller, bits: u32, on: bool) void {
        const status = self.regs.get("STR");
        self.regs.set("STR", if (on) status | bits else status & ~bits);
    }

    /// Bus time `lag` cycles ago.
    fn timeAt(self: *const Controller, lag: u64) i2c.Time {
        if (self.clocks.time_base) |time| {
            const cycle = time.cycles.* - lag;
            return .{ .cycle = cycle, .ps = time.psAt(cycle) };
        }
        return .{ .cycle = self.elapsed - lag, .ps = 0 };
    }

    fn busStart(self: *Controller, lag: u64, address: i2c.Address) i2c.Response {
        const bus = self.bus orelse return .nack;
        return bus.start(self.timeAt(lag), address, self.direction);
    }

    fn busWrite(self: *Controller, lag: u64, value: u8) i2c.Response {
        const bus = self.bus orelse return .nack;
        return bus.writeByte(self.timeAt(lag), value);
    }

    fn busRead(self: *Controller, lag: u64, controller_ack: bool) ?u8 {
        const bus = self.bus orelse return 0xFF;
        return bus.readByte(self.timeAt(lag), controller_ack);
    }

    fn busStop(self: *Controller, lag: u64) void {
        const bus = self.bus orelse return;
        bus.stop(self.timeAt(lag));
    }

    fn busAbandon(self: *Controller, lag: u64, reason: i2c.Abandon) void {
        const bus = self.bus orelse return;
        bus.abandon(self.timeAt(lag), reason);
    }
};

const testing = std.testing;

/// Register file target: the first byte written after a start sets the
/// pointer, the next ones are stored; reads return bytes from the pointer.
const TestTarget = struct {
    data: [256]u8 = @splat(0),
    pointer: u8 = 0,
    pointer_set: bool = false,

    pub fn onStart(self: *TestTarget, _: i2c.Time, _: i2c.Direction) bool {
        self.pointer_set = false;
        return true;
    }

    pub fn onWrite(self: *TestTarget, _: i2c.Time, value: u8) bool {
        if (self.pointer_set) {
            self.data[self.pointer] = value;
            self.pointer +%= 1;
        } else {
            self.pointer = value;
            self.pointer_set = true;
        }
        return true;
    }

    pub fn onRead(self: *TestTarget, _: i2c.Time, _: bool) u8 {
        defer self.pointer +%= 1;
        return self.data[self.pointer];
    }
};

const TestTap = struct {
    events: [32]i2c.Event = undefined,
    times: [32]u64 = undefined,
    count: usize = 0,

    pub fn onEvent(self: *TestTap, now: i2c.Time, event: *const i2c.Event) void {
        self.events[self.count] = event.*;
        self.times[self.count] = now.cycle;
        self.count += 1;
    }
};

/// Controller on a bus with a target at 0x50 and a tap, configured as
/// `I2C_initController(base, 200 MHz, 100 kHz, 50 %)` does: 2000 cycles per bit.
const Fixture = struct {
    clocks: clk.Clocks = .{},
    bus: i2c.Bus = .init("I2CA"),
    target: TestTarget = .{},
    tap: TestTap = .{},
    ctl: Controller = undefined,

    fn init(self: *Fixture) !void {
        self.ctl = .{ .clocks = &self.clocks, .bus = &self.bus };
        try self.bus.attach(0x50, .of(TestTarget, &self.target));
        try self.bus.attachTap(testing.allocator, .of(TestTap, &self.tap));
        self.set("PSC", 19);
        self.set("CLKL", 45);
        self.set("CLKH", 45);
        self.set("SAR", 0x50);
        self.set("MDR", mdr_irs);
        try testing.expectEqual(2000, self.ctl.bitCycles());
    }

    fn deinit(self: *Fixture) void {
        self.bus.deinit(testing.allocator);
    }

    fn set(self: *Fixture, comptime name: []const u8, value: u32) void {
        self.ctl.write(Controller.Regs.offsetOf(name), value, .w16);
    }

    fn get(self: *Fixture, comptime name: []const u8) u32 {
        return self.ctl.read(Controller.Regs.offsetOf(name), .w16);
    }

    fn mdrOr(self: *Fixture, bits: u32) void {
        self.set("MDR", self.get("MDR") | bits);
    }

    fn expectStatus(self: *Fixture, set_bits: u32, clear_bits: u32) !void {
        const status = self.get("STR");
        try testing.expectEqual(set_bits, status & set_bits);
        try testing.expectEqual(0, status & clear_bits);
    }

    fn run(self: *Fixture, cycles: u64) void {
        self.ctl.tick(cycles);
    }
};

test "polled write with stop: bytes, status sequence and timing" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();

    f.set("CNT", 3);
    f.set("MDR", mdr_irs | mdr_mst | mdr_trx);
    f.set("DXR", 0x10);
    try f.expectStatus(0, str_xrdy | str_bb);
    f.mdrOr(mdr_stt);
    f.mdrOr(mdr_stp);
    // DXR went to the shift register with the start.
    try f.expectStatus(str_bb | str_xrdy, 0);
    try testing.expectEqual(0, f.get("MDR") & mdr_stt);
    f.set("DXR", 0xAB);
    try f.expectStatus(0, str_xrdy);
    try testing.expectEqual(20_000, f.ctl.cyclesUntilChange());

    // Address, then the first byte: the second is loaded once it is out.
    f.run(20_000 + 17_999);
    try f.expectStatus(0, str_xrdy | str_bytesent);
    f.run(1);
    try f.expectStatus(str_xrdy | str_bytesent, 0);
    f.set("STR", str_bytesent);
    f.set("DXR", 0xCD);

    f.run(2 * 18_000);
    try f.expectStatus(str_xrdy | str_bb, str_scd);
    try testing.expectEqual(2_000, f.ctl.cyclesUntilChange());
    f.run(2_000);
    try f.expectStatus(str_scd | str_xrdy, str_bb | str_nack | str_ardy);
    try testing.expectEqual(0, f.get("MDR") & (mdr_mst | mdr_stp));
    try testing.expectEqualSlices(u8, &.{ 0xAB, 0xCD }, f.target.data[0x10..0x12]);

    try testing.expectEqual(5, f.tap.count);
    try testing.expectEqual(i2c.Event{ .start = .{ .address = 0x50, .direction = .write, .repeated = false, .response = .ack } }, f.tap.events[0]);
    try testing.expectEqualSlices(u64, &.{ 20_000, 38_000, 56_000, 74_000, 76_000 }, f.tap.times[0..5]);
}

test "transmit stalls without data, resumes on DXR write" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();

    f.set("CNT", 2);
    f.set("MDR", mdr_irs | mdr_mst | mdr_trx);
    f.set("DXR", 0x20);
    f.mdrOr(mdr_stt | mdr_stp);
    f.run(20_000 + 18_000);
    try f.expectStatus(str_xrdy, str_xsmt);
    try testing.expectEqual(std.math.maxInt(u64), f.ctl.cyclesUntilChange());
    f.run(100_000);
    f.set("DXR", 0x77);
    try f.expectStatus(str_xsmt | str_xrdy, 0);
    f.run(18_000 + 2_000);
    try f.expectStatus(str_scd, str_bb);
    try testing.expectEqual(0x77, f.target.data[0x20]);
}

test "random read: hold with ARDY, repeated start, RSFULL stall, NACKed last byte" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.target.data[0x40] = 0x11;
    f.target.data[0x41] = 0x22;

    f.set("CNT", 1);
    f.set("MDR", mdr_irs | mdr_mst | mdr_trx);
    f.set("DXR", 0x40);
    f.mdrOr(mdr_stt);
    f.run(20_000 + 18_000);
    try f.expectStatus(str_ardy | str_bb, str_scd);
    f.run(1_000_000);
    try f.expectStatus(str_bb, 0);

    f.set("STR", str_ardy);
    f.set("CNT", 2);
    f.set("MDR", mdr_irs | mdr_mst);
    f.mdrOr(mdr_stt);
    f.mdrOr(mdr_stp);
    f.run(20_000 + 18_000);
    try f.expectStatus(str_rrdy, str_rsfull);
    // DRR not read: the second byte waits before its ACK slot.
    f.run(18_000);
    try f.expectStatus(str_rrdy | str_rsfull | str_bb, 0);
    try testing.expectEqual(0x11, f.get("DRR"));
    try f.expectStatus(0, str_rrdy | str_rsfull);
    f.run(2_000);
    try f.expectStatus(str_rrdy, str_rsfull);
    f.run(2_000);
    try f.expectStatus(str_scd, str_bb);
    try testing.expectEqual(0x22, f.get("DRR"));
    try f.expectStatus(0, str_rrdy);

    // start w, byte, repeated start r, 2 bytes (last NACKed), stop.
    try testing.expectEqual(6, f.tap.count);
    try testing.expectEqual(true, f.tap.events[2].start.repeated);
    try testing.expectEqual(i2c.Event{ .byte = .{ .value = 0x11, .direction = .read, .acked = true } }, f.tap.events[3]);
    try testing.expectEqual(i2c.Event{ .byte = .{ .value = 0x22, .direction = .read, .acked = false } }, f.tap.events[4]);
}

test "repeat mode: STT during a write is a pending repeated start" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.target.data[0x40] = 0x11;
    f.target.data[0x41] = 0x22;

    // As i2c EEPROM drivers do: word address written in repeat mode, then the
    // direction switched and STT set while the address byte is still going out.
    f.set("MDR", mdr_irs | mdr_mst | mdr_trx | mdr_rm);
    f.set("DXR", 0x40);
    f.mdrOr(mdr_stt);
    f.set("MDR", mdr_irs | mdr_mst | mdr_rm);
    f.mdrOr(mdr_stt);
    try testing.expect(f.get("MDR") & mdr_stt != 0);
    // Address and data byte, then the repeated start once the data ran out.
    f.run(20_000 + 18_000);
    try testing.expectEqual(0, f.get("MDR") & mdr_stt);
    try f.expectStatus(str_bb, str_ardy | str_scd);
    f.run(20_000 + 18_000);
    try f.expectStatus(str_rrdy, 0);
    try testing.expectEqual(0x11, f.get("DRR"));
    f.mdrOr(mdr_stp);
    f.run(18_000 + 2_000);
    try f.expectStatus(str_scd | str_rrdy, str_bb);
    try testing.expectEqual(0x22, f.get("DRR"));

    // start w, byte, repeated start r, 2 bytes, stop.
    try testing.expectEqual(6, f.tap.count);
    try testing.expectEqual(i2c.Event{ .start = .{ .address = 0x50, .direction = .read, .repeated = true, .response = .ack } }, f.tap.events[2]);
}

test "repeat mode: STP after the last DXR write sends it before the stop" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();

    // Page write as i2c EEPROM drivers do: last byte written, STP set at once.
    f.set("MDR", mdr_irs | mdr_mst | mdr_trx | mdr_rm);
    f.set("DXR", 0x30);
    f.mdrOr(mdr_stt);
    f.set("DXR", 0xA1);
    f.mdrOr(mdr_stp);
    f.run(20_000 + 18_000 + 18_000 + 2_000);
    try f.expectStatus(str_scd, str_bb);
    try testing.expectEqual(0xA1, f.target.data[0x30]);

    // Stalled for data when STP comes: stop right away.
    f.set("STR", str_scd);
    f.set("MDR", mdr_irs | mdr_mst | mdr_trx | mdr_rm);
    f.set("DXR", 0x31);
    f.mdrOr(mdr_stt);
    f.run(20_000 + 18_000);
    try testing.expectEqual(std.math.maxInt(u64), f.ctl.cyclesUntilChange());
    f.mdrOr(mdr_stp);
    f.run(2_000);
    try f.expectStatus(str_scd, str_bb);
}

test "address NACK: stop with STP, hold without" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();

    f.set("SAR", 0x51);
    f.set("CNT", 2);
    f.set("MDR", mdr_irs | mdr_mst | mdr_trx);
    f.set("DXR", 0x00);
    f.mdrOr(mdr_stt);
    f.mdrOr(mdr_stp);
    f.run(20_000 + 2_000);
    // ARDY with the NACK: firmware retrying a start (EEPROM acknowledge polling) waits for it.
    try f.expectStatus(str_nack | str_scd | str_ardy, str_bb);
    // STP on an idle bus: no effect.
    f.mdrOr(mdr_stp);
    try testing.expectEqual(0, f.get("MDR") & mdr_stp);
    f.set("STR", str_nack | str_scd);

    f.mdrOr(mdr_mst | mdr_stt);
    f.run(20_000);
    try f.expectStatus(str_nack | str_bb, str_scd);
    f.run(1_000_000);
    f.mdrOr(mdr_stp);
    f.run(2_000);
    try f.expectStatus(str_scd, str_bb);
}

test "FIFO mode: transmit and receive through the FIFOs" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();

    f.set("FFTX", fftx_i2cffen | ff_reset | 1);
    f.set("FFRX", ff_reset | 2);
    for ([_]u8{ 0x30, 0x01, 0x02 }) |value| f.set("DXR", value);
    try testing.expectEqual(3 << 8, f.get("FFTX") & ff_status);
    try testing.expectEqual(0, f.get("FFTX") & ff_int);
    f.set("CNT", 3);
    f.set("MDR", mdr_irs | mdr_mst | mdr_trx | mdr_stt | mdr_stp);
    f.run(20_000 + 3 * 18_000 + 2_000);
    try f.expectStatus(str_scd, str_bb);
    try testing.expectEqual(ff_int, f.get("FFTX") & (ff_int | ff_status));
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x02 }, f.target.data[0x30..0x32]);

    f.set("CNT", 1);
    f.set("DXR", 0x30);
    f.set("MDR", mdr_irs | mdr_mst | mdr_trx | mdr_stt);
    f.run(20_000 + 18_000);
    f.set("CNT", 2);
    f.set("MDR", mdr_irs | mdr_mst | mdr_stt | mdr_stp);
    f.run(20_000 + 2 * 18_000 + 2_000);
    try testing.expectEqual(2 << 8 | ff_int, f.get("FFRX") & (ff_int | ff_status));
    try testing.expectEqual(0x01, f.get("DRR"));
    try testing.expectEqual(0x02, f.get("DRR"));
    try testing.expectEqual(0, f.get("FFRX") & (ff_int | ff_status));
    f.set("FFRX", 0);
    try testing.expectEqual(0, f.ctl.rx_fifo.len);
}

test "I2CINT1: ISRC priority, read-to-clear except ARDY/RRDY/XRDY, interrupt again while pending" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var p: pie.Pie = .{};
    p.channel_enables[7] = 0x3;
    f.ctl.interrupts = .{
        .ofRoute(&p, .{ .source = .{ .i2c = 0 }, .group = 8, .channel = 1 }),
        .ofRoute(&p, .{ .source = .{ .i2c_fifo = 0 }, .group = 8, .channel = 2 }),
    };
    // XRDY is set from reset: enabling it raises the line.
    f.set("IER", ier_xrdy | ier_scd | ier_nack);
    try testing.expectEqual(1, p.flags[7]);
    try testing.expectEqual(5, f.get("ISRC"));
    // XRDY not cleared by the read: interrupts again.
    try testing.expect(f.ctl.lines[0]);
    p.flags[7] = 0;
    f.set("IER", ier_scd | ier_nack);
    try testing.expect(!f.ctl.lines[0]);

    // Address NACK with STP: NACK, then SCD at the stop.
    f.set("CNT", 1);
    f.set("SAR", 0x51);
    f.set("MDR", mdr_irs | mdr_mst | mdr_trx | mdr_stt | mdr_stp);
    f.run(20_000 + 2_000);
    try f.expectStatus(str_nack | str_scd, 0);
    try testing.expectEqual(1, p.flags[7]);
    p.flags[7] = 0;
    // NACK first, cleared by the read; SCD still pending raises again.
    try testing.expectEqual(2, f.get("ISRC"));
    try f.expectStatus(str_scd, str_nack);
    try testing.expectEqual(1, p.flags[7]);
    p.flags[7] = 0;
    try testing.expectEqual(6, f.get("ISRC"));
    try f.expectStatus(0, str_scd);
    try testing.expectEqual(0, p.flags[7]);
    try testing.expectEqual(0, f.get("ISRC"));
}

test "I2CINT2: FIFO level interrupts with their enables, INTCLR raises again while the level holds" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var p: pie.Pie = .{};
    p.channel_enables[7] = 0x3;
    f.ctl.interrupts = .{
        .ofRoute(&p, .{ .source = .{ .i2c = 0 }, .group = 8, .channel = 1 }),
        .ofRoute(&p, .{ .source = .{ .i2c_fifo = 0 }, .group = 8, .channel = 2 }),
    };
    // Empty TX FIFO, level 0: TXFFINT set, not enabled.
    f.set("FFTX", fftx_i2cffen | ff_reset);
    try testing.expectEqual(ff_int, f.get("FFTX") & ff_int);
    try testing.expectEqual(0, p.flags[7]);
    f.set("FFTX", fftx_i2cffen | ff_reset | ff_ienable);
    try testing.expectEqual(2, p.flags[7]);
    p.flags[7] = 0;
    f.set("FFTX", fftx_i2cffen | ff_reset | ff_ienable | ff_intclr);
    try testing.expectEqual(2, p.flags[7]);
    p.flags[7] = 0;
    // Data in the FIFO: level condition false, line low.
    f.set("DXR", 0x30);
    try testing.expect(!f.ctl.lines[1]);
    f.set("FFTX", fftx_i2cffen | ff_reset);

    // RX FIFO level 2: interrupt once both bytes are in.
    f.set("FFRX", ff_reset | ff_ienable | 2);
    f.set("CNT", 1);
    f.set("MDR", mdr_irs | mdr_mst | mdr_trx | mdr_stt);
    f.run(20_000 + 18_000);
    f.set("CNT", 2);
    f.set("MDR", mdr_irs | mdr_mst | mdr_stt | mdr_stp);
    f.run(20_000 + 18_000);
    try testing.expectEqual(0, p.flags[7]);
    f.run(18_000 + 2_000);
    try testing.expectEqual(2, p.flags[7]);
    _ = f.get("DRR");
    try testing.expect(!f.ctl.lines[1]);
}

test "module reset, device reset and no bus" {
    var clocks: clk.Clocks = .{};
    var ctl: Controller = .{ .clocks = &clocks };
    const mdr = Controller.Regs.offsetOf("MDR");
    const str = Controller.Regs.offsetOf("STR");
    ctl.write(mdr, mdr_irs | mdr_mst | mdr_trx, .w16);
    ctl.write(Controller.Regs.offsetOf("DXR"), 0x00, .w16);
    ctl.write(mdr, mdr_irs | mdr_mst | mdr_trx | mdr_stt, .w16);
    ctl.tick(ctl.cyclesUntilChange());
    try testing.expectEqual(str_nack | str_bb, ctl.read(str, .w16) & (str_nack | str_bb));
    ctl.write(mdr, 0, .w16);
    try testing.expectEqual(str_reset, ctl.read(str, .w16));
    try testing.expectEqual(std.math.maxInt(u64), ctl.cyclesUntilChange());

    ctl.write(mdr, mdr_irs | mdr_mst | mdr_trx | mdr_stt, .w16);
    ctl.reset(.warm);
    try testing.expectEqual(str_reset, ctl.read(str, .w16));
    try testing.expectEqual(0, ctl.read(mdr, .w16));
}

/// 24xx EEPROM for the `i2c_eeprom` firmware: 16-bit word address, 64-byte
/// pages, NACKs during the 5 ms write cycle started by a page write.
const TestEeprom = struct {
    data: [0x8000]u8 = @splat(0xFF),
    page: [64]u8 = undefined,
    pointer: u16 = 0,
    address_bytes: u2 = 0,
    page_bytes: u8 = 0,
    busy_until_ps: u64 = 0,
    write_cycles: u32 = 0,

    const write_cycle_ps = 5_000_000_000;

    pub fn onStart(self: *TestEeprom, now: i2c.Time, direction: i2c.Direction) bool {
        if (now.ps < self.busy_until_ps) return false;
        if (direction == .write) self.address_bytes = 0;
        self.page_bytes = 0;
        return true;
    }

    pub fn onWrite(self: *TestEeprom, _: i2c.Time, value: u8) bool {
        if (self.address_bytes < 2) {
            self.pointer = (self.pointer << 8 | value) & 0x7FFF;
            self.address_bytes += 1;
            return true;
        }
        if (self.page_bytes == 0) @memcpy(&self.page, self.data[self.pointer & ~@as(u16, 63) ..][0..64]);
        self.page[(self.pointer + self.page_bytes) & 63] = value;
        self.page_bytes +|= 1;
        return true;
    }

    pub fn onRead(self: *TestEeprom, _: i2c.Time, _: bool) u8 {
        defer self.pointer = (self.pointer + 1) & 0x7FFF;
        return self.data[self.pointer];
    }

    pub fn onStop(self: *TestEeprom, now: i2c.Time) void {
        if (self.address_bytes < 2 or self.page_bytes == 0) return;
        @memcpy(self.data[self.pointer & ~@as(u16, 63) ..][0..64], &self.page);
        self.page_bytes = 0;
        self.busy_until_ps = now.ps + write_cycle_ps;
        self.write_cycles += 1;
    }
};

test "i2c_eeprom: driverlib page write, ack polling and read-back against a test EEPROM" {
    var rig: @import("../../test_rig.zig").Rig = undefined;
    try rig.init(testing.allocator, @embedFile("i2c_eeprom_elf"), .{});
    defer rig.deinit();
    const cpu = &rig.cpu;
    const mem = &rig.mem;
    var bus: i2c.Bus = .init("I2CA");
    defer bus.deinit(testing.allocator);
    var eeprom: TestEeprom = .{};
    try bus.attach(0x50, .of(TestEeprom, &eeprom));
    rig.periph.i2cByName("I2CA").?.bus = &bus;
    cpu.reset_controller = &rig.periph.reset_controller;
    rig.startTime();

    const status_addr = rig.symbol("eeprom_status");
    const polls_addr = rig.symbol("eeprom_ack_polls");
    // 100 ms of emulated time at most.
    while (try mem.read16(status_addr) == 0 and cpu.cycles < 20_000_000) {
        try testing.expectEqual(.none, try cpu.run(cpu.cycles + 100_000));
    }
    // EEPROM_PASS.
    try testing.expectEqual(1, try mem.read16(status_addr));
    try testing.expectEqual(1, eeprom.write_cycles);
    // Virgin EEPROM: the pattern starts at 0xFF + 1.
    for (0..64) |i| try testing.expectEqual(@as(u8, @truncate(i * 13)), eeprom.data[0x100 + i]);
    // Address-only polls during the write cycle: ~110 us each.
    const polls = try mem.read16(polls_addr);
    try testing.expect(polls > 10 and polls < 60);
}

test "repeat mode write without data: ARDY after the address phase and each byte, cleared when DXR is used" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();

    f.set("MDR", mdr_irs | mdr_mst | mdr_trx | mdr_rm);
    f.mdrOr(mdr_stt);
    try f.expectStatus(str_bb | str_xrdy | str_xsmt, str_ardy);
    f.run(20_000);
    // Nothing to send: the transfer waits for DXR, registers are ready.
    try f.expectStatus(str_ardy | str_bb | str_xrdy, str_xsmt | str_scd);
    try testing.expectEqual(std.math.maxInt(u64), f.ctl.cyclesUntilChange());
    f.set("STR", str_ardy);
    try f.expectStatus(0, str_ardy);

    f.set("DXR", 0x10);
    try f.expectStatus(str_xsmt | str_xrdy, str_ardy);
    f.run(18_000);
    // Byte out, nothing queued: underflow (XSMT clear), ARDY again.
    try f.expectStatus(str_ardy | str_bytesent, str_xsmt);
    f.set("DXR", 0x77);
    try f.expectStatus(str_xsmt, str_ardy);
    f.run(18_000);
    try f.expectStatus(str_ardy, str_xsmt);

    f.mdrOr(mdr_stp);
    f.run(2_000);
    try f.expectStatus(str_scd, str_bb | str_nack);
    try testing.expectEqual(0, f.get("MDR") & (mdr_mst | mdr_stp));
    try testing.expectEqual(0x11, f.target.pointer);
    try testing.expectEqual(0x77, f.target.data[0x10]);
}

test "repeat mode read: STP NACKs the byte in flight, NACKSNT set" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.target.data[0] = 0x31;
    f.target.data[1] = 0x32;

    f.set("MDR", mdr_irs | mdr_mst | mdr_rm);
    f.mdrOr(mdr_stt);
    f.run(20_000 + 18_000);
    try f.expectStatus(str_rrdy | str_ardy, str_nacksnt);
    try testing.expectEqual(0x31, f.get("DRR"));
    f.mdrOr(mdr_stp);
    f.run(18_000);
    try f.expectStatus(str_rrdy | str_ardy | str_nacksnt, str_rsfull);
    try testing.expectEqual(0x32, f.get("DRR"));
    f.run(2_000);
    try f.expectStatus(str_scd, str_bb | str_rrdy);
    try testing.expectEqual(0, f.get("MDR") & (mdr_mst | mdr_stp));
    // start, 2 bytes (the second NACKed), stop.
    try testing.expectEqual(4, f.tap.count);
    try testing.expectEqual(true, f.tap.events[1].byte.acked);
    try testing.expectEqual(false, f.tap.events[2].byte.acked);
}

test "NACKMOD: next byte NACKed, NACKSNT set, NACKMOD clears itself" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();

    f.set("CNT", 3);
    f.set("MDR", mdr_irs | mdr_mst);
    f.mdrOr(mdr_stt);
    f.mdrOr(mdr_nackmod);
    f.run(20_000 + 18_000);
    try f.expectStatus(str_nacksnt | str_rrdy, 0);
    try testing.expectEqual(0, f.get("MDR") & mdr_nackmod);
    try testing.expectEqual(false, f.tap.events[1].byte.acked);
}

test "repeat mode: STT and STP written together are reserved, no activity" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();

    f.set("MDR", mdr_irs | mdr_mst | mdr_trx | mdr_rm | mdr_stt | mdr_stp);
    try testing.expectEqual(0, f.get("MDR") & (mdr_stt | mdr_stp));
    try testing.expectEqual(std.math.maxInt(u64), f.ctl.cyclesUntilChange());
    try f.expectStatus(0, str_bb);
    try testing.expectEqual(0, f.tap.count);
}

test "module reset mid-transfer abandons the transaction: no stop, bus free" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();

    f.set("MDR", mdr_irs | mdr_mst | mdr_trx | mdr_rm);
    f.mdrOr(mdr_stt);
    f.run(20_000);
    try testing.expect(f.bus.isBusy());
    f.set("MDR", 0);
    try testing.expect(!f.bus.isBusy());
    try testing.expectEqual(2, f.tap.count);
    try testing.expectEqual(i2c.Event{ .abandoned = .module_reset }, f.tap.events[1]);
    try f.expectStatus(str_xrdy | str_xsmt, str_bb | str_scd | str_ardy);
}

test "NACKMOD written after a late DRR read still applies to the held byte" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.target.data[0] = 0x11;
    f.target.data[1] = 0x22;
    f.target.data[2] = 0x33;

    f.set("MDR", mdr_irs | mdr_mst | mdr_rm);
    f.mdrOr(mdr_stt);
    f.run(20_000 + 18_000);
    try f.expectStatus(str_rrdy, 0);
    // Byte 2 finished its data bits, DRR unread: held before the ACK slot.
    f.run(18_000);
    try f.expectStatus(str_rsfull, 0);
    try testing.expectEqual(0x11, f.get("DRR"));
    f.mdrOr(mdr_nackmod);
    f.run(2_000);
    try testing.expectEqual(false, f.tap.events[f.tap.count - 1].byte.acked);
    try f.expectStatus(str_nacksnt, 0);
}

test "new transaction drops a stale RRDY" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.set("MDR", mdr_irs | mdr_mst | mdr_rm);
    f.mdrOr(mdr_stt);
    f.run(20_000 + 18_000);
    _ = f.get("DRR");
    f.mdrOr(mdr_stp);
    f.run(20_000);
    try f.expectStatus(str_scd | str_rrdy, str_bb);
    f.mdrOr(mdr_mst | mdr_stt);
    try f.expectStatus(str_bb, str_rrdy);
}

/// Polling driver read of `length` bytes: STT with the count in CNT, then each
/// RRDY is polled (every `poll_cycles`) and DRR read; STP and NACKMOD are set
/// while the last byte is in flight: once the next-to-last byte was read, or,
/// with `set_before_read`, as soon as it is flagged.
fn expectPolledRead(length: u32, repeat: bool, poll_cycles: u64, set_before_read: bool) !void {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    for (&f.target.data, 0..) |*byte, i| byte.* = @truncate(0xA0 + i);

    f.set("CNT", length);
    const repeat_bit: u32 = if (repeat) mdr_rm else 0;
    f.set("MDR", mdr_irs | mdr_mst | repeat_bit);
    f.mdrOr(mdr_stt);
    if (length == 1) f.mdrOr(mdr_stp | mdr_nackmod);
    var received: u32 = 0;
    var polls: u32 = 0;
    while (received < length and polls < 100_000) : (polls += 1) {
        f.run(poll_cycles);
        if (f.get("STR") & str_rrdy == 0) continue;
        if (set_before_read and received + 2 == length) f.mdrOr(mdr_stp | mdr_nackmod);
        try testing.expectEqual(0xA0 + received, f.get("DRR"));
        received += 1;
        if (!set_before_read and received + 1 == length) f.mdrOr(mdr_stp | mdr_nackmod);
    }
    try testing.expectEqual(length, received);
    // Let the stop go out; nothing more may be clocked.
    f.run(40_000);
    try f.expectStatus(str_scd, str_bb | str_rrdy | str_rsfull);
    // start, `length` bytes, stop.
    try testing.expectEqual(length + 2, f.tap.count);
    for (f.tap.events[1 .. 1 + length], 0..) |event, i| {
        try testing.expectEqual(@as(u8, @truncate(0xA0 + i)), event.byte.value);
        try testing.expectEqual(i + 1 < length, event.byte.acked);
    }
}

test "polled read of 1 to 16 bytes: exactly N bytes, one NACK, RRDY clear" {
    var length: u32 = 1;
    while (length <= 16) : (length += 1) {
        for ([_]bool{ false, true }) |repeat| {
            for ([_]u64{ 100, 1_000 }) |poll_cycles| {
                try expectPolledRead(length, repeat, poll_cycles, false);
                try expectPolledRead(length, repeat, poll_cycles, true);
            }
        }
    }
}
