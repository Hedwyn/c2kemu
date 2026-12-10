//! Data the plot panel works on: the sources of a run (signals of the watch
//! protocol, firmware variables) and the sample history of the ones that are
//! subscribed. Filled by the stream thread of the session, read by the render
//! loop under `lock`.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const history = @import("history.zig");
const view_rule = @import("view_rule.zig");

/// How the raw 64-bit value of a source is read as a number.
pub const Decode = union(enum) {
    /// Logic level or bit vector.
    unsigned,
    /// Two's complement of `bits` bits.
    signed: u8,
    /// IEEE 754 single (2 words) or double (4 words) made of the raw words.
    float32,
    float64,

    pub fn value(self: Decode, raw: u64) f64 {
        return switch (self) {
            .unsigned => @floatFromInt(raw),
            .signed => |bits| blk: {
                if (bits >= 64) break :blk @floatFromInt(@as(i64, @bitCast(raw)));
                const shift: u6 = @intCast(64 - bits);
                break :blk @floatFromInt(@as(i64, @bitCast(raw << shift)) >> shift);
            },
            .float32 => @floatCast(@as(f32, @bitCast(@as(u32, @truncate(raw))))),
            .float64 => @bitCast(raw),
        };
    }
};

pub const Source = struct {
    id: u16,
    scope: []u8,
    name: []u8,
    width: u8,
    /// Shown on a digital lane when true.
    digital: bool,
    decode: Decode,
    /// Value at the start of the run, as the sources list gives it.
    initial: u64,
    /// Unit of the quantity and factor from the raw value to it, as the
    /// sources list gives them; empty and 1 without a unit.
    unit: [view_rule.unit_len:0]u8 = std.mem.zeroes([view_rule.unit_len:0]u8),
    scale: f64 = 1,
    /// Display name, `scope.name` unless renamed (a variable shows its expression).
    label: []u8,

    fn deinit(self: *Source, gpa: std.mem.Allocator) void {
        gpa.free(self.scope);
        gpa.free(self.name);
        gpa.free(self.label);
    }

    /// Name the protocol subscribes this source under.
    pub fn qualifiedName(self: *const Source, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}.{s}", .{ self.scope, self.name }) catch buffer[0..0];
    }
};

pub const default_depth: usize = 4 << 20;
const max_stops = 4096;

pub const Data = struct {
    gpa: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    sources: std.ArrayList(Source) = .empty,
    /// Indexed by source id; null when not subscribed.
    histories: std.ArrayList(?*history.History) = .empty,
    /// Emulated times (ps) at which the run stopped.
    stops: std.ArrayList(u64) = .empty,
    /// Samples kept per signal.
    depth: usize = default_depth,
    /// Incremented when a history changes, so views can reuse their points.
    version: u64 = 0,
    /// Emulated time reached by the stream.
    end_ps: u64 = 0,
    /// Incremented when the sources are replaced (a new run).
    run_generation: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, io: Io) Data {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *Data) void {
        self.clear();
        self.sources.deinit(self.gpa);
        self.histories.deinit(self.gpa);
        self.stops.deinit(self.gpa);
    }

    pub fn lock(self: *Data) void {
        self.mutex.lockUncancelable(self.io);
    }

    pub fn unlock(self: *Data) void {
        self.mutex.unlock(self.io);
    }

    /// Forgets everything (a new run). Caller holds the lock or is the only user.
    pub fn clear(self: *Data) void {
        for (self.sources.items) |*source| source.deinit(self.gpa);
        self.sources.clearRetainingCapacity();
        for (self.histories.items) |slot| if (slot) |h| {
            h.deinit();
            self.gpa.destroy(h);
        };
        self.histories.clearRetainingCapacity();
        self.stops.clearRetainingCapacity();
        self.end_ps = 0;
        self.version += 1;
        self.run_generation += 1;
    }

    /// Adds the next source; ids are the positions in the list. Caller holds the lock.
    pub fn addSource(self: *Data, scope: []const u8, name: []const u8, width: u8, digital: bool, decode: Decode, initial: u64) !void {
        const id: u16 = @intCast(self.sources.items.len);
        const scope_copy = try self.gpa.dupe(u8, scope);
        errdefer self.gpa.free(scope_copy);
        const name_copy = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(name_copy);
        const label = try std.fmt.allocPrint(self.gpa, "{s}.{s}", .{ scope, name });
        errdefer self.gpa.free(label);
        try self.sources.append(self.gpa, .{
            .id = id,
            .scope = scope_copy,
            .name = name_copy,
            .width = width,
            .digital = digital,
            .decode = decode,
            .initial = initial,
            .label = label,
        });
        try self.histories.append(self.gpa, null);
    }

    /// Sets the unit and scale of the last source added. Caller holds the lock.
    pub fn setUnit(self: *Data, unit: []const u8, scale: f64) void {
        const source = &self.sources.items[self.sources.items.len - 1];
        const length = @min(unit.len, view_rule.unit_len);
        @memcpy(source.unit[0..length], unit[0..length]);
        source.unit[length] = 0;
        source.scale = scale;
    }

    /// Sets how a source is read and named, once the protocol told what it holds (a variable watch).
    pub fn describe(self: *Data, id: u16, label: []const u8, decode: Decode, digital: bool) !void {
        if (id >= self.sources.items.len) return;
        const source = &self.sources.items[id];
        const copy = try self.gpa.dupe(u8, label);
        self.gpa.free(source.label);
        source.label = copy;
        source.decode = decode;
        source.digital = digital;
    }

    pub fn isSubscribed(self: *const Data, id: u16) bool {
        return id < self.histories.items.len and self.histories.items[id] != null;
    }

    /// Starts keeping samples of `id`. With `seed`, the value of the sources list is the first sample (valid
    /// when subscribed before the run advanced). Caller holds the lock.
    pub fn subscribe(self: *Data, id: u16, seed: bool) !void {
        if (id >= self.sources.items.len or self.histories.items[id] != null) return;
        const h = try self.gpa.create(history.History);
        errdefer self.gpa.destroy(h);
        h.* = .init(self.gpa, self.depth);
        if (seed) {
            const source = self.sources.items[id];
            try h.append(0, source.decode.value(source.initial));
        }
        self.histories.items[id] = h;
        self.version += 1;
    }

    pub fn unsubscribe(self: *Data, id: u16) void {
        if (id >= self.histories.items.len) return;
        if (self.histories.items[id]) |h| {
            h.deinit();
            self.gpa.destroy(h);
            self.histories.items[id] = null;
            self.version += 1;
        }
    }

    /// Stores the records of a batch. Caller holds the lock.
    pub fn record(self: *Data, id: u16, time_ps: u64, raw: u64) void {
        if (id >= self.histories.items.len) return;
        const h = self.histories.items[id] orelse return;
        h.append(time_ps, self.sources.items[id].decode.value(raw)) catch {};
    }

    /// A stretch of the stream was lost: every history breaks at `time_ps`.
    pub fn gap(self: *Data, time_ps: u64) void {
        for (self.histories.items) |slot| if (slot) |h| h.appendGap(time_ps) catch {};
        self.version += 1;
    }

    pub fn addStop(self: *Data, time_ps: u64) void {
        if (self.stops.items.len > 0 and self.stops.items[self.stops.items.len - 1] == time_ps) return;
        if (self.stops.items.len >= max_stops) _ = self.stops.orderedRemove(0);
        self.stops.append(self.gpa, time_ps) catch {};
        self.version += 1;
    }

    pub fn setDepth(self: *Data, depth: usize) void {
        self.depth = depth;
        for (self.histories.items) |slot| if (slot) |h| {
            h.depth = @max(depth, history.block_samples);
        };
    }
};

test "decode reads signed, float and unsigned raw values" {
    try std.testing.expectEqual(@as(f64, -2), (Decode{ .signed = 16 }).value(0xFFFE));
    try std.testing.expectEqual(@as(f64, 65534), (Decode{ .unsigned = {} }).value(0xFFFE));
    try std.testing.expectEqual(@as(f64, -5), (Decode{ .signed = 64 }).value(@bitCast(@as(i64, -5))));
    try std.testing.expectEqual(@as(f64, 1.5), (Decode{ .float32 = {} }).value(@as(u32, @bitCast(@as(f32, 1.5)))));
}

test "records go to subscribed sources only and a gap breaks them" {
    var data: Data = .init(std.testing.allocator, std.testing.io);
    defer data.deinit();
    try data.addSource("gpio", "GPIO0", 1, true, .unsigned, 0);
    try data.addSource("gpio", "GPIO1", 1, true, .unsigned, 1);
    try data.subscribe(0, true);
    data.record(0, 100, 1);
    data.record(1, 100, 1);
    try std.testing.expectEqual(@as(usize, 2), data.histories.items[0].?.count);
    try std.testing.expect(data.histories.items[1] == null);
    data.gap(150);
    try std.testing.expectEqual(@as(?f64, null), data.histories.items[0].?.valueAt(200));
    data.unsubscribe(0);
    try std.testing.expect(!data.isSubscribed(0));
}
