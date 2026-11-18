//! SPI module (SPIA..SPID) in controller mode: character shifting with the
//! module's timing, transmit and receive FIFOs, and the status flags driverlib
//! polls. It keeps start-up code and SPI drivers from timing out, and lets
//! firmware run a transfer against loopback or a simple bus participant.
//!
//! A character written to TXBUF (or DAT) is shifted out in (SPICHAR + 1) bit
//! times, a bit time being the SPICLK period set by BRR from LSPCLK. At the end
//! of the character the received character lands in RXBUF (INT_FLAG set), or in
//! the receive FIFO when the FIFO enhancements are enabled (SPIFFENA). The
//! received character is the transmitted one in loopback (CCR.SPILBK), the
//! answer of the attached `Peer` otherwise, and 0 with nothing attached.
//!
//! Without FIFOs, a character written while one is shifting waits in TXBUF
//! (BUFFULL set) and starts when the shift ends. With FIFOs, both are 16 words
//! deep; TXFFST counts words not yet moved to the shift register, TXFFINT /
//! RXFFINT are set when the level condition is met after a push or pop and stay
//! set until cleared. FFCT.TXDLY adds SPICLK cycles between FIFO words.
//!
//! Not modelled: peripheral (slave) mode, which never shifts; the SPISTE pin;
//! clock polarity and phase; the TALK bit (a controller clocks regardless);
//! interrupts to the PIE (flags are visible in STS and the FIFO registers).
//!
//! @date: 18.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const clk = @import("clocks.zig");

pub const frame_words = 0x10;
pub const fifo_depth = 16;
/// RXBUF is not in the register table: reading it pops the received character.
pub const rxbuf_offset = 0x7;

pub const ccr_spichar = 0xF;
pub const ccr_spilbk = 0x10;
pub const ccr_swreset = 0x80;

pub const ctl_controller = 0x4;

pub const sts_bufful = 0x20;
pub const sts_int_flag = 0x40;
pub const sts_overrun = 0x80;

pub const fftx_txffil = 0x1F;
pub const fftx_txffintclr = 0x40;
pub const fftx_txffint = 0x80;
pub const fftx_txffst_shift = 8;
pub const fftx_txfifo = 0x2000;
pub const fftx_spiffena = 0x4000;
pub const fftx_spirst = 0x8000;

pub const ffrx_rxffil = 0x1F;
pub const ffrx_rxffintclr = 0x40;
pub const ffrx_rxffint = 0x80;
pub const ffrx_rxffst_shift = 8;
pub const ffrx_rxfiforeset = 0x2000;
pub const ffrx_rxffovfclr = 0x4000;
pub const ffrx_rxffovf = 0x8000;

/// Device attached to the SPI pins, exchanging characters with the controller.
pub const Peer = struct {
    ctx: *anyopaque,
    /// Called when a character of `bits` bits has been shifted out (`sent`,
    /// right-justified); returns the character shifted in.
    exchange: *const fn (ctx: *anyopaque, sent: u16, bits: u5) u16,
};

pub const Spi = struct {
    regs: Regs = .init,
    clocks: *const clk.Clocks,
    peer: ?Peer = null,
    /// Character being shifted.
    shifting: ?Shift = null,
    /// Non-FIFO: character waiting in TXBUF while one is shifting.
    pending: ?u16 = null,
    /// Non-FIFO: last received character, and INT_FLAG / OVERRUN_FLAG.
    rx_char: u16 = 0,
    int_flag: bool = false,
    overrun: bool = false,
    tx_fifo: Fifo = .{},
    rx_fifo: Fifo = .{},
    txffint: bool = false,
    rxffint: bool = false,
    rxffovf: bool = false,

    // 16-bit registers, TXBUF and DAT left-justified, RXBUF right-justified.
    pub const Regs = mmio.RegisterFile(&.{
        .{ .name = "CCR", .offset = 0x0, .read_only = 0xFF00 },
        .{ .name = "CTL", .offset = 0x1, .read_only = 0xFFE0 },
        .{ .name = "STS", .offset = 0x2 },
        .{ .name = "BRR", .offset = 0x4, .read_only = 0xFF80 },
        .{ .name = "TXBUF", .offset = 0x8 },
        .{ .name = "FFTX", .offset = 0xA, .reset = fftx_txfifo | fftx_spirst, .write_only = fftx_txffintclr },
        .{ .name = "FFRX", .offset = 0xB, .reset = ffrx_rxfiforeset | 0x1F, .write_only = ffrx_rxffintclr | ffrx_rxffovfclr },
        .{ .name = "FFCT", .offset = 0xC, .read_only = 0xFF00 },
        .{ .name = "PRI", .offset = 0xF },
    });

    /// Bits of a 16-bit word left unused by a character of `bits` bits.
    fn unusedBits(bits: u5) u4 {
        return @intCast(16 - @as(u32, bits));
    }

    const Shift = struct {
        /// CPU cycles left.
        cycles: u64,
        /// Character sent, right-justified, and its length.
        sent: u16,
        bits: u5,
    };

    const Fifo = struct {
        words: [fifo_depth]u16 = undefined,
        head: u8 = 0,
        len: u8 = 0,

        fn push(self: *Fifo, word: u16) bool {
            if (self.len == fifo_depth) return false;
            self.words[(self.head + self.len) % fifo_depth] = word;
            self.len += 1;
            return true;
        }

        fn pop(self: *Fifo) ?u16 {
            if (self.len == 0) return null;
            const word = self.words[self.head];
            self.head = (self.head + 1) % fifo_depth;
            self.len -= 1;
            return word;
        }
    };

    pub fn read(self: *Spi, offset: mmio.Offset, width: mmio.Width) u32 {
        if (width == .w32) return self.read(offset, .w16) | self.read(offset + 1, .w16) << 16;
        if (offset == rxbuf_offset) return self.popReceived();
        return self.peek(offset, width);
    }

    /// Register values without the side effect of reading RXBUF.
    pub fn peek(self: *const Spi, offset: mmio.Offset, width: mmio.Width) u32 {
        if (width == .w32) return self.peek(offset, .w16) | self.peek(offset + 1, .w16) << 16;
        return switch (offset) {
            0x2 => self.status(),
            // RXEMU mirrors RXBUF.
            0x6, 0x7 => self.receivedChar(),
            // DAT reads back the shift register.
            0x9 => if (self.shifting) |s| s.sent << unusedBits(s.bits) else 0,
            0xA => self.regs.get("FFTX") & ~@as(u32, 0x1F80) | self.txfifoStatus(),
            0xB => self.regs.get("FFRX") & ~@as(u32, 0x9F80) | self.rxfifoStatus(),
            else => self.regs.read(offset, width),
        };
    }

    /// Without FIFOs, INT_FLAG is set once a character is received and clears
    /// when it is read; with FIFOs, receive flags are in FFRX.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        _ = offset;
        return false;
    }

    pub fn write(self: *Spi, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        if (width == .w32) {
            self.write(offset, value & 0xFFFF, .w16);
            self.write(offset + 1, value >> 16, .w16);
            return;
        }
        const char: u16 = @truncate(value);
        switch (offset) {
            // TXBUF and DAT: a write queues a character.
            0x8, 0x9 => self.transmit(char),
            0x2 => if (char & sts_overrun != 0) {
                self.overrun = false;
            },
            0xA => {
                self.regs.write(offset, value, .w16);
                if (char & fftx_txffintclr != 0) self.txffint = false;
                if (char & fftx_txfifo == 0) self.tx_fifo = .{};
                if (char & fftx_spirst == 0) self.resetChannels();
                self.regs.set("FFTX", self.regs.get("FFTX") & ~@as(u32, fftx_txffintclr));
            },
            0xB => {
                self.regs.write(offset, value, .w16);
                if (char & ffrx_rxffintclr != 0) self.rxffint = false;
                if (char & ffrx_rxffovfclr != 0) self.rxffovf = false;
                if (char & ffrx_rxfiforeset == 0) self.rx_fifo = .{};
                self.regs.set("FFRX", self.regs.get("FFRX") & ~@as(u32, ffrx_rxffintclr | ffrx_rxffovfclr));
            },
            else => {
                const was_in_reset = !self.running();
                self.regs.write(offset, value, .w16);
                if (offset == Regs.offsetOf("CCR") and !self.running() and !was_in_reset) self.resetChannels();
            },
        }
    }

    /// Device reset hook.
    pub fn reset(self: *Spi, kind: mmio.ResetKind) void {
        _ = kind;
        const clocks = self.clocks;
        const peer = self.peer;
        self.* = .{ .clocks = clocks, .peer = peer };
    }

    pub fn tick(self: *Spi, cycles: u64) void {
        var left = cycles;
        while (self.shifting) |*shift| {
            if (left < shift.cycles) {
                shift.cycles -= left;
                return;
            }
            left -= shift.cycles;
            self.finishShift(shift.*);
        }
    }

    pub fn cyclesUntilChange(self: *const Spi) u64 {
        return if (self.shifting) |shift| shift.cycles else std.math.maxInt(u64);
    }

    /// Module out of software reset (CCR.SPISWRESET) with the FIFO channels
    /// released (FFTX.SPIRST).
    fn running(self: *const Spi) bool {
        return self.regs.get("CCR") & ccr_swreset != 0 and self.regs.get("FFTX") & fftx_spirst != 0;
    }

    fn fifoEnabled(self: *const Spi) bool {
        return self.regs.get("FFTX") & fftx_spiffena != 0;
    }

    fn charBits(self: *const Spi) u5 {
        return @intCast((self.regs.get("CCR") & ccr_spichar) + 1);
    }

    fn status(self: *const Spi) u32 {
        var sts: u32 = 0;
        if (self.pending != null) sts |= sts_bufful;
        if (self.int_flag) sts |= sts_int_flag;
        if (self.overrun) sts |= sts_overrun;
        return sts;
    }

    fn txfifoStatus(self: *const Spi) u32 {
        const int: u32 = if (self.txffint) fftx_txffint else 0;
        return int | @as(u32, self.tx_fifo.len) << fftx_txffst_shift;
    }

    fn rxfifoStatus(self: *const Spi) u32 {
        var sts: u32 = @as(u32, self.rx_fifo.len) << ffrx_rxffst_shift;
        if (self.rxffint) sts |= ffrx_rxffint;
        if (self.rxffovf) sts |= ffrx_rxffovf;
        return sts;
    }

    fn receivedChar(self: *const Spi) u16 {
        if (!self.fifoEnabled()) return self.rx_char;
        return if (self.rx_fifo.len == 0) 0 else self.rx_fifo.words[self.rx_fifo.head];
    }

    fn popReceived(self: *Spi) u32 {
        if (!self.fifoEnabled()) {
            self.int_flag = false;
            return self.rx_char;
        }
        const word = self.rx_fifo.pop() orelse return 0;
        self.updateRxInterrupt();
        return word;
    }

    fn resetChannels(self: *Spi) void {
        self.shifting = null;
        self.pending = null;
        self.int_flag = false;
        self.overrun = false;
        self.tx_fifo = .{};
        self.rx_fifo = .{};
        self.txffint = false;
        self.rxffint = false;
        self.rxffovf = false;
    }

    /// Character written to TXBUF or DAT, left-justified.
    fn transmit(self: *Spi, left_justified: u16) void {
        if (!self.running()) return;
        if (self.fifoEnabled()) {
            _ = self.tx_fifo.push(left_justified);
            if (self.shifting == null) self.startNext();
            self.updateTxInterrupt();
        } else if (self.shifting == null) {
            self.start(left_justified, 0);
        } else {
            self.pending = left_justified;
        }
    }

    /// Starts the next queued character, if any.
    fn startNext(self: *Spi) void {
        if (!self.running()) return;
        const delay = if (self.fifoEnabled()) self.regs.get("FFCT") & 0xFF else 0;
        if (self.fifoEnabled()) {
            if (self.tx_fifo.pop()) |word| self.start(word, delay);
        } else if (self.pending) |word| {
            self.pending = null;
            self.start(word, 0);
        }
    }

    fn start(self: *Spi, left_justified: u16, delay_bits: u32) void {
        // Peripheral mode clocks nothing.
        if (self.regs.get("CTL") & ctl_controller == 0) return;
        const bits = self.charBits();
        self.shifting = .{
            .cycles = self.bitCycles() * (bits + delay_bits),
            .sent = left_justified >> unusedBits(bits),
            .bits = bits,
        };
    }

    /// CPU cycles per SPICLK period: LSPCLK / (BRR + 1), or LSPCLK / 4 for
    /// BRR = 0..2.
    fn bitCycles(self: *const Spi) u64 {
        const brr = self.regs.get("BRR") & 0x7F;
        const divider: u64 = if (brr < 3) 4 else brr + 1;
        return self.clocks.lspclkDivider() * divider;
    }

    fn finishShift(self: *Spi, shift: Shift) void {
        self.shifting = null;
        const mask: u16 = @intCast((@as(u32, 1) << shift.bits) - 1);
        const received: u16 = if (self.regs.get("CCR") & ccr_spilbk != 0)
            shift.sent
        else if (self.peer) |peer|
            peer.exchange(peer.ctx, shift.sent, shift.bits) & mask
        else
            0;
        if (self.fifoEnabled()) {
            if (!self.rx_fifo.push(received)) self.rxffovf = true;
            self.updateRxInterrupt();
        } else {
            if (self.int_flag) self.overrun = true;
            self.rx_char = received;
            self.int_flag = true;
        }
        self.startNext();
        if (self.fifoEnabled()) self.updateTxInterrupt();
    }

    fn updateTxInterrupt(self: *Spi) void {
        if (self.tx_fifo.len <= self.regs.get("FFTX") & fftx_txffil) self.txffint = true;
    }

    fn updateRxInterrupt(self: *Spi) void {
        if (self.rx_fifo.len >= self.regs.get("FFRX") & ffrx_rxffil) self.rxffint = true;
    }
};

const testing = std.testing;

/// Module configured as `SPI_setConfig` does for a controller (16-bit
/// characters unless `bits` says otherwise), out of reset.
fn configure(spi: *Spi, bits: u32, loopback: bool) void {
    const lbk: u32 = if (loopback) ccr_spilbk else 0;
    spi.write(Spi.Regs.offsetOf("CCR"), bits - 1 | lbk, .w16);
    spi.write(Spi.Regs.offsetOf("CTL"), ctl_controller | 0x2, .w16);
    spi.write(Spi.Regs.offsetOf("BRR"), 3, .w16);
    spi.write(Spi.Regs.offsetOf("CCR"), spi.regs.get("CCR") | ccr_swreset, .w16);
}

test "loopback character completes after its shift time" {
    var clocks: clk.Clocks = .{};
    var spi: Spi = .{ .clocks = &clocks };
    configure(&spi, 16, true);
    const sts = Spi.Regs.offsetOf("STS");
    spi.write(Spi.Regs.offsetOf("TXBUF"), 0xA55A, .w16);
    // LSPCLK = SYSCLK / 4, SPICLK = LSPCLK / 4: 16 cycles per bit.
    spi.tick(16 * 16 - 1);
    try testing.expectEqual(0, spi.read(sts, .w16) & sts_int_flag);
    spi.tick(1);
    try testing.expectEqual(sts_int_flag, spi.read(sts, .w16));
    try testing.expectEqual(0xA55A, spi.read(rxbuf_offset, .w16));
    try testing.expectEqual(0, spi.read(sts, .w16));
}

test "short characters are left-justified in TXBUF and right-justified in RXBUF" {
    var clocks: clk.Clocks = .{};
    var spi: Spi = .{ .clocks = &clocks };
    configure(&spi, 8, true);
    spi.write(Spi.Regs.offsetOf("TXBUF"), 0x3C00, .w16);
    spi.tick(8 * 16);
    try testing.expectEqual(0x3C, spi.read(rxbuf_offset, .w16));
}

test "a second character waits in TXBUF with BUFFULL set" {
    var clocks: clk.Clocks = .{};
    var spi: Spi = .{ .clocks = &clocks };
    configure(&spi, 8, true);
    const sts = Spi.Regs.offsetOf("STS");
    spi.write(Spi.Regs.offsetOf("TXBUF"), 0x1100, .w16);
    spi.write(Spi.Regs.offsetOf("TXBUF"), 0x2200, .w16);
    try testing.expectEqual(sts_bufful, spi.read(sts, .w16));
    spi.tick(8 * 16);
    try testing.expectEqual(sts_int_flag, spi.read(sts, .w16));
    try testing.expectEqual(0x11, spi.read(rxbuf_offset, .w16));
    spi.tick(8 * 16);
    try testing.expectEqual(0x22, spi.read(rxbuf_offset, .w16));
}

test "FIFO transfer fills the receive FIFO and its level flag" {
    var clocks: clk.Clocks = .{};
    var spi: Spi = .{ .clocks = &clocks };
    configure(&spi, 16, true);
    const fftx = Spi.Regs.offsetOf("FFTX");
    const ffrx = Spi.Regs.offsetOf("FFRX");
    spi.write(fftx, fftx_spirst | fftx_spiffena | fftx_txfifo, .w16);
    spi.write(ffrx, ffrx_rxfiforeset | 4, .w16);
    for ([_]u16{ 1, 2, 3, 4 }) |word| spi.write(Spi.Regs.offsetOf("TXBUF"), word, .w16);
    // One word in the shift register, three queued.
    try testing.expectEqual(3, spi.read(fftx, .w16) >> fftx_txffst_shift & 0x1F);
    spi.tick(3 * 16 * 16);
    try testing.expectEqual(3, spi.read(ffrx, .w16) >> ffrx_rxffst_shift & 0x1F);
    try testing.expectEqual(0, spi.read(ffrx, .w16) & ffrx_rxffint);
    spi.tick(16 * 16);
    try testing.expect(spi.read(ffrx, .w16) & ffrx_rxffint != 0);
    for ([_]u16{ 1, 2, 3, 4 }) |word| try testing.expectEqual(word, spi.read(rxbuf_offset, .w16));
    try testing.expectEqual(0, spi.read(ffrx, .w16) >> ffrx_rxffst_shift & 0x1F);
    spi.write(ffrx, ffrx_rxfiforeset | ffrx_rxffintclr | 4, .w16);
    try testing.expectEqual(0, spi.read(ffrx, .w16) & ffrx_rxffint);
}

const EchoPeer = struct {
    fn exchange(ctx: *anyopaque, sent: u16, bits: u5) u16 {
        _ = ctx;
        _ = bits;
        return ~sent;
    }
};

test "attached peer answers each character" {
    var clocks: clk.Clocks = .{};
    var spi: Spi = .{ .clocks = &clocks };
    var token: u8 = 0;
    spi.peer = .{ .ctx = &token, .exchange = EchoPeer.exchange };
    configure(&spi, 8, false);
    spi.write(Spi.Regs.offsetOf("TXBUF"), 0x0F00, .w16);
    spi.tick(8 * 16);
    try testing.expectEqual(0xF0, spi.read(rxbuf_offset, .w16));
}

test "no loopback and no peer receives zeros; overrun when RXBUF is not read" {
    var clocks: clk.Clocks = .{};
    var spi: Spi = .{ .clocks = &clocks };
    configure(&spi, 8, false);
    const sts = Spi.Regs.offsetOf("STS");
    spi.write(Spi.Regs.offsetOf("TXBUF"), 0xFF00, .w16);
    spi.tick(8 * 16);
    spi.write(Spi.Regs.offsetOf("TXBUF"), 0xFF00, .w16);
    spi.tick(8 * 16);
    try testing.expectEqual(sts_int_flag | sts_overrun, spi.read(sts, .w16));
    spi.write(sts, sts_overrun, .w16);
    try testing.expectEqual(sts_int_flag, spi.read(sts, .w16));
}

test "module in software reset ignores characters" {
    var clocks: clk.Clocks = .{};
    var spi: Spi = .{ .clocks = &clocks };
    spi.write(Spi.Regs.offsetOf("CTL"), ctl_controller, .w16);
    spi.write(Spi.Regs.offsetOf("TXBUF"), 0x1234, .w16);
    try testing.expectEqual(std.math.maxInt(u64), spi.cyclesUntilChange());
}
