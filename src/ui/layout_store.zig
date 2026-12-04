//! Text form of the panel layout tree (`layout.Tree`) for the layout file.
//!
//! Panels are written by name, not by numeric id, so a file survives panels
//! being added or reordered between builds. Loading never trusts the input:
//! ratios are range-checked, depth and size are bounded, and panels unknown to
//! this build are dropped (their tab group collapses when it ends up empty).
//!
//! Tree JSON: a split is `{"split":"h"|"v","ratio":0.5,"first":..,"second":..}`,
//! a tab group is `{"tabs":["source","console"],"active":0}`.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;
const layout = @import("layout.zig");

pub const Error = error{ InvalidLayout, EmptyLayout, OutOfMemory };

/// Bounds the recursion and node count of a loaded tree.
const max_depth = 32;
const max_nodes = 256;

/// Outcome details of a load, for a warning to the user.
pub const Report = struct {
    /// Panel names unknown to this build, dropped from their tab group.
    dropped_panels: u32 = 0,
};

/// Writes `tree` as JSON. `names[id]` is the name of panel `id`; names must be
/// plain identifiers (no characters needing JSON escapes).
pub fn write(writer: *std.Io.Writer, tree: *const layout.Tree, names: []const []const u8) std.Io.Writer.Error!void {
    try writeNode(writer, tree, tree.root, names);
}

fn writeNode(writer: *std.Io.Writer, tree: *const layout.Tree, index: layout.NodeIndex, names: []const []const u8) std.Io.Writer.Error!void {
    switch (tree.nodes.items[index]) {
        .split => |split| {
            const axis = switch (split.axis) {
                .horizontal => "h",
                .vertical => "v",
            };
            try writer.print("{{\"split\":\"{s}\",\"ratio\":{d},\"first\":", .{ axis, split.ratio });
            try writeNode(writer, tree, split.first, names);
            try writer.writeAll(",\"second\":");
            try writeNode(writer, tree, split.second, names);
            try writer.writeByte('}');
        },
        .leaf => |leaf| {
            try writer.writeAll("{\"tabs\":[");
            for (leaf.panels[0..leaf.panel_count], 0..) |id, i| {
                if (i != 0) try writer.writeByte(',');
                try writer.print("\"{s}\"", .{names[id]});
            }
            try writer.print("],\"active\":{d}}}", .{leaf.active});
        },
    }
}

/// Builds a tree from the parsed JSON `value`. `names[id]` is the name of
/// panel `id`. `report` is filled when given.
pub fn read(gpa: std.mem.Allocator, value: json.Value, names: []const []const u8, report: ?*Report) Error!layout.Tree {
    var tree: layout.Tree = .{};
    errdefer tree.deinit(gpa);
    var local: Report = .{};
    const root = try readNode(gpa, &tree, value, names, &local, 0) orelse return error.EmptyLayout;
    tree.root = root;
    if (report) |out| out.* = local;
    return tree;
}

fn readNode(gpa: std.mem.Allocator, tree: *layout.Tree, value: json.Value, names: []const []const u8, report: *Report, depth: u32) Error!?layout.NodeIndex {
    if (depth > max_depth or tree.nodes.items.len >= max_nodes) return error.InvalidLayout;
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidLayout,
    };
    if (object.get("split")) |axis_value| {
        const axis: layout.Axis = switch (axis_value) {
            .string => |text| if (std.mem.eql(u8, text, "h")) .horizontal else if (std.mem.eql(u8, text, "v")) .vertical else return error.InvalidLayout,
            else => return error.InvalidLayout,
        };
        const ratio: f32 = switch (object.get("ratio") orelse return error.InvalidLayout) {
            .float => |number| @floatCast(number),
            .integer => |number| @floatFromInt(number),
            else => return error.InvalidLayout,
        };
        if (!(ratio > 0 and ratio < 1)) return error.InvalidLayout;
        const first = try readNode(gpa, tree, object.get("first") orelse return error.InvalidLayout, names, report, depth + 1);
        const second = try readNode(gpa, tree, object.get("second") orelse return error.InvalidLayout, names, report, depth + 1);
        // A side left without panels disappears; the other side takes its place.
        if (first == null) return second;
        if (second == null) return first;
        return try tree.addSplit(gpa, axis, ratio, first.?, second.?);
    }
    const tabs = switch (object.get("tabs") orelse return error.InvalidLayout) {
        .array => |array| array.items,
        else => return error.InvalidLayout,
    };
    if (tabs.len > layout.max_tabs) return error.InvalidLayout;
    var leaf: layout.Node.Leaf = .{};
    const saved_active: usize = switch (object.get("active") orelse json.Value{ .integer = 0 }) {
        .integer => |number| if (number < 0) return error.InvalidLayout else @intCast(number),
        else => return error.InvalidLayout,
    };
    var active_panel: ?u8 = null;
    for (tabs, 0..) |tab, i| {
        const name = switch (tab) {
            .string => |text| text,
            else => return error.InvalidLayout,
        };
        const id = panelId(names, name) orelse {
            report.dropped_panels += 1;
            continue;
        };
        leaf.panels[leaf.panel_count] = id;
        leaf.panel_count += 1;
        if (i == saved_active) active_panel = id;
    }
    if (leaf.panel_count == 0) return null;
    // The active tab follows its panel when an earlier one was dropped.
    if (active_panel) |id| {
        leaf.active = @intCast(std.mem.indexOfScalar(u8, leaf.panels[0..leaf.panel_count], id).?);
    }
    return try tree.addLeaf(gpa, leaf);
}

fn panelId(names: []const []const u8, name: []const u8) ?u8 {
    for (names, 0..) |candidate, id| {
        if (std.mem.eql(u8, candidate, name)) return @intCast(id);
    }
    return null;
}

const testing = std.testing;

const test_names = [_][]const u8{ "source", "console", "plot", "watch", "signals", "locals", "registers", "stack", "breakpoints", "flow", "memory", "postmortem", "peripherals", "inputs", "board", "can", "system" };

fn testTree() !layout.Tree {
    return layout.defaultTree(testing.allocator, .{ .source = 0, .console = 1, .plot = 2, .watch = 3, .locals = 5, .registers = 6, .signals = 4, .stack = 7, .breakpoints = 8, .flow = 9, .memory = 10, .postmortem = 11, .peripherals = 12, .inputs = 13, .board = 14, .can = 15, .system = 16 });
}

fn parseText(text: []const u8, report: ?*Report) !layout.Tree {
    const parsed = try json.parseFromSlice(json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    return read(testing.allocator, parsed.value, &test_names, report);
}

test "round trip preserves the tree" {
    var tree = try testTree();
    defer tree.deinit(testing.allocator);
    tree.nodes.items[tree.root].split.ratio = 0.375;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(&out.writer, &tree, &test_names);

    var loaded = try parseText(out.written(), null);
    defer loaded.deinit(testing.allocator);
    var again: std.Io.Writer.Allocating = .init(testing.allocator);
    defer again.deinit();
    try write(&again.writer, &loaded, &test_names);
    try testing.expectEqualStrings(out.written(), again.written());
}

test "unknown panel is dropped and the active tab follows its panel" {
    var report: Report = .{};
    var tree = try parseText("{\"tabs\":[\"ghost\",\"source\",\"plot\"],\"active\":2}", &report);
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(1, report.dropped_panels);
    const leaf = tree.nodes.items[tree.root].leaf;
    try testing.expectEqual(2, leaf.panel_count);
    try testing.expectEqual(2, leaf.activePanel().?);
}

test "split with an emptied side collapses" {
    var tree = try parseText("{\"split\":\"h\",\"ratio\":0.5,\"first\":{\"tabs\":[\"ghost\"]},\"second\":{\"tabs\":[\"plot\"]}}", null);
    defer tree.deinit(testing.allocator);
    try testing.expect(tree.nodes.items[tree.root] == .leaf);
}

test "layout without any known panel is rejected" {
    try testing.expectError(error.EmptyLayout, parseText("{\"tabs\":[\"ghost\"]}", null));
}

test "malformed layouts are rejected" {
    const bad = [_][]const u8{
        "[]",
        "{}",
        "{\"split\":\"x\",\"ratio\":0.5,\"first\":{\"tabs\":[\"plot\"]},\"second\":{\"tabs\":[\"plot\"]}}",
        "{\"split\":\"h\",\"ratio\":1.5,\"first\":{\"tabs\":[\"plot\"]},\"second\":{\"tabs\":[\"plot\"]}}",
        "{\"split\":\"h\",\"ratio\":0,\"first\":{\"tabs\":[\"plot\"]},\"second\":{\"tabs\":[\"plot\"]}}",
        "{\"split\":\"h\",\"ratio\":0.5,\"first\":{\"tabs\":[\"plot\"]}}",
        "{\"tabs\":[1]}",
        "{\"tabs\":[\"plot\"],\"active\":-1}",
        "{\"tabs\":[\"source\",\"console\",\"plot\",\"watch\",\"signals\",\"locals\",\"registers\",\"stack\",\"flow\"]}",
    };
    for (bad) |text| try testing.expectError(error.InvalidLayout, parseText(text, null));
}

test "excessive depth is rejected" {
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    const depth = max_depth + 2;
    for (0..depth) |_| try text.writer.writeAll("{\"split\":\"h\",\"ratio\":0.5,\"first\":");
    try text.writer.writeAll("{\"tabs\":[\"plot\"]}");
    for (0..depth) |_| try text.writer.writeAll(",\"second\":{\"tabs\":[\"plot\"]}}");
    try testing.expectError(error.InvalidLayout, parseText(text.written(), null));
}
