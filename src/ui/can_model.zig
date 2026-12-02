//! Data of the CAN panel, apart from the drawing so that it is unit tested: the
//! buses and signal database the emulator lists (`c2k/can/list`), the frames it
//! reports (`c2k/can/frames`) kept in a ring, the filter of the log, the text
//! of a decoded frame, and the data bytes of a frame composed from signal values.
//!
//! @date: 02.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;
const kcd = @import("c2kemu").can_kcd;

pub const Direction = enum { rx, tx };

/// A frame of the log.
pub const Row = struct {
    seq: u64,
    /// End of the frame, emulated picoseconds.
    ps: u64,
    /// Index in the bus list of the emulator.
    bus: u8,
    id: u32,
    extended: bool,
    remote: bool,
    fd: bool,
    len: u8,
    data: [kcd.max_data_len]u8,
    direction: Direction,
    acked: bool,

    pub fn payload(self: *const Row) []const u8 {
        return self.data[0..self.len];
    }
};

/// The most recent frames, oldest dropped first.
pub const Rows = struct {
    items: []Row,
    head: usize = 0,
    count: usize = 0,
    /// Changes whenever a row is added or the log is cleared.
    generation: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, capacity: usize) !Rows {
        return .{ .items = try gpa.alloc(Row, capacity) };
    }

    pub fn deinit(self: *Rows, gpa: std.mem.Allocator) void {
        gpa.free(self.items);
    }

    pub fn clear(self: *Rows) void {
        self.head = 0;
        self.count = 0;
        self.generation +%= 1;
    }

    pub fn push(self: *Rows, row: Row) void {
        const slot = (self.head + self.count) % self.items.len;
        self.items[slot] = row;
        if (self.count == self.items.len) {
            self.head = (self.head + 1) % self.items.len;
        } else {
            self.count += 1;
        }
        self.generation +%= 1;
    }

    /// Row `index`, 0 being the oldest.
    pub fn at(self: *const Rows, index: usize) *const Row {
        return &self.items[(self.head + index) % self.items.len];
    }
};

/// Every frame seen for one identifier on one bus: the last one, how many, and
/// since when.
pub const Group = struct {
    bus: u8,
    id: u32,
    extended: bool,
    count: u64,
    first_ps: u64,
    last: Row,
    /// Drawing state: the individual frames are listed.
    expanded: bool = false,

    pub fn contains(self: *const Group, row: *const Row) bool {
        return self.bus == row.bus and self.id == row.id and self.extended == row.extended;
    }

    /// Average time between two frames, null before the second one.
    pub fn periodPs(self: *const Group) ?u64 {
        if (self.count < 2) return null;
        return (self.last.ps - self.first_ps) / (self.count - 1);
    }

    fn before(a: Group, b: Group) bool {
        if (a.bus != b.bus) return a.bus < b.bus;
        if (a.id != b.id) return a.id < b.id;
        return !a.extended and b.extended;
    }
};

/// The groups of a log, ordered by bus and identifier. Unlike `Rows` they keep
/// their totals however many frames the ring has dropped.
pub const Groups = struct {
    items: std.ArrayList(Group) = .empty,
    /// Changes whenever a frame is added or the groups are cleared.
    generation: u64 = 0,

    pub fn deinit(self: *Groups, gpa: std.mem.Allocator) void {
        self.items.deinit(gpa);
    }

    pub fn clear(self: *Groups) void {
        self.items.clearRetainingCapacity();
        self.generation +%= 1;
    }

    pub fn add(self: *Groups, gpa: std.mem.Allocator, row: Row) !void {
        self.generation +%= 1;
        const probe: Group = .{ .bus = row.bus, .id = row.id, .extended = row.extended, .count = 1, .first_ps = row.ps, .last = row };
        var low: usize = 0;
        var high: usize = self.items.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (Group.before(self.items.items[middle], probe)) low = middle + 1 else high = middle;
        }
        if (low < self.items.items.len and self.items.items[low].contains(&row)) {
            const group = &self.items.items[low];
            group.count += 1;
            group.last = row;
            return;
        }
        try self.items.insert(gpa, low, probe);
    }
};

/// Buses and messages the emulator lists, in its bus order. Every name is
/// followed by a zero byte, so that the panel hands it to ImGui as it is.
pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    buses: []const kcd.Bus,

    pub fn deinit(self: *Catalog) void {
        self.arena.deinit();
    }

    pub fn message(self: *const Catalog, bus: usize, id: u32, extended: bool) ?*const kcd.Message {
        if (bus >= self.buses.len) return null;
        return self.buses[bus].find(@intCast(id & 0x1FFF_FFFF), extended);
    }
};

fn number(object: json.ObjectMap, key: []const u8) f64 {
    const value = object.get(key) orelse return 0;
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |x| x,
        .number_string => |digits| std.fmt.parseFloat(f64, digits) catch 0,
        else => 0,
    };
}

fn integer(comptime T: type, object: json.ObjectMap, key: []const u8) T {
    const value = object.get(key) orelse return 0;
    return switch (value) {
        .integer => |n| std.math.cast(T, n) orelse 0,
        .number_string => |digits| std.fmt.parseInt(T, digits, 10) catch 0,
        else => 0,
    };
}

fn text(object: json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

fn flag(object: json.ObjectMap, key: []const u8) bool {
    const value = object.get(key) orelse return false;
    return value == .bool and value.bool;
}

fn optional(object: json.ObjectMap, key: []const u8) ?f64 {
    const value = object.get(key) orelse return null;
    return if (value == .null) null else number(object, key);
}

/// Catalog of a `c2k/can/list` body; null when it is not one.
pub fn parseList(gpa: std.mem.Allocator, body: []const u8) ?Catalog {
    const parsed = json.parseFromSlice(json.Value, gpa, body, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const bus_list = parsed.value.object.get("buses") orelse return null;
    if (bus_list != .array) return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    const result = build(arena.allocator(), bus_list.array.items) catch {
        arena.deinit();
        return null;
    };
    return .{ .arena = arena, .buses = result };
}

fn build(arena: std.mem.Allocator, bus_items: []const json.Value) ![]const kcd.Bus {
    const buses = try arena.alloc(kcd.Bus, bus_items.len);
    for (buses, bus_items) |*bus, item| {
        bus.* = .{ .name = "" };
        if (item != .object) continue;
        bus.name = try arena.dupeSentinel(u8, text(item.object, "name"), 0);
        const messages_json = item.object.get("messages") orelse continue;
        if (messages_json != .array) continue;
        const messages = try arena.alloc(kcd.Message, messages_json.array.items.len);
        for (messages, messages_json.array.items) |*message, message_item| {
            message.* = .{ .id = 0, .name = "", .length = 0 };
            if (message_item != .object) continue;
            const object = message_item.object;
            message.* = .{
                .id = @intCast(integer(u32, object, "id") & 0x1FFF_FFFF),
                .extended = flag(object, "extended"),
                .name = try arena.dupeSentinel(u8, text(object, "name"), 0),
                .length = @min(integer(u8, object, "length"), kcd.max_data_len),
                .interval_ms = integer(u32, object, "intervalMs"),
            };
            const signals_json = object.get("signals") orelse continue;
            if (signals_json != .array) continue;
            const signals = try arena.alloc(kcd.Signal, signals_json.array.items.len);
            var made: usize = 0;
            for (signals_json.array.items) |signal_item| {
                if (signal_item != .object) continue;
                const signal_object = signal_item.object;
                const length = integer(u8, signal_object, "length");
                if (length == 0 or length > 64) continue;
                signals[made] = .{
                    .name = try arena.dupeSentinel(u8, text(signal_object, "name"), 0),
                    .start = integer(u16, signal_object, "start"),
                    .length = length,
                    .big_endian = flag(signal_object, "bigEndian"),
                    .kind = std.meta.stringToEnum(kcd.Kind, text(signal_object, "kind")) orelse .unsigned,
                    .factor = number(signal_object, "factor"),
                    .offset = number(signal_object, "offset"),
                    .unit = try arena.dupeSentinel(u8, text(signal_object, "unit"), 0),
                    .min = optional(signal_object, "min"),
                    .max = optional(signal_object, "max"),
                };
                if (signals[made].factor == 0) signals[made].factor = 1;
                if (signal_object.get("labels")) |labels_json| if (labels_json == .array) {
                    const labels = try arena.alloc(kcd.Label, labels_json.array.items.len);
                    var label_count: usize = 0;
                    for (labels_json.array.items) |label_item| {
                        if (label_item != .object) continue;
                        labels[label_count] = .{ .value = integer(u64, label_item.object, "value"), .name = try arena.dupeSentinel(u8, text(label_item.object, "name"), 0) };
                        label_count += 1;
                    }
                    signals[made].labels = labels[0..label_count];
                };
                made += 1;
            }
            message.signals = signals[0..made];
        }
        bus.messages = messages;
    }
    return buses;
}

pub const Batch = struct { next: u64, lost: u64 };

/// Adds the frames of a `c2k/can/frames` body to `rows` and `groups`; null when it is not
/// one.
pub fn parseFrames(gpa: std.mem.Allocator, body: []const u8, rows: *Rows, groups: *Groups) ?Batch {
    const parsed = json.parseFromSlice(json.Value, gpa, body, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const object = parsed.value.object;
    const frames = object.get("frames") orelse return null;
    if (frames != .array) return null;
    for (frames.array.items) |item| {
        if (item != .object) continue;
        const frame = item.object;
        var row: Row = .{
            .seq = integer(u64, frame, "seq"),
            .ps = integer(u64, frame, "timePs"),
            .bus = integer(u8, frame, "bus"),
            .id = integer(u32, frame, "id"),
            .extended = flag(frame, "extended"),
            .remote = flag(frame, "remote"),
            .fd = flag(frame, "fd"),
            .len = 0,
            .data = @splat(0),
            .direction = std.meta.stringToEnum(Direction, text(frame, "direction")) orelse .rx,
            .acked = flag(frame, "acked"),
        };
        const hex = text(frame, "data");
        const size = @min(hex.len / 2, kcd.max_data_len);
        for (0..size) |index| row.data[index] = std.fmt.parseInt(u8, hex[index * 2 ..][0..2], 16) catch 0;
        row.len = @intCast(size);
        rows.push(row);
        groups.add(gpa, row) catch {};
    }
    return .{ .next = integer(u64, object, "next"), .lost = integer(u64, object, "lost") };
}

/// `0x110`, or `0x1ABCDE12` for an extended identifier.
pub fn formatId(buffer: []u8, row: *const Row) []const u8 {
    return (if (row.extended)
        std.fmt.bufPrint(buffer, "0x{X:0>8}", .{row.id})
    else
        std.fmt.bufPrint(buffer, "0x{X:0>3}", .{row.id})) catch "";
}

/// Data bytes in hexadecimal, `A0 0F`; `remote` for a remote frame.
pub fn formatData(buffer: []u8, row: *const Row) []const u8 {
    if (row.remote) return "remote";
    var writer: std.Io.Writer = .fixed(buffer);
    for (row.payload(), 0..) |byte, index| {
        writer.print("{s}{X:0>2}", .{ if (index == 0) "" else " ", byte }) catch break;
    }
    return writer.buffered();
}

/// Text of a signal value: an integer when nothing scales it, else a few
/// decimals; the label of the raw value when the database names it.
fn printSignal(writer: *std.Io.Writer, signal: kcd.Signal, data: []const u8) !void {
    const bits = signal.raw(data);
    if (signal.labelOf(bits)) |label| return writer.print("{s}={s}", .{ signal.name, label });
    const value = signal.value(data);
    const plain = signal.factor == 1 and signal.offset == 0 and (signal.kind == .unsigned or signal.kind == .signed);
    if (plain) {
        try writer.print("{s}={d}", .{ signal.name, @as(i64, @intFromFloat(value)) });
    } else {
        try writer.print("{s}={d:.3}", .{ signal.name, value });
    }
    if (signal.unit.len != 0) try writer.print(" {s}", .{signal.unit});
}

/// Message name and signal values of a frame the database knows; empty
/// otherwise. Cut at the buffer size.
pub fn decode(buffer: []u8, catalog: ?*const Catalog, row: *const Row) []const u8 {
    const known = catalog orelse return "";
    const message = known.message(row.bus, row.id, row.extended) orelse return "";
    var writer: std.Io.Writer = .fixed(buffer);
    writer.print("{s}", .{message.name}) catch return writer.buffered();
    if (row.remote) return writer.buffered();
    for (message.signals) |signal| {
        writer.writeAll(if (message.signals.len > 0) "  " else "") catch break;
        printSignal(&writer, signal, row.payload()) catch break;
    }
    return writer.buffered();
}

/// What the log shows.
pub const Filter = struct {
    /// Substring of the identifier (hexadecimal, `110`, `0x1AB`) or of the
    /// message name; empty: everything.
    text: [32:0]u8 = std.mem.zeroes([32:0]u8),
    direction: ?Direction = null,
    /// Index of a bus; null: all.
    bus: ?u8 = null,

    pub fn matches(self: *const Filter, catalog: ?*const Catalog, row: *const Row) bool {
        if (self.direction) |direction| if (row.direction != direction) return false;
        if (self.bus) |bus| if (row.bus != bus) return false;
        const needle = std.mem.sliceTo(&self.text, 0);
        if (needle.len == 0) return true;
        var buffer: [16]u8 = undefined;
        const id_text = formatId(&buffer, row);
        const wanted = if (std.ascii.startsWithIgnoreCase(needle, "0x")) needle[2..] else needle;
        if (wanted.len != 0 and std.ascii.findIgnoreCase(id_text["0x".len..], wanted) != null) return true;
        const known = catalog orelse return false;
        const message = known.message(row.bus, row.id, row.extended) orelse return false;
        return std.ascii.findIgnoreCase(message.name, needle) != null;
    }
};

/// Data bytes of `message` with the physical values `values` (one per signal,
/// in order); bits no signal covers stay zero. Returns the length.
pub fn compose(message: *const kcd.Message, values: []const f64, out: *[kcd.max_data_len]u8) usize {
    out.* = @splat(0);
    const length = message.length;
    for (message.signals, 0..) |signal, index| {
        const value = if (index < values.len) values[index] else 0;
        signal.setValue(out[0..length], value);
    }
    return length;
}

const testing = std.testing;

const sample_list =
    \\{"buses":[{"name":"MCANA","messages":[
    \\{"id":272,"extended":false,"name":"Setpoint","length":4,"intervalMs":0,"signals":[
    \\{"name":"current","start":0,"length":16,"bigEndian":false,"kind":"signed","factor":0.1,"offset":0,"unit":"A","min":null,"max":null,"labels":[]},
    \\{"name":"mode","start":16,"length":2,"bigEndian":false,"kind":"unsigned","factor":1,"offset":0,"unit":"","min":0,"max":3,"labels":[{"value":0,"name":"Off"},{"value":1,"name":"Run"}]}]}]}]}
;

test "parseList reads messages, signals and labels" {
    var catalog = parseList(testing.allocator, sample_list).?;
    defer catalog.deinit();
    try testing.expectEqual(1, catalog.buses.len);
    const message = catalog.message(0, 0x110, false).?;
    try testing.expectEqualStrings("Setpoint", message.name);
    try testing.expectEqual(2, message.signals.len);
    try testing.expectEqual(kcd.Kind.signed, message.signals[0].kind);
    try testing.expectEqual(@as(?f64, null), message.signals[0].min);
    try testing.expectEqual(@as(?f64, 3), message.signals[1].max);
    try testing.expectEqualStrings("Run", message.signals[1].labels[1].name);
    try testing.expect(catalog.message(0, 0x110, true) == null);
    try testing.expect(catalog.message(3, 0x110, false) == null);
    try testing.expect(parseList(testing.allocator, "{}") == null);
}

fn testRows(groups: *Groups) !Rows {
    var rows: Rows = try .init(testing.allocator, 4);
    errdefer rows.deinit(testing.allocator);
    const batch = parseFrames(testing.allocator,
        \\{"frames":[{"seq":7,"timePs":1500000000,"bus":0,"id":272,"extended":false,"remote":false,"fd":false,"dlc":4,"data":"b0ff0100","direction":"rx","acked":true},
        \\{"seq":8,"timePs":2000000000,"bus":0,"id":273,"extended":false,"remote":false,"fd":false,"dlc":1,"data":"aa","direction":"tx","acked":false}],"next":9,"lost":2}
    , &rows, groups).?;
    try testing.expectEqual(9, batch.next);
    try testing.expectEqual(2, batch.lost);
    return rows;
}

test "parseFrames fills rows" {
    var groups: Groups = .{};
    defer groups.deinit(testing.allocator);
    var rows = try testRows(&groups);
    defer rows.deinit(testing.allocator);
    try testing.expectEqual(2, rows.count);
    try testing.expectEqual(Direction.tx, rows.at(1).direction);
    try testing.expect(!rows.at(1).acked);
    try testing.expectEqual(@as(u8, 4), rows.at(0).len);
    try testing.expectEqual(@as(u8, 0xb0), rows.at(0).data[0]);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("B0 FF 01 00", formatData(&buffer, rows.at(0)));
    try testing.expectEqualStrings("0x110", formatId(&buffer, rows.at(0)));
}

test "rows keep the most recent frames" {
    var rows: Rows = try .init(testing.allocator, 3);
    defer rows.deinit(testing.allocator);
    for (0..5) |seq| {
        var row: Row = undefined;
        row.seq = seq;
        rows.push(row);
    }
    try testing.expectEqual(3, rows.count);
    try testing.expectEqual(2, rows.at(0).seq);
    try testing.expectEqual(4, rows.at(2).seq);
}

test "decode names the message and the signals" {
    var catalog = parseList(testing.allocator, sample_list).?;
    defer catalog.deinit();
    var groups: Groups = .{};
    defer groups.deinit(testing.allocator);
    var rows = try testRows(&groups);
    defer rows.deinit(testing.allocator);
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings("Setpoint  current=-8.000 A  mode=Run", decode(&buffer, &catalog, rows.at(0)));
    // Unknown identifier, no database.
    try testing.expectEqualStrings("", decode(&buffer, &catalog, rows.at(1)));
    try testing.expectEqualStrings("", decode(&buffer, null, rows.at(0)));
    // A short buffer cuts the text instead of failing.
    const cut = decode(buffer[0..11], &catalog, rows.at(0));
    try testing.expect(cut.len <= 11);
    try testing.expect(std.mem.startsWith(u8, cut, "Setpoint"));
}

test "filter on identifier, name, direction and bus" {
    var catalog = parseList(testing.allocator, sample_list).?;
    defer catalog.deinit();
    var groups: Groups = .{};
    defer groups.deinit(testing.allocator);
    var rows = try testRows(&groups);
    defer rows.deinit(testing.allocator);
    var filter: Filter = .{};
    try testing.expect(filter.matches(&catalog, rows.at(0)));
    @memcpy(filter.text[0..3], "110");
    try testing.expect(filter.matches(&catalog, rows.at(0)));
    try testing.expect(!filter.matches(&catalog, rows.at(1)));
    @memcpy(filter.text[0..8], "setpoint");
    try testing.expect(filter.matches(&catalog, rows.at(0)));
    try testing.expect(!filter.matches(null, rows.at(0)));
    filter.text = std.mem.zeroes([32:0]u8);
    filter.direction = .tx;
    try testing.expect(!filter.matches(&catalog, rows.at(0)));
    try testing.expect(filter.matches(&catalog, rows.at(1)));
    filter.direction = null;
    filter.bus = 1;
    try testing.expect(!filter.matches(&catalog, rows.at(0)));
}

test "compose packs the values of a message" {
    var catalog = parseList(testing.allocator, sample_list).?;
    defer catalog.deinit();
    const message = catalog.message(0, 0x110, false).?;
    var data: [kcd.max_data_len]u8 = undefined;
    const length = compose(message, &.{ -8.0, 1 }, &data);
    try testing.expectEqualSlices(u8, &.{ 0xB0, 0xFF, 0x01, 0x00 }, data[0..length]);
}

test "groups count frames per identifier and estimate the period" {
    var groups: Groups = .{};
    defer groups.deinit(testing.allocator);
    var row: Row = undefined;
    row.bus = 0;
    row.extended = false;
    for ([_]struct { u32, u64 }{ .{ 0x200, 1000 }, .{ 0x110, 1500 }, .{ 0x200, 3000 }, .{ 0x200, 5000 } }) |entry| {
        row.id = entry[0];
        row.ps = entry[1];
        try groups.add(testing.allocator, row);
    }
    try testing.expectEqual(2, groups.items.items.len);
    try testing.expectEqual(0x110, groups.items.items[0].id);
    try testing.expectEqual(@as(?u64, null), groups.items.items[0].periodPs());
    const busy = &groups.items.items[1];
    try testing.expectEqual(3, busy.count);
    try testing.expectEqual(5000, busy.last.ps);
    try testing.expectEqual(@as(?u64, 2000), busy.periodPs());
}
