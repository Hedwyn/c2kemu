//! Panel layout of the UI: a split tree whose leaves are tab groups. The tree
//! is solved into one rectangle per node for a window size; each leaf's
//! rectangle is where the UI pins the window of its active panel. Split bars
//! sit between siblings and can be dragged.
//!
//! No toolkit dependency: the solver only handles geometry, so window resizes
//! and bar drags can be tested without a window.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px < self.x + self.w and py >= self.y and py < self.y + self.h;
    }
};

pub const Axis = enum {
    /// Children side by side: the split bar is vertical.
    horizontal,
    /// Children stacked: the split bar is horizontal.
    vertical,
};

pub const Size = struct { w: f32, h: f32 };

pub const NodeIndex = u16;

pub const max_tabs = 8;

pub const Node = union(enum) {
    split: Split,
    leaf: Leaf,

    pub const Split = struct {
        axis: Axis,
        /// Share of the first child in the space left by the bar, within (0, 1).
        ratio: f32,
        first: NodeIndex,
        second: NodeIndex,
    };

    /// Tab group: `panels` are panel identifiers of the application.
    pub const Leaf = struct {
        panels: [max_tabs]u8 = undefined,
        panel_count: u8 = 0,
        active: u8 = 0,
        /// Smallest size the group can be given.
        min: Size = .{ .w = 120, .h = 80 },

        pub fn init(panels: []const u8) Leaf {
            var leaf: Leaf = .{ .panel_count = @intCast(panels.len) };
            @memcpy(leaf.panels[0..panels.len], panels);
            return leaf;
        }

        pub fn activePanel(self: Leaf) ?u8 {
            if (self.panel_count == 0) return null;
            return self.panels[@min(self.active, self.panel_count - 1)];
        }
    };
};

pub const Tree = struct {
    nodes: std.ArrayList(Node) = .empty,
    root: NodeIndex = 0,
    /// Thickness of the gap between siblings, where the bar is drawn.
    bar: f32 = 6,

    pub fn deinit(self: *Tree, gpa: std.mem.Allocator) void {
        self.nodes.deinit(gpa);
    }

    pub fn addLeaf(self: *Tree, gpa: std.mem.Allocator, leaf: Node.Leaf) !NodeIndex {
        try self.nodes.append(gpa, .{ .leaf = leaf });
        return @intCast(self.nodes.items.len - 1);
    }

    pub fn addSplit(self: *Tree, gpa: std.mem.Allocator, axis: Axis, ratio: f32, first: NodeIndex, second: NodeIndex) !NodeIndex {
        try self.nodes.append(gpa, .{ .split = .{ .axis = axis, .ratio = ratio, .first = first, .second = second } });
        return @intCast(self.nodes.items.len - 1);
    }

    /// Smallest size of the subtree: sizes add up along the split axis (plus
    /// the bar) and the largest minimum holds across it.
    pub fn minSize(self: *const Tree, index: NodeIndex) Size {
        switch (self.nodes.items[index]) {
            .leaf => |leaf| return leaf.min,
            .split => |split| {
                const first = self.minSize(split.first);
                const second = self.minSize(split.second);
                return switch (split.axis) {
                    .horizontal => .{ .w = first.w + self.bar + second.w, .h = @max(first.h, second.h) },
                    .vertical => .{ .w = @max(first.w, second.w), .h = first.h + self.bar + second.h },
                };
            },
        }
    }

    /// Rectangles of every node (`rects` has one entry per node) for `area`.
    /// Under a window smaller than the minimum sizes, the leaves overflow
    /// the area rather than shrink below their minimum.
    pub fn solve(self: *const Tree, area: Rect, rects: []Rect) void {
        std.debug.assert(rects.len >= self.nodes.items.len);
        self.solveNode(self.root, area, rects);
    }

    fn solveNode(self: *const Tree, index: NodeIndex, area: Rect, rects: []Rect) void {
        rects[index] = area;
        const split = switch (self.nodes.items[index]) {
            .leaf => return,
            .split => |split| split,
        };
        const first_rect, const second_rect = self.childRects(split, area);
        self.solveNode(split.first, first_rect, rects);
        self.solveNode(split.second, second_rect, rects);
    }

    /// Rectangles of the two children of `split` laid in `area`: the ratio
    /// applied to the space left by the bar, clamped to the minimum sizes.
    fn childRects(self: *const Tree, split: Node.Split, area: Rect) struct { Rect, Rect } {
        const first_min = self.minSize(split.first);
        const second_min = self.minSize(split.second);
        const horizontal = split.axis == .horizontal;
        const total = if (horizontal) area.w else area.h;
        const min_first = if (horizontal) first_min.w else first_min.h;
        const min_second = if (horizontal) second_min.w else second_min.h;
        const free = total - self.bar;
        const wanted = free * split.ratio;
        // Minimums win over the ratio; when they cannot both hold the first child keeps its minimum.
        const size_first = if (free <= min_first + min_second) min_first else std.math.clamp(wanted, min_first, free - min_second);
        const size_second = @max(free - size_first, min_second);
        if (horizontal) return .{
            .{ .x = area.x, .y = area.y, .w = size_first, .h = area.h },
            .{ .x = area.x + size_first + self.bar, .y = area.y, .w = size_second, .h = area.h },
        };
        return .{
            .{ .x = area.x, .y = area.y, .w = area.w, .h = size_first },
            .{ .x = area.x, .y = area.y + size_first + self.bar, .w = area.w, .h = size_second },
        };
    }

    /// The gap between the children of the split `index`, given its solved rectangles.
    pub fn barRect(self: *const Tree, index: NodeIndex, rects: []const Rect) Rect {
        const split = self.nodes.items[index].split;
        const first = rects[split.first];
        return switch (split.axis) {
            .horizontal => .{ .x = first.x + first.w, .y = first.y, .w = self.bar, .h = first.h },
            .vertical => .{ .x = first.x, .y = first.y + first.h, .w = first.w, .h = self.bar },
        };
    }

    /// Moves the bar of the split `index` to the pointer coordinate `pointer`
    /// (x for a horizontal split, y for a vertical one, window coordinates),
    /// keeping both sides above their minimum. `rects` are the solved
    /// rectangles of the current frame.
    pub fn dragBar(self: *Tree, index: NodeIndex, pointer: f32, rects: []const Rect) void {
        const split = &self.nodes.items[index].split;
        const area = rects[index];
        const horizontal = split.axis == .horizontal;
        const origin = if (horizontal) area.x else area.y;
        const total = if (horizontal) area.w else area.h;
        const first_min = self.minSize(split.first);
        const second_min = self.minSize(split.second);
        const min_first = if (horizontal) first_min.w else first_min.h;
        const min_second = if (horizontal) second_min.w else second_min.h;
        const free = total - self.bar;
        if (free <= min_first + min_second) return;
        // The pointer holds the middle of the bar.
        const size_first = std.math.clamp(pointer - origin - self.bar / 2, min_first, free - min_second);
        split.ratio = size_first / free;
    }

    /// Index of the leaf holding `panel`, if any.
    pub fn findPanel(self: *const Tree, panel: u8) ?NodeIndex {
        for (self.nodes.items, 0..) |node, i| switch (node) {
            .leaf => |leaf| for (leaf.panels[0..leaf.panel_count]) |id| {
                if (id == panel) return @intCast(i);
            },
            .split => {},
        };
        return null;
    }

    fn findParent(self: *const Tree, index: NodeIndex) ?NodeIndex {
        for (self.nodes.items, 0..) |node, i| switch (node) {
            .split => |split| if (split.first == index or split.second == index) return @intCast(i),
            .leaf => {},
        };
        return null;
    }

    /// Takes `panel` out of its tab group. An emptied group disappears and its
    /// sibling takes the space of the parent split; the last group of the tree
    /// stays, empty. Returns the leaf the panel sat in (index valid before the
    /// call only) or null when the panel was not in the tree.
    pub fn removePanel(self: *Tree, gpa: std.mem.Allocator, panel: u8) !?NodeIndex {
        const index = self.findPanel(panel) orelse return null;
        const leaf = &self.nodes.items[index].leaf;
        const position = std.mem.indexOfScalar(u8, leaf.panels[0..leaf.panel_count], panel).?;
        std.mem.copyForwards(u8, leaf.panels[position .. leaf.panel_count - 1], leaf.panels[position + 1 .. leaf.panel_count]);
        leaf.panel_count -= 1;
        if (position < leaf.active) leaf.active -= 1;
        if (leaf.panel_count > 0) {
            leaf.active = @min(leaf.active, leaf.panel_count - 1);
            return index;
        }
        leaf.active = 0;
        const parent_index = self.findParent(index) orelse return index;
        const parent = self.nodes.items[parent_index].split;
        const sibling = if (parent.first == index) parent.second else parent.first;
        if (self.findParent(parent_index)) |grand_index| {
            const grand = &self.nodes.items[grand_index].split;
            if (grand.first == parent_index) grand.first = sibling else grand.second = sibling;
        } else self.root = sibling;
        try self.compact(gpa);
        return index;
    }

    /// Puts `panel` at `target` and makes it the active tab of its group. A
    /// full tab group falls back to a new group along the bottom edge. Returns
    /// the leaf now holding the panel.
    pub fn insertPanel(self: *Tree, gpa: std.mem.Allocator, panel: u8, target: Target) !NodeIndex {
        switch (target) {
            .leaf => |index| {
                const leaf = &self.nodes.items[index].leaf;
                if (leaf.panel_count < max_tabs) {
                    leaf.panels[leaf.panel_count] = panel;
                    leaf.active = leaf.panel_count;
                    leaf.panel_count += 1;
                    return index;
                }
                return self.insertPanel(gpa, panel, .{ .edge = .bottom });
            },
            .edge => |edge| {
                const lone = try self.addLeaf(gpa, .init(&.{panel}));
                const old_root = self.root;
                const horizontal = edge == .left or edge == .right;
                const new_first = edge == .left or edge == .top;
                const ratio: f32 = if (new_first) 0.3 else 0.7;
                self.root = if (new_first)
                    try self.addSplit(gpa, if (horizontal) .horizontal else .vertical, ratio, lone, old_root)
                else
                    try self.addSplit(gpa, if (horizontal) .horizontal else .vertical, ratio, old_root, lone);
                return lone;
            },
        }
    }

    /// Rebuilds the node list from the root, dropping nodes no longer reachable.
    fn compact(self: *Tree, gpa: std.mem.Allocator) !void {
        var fresh: std.ArrayList(Node) = .empty;
        errdefer fresh.deinit(gpa);
        const root = try self.copyNode(gpa, &fresh, self.root);
        self.nodes.deinit(gpa);
        self.nodes = fresh;
        self.root = root;
    }

    fn copyNode(self: *const Tree, gpa: std.mem.Allocator, out: *std.ArrayList(Node), index: NodeIndex) !NodeIndex {
        const slot: NodeIndex = @intCast(out.items.len);
        try out.append(gpa, self.nodes.items[index]);
        switch (self.nodes.items[index]) {
            .leaf => {},
            .split => |split| {
                const first = try self.copyNode(gpa, out, split.first);
                const second = try self.copyNode(gpa, out, split.second);
                out.items[slot].split.first = first;
                out.items[slot].split.second = second;
            },
        }
        return slot;
    }
};

pub const Edge = enum { left, right, top, bottom };

/// Where `Tree.insertPanel` puts a panel.
pub const Target = union(enum) {
    /// Into an existing tab group.
    leaf: NodeIndex,
    /// Alone in a new group along an edge of the whole window.
    edge: Edge,
};

/// Default arrangement: source and console (with the call stack) on the left, plots on the right over a group of watches and signals.
pub const PanelIds = struct { source: u8, console: u8, plot: u8, watch: u8, locals: u8, registers: u8, signals: u8, stack: u8, breakpoints: u8, flow: u8, memory: u8, postmortem: u8, peripherals: u8, inputs: u8, board: u8, can: u8, system: u8 };

pub fn defaultTree(gpa: std.mem.Allocator, panels: PanelIds) !Tree {
    var tree: Tree = .{};
    errdefer tree.deinit(gpa);
    const source = try tree.addLeaf(gpa, .init(&.{panels.source}));
    const console = try tree.addLeaf(gpa, .init(&.{ panels.stack, panels.breakpoints, panels.flow, panels.memory, panels.postmortem, panels.peripherals, panels.console }));
    const left = try tree.addSplit(gpa, .vertical, 0.55, source, console);
    const plot = try tree.addLeaf(gpa, .init(&.{panels.plot}));
    const watch = try tree.addLeaf(gpa, .init(&.{ panels.watch, panels.locals, panels.registers, panels.signals, panels.inputs, panels.board, panels.can, panels.system }));
    const right = try tree.addSplit(gpa, .vertical, 0.6, plot, watch);
    tree.root = try tree.addSplit(gpa, .horizontal, 0.5, left, right);
    return tree;
}

const testing = std.testing;

fn testTree() !Tree {
    return defaultTree(testing.allocator, .{ .source = 0, .console = 1, .plot = 2, .watch = 3, .locals = 5, .registers = 6, .signals = 4, .stack = 7, .breakpoints = 8, .flow = 9, .memory = 10, .postmortem = 11, .peripherals = 12, .inputs = 13, .board = 14, .can = 15, .system = 16 });
}

fn expectTiled(tree: *const Tree, rects: []const Rect, area: Rect) !void {
    // Siblings never overlap and a split's children plus its bar fill the split.
    for (tree.nodes.items, 0..) |node, i| {
        const split = switch (node) {
            .leaf => continue,
            .split => |split| split,
        };
        const parent = rects[i];
        const a = rects[split.first];
        const b = rects[split.second];
        switch (split.axis) {
            .horizontal => {
                try testing.expectApproxEqAbs(parent.x, a.x, 0.01);
                try testing.expectApproxEqAbs(a.x + a.w + tree.bar, b.x, 0.01);
                try testing.expectApproxEqAbs(parent.x + parent.w, b.x + b.w, 0.01);
            },
            .vertical => {
                try testing.expectApproxEqAbs(parent.y, a.y, 0.01);
                try testing.expectApproxEqAbs(a.y + a.h + tree.bar, b.y, 0.01);
                try testing.expectApproxEqAbs(parent.y + parent.h, b.y + b.h, 0.01);
            },
        }
    }
    try testing.expectEqual(area, rects[tree.root]);
}

test "solve tiles the window" {
    var tree = try testTree();
    defer tree.deinit(testing.allocator);
    var rects: [16]Rect = undefined;
    const area: Rect = .{ .x = 0, .y = 30, .w = 1280, .h = 740 };
    tree.solve(area, &rects);
    try expectTiled(&tree, &rects, area);
}

test "resize keeps ratios" {
    var tree = try testTree();
    defer tree.deinit(testing.allocator);
    var rects: [16]Rect = undefined;
    tree.solve(.{ .x = 0, .y = 0, .w = 1000, .h = 800 }, &rects);
    const split = tree.nodes.items[tree.root].split;
    const before = rects[split.first].w / (1000 - tree.bar);
    tree.solve(.{ .x = 0, .y = 0, .w = 1800, .h = 500 }, &rects);
    try testing.expectApproxEqAbs(before, rects[split.first].w / (1800 - tree.bar), 0.001);
    try expectTiled(&tree, &rects, .{ .x = 0, .y = 0, .w = 1800, .h = 500 });
}

test "drag follows the pointer" {
    var tree = try testTree();
    defer tree.deinit(testing.allocator);
    var rects: [16]Rect = undefined;
    const area: Rect = .{ .x = 0, .y = 0, .w = 1000, .h = 800 };
    tree.solve(area, &rects);
    tree.dragBar(tree.root, 300, &rects);
    tree.solve(area, &rects);
    const bar = tree.barRect(tree.root, &rects);
    try testing.expectApproxEqAbs(300, bar.x + bar.w / 2, 0.01);
}

test "drag stops at minimum sizes" {
    var tree = try testTree();
    defer tree.deinit(testing.allocator);
    var rects: [16]Rect = undefined;
    const area: Rect = .{ .x = 0, .y = 0, .w = 1000, .h = 800 };
    tree.solve(area, &rects);
    const split = tree.nodes.items[tree.root].split;
    const first_min = tree.minSize(split.first).w;
    tree.dragBar(tree.root, -500, &rects);
    tree.solve(area, &rects);
    try testing.expectApproxEqAbs(first_min, rects[split.first].w, 0.01);
    tree.dragBar(tree.root, 5000, &rects);
    tree.solve(area, &rects);
    try testing.expectApproxEqAbs(tree.minSize(split.second).w, rects[split.second].w, 0.01);
}

test "small window overflows at minimum sizes" {
    var tree = try testTree();
    defer tree.deinit(testing.allocator);
    var rects: [16]Rect = undefined;
    tree.solve(.{ .x = 0, .y = 0, .w = 100, .h = 100 }, &rects);
    for (tree.nodes.items, 0..) |node, i| switch (node) {
        .leaf => |leaf| {
            try testing.expect(rects[i].w >= leaf.min.w - 0.01);
            try testing.expect(rects[i].h >= leaf.min.h - 0.01);
        },
        .split => {},
    };
}

test "minimum size adds up along the axis" {
    var tree = try testTree();
    defer tree.deinit(testing.allocator);
    const min = tree.minSize(tree.root);
    try testing.expectApproxEqAbs(120 + tree.bar + 120, min.w, 0.01);
    try testing.expectApproxEqAbs(80 + tree.bar + 80, min.h, 0.01);
}

test "removing the last panel of a group collapses its split" {
    var tree = try testTree();
    defer tree.deinit(testing.allocator);
    const before = tree.nodes.items.len;
    _ = try tree.removePanel(testing.allocator, 2); // plot: alone in its group
    try testing.expectEqual(before - 2, tree.nodes.items.len);
    try testing.expectEqual(@as(?NodeIndex, null), tree.findPanel(2));
    var rects: [16]Rect = undefined;
    const area: Rect = .{ .x = 0, .y = 0, .w = 1000, .h = 800 };
    tree.solve(area, &rects);
    try expectTiled(&tree, &rects, area);
    // Every other panel is still in the tree.
    for ([_]u8{ 0, 1, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 }) |panel| try testing.expect(tree.findPanel(panel) != null);
}

test "removing a tab keeps the group and the active tab" {
    var tree = try testTree();
    defer tree.deinit(testing.allocator);
    const index = tree.findPanel(3).?;
    tree.nodes.items[index].leaf.active = 2;
    _ = try tree.removePanel(testing.allocator, 3);
    const leaf = tree.nodes.items[tree.findPanel(5).?].leaf;
    try testing.expectEqual(@as(u8, 7), leaf.panel_count);
    try testing.expectEqual(@as(u8, 1), leaf.active);
    try testing.expectEqual(@as(?NodeIndex, null), try tree.removePanel(testing.allocator, 3));
}

test "the last group of the tree stays empty" {
    var tree: Tree = .{};
    defer tree.deinit(testing.allocator);
    tree.root = try tree.addLeaf(testing.allocator, .init(&.{0}));
    _ = try tree.removePanel(testing.allocator, 0);
    try testing.expectEqual(@as(usize, 1), tree.nodes.items.len);
    try testing.expectEqual(@as(u8, 0), tree.nodes.items[0].leaf.panel_count);
    _ = try tree.insertPanel(testing.allocator, 0, .{ .leaf = 0 });
    try testing.expectEqual(@as(?NodeIndex, 0), tree.findPanel(0));
}

test "insert into a group or along an edge" {
    var tree = try testTree();
    defer tree.deinit(testing.allocator);
    _ = try tree.removePanel(testing.allocator, 2);
    const group = tree.findPanel(3).?;
    _ = try tree.insertPanel(testing.allocator, 2, .{ .leaf = group });
    const leaf = tree.nodes.items[tree.findPanel(2).?].leaf;
    try testing.expectEqual(@as(u8, 2), leaf.activePanel().?);
    _ = try tree.removePanel(testing.allocator, 2);
    _ = try tree.insertPanel(testing.allocator, 2, .{ .edge = .right });
    var rects: [16]Rect = undefined;
    const area: Rect = .{ .x = 0, .y = 0, .w = 1000, .h = 800 };
    tree.solve(area, &rects);
    try expectTiled(&tree, &rects, area);
    try testing.expect(rects[tree.findPanel(2).?].x > 500);
}

test "a full group falls back to an edge" {
    var tree = try testTree();
    defer tree.deinit(testing.allocator);
    const group = tree.findPanel(1).?; // 7 tabs
    _ = try tree.removePanel(testing.allocator, 2);
    _ = try tree.insertPanel(testing.allocator, 2, .{ .leaf = tree.findPanel(1).? });
    _ = try tree.removePanel(testing.allocator, 3);
    const full = tree.findPanel(1).?;
    try testing.expectEqual(@as(u8, 8), tree.nodes.items[full].leaf.panel_count);
    _ = try tree.insertPanel(testing.allocator, 3, .{ .leaf = full });
    try testing.expect(tree.findPanel(3).? != full);
    _ = group;
}
