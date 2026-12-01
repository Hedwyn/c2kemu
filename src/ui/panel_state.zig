//! Text form of the per-panel state saved in a layout file: the user watches
//! (expression plus view rule, as typed) and the plot panel (time window and
//! which signals sit in which plot).
//!
//! The panels convert their live state to and from the plain structs here, so
//! the file format is tested without a window or a debug session. A saved
//! signal is a watch-style text `name [plot: ...]`: `name` is the signal
//! label, matched against the sources of the next run.
//!
//! Readers borrow strings from the parsed JSON value and allocate only the
//! arrays, from the arena they are given; results are valid while both live.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;

pub const Error = error{ InvalidState, OutOfMemory };

/// Bounds the sizes of a loaded file.
const max_items = 256;

pub const PlotSpec = struct {
    digital: bool = false,
    /// Plot name given by the `group` option of a view rule; empty for a plot made by a drop.
    group: []const u8 = "",
    auto_y: bool = true,
    /// Watch-style texts (label and view rule) of the signals in the plot.
    traces: []const []const u8 = &.{},
};

pub const PlotsState = struct {
    following: bool = true,
    span_ps: f64 = 10e9,
    plots: []const PlotSpec = &.{},
};

// Watches.

pub fn writeWatches(writer: *std.Io.Writer, texts: []const []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('[');
    for (texts, 0..) |text, i| {
        if (i != 0) try writer.writeByte(',');
        try json.Stringify.encodeJsonString(text, .{}, writer);
    }
    try writer.writeByte(']');
}

pub fn readWatches(arena: std.mem.Allocator, value: json.Value) Error![]const []const u8 {
    return readStrings(arena, value);
}

fn readStrings(arena: std.mem.Allocator, value: json.Value) Error![]const []const u8 {
    const items = switch (value) {
        .array => |array| array.items,
        else => return error.InvalidState,
    };
    if (items.len > max_items) return error.InvalidState;
    const out = try arena.alloc([]const u8, items.len);
    for (items, out) |item, *slot| slot.* = switch (item) {
        .string => |text| text,
        else => return error.InvalidState,
    };
    return out;
}

// Plots.

pub fn writePlots(writer: *std.Io.Writer, state: PlotsState) std.Io.Writer.Error!void {
    try writer.print("{{\"following\":{},\"span_ps\":{d},\"plots\":[", .{ state.following, state.span_ps });
    for (state.plots, 0..) |plot, i| {
        if (i != 0) try writer.writeByte(',');
        try writer.print("{{\"digital\":{},\"auto_y\":{},\"group\":", .{ plot.digital, plot.auto_y });
        try json.Stringify.encodeJsonString(plot.group, .{}, writer);
        try writer.writeAll(",\"traces\":");
        try writeWatches(writer, plot.traces);
        try writer.writeByte('}');
    }
    try writer.writeAll("]}");
}

pub fn readPlots(arena: std.mem.Allocator, value: json.Value) Error!PlotsState {
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidState,
    };
    var state: PlotsState = .{};
    if (object.get("following")) |following| state.following = try boolOf(following);
    if (object.get("span_ps")) |span| {
        state.span_ps = switch (span) {
            .float => |number| number,
            .integer => |number| @floatFromInt(number),
            else => return error.InvalidState,
        };
        if (!(state.span_ps > 0 and std.math.isFinite(state.span_ps))) return error.InvalidState;
    }
    const items = switch (object.get("plots") orelse return state) {
        .array => |array| array.items,
        else => return error.InvalidState,
    };
    if (items.len > max_items) return error.InvalidState;
    const plots = try arena.alloc(PlotSpec, items.len);
    for (items, plots) |item, *plot| {
        const entry = switch (item) {
            .object => |entry| entry,
            else => return error.InvalidState,
        };
        plot.* = .{};
        if (entry.get("digital")) |digital| plot.digital = try boolOf(digital);
        if (entry.get("auto_y")) |auto_y| plot.auto_y = try boolOf(auto_y);
        if (entry.get("group")) |group| plot.group = switch (group) {
            .string => |text| text,
            else => return error.InvalidState,
        };
        if (entry.get("traces")) |traces| plot.traces = try readStrings(arena, traces);
    }
    state.plots = plots;
    return state;
}

fn boolOf(value: json.Value) Error!bool {
    return switch (value) {
        .bool => |flag| flag,
        else => error.InvalidState,
    };
}

const testing = std.testing;

fn parse(text: []const u8) !json.Parsed(json.Value) {
    return json.parseFromSlice(json.Value, testing.allocator, text, .{});
}

test "watches round trip, with characters needing escapes" {
    const texts = [_][]const u8{ "v_dc [plot: group=bus, unit=V]", "a[3]", "name \"quoted\"\\" };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeWatches(&out.writer, &texts);

    const parsed = try parse(out.written());
    defer parsed.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const loaded = try readWatches(arena.allocator(), parsed.value);
    try testing.expectEqual(texts.len, loaded.len);
    for (texts, loaded) |expected, actual| try testing.expectEqualStrings(expected, actual);
}

test "plots round trip" {
    const traces = [_][]const u8{ "v_dc [plot: unit=V]", "i_l" };
    const plots = [_]PlotSpec{
        .{ .group = "bus", .traces = &traces },
        .{ .digital = true, .auto_y = false, .traces = &.{"pwm"} },
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writePlots(&out.writer, .{ .following = false, .span_ps = 2.5e9, .plots = &plots });

    const parsed = try parse(out.written());
    defer parsed.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const state = try readPlots(arena.allocator(), parsed.value);
    try testing.expect(!state.following);
    try testing.expectEqual(2.5e9, state.span_ps);
    try testing.expectEqual(2, state.plots.len);
    try testing.expectEqualStrings("bus", state.plots[0].group);
    try testing.expectEqualStrings("i_l", state.plots[0].traces[1]);
    try testing.expect(state.plots[1].digital and !state.plots[1].auto_y);
}

test "missing plot fields take their defaults" {
    const parsed = try parse("{\"plots\":[{}]}");
    defer parsed.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const state = try readPlots(arena.allocator(), parsed.value);
    try testing.expect(state.following);
    try testing.expectEqual(1, state.plots.len);
    try testing.expect(state.plots[0].auto_y and !state.plots[0].digital);
}

test "malformed state is rejected" {
    const bad_plots = [_][]const u8{
        "[]",
        "{\"following\":1}",
        "{\"span_ps\":0}",
        "{\"span_ps\":\"x\"}",
        "{\"plots\":{}}",
        "{\"plots\":[1]}",
        "{\"plots\":[{\"group\":3}]}",
        "{\"plots\":[{\"traces\":[1]}]}",
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (bad_plots) |text| {
        const parsed = try parse(text);
        defer parsed.deinit();
        try testing.expectError(error.InvalidState, readPlots(arena.allocator(), parsed.value));
    }
    const parsed = try parse("{}");
    defer parsed.deinit();
    try testing.expectError(error.InvalidState, readWatches(arena.allocator(), parsed.value));
}
