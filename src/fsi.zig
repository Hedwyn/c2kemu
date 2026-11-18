//! Fast Serial Interface (FSI) transmitter and receiver. The models let firmware
//! run the driverlib initialisation sequences and a frame exchange without
//! timing out: status flags rise when a frame has gone out or arrived, and the
//! data buffers carry the payload.
//!
//! The transmitter (`Tx`) sends the frame firmware starts through
//! FRAME_CTRL.START (or the user-data write in start mode 2): type, data words
//! from the transmit buffer, tag and user data. The frame takes
//! (header + payload + CRC + end of frame) bits at TXCLK = SYSCLK / (2 *
//! PRESCALE_VAL), divided over the data lanes. This duration is approximate: the
//! PLL clock source choice is not distinguished from SYSCLK. When it ends,
//! FRAME_DONE is set and the frame is handed to the receiver the transmitter is
//! paired with, if that receiver is in internal loopback (MAIN_CTRL.INT_LOOPBACK),
//! or to the external `Sink`.
//!
//! The receiver (`Rx`) takes frames from its paired transmitter (loopback) or
//! from `Rx.receive` (a node on the link): it stores the data words at its
//! buffer pointer, the tag and user data in FRAME_TAG_UDATA, and sets
//! FRAME_DONE with DATA_FRAME, PING_FRAME or ERR_FRAME. A software-sized data
//! frame whose length differs from RX_OPER_CTRL.N_WORDS sets EOF_ERR instead.
//!
//! Control registers with a key (MAIN_CTRL, LOCK_CTRL) ignore writes without
//! 0xA5 in the upper byte. Not modelled: CRC (frames never fail it), ECC, ping
//! and frame watchdogs, external triggers, TDM, SPI mode, delay lines, register
//! lock, buffer overrun and underrun, interrupts to the PIE.
//!
//! @date: 18.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");

pub const frame_words = 0x50;
pub const buffer_offset = 0x40;
pub const buffer_words = 16;

pub const frame_type_ping = 0x0;
pub const frame_type_nword = 0x3;
pub const frame_type_error = 0xF;

const key_mask = 0xFF00;
const key_value = 0xA500;

pub const tx_event_frame_done = 0x1;

pub const tx_frame_ctrl_start = 0x8000;
pub const tx_start_mode_shift = 3;
pub const tx_start_mode_mask = 0x38;
/// Start on a write of the frame tag and user data register.
pub const tx_start_mode_user_data = 2;

pub const rx_main_ctrl_core_rst = 0x1;
pub const rx_main_ctrl_int_loopback = 0x2;

pub const rx_event_eof_err = 0x10;
pub const rx_event_frame_done = 0x40;
pub const rx_event_err_frame = 0x100;
pub const rx_event_ping_frame = 0x200;
pub const rx_event_data_frame = 0x800;

/// A frame on the link.
pub const Frame = struct {
    frame_type: u4,
    tag: u4,
    user_data: u8,
    /// Data words, `len` of them valid.
    words: [buffer_words]u16 = undefined,
    len: u5 = 0,
};

/// Receiver of the frames a transmitter sends when not in loopback.
pub const Sink = struct {
    ctx: *anyopaque,
    deliver: *const fn (ctx: *anyopaque, frame: *const Frame) void,
};

/// Data words of a frame of type `frame_type`: fixed by the type, or
/// `software_len` for software-sized data frames.
fn wordCount(frame_type: u4, software_len: u5) u5 {
    return switch (frame_type) {
        0x4 => 1,
        0x5 => 2,
        0x6 => 4,
        0x7 => 6,
        frame_type_nword => software_len,
        else => 0,
    };
}

/// Clears or sets flags of a status register through its CLR and FRC registers.
fn applyEventWrite(status: *u32, flags: u32, set: bool) void {
    status.* = if (set) status.* | flags else status.* & ~flags;
}

pub const Tx = struct {
    regs: Regs = .init,
    /// Receiver in internal loopback with this transmitter.
    loopback_rx: ?*Rx = null,
    sink: ?Sink = null,
    buffer: [buffer_words]u16 = @splat(0),
    buffer_ptr: u4 = 0,
    sending: ?Sending = null,

    pub const Regs = mmio.RegisterFile(&.{
        .{ .name = "MAIN_CTRL", .offset = 0x00, .key = .{ .mask = key_mask, .value = key_value } },
        .{ .name = "CLK_CTRL", .offset = 0x02 },
        .{ .name = "OPER_CTRL_LO", .offset = 0x04 },
        .{ .name = "OPER_CTRL_HI", .offset = 0x05 },
        .{ .name = "FRAME_CTRL", .offset = 0x06, .write_only = tx_frame_ctrl_start },
        .{ .name = "FRAME_TAG_UDATA", .offset = 0x07 },
        .{ .name = "BUF_PTR_LOAD", .offset = 0x08, .read_only = 0xFFF0 },
        .{ .name = "BUF_PTR_STS", .offset = 0x09, .read_only = 0xFFFF },
        .{ .name = "PING_CTRL", .offset = 0x0A },
        .{ .name = "PING_TAG", .offset = 0x0B },
        .{ .name = "PING_TO_REF", .offset = 0x0C },
        .{ .name = "PING_TO_REF_H", .offset = 0x0D },
        .{ .name = "PING_TO_CNT", .offset = 0x0E, .read_only = 0xFFFF },
        .{ .name = "PING_TO_CNT_H", .offset = 0x0F, .read_only = 0xFFFF },
        .{ .name = "INT_CTRL", .offset = 0x10 },
        .{ .name = "DMA_CTRL", .offset = 0x11 },
        .{ .name = "LOCK_CTRL", .offset = 0x12, .key = .{ .mask = key_mask, .value = key_value } },
        .{ .name = "EVT_STS", .offset = 0x14, .read_only = 0xFFFF },
        .{ .name = "EVT_CLR", .offset = 0x16, .write_only = 0xFFFF },
        .{ .name = "EVT_FRC", .offset = 0x17, .write_only = 0xFFFF },
        .{ .name = "USER_CRC", .offset = 0x18 },
        .{ .name = "ECC_DATA", .offset = 0x20 },
        .{ .name = "ECC_DATA_H", .offset = 0x21 },
        .{ .name = "ECC_VAL", .offset = 0x22 },
        .{ .name = "DLYLINE_CTRL", .offset = 0x24 },
    });

    const Sending = struct {
        /// CPU cycles left.
        cycles: u64,
        frame: Frame,
    };

    pub fn read(self: *Tx, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.peek(offset, width);
    }

    pub fn peek(self: *const Tx, offset: mmio.Offset, width: mmio.Width) u32 {
        if (width == .w32) return self.peek(offset, .w16) | self.peek(offset + 1, .w16) << 16;
        if (offset >= buffer_offset and offset < buffer_offset + buffer_words) return self.buffer[offset - buffer_offset];
        if (offset == Regs.offsetOf("BUF_PTR_STS")) return self.buffer_ptr;
        return self.regs.read(offset, width);
    }

    /// Flags only change when a frame ends, at the time `cyclesUntilChange`
    /// reports.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        _ = offset;
        return false;
    }

    pub fn write(self: *Tx, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        if (width == .w32) {
            self.write(offset, value & 0xFFFF, .w16);
            self.write(offset + 1, value >> 16, .w16);
            return;
        }
        if (offset >= buffer_offset and offset < buffer_offset + buffer_words) {
            self.buffer[offset - buffer_offset] = @truncate(value);
            return;
        }
        const flags: u32 = value & 0xFFFF;
        switch (offset) {
            Regs.offsetOf("EVT_CLR") => applyEventWrite(&self.regs.values[Regs.index("EVT_STS")], flags, false),
            Regs.offsetOf("EVT_FRC") => applyEventWrite(&self.regs.values[Regs.index("EVT_STS")], flags, true),
            Regs.offsetOf("BUF_PTR_LOAD") => self.buffer_ptr = @truncate(flags),
            Regs.offsetOf("MAIN_CTRL") => {
                self.regs.write(offset, value, .w16);
                if (self.regs.get("MAIN_CTRL") & 1 != 0) self.coreReset();
            },
            Regs.offsetOf("FRAME_CTRL") => {
                self.regs.write(offset, value, .w16);
                const start = self.regs.get("FRAME_CTRL") & tx_frame_ctrl_start != 0;
                self.regs.set("FRAME_CTRL", self.regs.get("FRAME_CTRL") & ~@as(u32, tx_frame_ctrl_start));
                if (start) self.startFrame();
            },
            Regs.offsetOf("FRAME_TAG_UDATA") => {
                self.regs.write(offset, value, .w16);
                if (self.startMode() == tx_start_mode_user_data) self.startFrame();
            },
            else => self.regs.write(offset, value, .w16),
        }
    }

    /// Device reset hook.
    pub fn reset(self: *Tx, kind: mmio.ResetKind) void {
        _ = kind;
        self.regs = .init;
        self.buffer = @splat(0);
        self.buffer_ptr = 0;
        self.sending = null;
    }

    pub fn tick(self: *Tx, cycles: u64) void {
        const current = &(self.sending orelse return);
        if (cycles < current.cycles) {
            current.cycles -= cycles;
            return;
        }
        const frame = current.frame;
        self.sending = null;
        self.regs.set("EVT_STS", self.regs.get("EVT_STS") | tx_event_frame_done);
        if (self.loopback_rx) |rx| {
            if (rx.regs.get("MAIN_CTRL") & rx_main_ctrl_int_loopback != 0) {
                rx.receive(&frame);
                return;
            }
        }
        if (self.sink) |sink| sink.deliver(sink.ctx, &frame);
    }

    pub fn cyclesUntilChange(self: *const Tx) u64 {
        return if (self.sending) |s| s.cycles else std.math.maxInt(u64);
    }

    fn coreReset(self: *Tx) void {
        self.sending = null;
        self.buffer_ptr = 0;
    }

    fn startMode(self: *const Tx) u32 {
        return (self.regs.get("OPER_CTRL_LO") & tx_start_mode_mask) >> tx_start_mode_shift;
    }

    /// Frame firmware has started: ignored while the core is in reset or a frame
    /// is still going out.
    fn startFrame(self: *Tx) void {
        if (self.sending != null or self.regs.get("MAIN_CTRL") & 1 != 0) return;
        const ctrl = self.regs.get("FRAME_CTRL");
        const frame_type: u4 = @truncate(ctrl);
        const software_len: u5 = @as(u5, @truncate(ctrl >> 4 & 0xF)) + 1;
        var frame: Frame = .{
            .frame_type = frame_type,
            .tag = @truncate(self.regs.get("FRAME_TAG_UDATA")),
            .user_data = @truncate(self.regs.get("FRAME_TAG_UDATA") >> 8),
            .len = wordCount(frame_type, software_len),
        };
        if (frame_type == frame_type_ping) frame.tag = @truncate(self.regs.get("PING_TAG"));
        for (0..frame.len) |i| {
            frame.words[i] = self.buffer[self.buffer_ptr];
            self.buffer_ptr +%= 1;
        }
        self.sending = .{ .cycles = self.frameCycles(&frame), .frame = frame };
    }

    /// Frame start (4 bits), type (4), tag and user data (12, data frames only; ping
    /// frames carry the tag), data, CRC (8) and end of frame (4).
    fn frameCycles(self: *const Tx, frame: *const Frame) u64 {
        const payload: u64 = if (frame.frame_type == frame_type_ping) 4 else 12 + 16 * @as(u64, frame.len);
        const bits = 4 + 4 + payload + 8 + 4;
        // DATA_WIDTH: 0 = one data lane, 1 = two.
        const lanes: u64 = if (self.regs.get("OPER_CTRL_LO") & 0x3 == 0) 1 else 2;
        const prescale = @max((self.regs.get("CLK_CTRL") >> 2) & 0xFF, 1);
        return (std.math.divCeil(u64, bits, lanes) catch unreachable) * 2 * prescale;
    }
};

pub const Rx = struct {
    regs: Regs = .init,
    buffer: [buffer_words]u16 = @splat(0),
    buffer_ptr: u4 = 0,
    /// Words received since the pointer was loaded, capped by the buffer size.
    word_count: u5 = 0,

    pub const Regs = mmio.RegisterFile(&.{
        .{ .name = "MAIN_CTRL", .offset = 0x00, .key = .{ .mask = key_mask, .value = key_value } },
        .{ .name = "OPER_CTRL", .offset = 0x04 },
        .{ .name = "FRAME_INFO", .offset = 0x06, .read_only = 0xFFFF },
        .{ .name = "FRAME_TAG_UDATA", .offset = 0x07, .read_only = 0xFFFF },
        .{ .name = "DMA_CTRL", .offset = 0x08 },
        .{ .name = "EVT_STS", .offset = 0x0A, .read_only = 0xFFFF },
        .{ .name = "CRC_INFO", .offset = 0x0B, .read_only = 0xFFFF },
        .{ .name = "EVT_CLR", .offset = 0x0C, .write_only = 0xFFFF },
        .{ .name = "EVT_FRC", .offset = 0x0D, .write_only = 0xFFFF },
        .{ .name = "BUF_PTR_LOAD", .offset = 0x0E, .read_only = 0xFFF0 },
        .{ .name = "BUF_PTR_STS", .offset = 0x0F, .read_only = 0xFFFF },
        .{ .name = "FRAME_WD_CTRL", .offset = 0x10 },
        .{ .name = "FRAME_WD_REF", .offset = 0x12 },
        .{ .name = "FRAME_WD_REF_H", .offset = 0x13 },
        .{ .name = "FRAME_WD_CNT", .offset = 0x14, .read_only = 0xFFFF },
        .{ .name = "FRAME_WD_CNT_H", .offset = 0x15, .read_only = 0xFFFF },
        .{ .name = "PING_WD_CTRL", .offset = 0x16 },
        .{ .name = "PING_TAG", .offset = 0x17, .read_only = 0xFFFF },
        .{ .name = "PING_WD_REF", .offset = 0x18 },
        .{ .name = "PING_WD_REF_H", .offset = 0x19 },
        .{ .name = "PING_WD_CNT", .offset = 0x1A, .read_only = 0xFFFF },
        .{ .name = "PING_WD_CNT_H", .offset = 0x1B, .read_only = 0xFFFF },
        .{ .name = "INT1_CTRL", .offset = 0x1C },
        .{ .name = "INT2_CTRL", .offset = 0x1D },
        .{ .name = "LOCK_CTRL", .offset = 0x1E, .key = .{ .mask = key_mask, .value = key_value } },
        .{ .name = "ECC_DATA", .offset = 0x20 },
        .{ .name = "ECC_DATA_H", .offset = 0x21 },
        .{ .name = "ECC_VAL", .offset = 0x22 },
        .{ .name = "FRAME_TAG_CMP", .offset = 0x28 },
        .{ .name = "PING_TAG_CMP", .offset = 0x29 },
        .{ .name = "TRIG_CTRL_0", .offset = 0x2C },
        .{ .name = "TRIG_WIDTH_0", .offset = 0x2E },
        .{ .name = "DLYLINE_CTRL", .offset = 0x30 },
        .{ .name = "UDATA_FILTER", .offset = 0x3A },
    });

    pub fn read(self: *Rx, offset: mmio.Offset, width: mmio.Width) u32 {
        return self.peek(offset, width);
    }

    pub fn peek(self: *const Rx, offset: mmio.Offset, width: mmio.Width) u32 {
        if (width == .w32) return self.peek(offset, .w16) | self.peek(offset + 1, .w16) << 16;
        if (offset >= buffer_offset and offset < buffer_offset + buffer_words) return self.buffer[offset - buffer_offset];
        if (offset == Regs.offsetOf("BUF_PTR_STS")) return self.buffer_ptr | @as(u32, self.word_count) << 8;
        return self.regs.read(offset, width);
    }

    /// Flags only change when a frame arrives, which happens at the time the
    /// transmitter reports.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        _ = offset;
        return false;
    }

    pub fn write(self: *Rx, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        if (width == .w32) {
            self.write(offset, value & 0xFFFF, .w16);
            self.write(offset + 1, value >> 16, .w16);
            return;
        }
        // The receive buffer is read-only.
        if (offset >= buffer_offset and offset < buffer_offset + buffer_words) return;
        const flags: u32 = value & 0xFFFF;
        switch (offset) {
            Regs.offsetOf("EVT_CLR") => applyEventWrite(&self.regs.values[Regs.index("EVT_STS")], flags, false),
            Regs.offsetOf("EVT_FRC") => applyEventWrite(&self.regs.values[Regs.index("EVT_STS")], flags, true),
            Regs.offsetOf("BUF_PTR_LOAD") => {
                self.buffer_ptr = @truncate(flags);
                self.word_count = 0;
            },
            else => self.regs.write(offset, value, .w16),
        }
    }

    /// Device reset hook.
    pub fn reset(self: *Rx, kind: mmio.ResetKind) void {
        _ = kind;
        self.regs = .init;
        self.buffer = @splat(0);
        self.buffer_ptr = 0;
        self.word_count = 0;
    }

    /// Frame arriving on the link, from the paired transmitter in loopback or
    /// from a node. Dropped while the core is in reset.
    pub fn receive(self: *Rx, frame: *const Frame) void {
        if (self.regs.get("MAIN_CTRL") & rx_main_ctrl_core_rst != 0) return;
        var events: u32 = rx_event_frame_done;
        self.regs.set("FRAME_INFO", frame.frame_type);
        switch (frame.frame_type) {
            frame_type_ping => {
                events |= rx_event_ping_frame;
                self.regs.set("PING_TAG", frame.tag);
            },
            frame_type_error => events |= rx_event_err_frame,
            else => {
                const expected: u5 = @as(u5, @truncate(self.regs.get("OPER_CTRL") >> 3 & 0xF)) + 1;
                if (frame.frame_type == frame_type_nword and frame.len != expected) {
                    self.raise(rx_event_eof_err);
                    return;
                }
                events |= rx_event_data_frame;
                for (frame.words[0..frame.len]) |word| {
                    self.buffer[self.buffer_ptr] = word;
                    self.buffer_ptr +%= 1;
                }
                self.word_count = @min(self.word_count + frame.len, buffer_words);
            },
        }
        // Tag at bits 4:1, user data at bits 15:8.
        self.regs.set("FRAME_TAG_UDATA", @as(u32, frame.tag) << 1 | @as(u32, frame.user_data) << 8);
        self.raise(events);
    }

    fn raise(self: *Rx, events: u32) void {
        self.regs.set("EVT_STS", self.regs.get("EVT_STS") | events);
    }
};

const testing = std.testing;

/// Transmitter and receiver brought up as `FSI_performTxInitialization` and
/// `FSI_performRxInitialization` do, receiver in loopback.
fn bringUp(tx: *Tx, rx: *Rx, prescale: u32) void {
    tx.loopback_rx = rx;
    tx.write(Tx.Regs.offsetOf("MAIN_CTRL"), key_value | 1, .w16);
    tx.write(Tx.Regs.offsetOf("CLK_CTRL"), prescale << 2 | 0x2, .w16);
    tx.write(Tx.Regs.offsetOf("EVT_CLR"), 0xF, .w16);
    tx.write(Tx.Regs.offsetOf("MAIN_CTRL"), key_value, .w16);
    rx.write(Rx.Regs.offsetOf("MAIN_CTRL"), key_value | rx_main_ctrl_core_rst, .w16);
    rx.write(Rx.Regs.offsetOf("EVT_CLR"), 0xFFF, .w16);
    rx.write(Rx.Regs.offsetOf("MAIN_CTRL"), key_value | rx_main_ctrl_int_loopback, .w16);
}

test "MAIN_CTRL ignores writes without the key" {
    var tx: Tx = .{};
    tx.write(Tx.Regs.offsetOf("MAIN_CTRL"), 1, .w16);
    try testing.expectEqual(0, tx.read(Tx.Regs.offsetOf("MAIN_CTRL"), .w16));
    tx.write(Tx.Regs.offsetOf("MAIN_CTRL"), key_value | 1, .w16);
    try testing.expectEqual(1, tx.read(Tx.Regs.offsetOf("MAIN_CTRL"), .w16));
}

test "loopback delivers a 2-word frame after its duration" {
    var tx: Tx = .{};
    var rx: Rx = .{};
    bringUp(&tx, &rx, 1);
    tx.write(buffer_offset, 0x1234, .w16);
    tx.write(buffer_offset + 1, 0xABCD, .w16);
    tx.write(Tx.Regs.offsetOf("FRAME_TAG_UDATA"), 0x5A00 | 0x9, .w16);
    tx.write(Tx.Regs.offsetOf("FRAME_CTRL"), tx_frame_ctrl_start | 0x5, .w16);
    // 4 + 4 + 12 + 32 + 8 + 4 = 64 bits, one lane, 2 SYSCLK per bit.
    const duration = 128;
    tx.tick(duration - 1);
    try testing.expectEqual(0, tx.read(Tx.Regs.offsetOf("EVT_STS"), .w16));
    try testing.expectEqual(0, rx.read(Rx.Regs.offsetOf("EVT_STS"), .w16));
    tx.tick(1);
    try testing.expectEqual(tx_event_frame_done, tx.read(Tx.Regs.offsetOf("EVT_STS"), .w16));
    try testing.expectEqual(rx_event_frame_done | rx_event_data_frame, rx.read(Rx.Regs.offsetOf("EVT_STS"), .w16));
    try testing.expectEqual(0x5, rx.read(Rx.Regs.offsetOf("FRAME_INFO"), .w16));
    try testing.expectEqual(0x9, rx.read(Rx.Regs.offsetOf("FRAME_TAG_UDATA"), .w16) >> 1 & 0xF);
    try testing.expectEqual(0x5A, rx.read(Rx.Regs.offsetOf("FRAME_TAG_UDATA"), .w16) >> 8);
    try testing.expectEqual(0x1234, rx.read(buffer_offset, .w16));
    try testing.expectEqual(0xABCD, rx.read(buffer_offset + 1, .w16));
    try testing.expectEqual(2, rx.read(Rx.Regs.offsetOf("BUF_PTR_STS"), .w16) >> 8);
    // The start bit is self-clearing and events clear by writing EVT_CLR.
    try testing.expectEqual(0, tx.read(Tx.Regs.offsetOf("FRAME_CTRL"), .w16) & tx_frame_ctrl_start);
    tx.write(Tx.Regs.offsetOf("EVT_CLR"), tx_event_frame_done, .w16);
    try testing.expectEqual(0, tx.read(Tx.Regs.offsetOf("EVT_STS"), .w16));
}

test "ping frame sets the receiver ping flag and tag" {
    var tx: Tx = .{};
    var rx: Rx = .{};
    bringUp(&tx, &rx, 1);
    tx.write(Tx.Regs.offsetOf("PING_TAG"), 0x6, .w16);
    tx.write(Tx.Regs.offsetOf("FRAME_CTRL"), tx_frame_ctrl_start | frame_type_ping, .w16);
    tx.tick(tx.cyclesUntilChange());
    try testing.expectEqual(rx_event_frame_done | rx_event_ping_frame, rx.read(Rx.Regs.offsetOf("EVT_STS"), .w16));
    try testing.expectEqual(0x6, rx.read(Rx.Regs.offsetOf("PING_TAG"), .w16));
}

test "software-sized frame must match the receiver length" {
    var tx: Tx = .{};
    var rx: Rx = .{};
    bringUp(&tx, &rx, 1);
    // Three words sent, receiver expects four (N_WORDS = 3).
    rx.write(Rx.Regs.offsetOf("OPER_CTRL"), 3 << 3, .w16);
    tx.write(Tx.Regs.offsetOf("FRAME_CTRL"), tx_frame_ctrl_start | 2 << 4 | frame_type_nword, .w16);
    tx.tick(tx.cyclesUntilChange());
    try testing.expectEqual(rx_event_eof_err, rx.read(Rx.Regs.offsetOf("EVT_STS"), .w16));
    rx.write(Rx.Regs.offsetOf("EVT_CLR"), 0xFFF, .w16);
    tx.write(Tx.Regs.offsetOf("FRAME_CTRL"), tx_frame_ctrl_start | 3 << 4 | frame_type_nword, .w16);
    tx.tick(tx.cyclesUntilChange());
    try testing.expectEqual(rx_event_frame_done | rx_event_data_frame, rx.read(Rx.Regs.offsetOf("EVT_STS"), .w16));
}

const Collector = struct {
    frames: usize = 0,
    last: Frame = undefined,

    fn deliver(ctx: *anyopaque, frame: *const Frame) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        self.frames += 1;
        self.last = frame.*;
    }
};

test "without loopback the frame goes to the external sink" {
    var tx: Tx = .{};
    var rx: Rx = .{};
    var collector: Collector = .{};
    tx.sink = .{ .ctx = &collector, .deliver = Collector.deliver };
    bringUp(&tx, &rx, 1);
    rx.write(Rx.Regs.offsetOf("MAIN_CTRL"), key_value, .w16);
    tx.write(buffer_offset, 0x77, .w16);
    tx.write(Tx.Regs.offsetOf("FRAME_CTRL"), tx_frame_ctrl_start | 0x4, .w16);
    tx.tick(tx.cyclesUntilChange());
    try testing.expectEqual(1, collector.frames);
    try testing.expectEqual(0x77, collector.last.words[0]);
    try testing.expectEqual(0, rx.read(Rx.Regs.offsetOf("EVT_STS"), .w16));
    // A node on the link feeds the receiver.
    rx.receive(&collector.last);
    try testing.expectEqual(0x77, rx.read(buffer_offset, .w16));
}

test "starting by user-data write and ignoring starts during reset" {
    var tx: Tx = .{};
    var rx: Rx = .{};
    bringUp(&tx, &rx, 1);
    tx.write(Tx.Regs.offsetOf("MAIN_CTRL"), key_value | 1, .w16);
    tx.write(Tx.Regs.offsetOf("FRAME_CTRL"), tx_frame_ctrl_start | 0x4, .w16);
    try testing.expectEqual(std.math.maxInt(u64), tx.cyclesUntilChange());
    tx.write(Tx.Regs.offsetOf("MAIN_CTRL"), key_value, .w16);
    tx.write(Tx.Regs.offsetOf("OPER_CTRL_LO"), tx_start_mode_user_data << tx_start_mode_shift, .w16);
    tx.write(Tx.Regs.offsetOf("FRAME_CTRL"), 0x4, .w16);
    tx.write(Tx.Regs.offsetOf("FRAME_TAG_UDATA"), 0x0100, .w16);
    try testing.expect(tx.cyclesUntilChange() != std.math.maxInt(u64));
}
