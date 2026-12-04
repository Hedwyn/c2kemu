//! System panel: the emulated device as a chip with what the board file and the UI file declare around it
//! (stimuli, plugin models, buses, the lockstep master, board parts, the reset script), wired to the chip
//! connectors. A diagram of the configuration, not of the hardware. Hovering an item shows its configuration and,
//! for connectors that are signals of the run, the live value; clicking pins the inspector. A connector that is a
//! signal can be dragged onto the Plot panel. Connector brightness follows the level of the signal.
//!
//! The graph comes from the emulator (`c2k/system/graph`); `system_model.zig` places it.
//!
//! @date: 04.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const zgui = @import("zgui");
const model = @import("system_model.zig");
const plot_panel = @import("plot_panel.zig");
const session_mod = @import("session.zig");
const theme = @import("theme.zig");

const Session = session_mod.Session;
const palette = theme.palette;

/// Mouse wheel movement of the frame, set by the application before drawing.
pub var wheel: f32 = 0;

fn abgr(hex: u24, alpha: f32) u32 {
    const a: u32 = @intFromFloat(std.math.clamp(alpha, 0, 1) * 255);
    return a << 24 | @as(u32, hex & 0xff) << 16 | @as(u32, (hex >> 8) & 0xff) << 8 | @as(u32, hex >> 16);
}

fn connectorColor(kind: model.ConnectorKind) u24 {
    return switch (kind) {
        .adc => 0x5aa0f0,
        .dac => 0xb48cf0,
        .gpio => 0x5ccf6a,
        .pwm => 0xf0a050,
        .bus => 0x4fb8a8,
        .system => 0x8b91a0,
    };
}

fn kindName(kind: model.ConnectorKind) []const u8 {
    return switch (kind) {
        .adc => "ADC input",
        .dac => "DAC output",
        .gpio => "GPIO",
        .pwm => "ePWM output",
        .bus => "Bus port",
        .system => "System",
    };
}

fn nodeColor(kind: model.NodeKind) u24 {
    return switch (kind) {
        .stimulus => 0x8b91a0,
        .plugin => 0xe0a458,
        .bus => 0x4fb8a8,
        .master => 0xb48cf0,
        .parts => 0x5ccf6a,
        .reset => 0xf87171,
    };
}

const inspector_width: f32 = 280;
const row_height: f32 = 18;

pub const Panel = struct {
    gpa: std.mem.Allocator,
    loaded: ?model.Loaded = null,
    placement: ?model.Placement = null,
    view: model.View = .{},
    /// The view has been fitted to the panel (again at a new run or a double click).
    fitted: bool = false,
    pinned: ?model.Hit = null,
    /// What the left button went down on, null for the background (which pans).
    press: ?model.Hit = null,
    pressed: bool = false,
    moved: bool = false,
    asked: bool = false,
    /// The emulator answered the request of the current run (with a graph, or a refusal).
    listed: bool = false,
    run_seen: u64 = std.math.maxInt(u64),
    tag: u32 = 0,
    answers: std.ArrayList(session_mod.Answer) = .empty,

    pub fn init(gpa: std.mem.Allocator) Panel {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Panel) void {
        self.clear();
        self.answers.deinit(self.gpa);
    }

    fn clear(self: *Panel) void {
        if (self.placement) |placed| placed.deinit(self.gpa);
        self.placement = null;
        if (self.loaded) |loaded| loaded.deinit();
        self.loaded = null;
        self.fitted = false;
        self.pinned = null;
        self.press = null;
    }

    /// Declared items the run has, for the availability rule.
    pub fn itemCount(self: *const Panel) u32 {
        const loaded = self.loaded orelse return 0;
        return @intCast(loaded.value.connectors.len);
    }

    /// Once per frame: the graph of a new run.
    pub fn pump(self: *Panel, session: *Session, snapshot: *const session_mod.Snapshot) void {
        self.answers.clearRetainingCapacity();
        session.takeAnswers(&self.answers, .{ .debug = .system });
        defer for (self.answers.items) |reply| session.freeAnswer(reply);
        var run: u64 = 0;
        {
            session.data.lock();
            defer session.data.unlock();
            run = session.data.run_generation;
        }
        if (run != self.run_seen) {
            self.run_seen = run;
            self.clear();
            self.asked = false;
            self.listed = false;
        }
        for (self.answers.items) |reply| {
            if (reply.tag != self.tag) continue;
            // A refusal (no board file, an emulator without the request) leaves the panel unavailable.
            self.listed = true;
            if (!reply.ok) continue;
            const loaded = model.parse(self.gpa, reply.text) orelse continue;
            self.placement = model.place(self.gpa, loaded.value) catch {
                loaded.deinit();
                continue;
            };
            self.loaded = loaded;
        }
        const linked = snapshot.state == .held or snapshot.state == .running;
        if (linked and !self.asked) {
            self.asked = true;
            self.tag = session_mod.debugTag(.system, 1);
            session.call("c2k/system/graph", null, self.tag);
        }
    }

    /// Value of the signal behind `connector` in the stream, subscribing to it; null without one or a sample.
    fn liveValue(session: *Session, connector: model.Connector) ?f64 {
        const signal = model.signalOf(connector) orelse return null;
        const id = signalId(session, signal.scope, signal.name) orelse return null;
        session.subscribe(id);
        session.data.lock();
        defer session.data.unlock();
        const history = if (id < session.data.histories.items.len) session.data.histories.items[id] else null;
        if (history) |kept| {
            if (kept.lastTime()) |last| if (kept.valueAt(last)) |value| return value;
        }
        return @floatFromInt(session.data.sources.items[id].initial);
    }

    fn signalId(session: *Session, scope: []const u8, name: []const u8) ?u16 {
        session.data.lock();
        defer session.data.unlock();
        for (session.data.sources.items) |source| {
            if (std.mem.eql(u8, source.scope, scope) and std.mem.eql(u8, source.name, name)) return source.id;
        }
        return null;
    }

    /// Brightness of a connector, 0 to 1: the level of GPIO and PWM, the voltage over 3.3 V for a DAC.
    fn brightness(connector: model.Connector, value: ?f64) f32 {
        const live = value orelse return 0.8;
        return switch (connector.kind) {
            .dac => @floatCast(std.math.clamp(live / 3.3e6, 0, 1)),
            else => if (live != 0) 1 else 0,
        };
    }

    pub fn draw(self: *Panel, session: *Session) void {
        const loaded = self.loaded orelse {
            zgui.textColored(palette.text_disabled, "No system view (no run, no board file, or nothing declared)", .{});
            return;
        };
        const graph = loaded.value;
        const placement = self.placement orelse return;
        const size = zgui.getContentRegionAvail();
        if (size[0] < 40 or size[1] < 40) return;
        const origin = zgui.getCursorScreenPos();
        if (!self.fitted) {
            self.view = model.View.fit(placement.bounds, size[0], size[1]);
            self.fitted = true;
        }
        _ = zgui.invisibleButton("##system", .{ .w = size[0], .h = size[1] });
        const hovered_canvas = zgui.isItemHovered(.{});
        const mouse = zgui.getMousePos();
        const local: model.Point = .{ .x = mouse[0] - origin[0], .y = mouse[1] - origin[1] };
        const under = if (hovered_canvas) model.hit(placement, self.view.toDiagram(local)) else null;
        self.interact(session, graph, local, hovered_canvas, under);

        const list = zgui.getWindowDrawList();
        list.pushClipRect(.{ .pmin = origin, .pmax = .{ origin[0] + size[0], origin[1] + size[1] }, .intersect_with_current = true });
        defer list.popClipRect();
        const shown = under orelse self.pinned;
        self.drawWires(list, graph, placement, origin, shown);
        self.drawChip(list, graph, placement, origin);
        for (graph.connectors, 0..) |connector, index| {
            const value = liveValue(session, connector);
            self.drawConnector(list, connector, placement, origin, @intCast(index), brightness(connector, value), shown);
        }
        for (graph.nodes, 0..) |node, index| self.drawNode(list, node, placement.node_rects[index], origin, shown, @intCast(index));
        self.drawInspector(list, session, graph, origin, shown);
    }

    fn screen(self: *const Panel, origin: [2]f32, point: model.Point) [2]f32 {
        const moved = self.view.toScreen(point);
        return .{ origin[0] + moved.x, origin[1] + moved.y };
    }

    fn screenRect(self: *const Panel, origin: [2]f32, rect: model.Rect) struct { min: [2]f32, max: [2]f32 } {
        return .{
            .min = self.screen(origin, .{ .x = rect.x, .y = rect.y }),
            .max = self.screen(origin, .{ .x = rect.x + rect.w, .y = rect.y + rect.h }),
        };
    }

    /// Pan (left drag on the background), zoom (wheel), fit (double click), pin (click), drag a signal to a plot.
    fn interact(self: *Panel, session: *Session, graph: model.Graph, local: model.Point, hovered_canvas: bool, under: ?model.Hit) void {
        if (hovered_canvas and wheel != 0) self.view.zoom(local, std.math.pow(f32, 1.1, wheel));
        if (hovered_canvas and zgui.isMouseDoubleClicked(.left) and under == null) {
            if (self.placement) |placed| {
                const size = zgui.getContentRegionAvail();
                self.view = model.View.fit(placed.bounds, size[0], size[1]);
            }
            return;
        }
        if (hovered_canvas and zgui.isMouseClicked(.left)) {
            self.pressed = true;
            self.moved = false;
            self.press = under;
        }
        if (self.pressed and zgui.isMouseDown(.left)) {
            const delta = zgui.getMouseDragDelta(.left, .{ .lock_threshold = 4 });
            if (delta[0] != 0 or delta[1] != 0) self.moved = true;
            if (self.press == null) {
                zgui.resetMouseDragDelta(.left);
                self.view.offset.x += delta[0];
                self.view.offset.y += delta[1];
            }
        }
        if (self.pressed and !zgui.isMouseDown(.left)) {
            self.pressed = false;
            // A click pins what is under the cursor; a click again, or on the background, releases it.
            if (!self.moved) {
                const same = if (under != null and self.pinned != null) std.meta.eql(under.?, self.pinned.?) else false;
                self.pinned = if (same) null else under;
            }
        }
        // A signal connector goes to the Plot panel by drag and drop, as from the Signals panel.
        if (self.press) |target| if (self.pressed and target == .connector) {
            const connector = graph.connectors[target.connector];
            const signal = model.signalOf(connector) orelse return;
            const id = signalId(session, signal.scope, signal.name) orelse return;
            if (zgui.beginDragDropSource(.{})) {
                var bytes: [2]u8 = undefined;
                std.mem.writeInt(u16, &bytes, id, .little);
                _ = zgui.setDragDropPayload(plot_panel.payload_type, &bytes, .once);
                zgui.textUnformatted(connector.key);
                zgui.endDragDropSource();
            }
        };
    }

    fn drawWires(self: *Panel, list: zgui.DrawList, graph: model.Graph, placement: model.Placement, origin: [2]f32, shown: ?model.Hit) void {
        for (graph.wires, placement.wire_points) |wire, points| {
            const node = graph.nodes[wire.node];
            const lit = if (shown) |item| switch (item) {
                .connector => |index| index == wire.connector,
                .node => |index| index == wire.node,
            } else false;
            const thickness: f32 = if (node.kind == .bus) 3 else 1.5;
            const color = abgr(nodeColor(node.kind), if (lit) 1 else 0.55);
            for (0..3) |i| {
                list.addLine(.{ .p1 = self.screen(origin, points[i]), .p2 = self.screen(origin, points[i + 1]), .col = color, .thickness = if (lit) thickness + 1 else thickness });
            }
            // Arrow head at the end the signal flows to; none on a wire that goes both ways.
            if (wire.direction == .both) continue;
            const toward_chip = wire.direction == .to_chip;
            const tip = if (toward_chip) points[3] else points[0];
            const from = if (toward_chip) points[2] else points[1];
            const dx = tip.x - from.x;
            const dy = tip.y - from.y;
            const length = @sqrt(dx * dx + dy * dy);
            if (length < 1) continue;
            const ux = dx / length;
            const uy = dy / length;
            const size: f32 = 7;
            const base: model.Point = .{ .x = tip.x - ux * size, .y = tip.y - uy * size };
            list.addTriangleFilled(.{
                .p1 = self.screen(origin, tip),
                .p2 = self.screen(origin, .{ .x = base.x - uy * size / 2, .y = base.y + ux * size / 2 }),
                .p3 = self.screen(origin, .{ .x = base.x + uy * size / 2, .y = base.y - ux * size / 2 }),
                .col = color,
            });
        }
    }

    fn drawChip(self: *Panel, list: zgui.DrawList, graph: model.Graph, placement: model.Placement, origin: [2]f32) void {
        const rect = self.screenRect(origin, placement.chip);
        list.addRectFilled(.{ .pmin = rect.min, .pmax = rect.max, .col = abgr(0x222731, 1), .rounding = 6 });
        list.addRect(.{ .pmin = rect.min, .pmax = rect.max, .col = abgr(0x3a4050, 1), .rounding = 6, .thickness = 2 });
        const centre_x = (rect.min[0] + rect.max[0]) / 2;
        var y = (rect.min[1] + rect.max[1]) / 2 - row_height * (1 + @as(f32, @floatFromInt(graph.chip.facts.len))) / 2;
        centred(list, centre_x, y, graph.chip.name, abgr(0xe6e8ee, 1));
        y += row_height;
        if (self.view.scale < 0.45) return;
        var line: [96]u8 = undefined;
        for (graph.chip.facts) |item| {
            const text = std.fmt.bufPrint(&line, "{s}: {s}", .{ item.key, item.value }) catch continue;
            centred(list, centre_x, y, text, abgr(0x8b91a0, 1));
            y += row_height;
        }
    }

    fn centred(list: zgui.DrawList, centre_x: f32, y: f32, text: []const u8, color: u32) void {
        const width = zgui.calcTextSize(text, .{})[0];
        list.addTextUnformatted(.{ centre_x - width / 2, y }, color, text);
    }

    fn isShown(shown: ?model.Hit, comptime tag: std.meta.Tag(model.Hit), index: u32) bool {
        const item = shown orelse return false;
        return switch (item) {
            tag => |found| found == index,
            else => false,
        };
    }

    fn drawConnector(self: *Panel, list: zgui.DrawList, connector: model.Connector, placement: model.Placement, origin: [2]f32, index: u32, level: f32, shown: ?model.Hit) void {
        const rect = self.screenRect(origin, placement.connector_rects[index]);
        const color = connectorColor(connector.kind);
        const lit = isShown(shown, .connector, index);
        list.addRectFilled(.{ .pmin = rect.min, .pmax = rect.max, .col = abgr(color, 0.25 + 0.75 * level), .rounding = 2 });
        list.addRect(.{ .pmin = rect.min, .pmax = rect.max, .col = if (lit) abgr(0xffffff, 1) else abgr(color, 1), .rounding = 2, .thickness = if (lit) 2 else 1 });
        if (self.view.scale < 0.45) return;
        const width = zgui.calcTextSize(connector.label, .{})[0];
        const label_color = abgr(0xe6e8ee, 1);
        switch (placement.connector_edges[index]) {
            .left => list.addTextUnformatted(.{ rect.max[0] + 6, rect.min[1] - 1 }, label_color, connector.label),
            .right => list.addTextUnformatted(.{ rect.min[0] - 6 - width, rect.min[1] - 1 }, label_color, connector.label),
            .top => list.addTextUnformatted(.{ (rect.min[0] + rect.max[0]) / 2 - width / 2, rect.max[1] + 4 }, label_color, connector.label),
            .bottom => list.addTextUnformatted(.{ (rect.min[0] + rect.max[0]) / 2 - width / 2, rect.min[1] - 4 - row_height + 4 }, label_color, connector.label),
        }
    }

    fn drawNode(self: *Panel, list: zgui.DrawList, node: model.Node, rect_in: model.Rect, origin: [2]f32, shown: ?model.Hit, index: u32) void {
        const rect = self.screenRect(origin, rect_in);
        const color = nodeColor(node.kind);
        const lit = isShown(shown, .node, index);
        list.addRectFilled(.{ .pmin = rect.min, .pmax = rect.max, .col = abgr(0x1c1f26, 1), .rounding = 6 });
        list.addRect(.{ .pmin = rect.min, .pmax = rect.max, .col = abgr(color, if (lit) 1 else 0.7), .rounding = 6, .thickness = if (lit) 2 else 1 });
        if (self.view.scale < 0.45) return;
        list.pushClipRect(.{ .pmin = rect.min, .pmax = rect.max, .intersect_with_current = true });
        defer list.popClipRect();
        const pad = model.block_padding * self.view.scale;
        list.addTextUnformatted(.{ rect.min[0] + pad, rect.min[1] + pad }, abgr(color, 1), node.title);
        var line: [160]u8 = undefined;
        var y = rect.min[1] + pad + row_height;
        for (node.facts[0..@min(node.facts.len, model.max_block_lines)]) |item| {
            const text = std.fmt.bufPrint(&line, "{s}: {s}", .{ item.key, item.value }) catch continue;
            list.addTextUnformatted(.{ rect.min[0] + pad, y }, abgr(0x8b91a0, 1), text);
            y += row_height;
        }
    }

    fn drawInspector(self: *Panel, list: zgui.DrawList, session: *Session, graph: model.Graph, origin: [2]f32, shown: ?model.Hit) void {
        _ = self;
        const size = zgui.getContentRegionAvail();
        const item = shown orelse {
            list.addTextUnformatted(.{ origin[0] + 10, origin[1] + 8 }, abgr(0x8b91a0, 1), "Hover an item: configuration and live value. Click to pin.");
            return;
        };
        var title: []const u8 = undefined;
        var kind: []const u8 = undefined;
        var color: u24 = undefined;
        var facts: []const model.Fact = undefined;
        var live: ?f64 = null;
        switch (item) {
            .connector => |index| {
                const connector = graph.connectors[index];
                title = connector.label;
                kind = kindName(connector.kind);
                color = connectorColor(connector.kind);
                facts = connector.facts;
                live = liveValue(session, connector);
            },
            .node => |index| {
                const node = graph.nodes[index];
                title = node.title;
                kind = @tagName(node.kind);
                color = nodeColor(node.kind);
                facts = node.facts;
            },
        }
        const rows: f32 = @floatFromInt(facts.len + @intFromBool(live != null));
        const height = 16 + row_height * (2 + rows);
        const x = origin[0] + size[0] - inspector_width - 10;
        const y = origin[1] + 10;
        list.addRectFilled(.{ .pmin = .{ x, y }, .pmax = .{ x + inspector_width, y + height }, .col = abgr(0x1c1f26, 0.95), .rounding = 6 });
        list.addRect(.{ .pmin = .{ x, y }, .pmax = .{ x + inspector_width, y + height }, .col = abgr(0x2b2f38, 1), .rounding = 6 });
        list.pushClipRect(.{ .pmin = .{ x, y }, .pmax = .{ x + inspector_width, y + height }, .intersect_with_current = true });
        defer list.popClipRect();
        var row: f32 = y + 8;
        list.addTextUnformatted(.{ x + 10, row }, abgr(0xe6e8ee, 1), title);
        row += row_height;
        list.addTextUnformatted(.{ x + 10, row }, abgr(color, 1), kind);
        row += row_height;
        var line: [160]u8 = undefined;
        if (live) |value| {
            const text = std.fmt.bufPrint(&line, "Live: {d}", .{value}) catch "";
            list.addTextUnformatted(.{ x + 10, row }, abgr(0x5ccf6a, 1), text);
            row += row_height;
        }
        for (facts) |fact| {
            const text = std.fmt.bufPrint(&line, "{s}: {s}", .{ fact.key, fact.value }) catch continue;
            list.addTextUnformatted(.{ x + 10, row }, abgr(0xc0c4d0, 1), text);
            row += row_height;
        }
    }
};
