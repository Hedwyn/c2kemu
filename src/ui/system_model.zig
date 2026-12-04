//! Data and layout of the System panel: the `c2k/system/graph` answer (connectors on the chip, blocks around it,
//! wires) and where each of them is drawn. Placement is deterministic: connectors keep the order of the files on
//! their edge, blocks stack on the edge of the connectors they are wired to, wires are orthogonal polylines. Kept
//! apart from the panel so it is unit tested without a window.
//!
//! @date: 04.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;

pub const ConnectorKind = enum { adc, dac, gpio, pwm, bus, system };
pub const NodeKind = enum { stimulus, plugin, bus, master, parts, reset };
pub const Direction = enum { to_chip, from_chip, both };

pub const Fact = struct { key: []const u8, value: []const u8 };

pub const Connector = struct {
    key: []const u8,
    label: []const u8,
    kind: ConnectorKind,
    facts: []const Fact = &.{},
};

/// What a plugin computes (from its manifest): the connectors of its inputs feed those of its outputs.
pub const Flow = struct {
    label: []const u8 = "",
    from: []const u32 = &.{},
    to: []const u32 = &.{},
};

pub const Node = struct {
    kind: NodeKind,
    title: []const u8,
    facts: []const Fact = &.{},
    /// From the manifest of a plugin, all optional.
    display_name: ?[]const u8 = null,
    class: ?[]const u8 = null,
    description: ?[]const u8 = null,
    flows: []const Flow = &.{},

    /// What the block is called: the manifest's name, else the title.
    pub fn name(self: Node) []const u8 {
        return self.display_name orelse self.title;
    }
};

pub const Wire = struct { node: u32, connector: u32, direction: Direction };

/// The answer of the emulator.
pub const Graph = struct {
    chip: struct { name: []const u8 = "", facts: []const Fact = &.{} } = .{},
    connectors: []const Connector = &.{},
    nodes: []const Node = &.{},
    wires: []const Wire = &.{},

    pub fn isEmpty(self: Graph) bool {
        return self.connectors.len == 0;
    }
};

/// A graph and what holds its text.
pub const Loaded = json.Parsed(Graph);

/// Parses a `c2k/system/graph` body; null when it is not one. Strings are copied: the caller frees `body`
/// while the graph lives on (by default a string without escapes would point into `body`).
pub fn parse(gpa: std.mem.Allocator, body: []const u8) ?Loaded {
    return json.parseFromSlice(Graph, gpa, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
}

pub const Edge = enum { left, right, top, bottom };

/// Edge a connector sits on: analog and DAC left, GPIO top, PWM and system bottom, buses right.
pub fn edgeOf(kind: ConnectorKind) Edge {
    return switch (kind) {
        .adc, .dac => .left,
        .gpio => .top,
        .pwm, .system => .bottom,
        .bus => .right,
    };
}

/// The sample-stream signal behind a connector, null when it has none: `gpio.GPIO8`, `dac.DACA` and `epwm1.A`
/// are signals of the run; analog pins, bus ports and system pins are not.
pub fn signalOf(connector: Connector) ?struct { scope: []const u8, name: []const u8 } {
    switch (connector.kind) {
        .adc, .bus, .system => return null,
        .gpio, .dac, .pwm => {
            const dot = std.mem.indexOfScalar(u8, connector.key, '.') orelse return null;
            return .{ .scope = connector.key[0..dot], .name = connector.key[dot + 1 ..] };
        },
    }
}

pub const Point = struct { x: f32, y: f32 };

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Rect, point: Point) bool {
        return point.x >= self.x and point.x <= self.x + self.w and point.y >= self.y and point.y <= self.y + self.h;
    }

    fn centre(self: Rect) Point {
        return .{ .x = self.x + self.w / 2, .y = self.y + self.h / 2 };
    }
};

pub const connector_size: f32 = 14;
/// Distance between connectors of the left and right edges.
pub const connector_pitch: f32 = 24;
/// Distance between connectors of the top and bottom edges: wider, their labels are horizontal.
pub const horizontal_pitch: f32 = 64;
pub const block_width: f32 = 220;
pub const line_height: f32 = 16;
pub const block_padding: f32 = 8;
/// Fact lines a block shows; the inspector has all of them.
pub const max_block_lines = 4;
const gap: f32 = 90;
const block_gap: f32 = 14;
const min_chip_side: f32 = 220;
const chip_margin: f32 = 24;

/// Fact lines a block shows under its title. A bus shows none: its configuration is for the inspector.
pub fn shownLines(node: Node) usize {
    return if (node.kind == .bus) 0 else @min(node.facts.len, max_block_lines);
}

pub fn blockHeight(node: Node) f32 {
    const lines: f32 = @floatFromInt(shownLines(node));
    return block_padding * 2 + line_height * (1 + lines);
}

/// Where everything of a graph is, in diagram units (the panel scales and pans them).
pub const Placement = struct {
    chip: Rect,
    connector_edges: []Edge,
    /// The square of each connector, outside the chip.
    connector_rects: []Rect,
    node_rects: []Rect,
    /// Four points per wire: block, two bends, connector.
    wire_points: [][4]Point,
    bounds: Rect,

    pub fn deinit(self: Placement, gpa: std.mem.Allocator) void {
        gpa.free(self.connector_edges);
        gpa.free(self.connector_rects);
        gpa.free(self.node_rects);
        gpa.free(self.wire_points);
    }
};

pub const Hit = union(enum) {
    connector: u32,
    node: u32,
    chip,
};

/// The point of a connector on the chip side, where the arrows of a flow start and end.
pub fn inner(rect: Rect, edge: Edge) Point {
    const depth: f32 = connector_size + 8;
    const middle = rect.centre();
    return switch (edge) {
        .left => .{ .x = rect.x + rect.w + depth, .y = middle.y },
        .right => .{ .x = rect.x - depth, .y = middle.y },
        .top => .{ .x = middle.x, .y = rect.y + rect.h + depth },
        .bottom => .{ .x = middle.x, .y = rect.y - depth },
    };
}

/// The point of a connector a wire ends on: the outer middle of its square.
fn tip(rect: Rect, edge: Edge) Point {
    return switch (edge) {
        .left => .{ .x = rect.x, .y = rect.y + rect.h / 2 },
        .right => .{ .x = rect.x + rect.w, .y = rect.y + rect.h / 2 },
        .top => .{ .x = rect.x + rect.w / 2, .y = rect.y },
        .bottom => .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h },
    };
}

pub fn place(gpa: std.mem.Allocator, graph: Graph) std.mem.Allocator.Error!Placement {
    const edges = try gpa.alloc(Edge, graph.connectors.len);
    errdefer gpa.free(edges);
    var counts: [4]usize = @splat(0);
    for (graph.connectors, edges) |connector, *edge| {
        edge.* = edgeOf(connector.kind);
        counts[@intFromEnum(edge.*)] += 1;
    }
    const side = struct {
        fn length(count: usize, pitch: f32) f32 {
            return @as(f32, @floatFromInt(count)) * pitch + chip_margin * 2;
        }
    };
    const chip_h = @max(min_chip_side, side.length(@max(counts[@intFromEnum(Edge.left)], counts[@intFromEnum(Edge.right)]), connector_pitch));
    const chip_w = @max(min_chip_side, side.length(@max(counts[@intFromEnum(Edge.top)], counts[@intFromEnum(Edge.bottom)]), horizontal_pitch));
    const chip: Rect = .{ .x = 0, .y = 0, .w = chip_w, .h = chip_h };

    // Connectors along their edge, centred on it, in the order of the files.
    const connector_rects = try gpa.alloc(Rect, graph.connectors.len);
    errdefer gpa.free(connector_rects);
    var seen: [4]usize = @splat(0);
    for (edges, connector_rects) |edge, *rect| {
        const index = seen[@intFromEnum(edge)];
        seen[@intFromEnum(edge)] += 1;
        const count: f32 = @floatFromInt(counts[@intFromEnum(edge)]);
        const pitch: f32 = if (edge == .left or edge == .right) connector_pitch else horizontal_pitch;
        const along = @as(f32, @floatFromInt(index)) * pitch - (count - 1) * pitch / 2;
        const half = connector_size / 2;
        rect.* = switch (edge) {
            .left => .{ .x = chip.x - connector_size, .y = chip.y + chip_h / 2 + along - half, .w = connector_size, .h = connector_size },
            .right => .{ .x = chip.x + chip_w, .y = chip.y + chip_h / 2 + along - half, .w = connector_size, .h = connector_size },
            .top => .{ .x = chip.x + chip_w / 2 + along - half, .y = chip.y - connector_size, .w = connector_size, .h = connector_size },
            .bottom => .{ .x = chip.x + chip_w / 2 + along - half, .y = chip.y + chip_h, .w = connector_size, .h = connector_size },
        };
    }

    // A block goes on the edge of the first connector it is wired to; one without a wire goes right.
    const node_edges = try gpa.alloc(Edge, graph.nodes.len);
    defer gpa.free(node_edges);
    @memset(node_edges, .right);
    const assigned = try gpa.alloc(bool, graph.nodes.len);
    defer gpa.free(assigned);
    @memset(assigned, false);
    for (graph.wires) |wire| {
        if (assigned[wire.node]) continue;
        assigned[wire.node] = true;
        node_edges[wire.node] = edges[wire.connector];
    }

    const node_rects = try gpa.alloc(Rect, graph.nodes.len);
    errdefer gpa.free(node_rects);
    for ([_]Edge{ .left, .right, .top, .bottom }) |edge| {
        var total: f32 = 0;
        var members: usize = 0;
        for (graph.nodes, node_edges) |node, node_edge| {
            if (node_edge != edge) continue;
            total += if (edge == .top or edge == .bottom) block_width else blockHeight(node);
            members += 1;
        }
        if (members == 0) continue;
        total += block_gap * @as(f32, @floatFromInt(members - 1));
        var cursor: f32 = -total / 2;
        for (graph.nodes, node_edges, node_rects) |node, node_edge, *rect| {
            if (node_edge != edge) continue;
            const height = blockHeight(node);
            switch (edge) {
                .left, .right => {
                    const x = if (edge == .left) chip.x - connector_size - gap - block_width else chip.x + chip_w + connector_size + gap;
                    rect.* = .{ .x = x, .y = chip.y + chip_h / 2 + cursor, .w = block_width, .h = height };
                    cursor += height + block_gap;
                },
                .top, .bottom => {
                    // Blocks of a row share the height of the tallest, so that rows stay level.
                    const y = if (edge == .top) chip.y - connector_size - gap - height else chip.y + chip_h + connector_size + gap;
                    rect.* = .{ .x = chip.x + chip_w / 2 + cursor, .y = y, .w = block_width, .h = height };
                    cursor += block_width + block_gap;
                },
            }
        }
    }

    const wire_points = try gpa.alloc([4]Point, graph.wires.len);
    errdefer gpa.free(wire_points);
    // Wires of one block use their own lane for the bend, so that they do not overlap.
    const lanes = try gpa.alloc(u32, graph.nodes.len);
    defer gpa.free(lanes);
    @memset(lanes, 0);
    for (graph.wires, wire_points) |wire, *points| {
        const block = node_rects[wire.node];
        const edge = edges[wire.connector];
        const end = tip(connector_rects[wire.connector], edge);
        const lane: f32 = @floatFromInt(lanes[wire.node]);
        lanes[wire.node] += 1;
        const centre = block.centre();
        switch (edge) {
            .left, .right => {
                const start_x = if (edge == .left) block.x + block.w else block.x;
                const start: Point = .{ .x = start_x, .y = centre.y };
                const bend_x = (start_x + end.x) / 2 + (lane - 1) * 6;
                points.* = .{ start, .{ .x = bend_x, .y = start.y }, .{ .x = bend_x, .y = end.y }, end };
            },
            .top, .bottom => {
                const start_y = if (edge == .top) block.y + block.h else block.y;
                const start: Point = .{ .x = centre.x, .y = start_y };
                const bend_y = (start_y + end.y) / 2 + (lane - 1) * 6;
                points.* = .{ start, .{ .x = start.x, .y = bend_y }, .{ .x = end.x, .y = bend_y }, end };
            },
        }
    }

    var minimum: Point = .{ .x = chip.x, .y = chip.y };
    var maximum: Point = .{ .x = chip.x + chip_w, .y = chip.y + chip_h };
    for (connector_rects) |rect| {
        minimum = .{ .x = @min(minimum.x, rect.x), .y = @min(minimum.y, rect.y) };
        maximum = .{ .x = @max(maximum.x, rect.x + rect.w), .y = @max(maximum.y, rect.y + rect.h) };
    }
    for (node_rects) |rect| {
        minimum = .{ .x = @min(minimum.x, rect.x), .y = @min(minimum.y, rect.y) };
        maximum = .{ .x = @max(maximum.x, rect.x + rect.w), .y = @max(maximum.y, rect.y + rect.h) };
    }
    return .{
        .chip = chip,
        .connector_edges = edges,
        .connector_rects = connector_rects,
        .node_rects = node_rects,
        .wire_points = wire_points,
        .bounds = .{ .x = minimum.x, .y = minimum.y, .w = maximum.x - minimum.x, .h = maximum.y - minimum.y },
    };
}

/// What is under `point` (diagram units): connectors first, then blocks, then the chip.
pub fn hit(placement: Placement, point: Point) ?Hit {
    for (placement.connector_rects, 0..) |rect, index| {
        if (rect.contains(point)) return .{ .connector = @intCast(index) };
    }
    for (placement.node_rects, 0..) |rect, index| {
        if (rect.contains(point)) return .{ .node = @intCast(index) };
    }
    if (placement.chip.contains(point)) return .chip;
    return null;
}

/// Scale and offset that fit `bounds` in a panel of `width` by `height` pixels, with a margin.
pub const View = struct {
    scale: f32 = 1,
    /// Screen position of the diagram origin, relative to the panel.
    offset: Point = .{ .x = 0, .y = 0 },

    pub fn fit(bounds: Rect, width: f32, height: f32) View {
        const margin: f32 = 24;
        const usable_w = @max(width - 2 * margin, 1);
        const usable_h = @max(height - 2 * margin, 1);
        const scale = @min(@min(usable_w / @max(bounds.w, 1), usable_h / @max(bounds.h, 1)), 2);
        return .{
            .scale = scale,
            .offset = .{
                .x = (width - bounds.w * scale) / 2 - bounds.x * scale,
                .y = (height - bounds.h * scale) / 2 - bounds.y * scale,
            },
        };
    }

    pub fn toScreen(self: View, point: Point) Point {
        return .{ .x = point.x * self.scale + self.offset.x, .y = point.y * self.scale + self.offset.y };
    }

    pub fn toDiagram(self: View, point: Point) Point {
        return .{ .x = (point.x - self.offset.x) / self.scale, .y = (point.y - self.offset.y) / self.scale };
    }

    /// Zooms by `factor` keeping the diagram point under the screen point `anchor`.
    pub fn zoom(self: *View, anchor: Point, factor: f32) void {
        const before = self.toDiagram(anchor);
        self.scale = std.math.clamp(self.scale * factor, 0.1, 8);
        self.offset = .{ .x = anchor.x - before.x * self.scale, .y = anchor.y - before.y * self.scale };
    }
};

const testing = std.testing;

const sample =
    \\{"chip":{"name":"F280049","facts":[{"key":"Crystal","value":"20 MHz"}]},
    \\"connectors":[
    \\{"key":"analog.A2/B6","label":"A2/B6","kind":"adc","facts":[]},
    \\{"key":"analog.A3","label":"A3","kind":"adc","facts":[]},
    \\{"key":"gpio.GPIO0","label":"GPIO0","kind":"gpio","facts":[]},
    \\{"key":"gpio.GPIO2","label":"GPIO2","kind":"gpio","facts":[]},
    \\{"key":"bus.I2CA","label":"I2CA","kind":"bus","facts":[]}],
    \\"nodes":[
    \\{"kind":"plugin","title":"buck_plant","facts":[{"key":"Model","value":"buck_plant"}]},
    \\{"kind":"stimulus","title":"Analog stimuli","facts":[]},
    \\{"kind":"plugin","title":"eeprom_24xx","facts":[]}],
    \\"wires":[
    \\{"node":0,"connector":0,"direction":"to_chip"},
    \\{"node":0,"connector":1,"direction":"to_chip"},
    \\{"node":0,"connector":2,"direction":"from_chip"},
    \\{"node":1,"connector":1,"direction":"to_chip"},
    \\{"node":2,"connector":4,"direction":"both"}]}
;

test "parse the answer of the emulator" {
    const loaded = parse(testing.allocator, sample).?;
    defer loaded.deinit();
    try testing.expectEqualStrings("F280049", loaded.value.chip.name);
    try testing.expectEqual(@as(usize, 5), loaded.value.connectors.len);
    try testing.expectEqual(ConnectorKind.bus, loaded.value.connectors[4].kind);
    try testing.expectEqual(Direction.both, loaded.value.wires[4].direction);
    try testing.expect(parse(testing.allocator, "[]") == null);
}

test "connectors sit on the edge of their kind, in file order, outside the chip" {
    const loaded = parse(testing.allocator, sample).?;
    defer loaded.deinit();
    const placement = try place(testing.allocator, loaded.value);
    defer placement.deinit(testing.allocator);
    const rects = placement.connector_rects;
    try testing.expectEqual(Edge.left, placement.connector_edges[0]);
    try testing.expectEqual(Edge.top, placement.connector_edges[2]);
    try testing.expectEqual(Edge.right, placement.connector_edges[4]);
    // Left edge: A2/B6 above A3, both outside the chip on its left.
    try testing.expect(rects[0].y < rects[1].y);
    try testing.expect(rects[0].x + rects[0].w <= placement.chip.x);
    // Top edge: GPIO0 before GPIO2.
    try testing.expect(rects[2].x < rects[3].x);
    try testing.expect(rects[2].y + rects[2].h <= placement.chip.y);
    try testing.expect(rects[4].x >= placement.chip.x + placement.chip.w);
}

test "blocks sit on the edge of their first wire and never overlap" {
    const loaded = parse(testing.allocator, sample).?;
    defer loaded.deinit();
    const placement = try place(testing.allocator, loaded.value);
    defer placement.deinit(testing.allocator);
    const blocks = placement.node_rects;
    // buck_plant is wired first to A2/B6 (left); the stimulus block to A3 (left); the EEPROM to I2CA (right).
    try testing.expect(blocks[0].x + blocks[0].w < placement.chip.x);
    try testing.expect(blocks[1].x + blocks[1].w < placement.chip.x);
    try testing.expect(blocks[2].x > placement.chip.x + placement.chip.w);
    try testing.expect(blocks[0].y + blocks[0].h <= blocks[1].y or blocks[1].y + blocks[1].h <= blocks[0].y);
    for (blocks) |rect| {
        try testing.expect(rect.x >= placement.bounds.x and rect.x + rect.w <= placement.bounds.x + placement.bounds.w + 0.01);
    }
}

test "wires are orthogonal and join the block to the connector" {
    const loaded = parse(testing.allocator, sample).?;
    defer loaded.deinit();
    const placement = try place(testing.allocator, loaded.value);
    defer placement.deinit(testing.allocator);
    for (placement.wire_points, loaded.value.wires) |points, wire| {
        for (0..3) |i| {
            const horizontal = points[i].y == points[i + 1].y;
            const vertical = points[i].x == points[i + 1].x;
            try testing.expect(horizontal or vertical);
        }
        try testing.expect(placement.node_rects[wire.node].contains(points[0]) or
            @abs(points[0].x - placement.node_rects[wire.node].x) <= 0.01 or
            @abs(points[0].x - placement.node_rects[wire.node].x - block_width) <= 0.01);
        const connector = placement.connector_rects[wire.connector];
        const end = points[3];
        try testing.expect(end.x >= connector.x - 0.01 and end.x <= connector.x + connector.w + 0.01);
        try testing.expect(end.y >= connector.y - 0.01 and end.y <= connector.y + connector.h + 0.01);
    }
}

test "a manifest names the block and gives flows between connectors" {
    const loaded = parse(testing.allocator,
        \\{"connectors":[{"key":"analog.A2/B6","label":"A2/B6","kind":"adc"},{"key":"gpio.GPIO0","label":"GPIO0","kind":"gpio"}],
        \\"nodes":[{"kind":"plugin","title":"buck_plant","display_name":"Buck converter","class":"plant","description":"d",
        \\"flows":[{"label":"gates to sense","from":[1],"to":[0]}]},{"kind":"plugin","title":"other"}],"wires":[]}
    ).?;
    defer loaded.deinit();
    const nodes = loaded.value.nodes;
    try testing.expectEqualStrings("Buck converter", nodes[0].name());
    try testing.expectEqualStrings("plant", nodes[0].class.?);
    try testing.expectEqual(@as(u32, 1), nodes[0].flows[0].from[0]);
    // A plugin without a manifest keeps its model name.
    try testing.expectEqualStrings("other", nodes[1].name());
    try testing.expectEqual(null, nodes[1].display_name);
    try testing.expectEqual(@as(usize, 0), nodes[1].flows.len);
}

test "flow arrows start and end inside the chip" {
    const loaded = parse(testing.allocator, sample).?;
    defer loaded.deinit();
    const placement = try place(testing.allocator, loaded.value);
    defer placement.deinit(testing.allocator);
    for (placement.connector_rects, placement.connector_edges) |rect, edge| {
        const point = inner(rect, edge);
        try testing.expect(placement.chip.contains(point));
    }
}

test "signals behind connectors" {
    const loaded = parse(testing.allocator, sample).?;
    defer loaded.deinit();
    try testing.expectEqual(null, signalOf(loaded.value.connectors[0]));
    const gpio = signalOf(loaded.value.connectors[2]).?;
    try testing.expectEqualStrings("gpio", gpio.scope);
    try testing.expectEqualStrings("GPIO0", gpio.name);
    const pwm = signalOf(.{ .key = "epwm1.A", .label = "epwm1.A", .kind = .pwm }).?;
    try testing.expectEqualStrings("epwm1", pwm.scope);
    try testing.expectEqualStrings("A", pwm.name);
    try testing.expectEqual(null, signalOf(loaded.value.connectors[4]));
}

test "hit testing finds connectors, then blocks" {
    const loaded = parse(testing.allocator, sample).?;
    defer loaded.deinit();
    const placement = try place(testing.allocator, loaded.value);
    defer placement.deinit(testing.allocator);
    const connector = placement.connector_rects[3].centre();
    try testing.expectEqual(@as(u32, 3), hit(placement, connector).?.connector);
    const block = placement.node_rects[2].centre();
    try testing.expectEqual(@as(u32, 2), hit(placement, block).?.node);
    try testing.expectEqual(null, hit(placement, .{ .x = -10_000, .y = 0 }));
    try testing.expectEqual(Hit.chip, hit(placement, placement.chip.centre()).?);
}

test "the view fits the diagram and zooms around the cursor" {
    const loaded = parse(testing.allocator, sample).?;
    defer loaded.deinit();
    const placement = try place(testing.allocator, loaded.value);
    defer placement.deinit(testing.allocator);
    var view = View.fit(placement.bounds, 800, 600);
    const corner = view.toScreen(.{ .x = placement.bounds.x, .y = placement.bounds.y });
    const far = view.toScreen(.{ .x = placement.bounds.x + placement.bounds.w, .y = placement.bounds.y + placement.bounds.h });
    try testing.expect(corner.x >= 0 and corner.y >= 0 and far.x <= 800 and far.y <= 600);
    const anchor: Point = .{ .x = 300, .y = 200 };
    const before = view.toDiagram(anchor);
    view.zoom(anchor, 1.5);
    const after = view.toDiagram(anchor);
    try testing.expectApproxEqAbs(before.x, after.x, 0.01);
    try testing.expectApproxEqAbs(before.y, after.y, 0.01);
}

test "an empty graph places nothing" {
    const placement = try place(testing.allocator, .{});
    defer placement.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), placement.node_rects.len);
}
