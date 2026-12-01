//! Watch panels: lists of expressions with their value, type and an
//! expandable tree. One implementation serves the Watch panel (expressions
//! typed by the user) and the Locals and Registers panels (a fixed source).
//!
//! Values come from the debugger (`evaluate` and `variables` over DAP) and are
//! read again at each stop; a value that differs from the previous stop is
//! highlighted. A watch whose view rule asks for sampling (`plot`, `spark` or
//! `sample=`) is also streamed during the run through the sample stream, like
//! a trace signal of the signal browser. Rules are written as text, see
//! `view_rule.zig`.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;
const zgui = @import("zgui");
const debug_state = @import("debug_state.zig");
const plot_panel = @import("plot_panel.zig");
const session_mod = @import("session.zig");
const view_rule = @import("view_rule.zig");
const watch_data = @import("watch_data.zig");
const widgets = @import("widgets.zig");
const model = @import("watch_model.zig");
const panel_state = @import("panel_state.zig");

const Session = session_mod.Session;
const ViewRule = view_rule.ViewRule;
const Node = model.Node;
const formatValue = model.formatValue;
const textOf = model.textOf;
const countOf = model.countOf;
const applyChildren = model.applyChildren;
const numberOf = model.numberOf;

/// Children asked for at once under one node (an array shows its first elements only).
const max_children = 64;
const max_depth = 8;
const text_len = 160;
const spark_points = 48;

const changed_color = [4]f32{ 1, 0.65, 0.2, 1 };
const error_color = [4]f32{ 1, 0.4, 0.4, 1 };

pub const Kind = enum(u2) {
    /// Expressions typed by the user.
    user,
    /// Locals of the innermost frame.
    locals,
    /// CPU registers.
    registers,

    fn scopeName(self: Kind) []const u8 {
        return switch (self) {
            .user => "",
            .locals => "Locals",
            .registers => "Registers",
        };
    }
};

// Watches.

const Watch = struct {
    id: u32,
    /// The text as typed: expression and rule.
    text: []u8,
    expression: []u8,
    rule: ViewRule,
    /// Why the text does not parse, or the debugger's refusal of the expression.
    error_text: []u8 = &.{},
    root: Node = .{},
    /// A read at the current stop is wanted.
    dirty: bool = true,
    /// Source of the stream: a trace signal, or the sampling of the expression.
    signal: ?u16 = null,
    slot: ?u32 = null,
    /// The run this watch was resolved for (sources are those of one run).
    resolved_run: u64 = std.math.maxInt(u64),
    live_asked: bool = false,
    plotted: bool = false,
    target_plot: ?usize = null,

    fn deinit(self: *Watch, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        gpa.free(self.expression);
        gpa.free(self.error_text);
        self.root.deinit(gpa);
    }

    fn setError(self: *Watch, gpa: std.mem.Allocator, message: []const u8) void {
        const copy = gpa.dupe(u8, message) catch return;
        gpa.free(self.error_text);
        self.error_text = copy;
    }

    fn figure(self: *const Watch) bool {
        return self.expression.len > 1 and self.expression[0] == '@';
    }
};

const RequestKind = enum { evaluate, children, scopes, set, live, remove };

const Request = struct {
    kind: RequestKind,
    watch: u32,
    /// Stop the request was made at: an answer of an earlier stop is dropped.
    stop: u32,
    path: []u16 = &.{},
};

pub const List = struct {
    gpa: std.mem.Allocator,
    kind: Kind,
    watches: std.ArrayList(Watch) = .empty,
    next_watch: u32 = 1,
    requests: std.AutoHashMapUnmanaged(u32, Request) = .empty,
    next_tag: u32 = 1,
    /// Stop count the values were last read at, and the run they belong to.
    read_stop: u32 = std.math.maxInt(u32),
    run_seen: u64 = std.math.maxInt(u64),
    input: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    /// Row being edited: a value (`edit_rule` false) or the text of a watch.
    edit_key: u64 = 0,
    edit_rule: bool = false,
    edit_buffer: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    edit_focus: bool = false,
    /// Something changed the debuggee: every watch is read again.
    all_dirty: bool = false,
    /// Selected call stack frame, shared with the other panels. Null: innermost frame.
    state: ?*const debug_state.State = null,
    /// `state.generation` last read.
    frame_seen: u32 = 0,
    spark: [spark_points]f32 = undefined,
    /// Time window of the sparklines (the span of the plot panel).
    spark_span_ps: f64 = 10e9,
    action: Action = .none,
    action_text: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),

    pub fn init(gpa: std.mem.Allocator, kind: Kind) List {
        var list: List = .{ .gpa = gpa, .kind = kind };
        if (kind != .user) list.addFixed();
        return list;
    }

    pub fn deinit(self: *List) void {
        for (self.watches.items) |*watch| watch.deinit(self.gpa);
        self.watches.deinit(self.gpa);
        self.clearRequests();
        self.requests.deinit(self.gpa);
    }

    fn clearRequests(self: *List) void {
        var iterator = self.requests.valueIterator();
        while (iterator.next()) |request| self.gpa.free(request.path);
        self.requests.clearRetainingCapacity();
    }

    fn addFixed(self: *List) void {
        const name = self.kind.scopeName();
        var watch: Watch = .{
            .id = self.next_watch,
            .text = self.gpa.dupe(u8, name) catch return,
            .expression = self.gpa.dupe(u8, name) catch return,
            .rule = .{},
        };
        watch.root.expanded = true;
        self.next_watch += 1;
        self.watches.append(self.gpa, watch) catch watch.deinit(self.gpa);
    }

    /// Writes the watches as saved text. For the user list only: the other lists are fixed.
    pub fn saveState(self: *const List, writer: *std.Io.Writer) !void {
        std.debug.assert(self.kind == .user);
        var texts: std.ArrayList([]const u8) = .empty;
        defer texts.deinit(self.gpa);
        for (self.watches.items) |watch| try texts.append(self.gpa, watch.text);
        try panel_state.writeWatches(writer, texts.items);
    }

    /// Replaces the watches by `texts`. For the user list only.
    pub fn loadState(self: *List, session: *Session, texts: []const []const u8) void {
        std.debug.assert(self.kind == .user);
        while (self.watches.items.len != 0) self.remove(session, self.watches.items[0].id);
        for (texts) |text| _ = self.add(text);
    }

    /// Adds a watch from its text (expression and optional rule). Returns its id.
    pub fn add(self: *List, text: []const u8) ?u32 {
        const trimmed = std.mem.trim(u8, text, " \t");
        if (trimmed.len == 0) return null;
        var watch = self.make(trimmed) orelse return null;
        self.watches.append(self.gpa, watch) catch {
            watch.deinit(self.gpa);
            return null;
        };
        return watch.id;
    }

    fn make(self: *List, text: []const u8) ?Watch {
        const copy = self.gpa.dupe(u8, text) catch return null;
        var watch: Watch = .{ .id = self.next_watch, .text = copy, .expression = &.{}, .rule = .{} };
        self.next_watch += 1;
        self.parseInto(&watch);
        return watch;
    }

    fn parseInto(self: *List, watch: *Watch) void {
        self.gpa.free(watch.expression);
        watch.expression = &.{};
        if (view_rule.parse(watch.text)) |parsed| {
            watch.expression = self.gpa.dupe(u8, parsed.expression) catch &.{};
            watch.rule = parsed.rule;
            self.gpa.free(watch.error_text);
            watch.error_text = &.{};
        } else |err| {
            watch.expression = self.gpa.dupe(u8, "") catch &.{};
            watch.setError(self.gpa, view_rule.errorText(err));
        }
        watch.dirty = true;
    }

    fn find(self: *List, id: u32) ?*Watch {
        for (self.watches.items) |*watch| if (watch.id == id) return watch;
        return null;
    }

    fn remove(self: *List, session: *Session, id: u32) void {
        for (self.watches.items, 0..) |*watch, index| {
            if (watch.id != id) continue;
            self.stopSampling(session, watch);
            watch.deinit(self.gpa);
            _ = self.watches.orderedRemove(index);
            return;
        }
    }

    fn stopSampling(self: *List, session: *Session, watch: *Watch) void {
        if (watch.slot) |slot| session.call("c2k/watch/removeVariable", .{ .slot = slot }, self.tagFor(.remove, watch.id, 0, &.{}));
        watch.slot = null;
        watch.signal = null;
        watch.live_asked = false;
        watch.plotted = false;
        watch.resolved_run = std.math.maxInt(u64);
    }

    /// Replaces the text of a watch.
    fn retext(self: *List, session: *Session, id: u32, text: []const u8) void {
        const watch = self.find(id) orelse return;
        const copy = self.gpa.dupe(u8, std.mem.trim(u8, text, " \t")) catch return;
        self.gpa.free(watch.text);
        watch.text = copy;
        self.stopSampling(session, watch);
        self.parseInto(watch);
        watch.root.deinit(self.gpa);
        watch.root = .{};
        watch.root.expanded = false;
    }

    fn tagFor(self: *List, kind: RequestKind, watch: u32, stop: u32, path: []const u16) u32 {
        const tag = (@as(u32, @intFromEnum(self.kind)) << 28) | (self.next_tag & 0x0fff_ffff);
        self.next_tag +%= 1;
        const owned: []u16 = self.gpa.dupe(u16, path) catch &.{};
        self.requests.put(self.gpa, tag, .{ .kind = kind, .watch = watch, .stop = stop, .path = owned }) catch self.gpa.free(owned);
        return tag;
    }

    // Requests.

    /// Asks for the value of the watch at the current stop. Members of expanded nodes follow with the answers.
    fn read(self: *List, session: *Session, watch: *Watch, stop: u32) void {
        watch.dirty = false;
        if (watch.figure() or watch.expression.len == 0 or watch.signal != null or watch.rule.live()) return;
        if (self.kind == .user) {
            session.call("evaluate", .{ .expression = watch.expression, .frameId = self.frameId(), .context = "watch" }, self.tagFor(.evaluate, watch.id, stop, &.{}));
        } else {
            session.call("scopes", .{ .frameId = self.frameId() }, self.tagFor(.scopes, watch.id, stop, &.{}));
        }
    }

    fn requestChildren(self: *List, session: *Session, watch_id: u32, node: *Node, path: []const u16, stop: u32) void {
        if (node.reference == 0 or node.requested == stop) return;
        node.requested = stop;
        session.call("variables", .{ .variablesReference = node.reference, .count = max_children }, self.tagFor(.children, watch_id, stop, path));
    }

    fn edit(self: *List, session: *Session, watch: *const Watch, node: *const Node, text: []const u8, stop: u32) void {
        const tag = self.tagFor(.set, watch.id, stop, &.{});
        if (node.eval_name.len != 0) {
            session.call("setExpression", .{ .expression = node.eval_name, .value = text, .frameId = self.frameId() }, tag);
        } else if (node.parent_reference != 0) {
            session.call("setVariable", .{ .variablesReference = node.parent_reference, .name = node.name, .value = text }, tag);
        } else if (watch.expression.len != 0) {
            session.call("setExpression", .{ .expression = watch.expression, .value = text, .frameId = self.frameId() }, tag);
        }
    }

    fn frameId(self: *const List) u32 {
        return if (self.state) |state| state.frameId() else 1;
    }

    /// Per frame: resolves sources, reads values at a new stop, and applies the answers of `answers`.
    fn update(self: *List, session: *Session, plots: *plot_panel.Panel, snapshot: *const session_mod.Snapshot, run: u64, answers: []const session_mod.Answer) void {
        for (answers) |reply| self.answer(session, plots, reply, snapshot.stops);
        const connected = snapshot.state == .held or snapshot.state == .running;
        if (run != self.run_seen) {
            self.run_seen = run;
            self.clearRequests();
            self.read_stop = std.math.maxInt(u32);
            for (self.watches.items) |*watch| {
                watch.signal = null;
                watch.slot = null;
                watch.live_asked = false;
                watch.plotted = false;
                watch.resolved_run = std.math.maxInt(u64);
                watch.dirty = true;
                watch.root.clearChildren(self.gpa);
                watch.root.loaded = false;
            }
        }
        if (!connected) return;
        if (self.kind == .user) for (self.watches.items) |*watch| self.resolve(session, plots, watch, run);
        if (snapshot.state != .held) return;
        var frame_changed = false;
        if (self.state) |state| {
            frame_changed = state.generation != self.frame_seen;
            self.frame_seen = state.generation;
        }
        const new_stop = self.read_stop != snapshot.stops or self.all_dirty or frame_changed;
        self.all_dirty = false;
        self.read_stop = snapshot.stops;
        for (self.watches.items) |*watch| {
            if (!new_stop and !watch.dirty) continue;
            self.read(session, watch, snapshot.stops);
        }
    }

    /// A trace signal of the same name, or sampling of the variable when the rule asks for it.
    fn resolve(self: *List, session: *Session, plots: *plot_panel.Panel, watch: *Watch, run: u64) void {
        if (watch.resolved_run == run or watch.expression.len == 0 or watch.figure()) return;
        watch.resolved_run = run;
        var found: ?u16 = null;
        {
            session.data.lock();
            defer session.data.unlock();
            for (session.data.sources.items) |source| {
                if (std.mem.eql(u8, source.label, watch.expression)) {
                    found = source.id;
                    break;
                }
            }
        }
        if (found) |id| {
            watch.signal = id;
            session.subscribe(id);
            plotSignal(session, plots, watch);
            return;
        }
        if (!watch.rule.live() or watch.live_asked) return;
        watch.live_asked = true;
        var buffer: [text_len + view_rule.sample_len + 2]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{s}@{s}", .{ watch.expression, watch.rule.samplingText() }) catch return;
        session.watchVariable(text, self.tagFor(.live, watch.id, 0, &.{}));
    }

    fn answer(self: *List, session: *Session, plots: *plot_panel.Panel, reply: session_mod.Answer, stop: u32) void {
        const request = (self.requests.fetchRemove(reply.tag) orelse return).value;
        defer self.gpa.free(request.path);
        const watch = self.find(request.watch) orelse return;
        const current = switch (request.kind) {
            .evaluate, .children, .scopes => request.stop == stop,
            .set, .live, .remove => true,
        };
        if (!current) return;
        if (!reply.ok) {
            switch (request.kind) {
                .evaluate, .scopes, .live, .set => watch.setError(self.gpa, reply.text),
                .children, .remove => {},
            }
            if (request.kind == .evaluate) {
                watch.root.clearChildren(self.gpa);
                watch.root.reference = 0;
                self.gpa.free(watch.root.value);
                watch.root.value = &.{};
            }
            if (request.kind == .set) self.all_dirty = true;
            return;
        }
        switch (request.kind) {
            .evaluate => self.evaluated(session, watch, reply.text, request.stop),
            .scopes => self.scoped(session, watch, reply.text, request.stop),
            .children => {
                const node = watch.root.pathNode(request.path) orelse return;
                applyChildren(self.gpa, node, reply.text) catch return;
                for (node.children.items, 0..) |*child, index| {
                    if (!child.expanded or request.path.len + 1 >= max_depth) continue;
                    var path: [max_depth]u16 = undefined;
                    @memcpy(path[0..request.path.len], request.path);
                    path[request.path.len] = @intCast(index);
                    self.requestChildren(session, watch.id, child, path[0 .. request.path.len + 1], request.stop);
                }
            },
            .set => {
                // The write may change other values too.
                self.all_dirty = true;
                self.clearError(watch);
            },
            .live => {
                self.clearError(watch);
                watch.signal = reply.source;
                watch.slot = slotOf(self.gpa, reply.text);
                plotSignal(session, plots, watch);
            },
            .remove => {},
        }
    }

    fn clearError(self: *List, watch: *Watch) void {
        self.gpa.free(watch.error_text);
        watch.error_text = &.{};
    }

    fn evaluated(self: *List, session: *Session, watch: *Watch, text: []const u8, stop: u32) void {
        const parsed = json.parseFromSlice(json.Value, self.gpa, text, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const object = parsed.value.object;
        const root = &watch.root;
        const value = textOf(object, "result");
        root.changed = root.value.len != 0 and !std.mem.eql(u8, root.value, value);
        root.setValue(self.gpa, value) catch return;
        self.gpa.free(root.type_name);
        root.type_name = self.gpa.dupe(u8, textOf(object, "type")) catch &.{};
        if (root.eval_name.len == 0) root.eval_name = self.gpa.dupe(u8, watch.expression) catch &.{};
        root.reference = countOf(object, "variablesReference");
        root.indexed = countOf(object, "indexedVariables");
        root.requested = std.math.maxInt(u32);
        root.loaded = false;
        self.clearError(watch);
        if (root.expanded or watch.rule.visualizer == .curve) self.requestChildren(session, watch.id, root, &.{}, stop);
    }

    fn scoped(self: *List, session: *Session, watch: *Watch, text: []const u8, stop: u32) void {
        const parsed = json.parseFromSlice(json.Value, self.gpa, text, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const scopes = parsed.value.object.get("scopes") orelse return;
        if (scopes != .array) return;
        for (scopes.array.items) |item| {
            if (item != .object or !std.mem.eql(u8, textOf(item.object, "name"), self.kind.scopeName())) continue;
            watch.root.reference = countOf(item.object, "variablesReference");
            watch.root.requested = std.math.maxInt(u32);
            self.requestChildren(session, watch.id, &watch.root, &.{}, stop);
            return;
        }
    }

    /// A watch dropped on the plot panel: plotted now when it streams, otherwise it starts sampling first.
    fn plotWatch(self: *List, session: *Session, plots: *plot_panel.Panel, dropped: plot_panel.DroppedWatch) void {
        const watch = self.find(dropped.watch) orelse return;
        watch.target_plot = dropped.plot;
        if (watch.signal) |signal| {
            watch.plotted = true;
            plots.addTrace(session, signal, dropped.plot, watch.rule.groupText(), watch.rule);
            return;
        }
        if (watch.rule.visualizer == .plot) return;
        var buffer: [text_len + 40]u8 = undefined;
        var rule = watch.rule;
        rule.visualizer = .plot;
        var writer: std.Io.Writer = .fixed(&buffer);
        view_rule.write(&writer, watch.expression, &rule) catch return;
        self.retext(session, watch.id, writer.buffered());
    }

    // Drawing.

    const Action = union(enum) {
        none,
        remove: u32,
        /// Replace the text of a watch by `action_text`.
        retext: u32,
        add,
        edit_text: u32,
    };

    fn setAction(self: *List, action: Action, text: []const u8) void {
        self.action = action;
        const length = @min(text.len, text_len);
        @memcpy(self.action_text[0..length], text[0..length]);
        self.action_text[length] = 0;
    }

    fn draw(self: *List, session: *Session, plots: *plot_panel.Panel, snapshot: *const session_mod.Snapshot) void {
        _ = plots;
        const held = snapshot.state == .held;
        if (self.kind == .user) self.drawInput();
        const connected = held or snapshot.state == .running;
        if (!connected and (self.kind != .user or self.watches.items.len == 0)) {
            widgets.textDim("No run.", .{});
            if (self.kind != .user) return;
        } else if (self.kind != .user and !held) {
            widgets.textDim("Running: values are read at a stop.", .{});
            return;
        }
        const flags: zgui.TableFlags = .{
            .resizable = true,
            .row_bg = true,
            .scroll_y = true,
            .sizing = .stretch_prop,
            .borders = .{ .inner_v = true },
        };
        if (zgui.beginTable("##watches", .{ .column = 3, .flags = flags })) {
            defer zgui.endTable();
            zgui.tableSetupColumn("Name", .{ .init_width_or_height = 1.2 });
            zgui.tableSetupColumn("Value", .{ .init_width_or_height = 2 });
            zgui.tableSetupColumn("Type", .{ .init_width_or_height = 0.8 });
            zgui.tableSetupScrollFreeze(0, 1);
            zgui.tableHeadersRow();
            for (self.watches.items) |*watch| {
                if (self.kind == .user) {
                    self.drawNode(session, snapshot, watch, &watch.root, &.{}, true);
                } else {
                    for (watch.root.children.items, 0..) |*child, index| {
                        const path = [_]u16{@intCast(index)};
                        self.drawNode(session, snapshot, watch, child, &path, false);
                    }
                }
            }
        }
        self.applyAction(session);
    }

    fn drawInput(self: *List) void {
        zgui.setNextItemWidth(-60);
        const entered = zgui.inputTextWithHint("##add", .{
            .hint = "expression [plot: unit=V, sample=symbol]",
            .buf = &self.input,
            .flags = .{ .enter_returns_true = true },
        });
        zgui.sameLine(.{});
        if (zgui.button("Add", .{}) or entered) {
            self.setAction(.add, std.mem.sliceTo(&self.input, 0));
            self.input[0] = 0;
        }
    }

    fn applyAction(self: *List, session: *Session) void {
        const action = self.action;
        self.action = .none;
        const text = std.mem.sliceTo(&self.action_text, 0);
        switch (action) {
            .none => {},
            .remove => |id| self.remove(session, id),
            .retext => |id| self.retext(session, id, text),
            .add => _ = self.add(text),
            .edit_text => |id| {
                const watch = self.find(id) orelse return;
                const length = @min(watch.text.len, text_len);
                @memcpy(self.edit_buffer[0..length], watch.text[0..length]);
                self.edit_buffer[length] = 0;
                self.edit_rule = true;
                self.edit_key = rowKey(id, &.{});
                self.edit_focus = true;
            },
        }
    }

    /// Text of the value cell of a node.
    fn valueText(self: *List, buffer: []u8, session: *Session, snapshot: *const session_mod.Snapshot, watch: *Watch, node: *const Node, is_root: bool) []const u8 {
        if (!is_root) return formatValue(buffer, node.value, &watch.rule);
        if (watch.figure()) return figureText(buffer, watch.expression[1..], &snapshot.figures);
        if (self.liveValue(session, watch)) |value| {
            var number: [48]u8 = undefined;
            const text = std.fmt.bufPrint(&number, "{d}", .{value}) catch return "?";
            return formatValue(buffer, text, &watch.rule);
        }
        if ((watch.rule.live() or watch.signal != null) and watch.error_text.len == 0) return if (watch.signal == null) "waiting for the run" else "no sample yet";
        return formatValue(buffer, node.value, &watch.rule);
    }

    fn liveValue(self: *List, session: *Session, watch: *const Watch) ?f64 {
        _ = self;
        const id = watch.signal orelse return null;
        session.data.lock();
        defer session.data.unlock();
        if (id >= session.data.histories.items.len) return null;
        const history_of = session.data.histories.items[id] orelse return null;
        const last = history_of.lastTime() orelse return null;
        return history_of.valueAt(last);
    }

    /// Fills `self.spark` with the last `span_ps` of the history of the watch; false when it has no history.
    fn sparkPoints(self: *List, session: *Session, watch: *const Watch, span_ps: f64) bool {
        const id = watch.signal orelse return false;
        session.data.lock();
        defer session.data.unlock();
        if (id >= session.data.histories.items.len) return false;
        const history_of = session.data.histories.items[id] orelse return false;
        const last: f64 = @floatFromInt(history_of.lastTime() orelse return false);
        var any = false;
        for (&self.spark, 0..) |*point, index| {
            const at = last - span_ps * (1 - @as(f64, @floatFromInt(index)) / (spark_points - 1));
            const value = history_of.valueAt(@intFromFloat(@max(at, 0))) orelse if (any) @as(f64, point.*) else 0;
            point.* = @floatCast(value);
            any = true;
        }
        return any;
    }

    fn drawNode(
        self: *List,
        session: *Session,
        snapshot: *const session_mod.Snapshot,
        watch: *Watch,
        node: *Node,
        path: []const u16,
        is_root: bool,
    ) void {
        const held = snapshot.state == .held;
        const key = rowKey(watch.id, path);
        zgui.pushIntId(@bitCast(@as(u32, @truncate(key))));
        defer zgui.popId();
        zgui.tableNextRow(.{});
        _ = zgui.tableSetColumnIndex(0);

        const name = if (is_root) watch.expression else node.name;
        const members = node.reference != 0 and path.len < max_depth and
            (!is_root or watch.rule.visualizer != .value or self.kind != .user);
        var label: [text_len + 8]u8 = undefined;
        const label_text = zlabel(&label, if (name.len == 0) watch.text else name, "##n");
        if (is_root and self.edit_rule and self.edit_key == key) {
            self.drawRuleEditor(session, watch);
            return;
        }
        var open = false;
        if (members) {
            zgui.setNextItemOpen(.{ .is_open = node.expanded, .cond = .always });
            open = zgui.treeNodeFlags(label_text, .{ .span_avail_width = true, .open_on_arrow = true });
        } else {
            _ = zgui.treeNodeFlags(label_text, .{ .leaf = true, .no_tree_push_on_open = true, .span_avail_width = true });
        }
        if (members) node.expanded = open;
        if (is_root) self.rowMenu(watch);
        if (open and !node.loaded and held) self.requestChildren(session, watch.id, node, path, snapshot.stops);

        _ = zgui.tableSetColumnIndex(1);
        self.drawValue(session, snapshot, watch, node, key, is_root);
        _ = zgui.tableSetColumnIndex(2);
        if (watch.error_text.len == 0 or !is_root) {
            const type_text = if (is_root and watch.signal != null) "live" else node.type_name;
            widgets.textDim("{s}", .{type_text});
        }

        if (open) {
            defer zgui.treePop();
            if (path.len + 1 < max_depth) {
                for (node.children.items, 0..) |*child, index| {
                    var child_path: [max_depth]u16 = undefined;
                    @memcpy(child_path[0..path.len], path);
                    child_path[path.len] = @intCast(index);
                    self.drawNode(session, snapshot, watch, child, child_path[0 .. path.len + 1], false);
                }
                if (node.indexed > node.children.items.len and node.children.items.len > 0) {
                    zgui.tableNextRow(.{});
                    _ = zgui.tableSetColumnIndex(0);
                    widgets.textDim("... {d} more", .{node.indexed - node.children.items.len});
                }
            }
        }
    }

    fn drawRuleEditor(self: *List, session: *Session, watch: *Watch) void {
        _ = session;
        if (self.edit_focus) {
            zgui.setKeyboardFocusHere(0);
            self.edit_focus = false;
        }
        zgui.setNextItemWidth(-1);
        if (zgui.inputText("##rule", .{ .buf = &self.edit_buffer, .flags = .{ .enter_returns_true = true, .auto_select_all = true } })) {
            self.setAction(.{ .retext = watch.id }, std.mem.sliceTo(&self.edit_buffer, 0));
            self.edit_rule = false;
        } else if (zgui.isItemDeactivated()) {
            self.edit_rule = false;
        }
    }

    /// Context menu and drag source of a watch row (the tree node is the last item).
    fn rowMenu(self: *List, watch: *Watch) void {
        if (zgui.beginPopupContextItem()) {
            defer zgui.endPopup();
            if (zgui.menuItem("Edit text", .{})) self.action = .{ .edit_text = watch.id };
            var buffer: [text_len + 40:0]u8 = undefined;
            if (watch.rule.visualizer != .plot and zgui.menuItem("Plot", .{})) self.retextWith(watch, .plot, &buffer);
            if (watch.rule.visualizer != .spark and zgui.menuItem("Sparkline", .{})) self.retextWith(watch, .spark, &buffer);
            if (watch.rule.visualizer != .tree and zgui.menuItem("Tree", .{})) self.retextWith(watch, .tree, &buffer);
            if (zgui.menuItem("Copy text", .{})) {
                const copy = std.fmt.bufPrintSentinel(&buffer, "{s}", .{watch.text}, 0) catch return;
                zgui.setClipboardText(copy);
            }
            if (zgui.menuItem("Remove", .{})) self.action = .{ .remove = watch.id };
        }
        if (zgui.beginDragDropSource(.{})) {
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, watch.id, .little);
            _ = zgui.setDragDropPayload(plot_panel.watch_payload_type, &bytes, .once);
            zgui.textUnformatted(watch.expression);
            zgui.endDragDropSource();
        }
    }

    fn retextWith(self: *List, watch: *Watch, visualizer: view_rule.Visualizer, buffer: []u8) void {
        var rule = watch.rule;
        rule.visualizer = visualizer;
        var writer: std.Io.Writer = .fixed(buffer);
        view_rule.write(&writer, watch.expression, &rule) catch return;
        self.setAction(.{ .retext = watch.id }, writer.buffered());
    }

    fn drawValue(self: *List, session: *Session, snapshot: *const session_mod.Snapshot, watch: *Watch, node: *Node, key: u64, is_root: bool) void {
        if (!self.edit_rule and self.edit_key == key) {
            if (self.edit_focus) {
                zgui.setKeyboardFocusHere(0);
                self.edit_focus = false;
            }
            zgui.setNextItemWidth(-1);
            if (zgui.inputText("##edit", .{ .buf = &self.edit_buffer, .flags = .{ .enter_returns_true = true, .auto_select_all = true } })) {
                self.edit(session, watch, node, std.mem.sliceTo(&self.edit_buffer, 0), snapshot.stops);
                self.edit_key = 0;
            } else if (zgui.isItemDeactivated()) {
                self.edit_key = 0;
            }
            return;
        }
        var buffer: [128]u8 = undefined;
        const failed = is_root and watch.error_text.len != 0;
        const text = if (failed) watch.error_text else self.valueText(&buffer, session, snapshot, watch, node, is_root);
        var shown: [200]u8 = undefined;
        const row = zlabel(&shown, text, "##v");
        const color: ?[4]f32 = if (failed) error_color else if (node.changed) changed_color else null;
        if (color) |value| zgui.pushStyleColor4f(.{ .idx = .text, .c = value });
        _ = zgui.selectable(row, .{ .flags = .{ .allow_double_click = true } });
        if (color != null) zgui.popStyleColor(.{});
        const editable = snapshot.state == .held and node.reference == 0 and !failed and node.value.len != 0 and !watch.figure() and watch.signal == null;
        if (editable and zgui.isItemHovered(.{}) and zgui.isMouseDoubleClicked(.left)) {
            const length = @min(node.value.len, text_len);
            @memcpy(self.edit_buffer[0..length], node.value[0..length]);
            self.edit_buffer[length] = 0;
            self.edit_key = key;
            self.edit_rule = false;
            self.edit_focus = true;
        }
        // Inline visualizers.
        if (!is_root) return;
        switch (watch.rule.visualizer) {
            .spark => if (self.sparkPoints(session, watch, self.spark_span_ps)) {
                zgui.sameLine(.{});
                zgui.plotLines("##spark", .{ .v = &self.spark, .v_count = spark_points, .graph_size = .{ 120, 20 } });
            },
            .curve => if (node.children.items.len > 1) {
                var points: [max_children]f32 = undefined;
                var count: usize = 0;
                for (node.children.items) |child| {
                    points[count] = @floatCast(numberOf(child.value) orelse 0);
                    count += 1;
                }
                zgui.plotLines("##curve", .{ .v = &points, .v_count = @intCast(count), .graph_size = .{ -1, 40 } });
            },
            else => {},
        }
    }
};

/// `text` followed by `suffix` (an ImGui id), cut when the buffer is too small.
fn zlabel(buffer: []u8, text: []const u8, suffix: []const u8) [:0]const u8 {
    const kept = @min(text.len, buffer.len - suffix.len - 1);
    @memcpy(buffer[0..kept], text[0..kept]);
    @memcpy(buffer[kept..][0..suffix.len], suffix);
    buffer[kept + suffix.len] = 0;
    return buffer[0 .. kept + suffix.len :0];
}

fn rowKey(watch: u32, path: []const u16) u64 {
    var hasher = std.hash.Wyhash.init(watch);
    hasher.update(std.mem.sliceAsBytes(path));
    return hasher.final();
}

/// Value of an emulator figure (`@time`, `@cycles`, ...).
fn figureText(buffer: []u8, name: []const u8, figures: *const session_mod.Figures) []const u8 {
    if (std.mem.eql(u8, name, "time")) {
        const text = @import("units.zig").timeText(buffer, @floatFromInt(figures.emulated_ps));
        return text;
    }
    const printed = if (std.mem.eql(u8, name, "cycles"))
        std.fmt.bufPrint(buffer, "{d}", .{figures.cycles})
    else if (std.mem.eql(u8, name, "sysclk"))
        std.fmt.bufPrint(buffer, "{d} Hz", .{figures.sysclk_hz})
    else if (std.mem.eql(u8, name, "ratio"))
        std.fmt.bufPrint(buffer, "{d:.2}", .{figures.wall_ratio})
    else if (std.mem.eql(u8, name, "lag"))
        std.fmt.bufPrint(buffer, "{d} ps", .{figures.lag_ps})
    else if (std.mem.eql(u8, name, "dropped"))
        std.fmt.bufPrint(buffer, "{d}", .{figures.dropped_samples})
    else
        std.fmt.bufPrint(buffer, "unknown figure (time, cycles, sysclk, ratio, lag, dropped)", .{});
    return printed catch "?";
}

fn slotOf(gpa: std.mem.Allocator, text: []const u8) ?u32 {
    const parsed = json.parseFromSlice(json.Value, gpa, text, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const value = parsed.value.object.get("slot") orelse return null;
    return if (value == .integer and value.integer >= 0) @intCast(value.integer) else null;
}

/// Adds the trace of a sampled watch to its plot, once.
fn plotSignal(session: *Session, plots: *plot_panel.Panel, watch: *Watch) void {
    if (watch.rule.visualizer != .plot or watch.plotted) return;
    const signal = watch.signal orelse return;
    watch.plotted = true;
    plots.addTrace(session, signal, watch.target_plot, watch.rule.groupText(), watch.rule);
}

/// The three watch panels, and what they share: the answers of the debugger, the watches dropped on a plot.
pub const Watches = struct {
    gpa: std.mem.Allocator,
    lists: [3]List,
    answers: std.ArrayList(session_mod.Answer) = .empty,
    dropped: std.ArrayList(plot_panel.DroppedWatch) = .empty,

    pub fn init(gpa: std.mem.Allocator) Watches {
        return .{ .gpa = gpa, .lists = .{ List.init(gpa, .user), List.init(gpa, .locals), List.init(gpa, .registers) } };
    }

    pub fn deinit(self: *Watches) void {
        for (&self.lists) |*list| list.deinit();
        self.answers.deinit(self.gpa);
        self.dropped.deinit(self.gpa);
    }

    /// Follows the frame selected in `state`.
    pub fn bind(self: *Watches, state: *const debug_state.State) void {
        for (&self.lists) |*list| {
            list.state = state;
            list.frame_seen = state.generation;
        }
    }

    pub fn user(self: *Watches) *List {
        return &self.lists[@intFromEnum(Kind.user)];
    }

    /// Once per frame, whether or not the panels are shown: answers, values of a new stop, sampling requests.
    pub fn pump(self: *Watches, session: *Session, plots: *plot_panel.Panel, snapshot: *const session_mod.Snapshot) void {
        self.answers.clearRetainingCapacity();
        session.takeAnswers(&self.answers, .watch);
        defer for (self.answers.items) |reply| session.freeAnswer(reply);
        var run: u64 = 0;
        {
            session.data.lock();
            defer session.data.unlock();
            run = session.data.run_generation;
        }
        for (&self.lists) |*list| {
            list.spark_span_ps = plots.span_ps;
            list.update(session, plots, snapshot, run, self.answers.items);
        }
        self.dropped.clearRetainingCapacity();
        plots.takeDroppedWatches(&self.dropped);
        for (self.dropped.items) |dropped| self.user().plotWatch(session, plots, dropped);
    }

    pub fn draw(self: *Watches, kind: Kind, session: *Session, plots: *plot_panel.Panel, snapshot: *const session_mod.Snapshot) void {
        self.lists[@intFromEnum(kind)].draw(session, plots, snapshot);
    }
};
