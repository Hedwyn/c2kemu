//! CAN signal database in KCD format (Kayak XML): the messages of a bus, the
//! signals packed in their data bytes, and how to turn raw bits into physical
//! values and back.
//!
//! A raw CAN frame is a bare identifier and a few bytes. The UI uses a database
//! to show what a frame means (`SetpointCmd: setpoint = 8.0 A`) and to build
//! frames from named values instead of hex bytes. The emulator reads the file
//! once and hands the definitions to the UI; both sides decode with this module.
//!
//! Supported: buses, messages (standard and extended identifiers), signals
//! with bit position, length, byte order, integer or float type, factor,
//! offset, unit, range and label sets. Multiplexed signals are read as far as
//! the selector (the signals of the groups are skipped). Bit 0 is the least
//! significant bit of byte 0; a little endian signal starts at its least
//! significant bit. For a big endian signal the position is read as that of its
//! most significant bit, the signal running towards the following bytes (DBC
//! numbering). That reading is unverified against KCD files written by other
//! tools: the format's own text speaks of the least significant bit.
//!
//! @date: 02.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const max_data_len = 64;

/// How the raw bits of a signal are read.
pub const Kind = enum { unsigned, signed, float32, float64 };

pub const Label = struct {
    value: u64,
    name: []const u8,
};

pub const Signal = struct {
    name: []const u8,
    /// Position of the first bit (see the module description).
    start: u16,
    length: u8,
    big_endian: bool = false,
    kind: Kind = .unsigned,
    /// Physical value = raw value * `factor` + `offset`.
    factor: f64 = 1,
    offset: f64 = 0,
    unit: []const u8 = "",
    min: ?f64 = null,
    max: ?f64 = null,
    labels: []const Label = &.{},

    /// Raw bits of the signal in `data` (missing bytes read as zero).
    pub fn raw(self: Signal, data: []const u8) u64 {
        var bits: u64 = 0;
        if (self.big_endian) {
            var position: u16 = self.start;
            for (0..self.length) |_| {
                bits = (bits << 1) | bitAt(data, position);
                position = if (position % 8 == 0) position + 15 else position - 1;
            }
        } else {
            for (0..self.length) |index| bits |= @as(u64, bitAt(data, self.start + @as(u16, @intCast(index)))) << @intCast(index);
        }
        return bits;
    }

    /// Physical value of the signal in `data`.
    pub fn value(self: Signal, data: []const u8) f64 {
        return self.physical(self.raw(data));
    }

    /// Physical value of the raw bits `bits`.
    pub fn physical(self: Signal, bits: u64) f64 {
        const number: f64 = switch (self.kind) {
            .unsigned => @floatFromInt(bits),
            .signed => blk: {
                const shift: u6 = @intCast(64 - @as(u8, self.length));
                break :blk @floatFromInt(@as(i64, @bitCast(bits << shift)) >> shift);
            },
            .float32 => @as(f32, @bitCast(@as(u32, @truncate(bits)))),
            .float64 => @bitCast(bits),
        };
        return number * self.factor + self.offset;
    }

    /// Raw bits of the physical value `number`, saturated to what the signal
    /// can hold.
    pub fn rawOf(self: Signal, number: f64) u64 {
        const scaled = (number - self.offset) / self.factor;
        const mask = maskOf(self.length);
        switch (self.kind) {
            .float32 => return @as(u32, @bitCast(@as(f32, @floatCast(scaled)))),
            .float64 => return @bitCast(scaled),
            .unsigned => {
                if (!(scaled > 0)) return 0;
                if (scaled >= std.math.ldexp(@as(f64, 1), self.length)) return mask;
                return @intFromFloat(@round(scaled));
            },
            .signed => {
                const sign_bit = @as(u64, 1) << @intCast(self.length - 1);
                const limit = std.math.ldexp(@as(f64, 1), self.length - 1);
                if (std.math.isNan(scaled)) return 0;
                if (scaled >= limit) return sign_bit - 1;
                if (scaled < -limit) return sign_bit;
                const rounded: i64 = @intFromFloat(@round(scaled));
                return @as(u64, @bitCast(rounded)) & mask;
            },
        }
    }

    /// Writes the raw bits `bits` into `data`, leaving the other bits alone.
    pub fn setRaw(self: Signal, data: []u8, bits: u64) void {
        if (self.big_endian) {
            var position: u16 = self.start;
            var shift: u8 = self.length;
            for (0..self.length) |_| {
                shift -= 1;
                setBitAt(data, position, @truncate(bits >> @intCast(shift)));
                position = if (position % 8 == 0) position + 15 else position - 1;
            }
        } else {
            for (0..self.length) |index| setBitAt(data, self.start + @as(u16, @intCast(index)), @truncate(bits >> @intCast(index)));
        }
    }

    /// Writes the physical value `number` into `data`.
    pub fn setValue(self: Signal, data: []u8, number: f64) void {
        self.setRaw(data, self.rawOf(number));
    }

    /// Name the database gives to the raw value `bits`, if any.
    pub fn labelOf(self: Signal, bits: u64) ?[]const u8 {
        for (self.labels) |label| if (label.value == bits) return label.name;
        return null;
    }
};

fn maskOf(length: u8) u64 {
    return if (length >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(length)) - 1;
}

fn bitAt(data: []const u8, position: u16) u1 {
    const byte = position / 8;
    if (byte >= data.len) return 0;
    return @truncate(data[byte] >> @intCast(position % 8));
}

fn setBitAt(data: []u8, position: u16, bit: u1) void {
    const byte = position / 8;
    if (byte >= data.len) return;
    const mask = @as(u8, 1) << @intCast(position % 8);
    data[byte] = if (bit == 1) data[byte] | mask else data[byte] & ~mask;
}

pub const Message = struct {
    id: u29,
    extended: bool = false,
    name: []const u8,
    /// Data bytes of the frame.
    length: u8,
    /// Period of a cyclic message, ms (0: not cyclic).
    interval_ms: u32 = 0,
    signals: []const Signal = &.{},
};

pub const Bus = struct {
    name: []const u8,
    messages: []const Message = &.{},

    pub fn find(self: *const Bus, id: u29, extended: bool) ?*const Message {
        for (self.messages) |*message| {
            if (message.id == id and message.extended == extended) return message;
        }
        return null;
    }

    pub fn findByName(self: *const Bus, name: []const u8) ?*const Message {
        for (self.messages) |*message| {
            if (std.mem.eql(u8, message.name, name)) return message;
        }
        return null;
    }
};

pub const ParseError = error{
    InvalidXml,
    MissingAttribute,
    BadNumber,
    UnexpectedElement,
    SignalOutsideFrame,
    BadSignal,
    OutOfMemory,
};

/// Everything parsed from one file; strings and lists live in `arena`.
pub const Database = struct {
    arena: std.heap.ArenaAllocator,
    buses: []const Bus,

    pub fn deinit(self: *Database) void {
        self.arena.deinit();
    }

    /// Bus named `name` (case-insensitive); the only bus of the file when
    /// there is just one, whatever its name.
    pub fn busFor(self: *const Database, name: []const u8) ?*const Bus {
        for (self.buses) |*bus| if (std.ascii.eqlIgnoreCase(bus.name, name)) return bus;
        if (self.buses.len == 1) return &self.buses[0];
        return null;
    }

    /// Parses `text`. On an error, `error_line` holds the 1-based line of the
    /// element that failed.
    pub fn parse(gpa: std.mem.Allocator, text: []const u8, error_line: *usize) ParseError!Database {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        var builder: Builder = .{ .arena = arena.allocator() };
        var reader: Reader = .{ .text = text };
        while (try reader.next()) |tag| {
            error_line.* = tag.line;
            try builder.handle(tag);
        }
        if (builder.depth != 0) return error.InvalidXml;
        const buses = try builder.buses.toOwnedSlice(builder.arena);
        return .{ .arena = arena, .buses = buses };
    }
};

/// One tag of the XML text.
const Tag = struct {
    name: []const u8,
    /// Text between the name and the end of the tag.
    attributes: []const u8,
    kind: enum { open, close, empty },
    line: usize,

    /// Raw (still escaped) value of the attribute `key`.
    fn attribute(self: Tag, key: []const u8) ?[]const u8 {
        var rest = self.attributes;
        while (true) {
            rest = std.mem.trimStart(u8, rest, " \t\r\n");
            const equals = std.mem.indexOfScalar(u8, rest, '=') orelse return null;
            const found = std.mem.trim(u8, rest[0..equals], " \t\r\n");
            rest = std.mem.trimStart(u8, rest[equals + 1 ..], " \t\r\n");
            if (rest.len == 0 or (rest[0] != '"' and rest[0] != '\'')) return null;
            const end = std.mem.indexOfScalarPos(u8, rest, 1, rest[0]) orelse return null;
            if (std.mem.eql(u8, found, key)) return rest[1..end];
            rest = rest[end + 1 ..];
        }
    }
};

/// Minimal XML tokenizer: elements and their attributes; text, comments,
/// declarations and doctypes are skipped.
const Reader = struct {
    text: []const u8,
    position: usize = 0,
    line: usize = 1,

    fn skipTo(self: *Reader, target: usize) void {
        self.line += std.mem.count(u8, self.text[self.position..target], "\n");
        self.position = target;
    }

    fn skipPast(self: *Reader, marker: []const u8) ParseError!void {
        const found = std.mem.indexOfPos(u8, self.text, self.position, marker) orelse return error.InvalidXml;
        self.skipTo(found + marker.len);
    }

    fn next(self: *Reader) ParseError!?Tag {
        while (true) {
            const open = std.mem.indexOfScalarPos(u8, self.text, self.position, '<') orelse return null;
            self.skipTo(open);
            const rest = self.text[open..];
            if (std.mem.startsWith(u8, rest, "<!--")) {
                try self.skipPast("-->");
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<?")) {
                try self.skipPast("?>");
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<!")) {
                try self.skipPast(">");
                continue;
            }
            const line = self.line;
            var end: usize = open + 1;
            var quote: u8 = 0;
            while (end < self.text.len) : (end += 1) {
                const char = self.text[end];
                if (quote != 0) {
                    if (char == quote) quote = 0;
                } else if (char == '"' or char == '\'') {
                    quote = char;
                } else if (char == '>') break;
            }
            if (end >= self.text.len) return error.InvalidXml;
            var body = self.text[open + 1 .. end];
            self.skipTo(end + 1);
            if (body.len != 0 and body[0] == '/') {
                return .{ .name = std.mem.trim(u8, body[1..], " \t\r\n"), .attributes = "", .kind = .close, .line = line };
            }
            var kind: @FieldType(Tag, "kind") = .open;
            if (body.len != 0 and body[body.len - 1] == '/') {
                kind = .empty;
                body = body[0 .. body.len - 1];
            }
            const name_end = std.mem.indexOfAny(u8, body, " \t\r\n") orelse body.len;
            if (name_end == 0) return error.InvalidXml;
            return .{ .name = body[0..name_end], .attributes = body[name_end..], .kind = kind, .line = line };
        }
    }
};

/// Turns the tags into the database, one element at a time.
const Builder = struct {
    arena: std.mem.Allocator,
    depth: usize = 0,
    buses: std.ArrayList(Bus) = .empty,
    messages: std.ArrayList(Message) = .empty,
    signals: std.ArrayList(Signal) = .empty,
    labels: std.ArrayList(Label) = .empty,
    bus: ?Bus = null,
    message: ?Message = null,
    signal: ?Signal = null,
    /// Open `MuxGroup` elements: the signals inside are skipped.
    mux_depth: usize = 0,

    fn handle(self: *Builder, tag: Tag) ParseError!void {
        switch (tag.kind) {
            .open => {
                self.depth += 1;
                try self.start(tag);
            },
            .empty => {
                try self.start(tag);
                try self.finish(tag.name);
            },
            .close => {
                if (self.depth == 0) return error.InvalidXml;
                self.depth -= 1;
                try self.finish(tag.name);
            },
        }
    }

    fn text(self: *Builder, tag: Tag, key: []const u8) ParseError!?[]const u8 {
        const raw = tag.attribute(key) orelse return null;
        return try unescape(self.arena, raw);
    }

    fn required(self: *Builder, tag: Tag, key: []const u8) ParseError![]const u8 {
        return (try self.text(tag, key)) orelse error.MissingAttribute;
    }

    fn number(self: *Builder, comptime T: type, tag: Tag, key: []const u8) ParseError!?T {
        const raw = (try self.text(tag, key)) orelse return null;
        const trimmed = std.mem.trim(u8, raw, " \t");
        return switch (@typeInfo(T)) {
            .float => std.fmt.parseFloat(T, trimmed) catch error.BadNumber,
            else => std.fmt.parseInt(T, trimmed, 0) catch error.BadNumber,
        };
    }

    fn start(self: *Builder, tag: Tag) ParseError!void {
        const name = tag.name;
        if (std.mem.eql(u8, name, "Bus")) {
            self.bus = .{ .name = try self.required(tag, "name") };
        } else if (std.mem.eql(u8, name, "Message")) {
            if (self.bus == null) return error.UnexpectedElement;
            const extended = if (try self.text(tag, "format")) |format| std.mem.eql(u8, format, "extended") else false;
            const id = (try self.number(u32, tag, "id")) orelse return error.MissingAttribute;
            const id_limit: u32 = if (extended) 0x1FFF_FFFF else 0x7FF;
            if (id > id_limit) return error.BadNumber;
            const length = (try self.number(u8, tag, "length")) orelse 8;
            if (length > max_data_len) return error.BadNumber;
            self.message = .{
                .id = @intCast(id),
                .extended = extended,
                .name = (try self.text(tag, "name")) orelse "",
                .length = length,
                .interval_ms = (try self.number(u32, tag, "interval")) orelse 0,
            };
        } else if (std.mem.eql(u8, name, "Signal") or std.mem.eql(u8, name, "Multiplex")) {
            const message = self.message orelse return error.UnexpectedElement;
            // Signals of the groups are skipped; the selector stays the current signal.
            if (self.mux_depth != 0) return;
            const length = (try self.number(u8, tag, "length")) orelse 1;
            const start_bit = (try self.number(u16, tag, "offset")) orelse 0;
            const big_endian = if (try self.text(tag, "endianess")) |order| std.mem.eql(u8, order, "big") else false;
            if (length == 0 or length > 64) return error.BadSignal;
            // The last bit of a big endian signal is not at start + length - 1:
            // the check below only bounds the first bit.
            if (!big_endian and @as(usize, start_bit) + length > @as(usize, message.length) * 8) return error.SignalOutsideFrame;
            if (start_bit >= @as(usize, message.length) * 8) return error.SignalOutsideFrame;
            self.signal = .{
                .name = try self.required(tag, "name"),
                .start = start_bit,
                .length = length,
                .big_endian = big_endian,
            };
            if (big_endian and !fitsBigEndian(self.signal.?, message.length)) return error.SignalOutsideFrame;
        } else if (std.mem.eql(u8, name, "Value")) {
            if (self.mux_depth != 0) return;
            var signal = self.signal orelse return;
            if (try self.text(tag, "type")) |kind| {
                signal.kind = std.meta.stringToEnum(Kind, kind) orelse if (std.mem.eql(u8, kind, "single")) .float32 else if (std.mem.eql(u8, kind, "double")) .float64 else return error.BadSignal;
            }
            if (signal.kind == .float32 and signal.length != 32) return error.BadSignal;
            if (signal.kind == .float64 and signal.length != 64) return error.BadSignal;
            signal.factor = (try self.number(f64, tag, "slope")) orelse 1;
            signal.offset = (try self.number(f64, tag, "intercept")) orelse 0;
            signal.unit = (try self.text(tag, "unit")) orelse "";
            signal.min = try self.number(f64, tag, "min");
            signal.max = try self.number(f64, tag, "max");
            self.signal = signal;
        } else if (std.mem.eql(u8, name, "Label")) {
            if (self.signal == null or self.mux_depth != 0) return;
            const label: Label = .{
                .value = (try self.number(u64, tag, "value")) orelse return error.MissingAttribute,
                .name = try self.required(tag, "name"),
            };
            try self.labels.append(self.arena, label);
        } else if (std.mem.eql(u8, name, "MuxGroup")) {
            if (tag.kind == .open) self.mux_depth += 1;
        }
    }

    fn finish(self: *Builder, name: []const u8) ParseError!void {
        if (std.mem.eql(u8, name, "Signal") or std.mem.eql(u8, name, "Multiplex")) {
            if (self.mux_depth != 0) return;
            var signal = self.signal orelse return;
            signal.labels = try self.labels.toOwnedSlice(self.arena);
            try self.signals.append(self.arena, signal);
            self.signal = null;
        } else if (std.mem.eql(u8, name, "Message")) {
            var message = self.message orelse return;
            message.signals = try self.signals.toOwnedSlice(self.arena);
            try self.messages.append(self.arena, message);
            self.message = null;
        } else if (std.mem.eql(u8, name, "Bus")) {
            var bus = self.bus orelse return;
            bus.messages = try self.messages.toOwnedSlice(self.arena);
            try self.buses.append(self.arena, bus);
            self.bus = null;
        } else if (std.mem.eql(u8, name, "MuxGroup")) {
            if (self.mux_depth != 0) self.mux_depth -= 1;
        }
    }
};

/// A big endian signal fits when its last bit, following the sawtooth order,
/// still lies inside the frame.
fn fitsBigEndian(signal: Signal, length: u8) bool {
    var position: u16 = signal.start;
    for (1..signal.length) |_| {
        position = if (position % 8 == 0) position + 15 else position - 1;
    }
    return position / 8 < length;
}

/// Copy of `raw` in `arena`, XML entities replaced.
fn unescape(arena: std.mem.Allocator, raw: []const u8) ParseError![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '&') == null) return try arena.dupe(u8, raw);
    const entities = [_]struct { []const u8, u8 }{ .{ "&amp;", '&' }, .{ "&lt;", '<' }, .{ "&gt;", '>' }, .{ "&quot;", '"' }, .{ "&apos;", '\'' } };
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    outer: while (index < raw.len) {
        if (raw[index] == '&') {
            for (entities) |entity| {
                if (std.mem.startsWith(u8, raw[index..], entity[0])) {
                    try out.append(arena, entity[1]);
                    index += entity[0].len;
                    continue :outer;
                }
            }
        }
        try out.append(arena, raw[index]);
        index += 1;
    }
    return out.items;
}

const testing = std.testing;

const sample =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!-- control_loop commands -->
    \\<NetworkDefinition xmlns="http://kayak.2codeornot2code.org/1.0">
    \\  <Document name="demo" version="1"/>
    \\  <Node id="1" name="Host"/>
    \\  <Bus name="CANA">
    \\    <Message id="0x110" name="Setpoint" length="4" interval="100">
    \\      <Signal name="current" offset="0" length="16" endianess="little">
    \\        <Value type="signed" slope="0.1" intercept="0" unit="A"/>
    \\      </Signal>
    \\      <Signal name="mode" offset="16" length="2">
    \\        <LabelSet>
    \\          <Label value="0" name="Off"/>
    \\          <Label value="1" name="Run &amp; go"/>
    \\        </LabelSet>
    \\      </Signal>
    \\      <Signal name="gain" offset="0" length="12" endianess="big"/>
    \\    </Message>
    \\    <Message id="0x1ABCDE" name="Ext" format="extended" length="8">
    \\      <Signal name="ratio" offset="0" length="32"><Value type="single"/></Signal>
    \\      <Multiplex name="sel" offset="32" length="8">
    \\        <MuxGroup count="1"><Signal name="hidden" offset="40" length="8"/></MuxGroup>
    \\      </Multiplex>
    \\    </Message>
    \\  </Bus>
    \\</NetworkDefinition>
;

test "parse reads buses, messages, signals and labels" {
    var line: usize = 0;
    var database: Database = try .parse(testing.allocator, sample, &line);
    defer database.deinit();
    try testing.expectEqual(1, database.buses.len);
    const bus = database.busFor("cana").?;
    try testing.expectEqual(2, bus.messages.len);
    const setpoint = bus.find(0x110, false).?;
    try testing.expectEqualStrings("Setpoint", setpoint.name);
    try testing.expectEqual(100, setpoint.interval_ms);
    try testing.expectEqual(3, setpoint.signals.len);
    try testing.expectEqualStrings("A", setpoint.signals[0].unit);
    try testing.expectEqual(Kind.signed, setpoint.signals[0].kind);
    try testing.expectEqualStrings("Run & go", setpoint.signals[1].labels[1].name);
    const extended = bus.find(0x1ABCDE, true).?;
    // The multiplexed group is skipped, its selector kept.
    try testing.expectEqual(2, extended.signals.len);
    try testing.expectEqualStrings("sel", extended.signals[1].name);
    try testing.expect(bus.find(0x110, true) == null);
    // A file with a single bus serves any module.
    try testing.expect(database.busFor("MCANB") != null);
}

test "decode: little endian signed with factor, labels" {
    var line: usize = 0;
    var database: Database = try .parse(testing.allocator, sample, &line);
    defer database.deinit();
    const message = database.buses[0].find(0x110, false).?;
    // -80 raw, mode 1.
    const data = [_]u8{ 0xB0, 0xFF, 0x01, 0x00 };
    try testing.expectApproxEqAbs(-8.0, message.signals[0].value(&data), 1e-9);
    try testing.expectEqual(1, message.signals[1].raw(&data));
    try testing.expectEqualStrings("Run & go", message.signals[1].labelOf(1).?);
    try testing.expect(message.signals[1].labelOf(3) == null);
}

test "decode: big endian runs over the next byte" {
    const signal: Signal = .{ .name = "x", .start = 7, .length = 12, .big_endian = true };
    const data = [_]u8{ 0xAB, 0xC0 };
    try testing.expectEqual(0xABC, signal.raw(&data));
    var written = [_]u8{ 0, 0x0F };
    signal.setRaw(&written, 0x123);
    try testing.expectEqualSlices(u8, &.{ 0x12, 0x3F }, &written);
}

test "encode: round trip, saturation and neighbouring bits" {
    var line: usize = 0;
    var database: Database = try .parse(testing.allocator, sample, &line);
    defer database.deinit();
    const message = database.buses[0].find(0x110, false).?;
    var data = [_]u8{ 0, 0, 0, 0 };
    message.signals[1].setRaw(&data, 3);
    message.signals[0].setValue(&data, 8.0);
    try testing.expectApproxEqAbs(8.0, message.signals[0].value(&data), 1e-9);
    try testing.expectEqual(3, message.signals[1].raw(&data));
    // 16 bit signed saturates at 32767 raw.
    message.signals[0].setValue(&data, 1e9);
    try testing.expectApproxEqAbs(3276.7, message.signals[0].value(&data), 1e-6);
    message.signals[0].setValue(&data, -1e9);
    try testing.expectApproxEqAbs(-3276.8, message.signals[0].value(&data), 1e-6);
    // Unsigned negative saturates to zero.
    const unsigned: Signal = .{ .name = "u", .start = 0, .length = 8 };
    try testing.expectEqual(0, unsigned.rawOf(-4));
    try testing.expectEqual(255, unsigned.rawOf(300));
}

test "decode: float32" {
    const signal: Signal = .{ .name = "r", .start = 0, .length = 32, .kind = .float32 };
    var data = [_]u8{ 0, 0, 0, 0 };
    signal.setValue(&data, 1.5);
    try testing.expectEqual(1.5, signal.value(&data));
}

test "parse errors carry the line" {
    var line: usize = 0;
    try testing.expectError(error.SignalOutsideFrame, Database.parse(testing.allocator,
        \\<NetworkDefinition>
        \\<Bus name="A"><Message id="1" length="2">
        \\<Signal name="s" offset="12" length="8"/>
    , &line));
    try testing.expectEqual(3, line);
    try testing.expectError(error.MissingAttribute, Database.parse(testing.allocator, "<Bus name=\"A\"><Message length=\"2\"/></Bus>", &line));
    try testing.expectError(error.InvalidXml, Database.parse(testing.allocator, "<Bus name=\"A\"><Message id=\"1\">", &line));
}
