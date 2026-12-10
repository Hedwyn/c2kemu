//! Plot panel: time plots and digital lanes over the subscribed sources of a
//! run, several plots stacked with one shared time axis and one shared time
//! cursor.
//!
//! The history of a signal can hold millions of samples, so a plot never hands
//! it to ImPlot as is: `history.zig` reduces the visible window to a few
//! points per pixel column first (min/max per column, edges kept). Traces of a
//! frame are reduced in parallel when the amount of data warrants it, and the
//! points are reused while the window and the data do not change.
//!
//! Gestures: drag to pan, wheel to zoom (both leave follow mode), middle click
//! places the cursor, the cursor line can be dragged; a signal from the signal
//! browser is dropped on a plot.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const zgui = @import("zgui");
const history = @import("history.zig");
const watch_data = @import("watch_data.zig");
const view_rule = @import("view_rule.zig");
const units = @import("units.zig");
const session_mod = @import("session.zig");
const widgets = @import("widgets.zig");
const panel_state = @import("panel_state.zig");

const Session = session_mod.Session;
const ViewRule = view_rule.ViewRule;

extern fn c2kPlot_SetupAxisLinks(axis: i32, link_min: *f64, link_max: *f64) void;
extern fn c2kPlot_DragLineX(id: i32, x: *f64, color: *const [4]f32, thickness: f32) bool;
extern fn c2kPlot_PlotInfLinesX(label: [*:0]const u8, values: [*]const f64, count: i32) void;
extern fn c2kPlot_BeginDragDropTargetPlot() bool;
extern fn c2kPlot_YAxisGesture() bool;

/// Drag and drop payload type of a source id (`u16`).
pub const payload_type = "C2K_SIGNAL";
/// Drag and drop payload type of a watch of the watch panel (`u32` watch id): the watch panel starts sampling it
/// and adds the trace.
pub const watch_payload_type = "C2K_WATCH";

/// A watch of the watch panel dropped on the plot panel.
pub const DroppedWatch = struct { plot: ?usize, watch: u32 };

/// Vertical distance of digital lanes.
const lane_pitch = 1.4;
/// Pixels of a plot that are not data columns (axis labels, padding).
const plot_margin = 70;
/// Pixels per data column: the points handed to ImPlot stay within about one per pixel of plot width, which
/// keeps drawing (the larger part of a frame with many traces) cheap. A digital column emits up to four points,
/// so it is twice as wide; a pulse is never drawn thinner than a column.
const analog_pixels_per_column = 2;
const digital_pixels_per_column = 4;
/// Below this many samples in the windows of a frame, reduction stays on the render thread.
const parallel_threshold = 400_000;
const max_workers = 8;
/// Work above which the next frames reduce on several threads.
const parallel_work_ns = 1_500_000;
const max_name = 64;

const Key = struct {
    version: u64 = 0,
    t0: f64 = 0,
    t1: f64 = 0,
    columns: usize = 0,
    mapping: history.Mapping = .{},
    shape: history.Shape = .analog,
    valid: bool = false,

    fn eql(a: Key, b: Key) bool {
        return a.valid and b.valid and a.version == b.version and a.t0 == b.t0 and a.t1 == b.t1 and
            a.columns == b.columns and a.shape == b.shape and a.mapping.scale == b.mapping.scale and
            a.mapping.offset == b.mapping.offset and a.mapping.lane == b.mapping.lane;
    }
};

const Trace = struct {
    source: u16,
    /// Label of the source when the trace was added: a new run that reuses the id for something else drops it.
    name: [max_name]u8,
    name_len: u8,
    /// Custom label shown instead of `name` (UI file); empty for the label of the source.
    display: [max_name]u8 = undefined,
    display_len: u8 = 0,
    rule: ViewRule = .{},
    points: history.Points = .{},
    key: Key = .{},

    fn nameText(self: *const Trace) []const u8 {
        return self.name[0..self.name_len];
    }

    /// What the panel shows: the custom label when there is one, the source label otherwise.
    fn displayText(self: *const Trace) []const u8 {
        if (self.display_len != 0) return self.display[0..self.display_len];
        return self.nameText();
    }
};

const Plot = struct {
    id: u32,
    digital: bool,
    /// Name given by the `group` option of a view rule; empty for a plot made by a drop.
    group: [view_rule.group_len:0]u8 = std.mem.zeroes([view_rule.group_len:0]u8),
    auto_y: bool = true,
    /// Box-select in progress while `auto y` is on: ImPlot ignores the vertical extent of the box then, so the
    /// start of the drag is tracked here (screen y, plot y).
    box_start: ?[2]f64 = null,
    /// Vertical range chosen by a box-select, applied on the next frame once `auto y` is off.
    box_range_y: ?[2]f64 = null,
    traces: std.ArrayList(Trace) = .empty,

    fn deinit(self: *Plot, gpa: std.mem.Allocator) void {
        for (self.traces.items) |*trace| trace.points.deinit(gpa);
        self.traces.deinit(gpa);
    }

    fn has(self: *const Plot, source: u16) bool {
        for (self.traces.items) |trace| if (trace.source == source) return true;
        return false;
    }
};

/// A plot read from a layout file, waiting for its signals: sources only exist once a run is live.
const SavedPlot = struct {
    digital: bool,
    group: []u8,
    auto_y: bool,
    /// Watch-style texts (label and rule) of the signals not yet found.
    traces: std.ArrayList([]u8) = .empty,
    /// The plot made for it once its first signal was found.
    plot_id: ?u32 = null,

    fn deinit(self: *SavedPlot, gpa: std.mem.Allocator) void {
        gpa.free(self.group);
        for (self.traces.items) |text| gpa.free(text);
        self.traces.deinit(gpa);
    }
};

const Job = struct {
    source: *history.History,
    /// Jobs of one source stay on one worker: its column cache is not shared.
    source_id: u16,
    trace: *Trace,
    shape: history.Shape,
    mapping: history.Mapping,
    t0: f64,
    t1: f64,
    columns: usize,
    /// Time the reduction took, written by the worker that ran it.
    ns: u64 = 0,
};

const Pending = struct { plot: ?usize, source: u16 };

pub const Panel = struct {
    gpa: std.mem.Allocator,
    plots: std.ArrayList(Plot) = .empty,
    next_plot_id: u32 = 1,
    /// Plots loaded from a layout file, resolved against the sources of the run.
    restore: std.ArrayList(SavedPlot) = .empty,
    /// Source count at the last resolution attempt: sources are only searched again when it changes.
    restore_sources_seen: usize = std.math.maxInt(usize),
    /// Time axis shared by all plots, in picoseconds. Plots are linked to these.
    x_min: f64 = 0,
    x_max: f64 = 10e9,
    /// "Now" tracks the run; any pan or zoom of the user ends it.
    following: bool = true,
    span_ps: f64 = 10e9,
    cursor_ps: f64 = 0,
    cursor_set: bool = false,
    depth_millions: i32 = 4,
    stops_scratch: std.ArrayList(f64) = .empty,
    jobs: std.ArrayList(Job) = .empty,
    /// Signals dropped on the panel, handled once the data lock is released.
    pending: std.ArrayList(Pending) = .empty,
    pending_subscriptions: std.ArrayList(u16) = .empty,
    /// Watches dropped on the panel, taken by the watch panel with `takeDroppedWatches`.
    dropped_watches: std.ArrayList(DroppedWatch) = .empty,
    /// Wall time of the last reduction (all traces of a frame), for measurements.
    reduction_ns: u64 = 0,
    /// Samples held by all histories at the last frame.
    samples_held: usize = 0,
    /// Measurement aid: column count computed for this panel width instead of the real one (a window that
    /// the desktop keeps narrow still gets the point count of a wide one).
    width_override: ?f32 = null,
    /// Width of the panel content at the last frame, in pixels.
    content_width: f32 = 0,
    bytes_held: usize = 0,
    workers: usize = 0,
    /// Summed time of the jobs of the last reduction: what a single thread would have spent.
    work_ns: u64 = 0,
    /// Window width at the last reduction: a change (zoom) empties the column caches.
    reduced_span: f64 = 0,

    pub fn init(gpa: std.mem.Allocator) Panel {
        const cpus = std.Thread.getCpuCount() catch 1;
        return .{ .gpa = gpa, .workers = std.math.clamp(cpus, 1, max_workers) };
    }

    pub fn deinit(self: *Panel) void {
        for (self.plots.items) |*plot| plot.deinit(self.gpa);
        self.plots.deinit(self.gpa);
        self.clearRestore();
        self.restore.deinit(self.gpa);
        self.stops_scratch.deinit(self.gpa);
        self.jobs.deinit(self.gpa);
        self.pending.deinit(self.gpa);
        self.pending_subscriptions.deinit(self.gpa);
        self.dropped_watches.deinit(self.gpa);
    }

    /// Moves the watches dropped since the last call to `out`.
    pub fn takeDroppedWatches(self: *Panel, out: *std.ArrayList(DroppedWatch)) void {
        out.appendSlice(self.gpa, self.dropped_watches.items) catch {};
        self.dropped_watches.clearRetainingCapacity();
    }

    /// Number of plots, for a drop target index.
    pub fn plotCount(self: *const Panel) usize {
        return self.plots.items.len;
    }

    /// Adds a source as a trace of plot `plot_index` (a new plot when null, when the kind does not match, or
    /// when it is already there) and follows it. Not to be called with the data lock held.
    pub fn addSignal(self: *Panel, session: *Session, source: u16, plot_index: ?usize) void {
        self.addTrace(session, source, plot_index, "", .{});
    }

    /// `addSignal` with a view rule for the trace. A non-empty `group` names the plot the trace goes to: the plot
    /// of that name, made when there is none (a drop target `plot_index` is ignored then).
    pub fn addTrace(self: *Panel, session: *Session, source: u16, plot_index: ?usize, group: []const u8, given: ViewRule) void {
        self.addLabeledTrace(session, source, plot_index, group, given, "");
    }

    /// `addTrace` showing `display` instead of the label of the source (empty: the label of the source).
    pub fn addLabeledTrace(self: *Panel, session: *Session, source: u16, plot_index: ?usize, group: []const u8, given: ViewRule, display: []const u8) void {
        var rule = given;
        var name: [max_name]u8 = undefined;
        var name_len: usize = 0;
        var digital = false;
        {
            session.data.lock();
            defer session.data.unlock();
            if (source >= session.data.sources.items.len) return;
            const entry = session.data.sources.items[source];
            name_len = @min(entry.label.len, max_name);
            @memcpy(name[0..name_len], entry.label[0..name_len]);
            digital = entry.digital;
            // A rule that says nothing takes the unit of the source.
            if (rule.unitText().len == 0 and rule.scale == 1 and rule.offset == 0) {
                rule.unit = entry.unit;
                rule.scale = entry.scale;
            }
        }
        var target: ?*Plot = null;
        if (group.len != 0) {
            for (self.plots.items) |*plot| {
                if (plot.digital == digital and std.mem.eql(u8, std.mem.sliceTo(&plot.group, 0), group)) {
                    if (plot.has(source)) return;
                    target = plot;
                    break;
                }
            }
            if (target == null) {
                self.plots.append(self.gpa, .{ .id = self.next_plot_id, .digital = digital }) catch return;
                self.next_plot_id += 1;
                target = &self.plots.items[self.plots.items.len - 1];
                const length = @min(group.len, view_rule.group_len - 1);
                @memcpy(target.?.group[0..length], group[0..length]);
            }
        } else if (plot_index) |index| if (index < self.plots.items.len) {
            const plot = &self.plots.items[index];
            if (plot.digital == digital and !plot.has(source)) target = plot;
        };
        if (target == null and group.len == 0) {
            // The last plot of the right kind takes it when no plot was aimed at.
            if (plot_index == null) {
                var i = self.plots.items.len;
                while (i > 0) {
                    i -= 1;
                    const plot = &self.plots.items[i];
                    if (plot.digital == digital) {
                        if (!plot.has(source)) target = plot;
                        break;
                    }
                }
                if (target == null and self.hasTraceOfKind(digital, source)) return;
            }
            if (target == null) {
                self.plots.append(self.gpa, .{ .id = self.next_plot_id, .digital = digital }) catch return;
                self.next_plot_id += 1;
                target = &self.plots.items[self.plots.items.len - 1];
            }
        }
        var trace: Trace = .{ .source = source, .name = name, .name_len = @intCast(name_len), .rule = rule };
        trace.display_len = @intCast(@min(display.len, max_name));
        @memcpy(trace.display[0..trace.display_len], display[0..trace.display_len]);
        target.?.traces.append(self.gpa, trace) catch return;
        session.subscribe(source);
    }

    fn hasTraceOfKind(self: *const Panel, digital: bool, source: u16) bool {
        for (self.plots.items) |plot| if (plot.digital == digital and plot.has(source)) return true;
        return false;
    }

    pub fn clear(self: *Panel) void {
        for (self.plots.items) |*plot| plot.deinit(self.gpa);
        self.plots.clearRetainingCapacity();
        self.clearRestore();
    }

    fn clearRestore(self: *Panel) void {
        for (self.restore.items) |*saved| saved.deinit(self.gpa);
        self.restore.clearRetainingCapacity();
        self.restore_sources_seen = std.math.maxInt(usize);
    }

    // Layout file.

    /// Writes the time window and the plots with their signals. Signals of a loaded file that no run has
    /// provided yet are written too, so saving before a run does not lose them.
    pub fn saveState(self: *const Panel, writer: *std.Io.Writer) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const scratch = arena.allocator();
        var specs: std.ArrayList(panel_state.PlotSpec) = .empty;
        for (self.plots.items) |plot| {
            var texts: std.ArrayList([]const u8) = .empty;
            for (plot.traces.items) |trace| {
                var text: std.Io.Writer.Allocating = .init(scratch);
                try view_rule.write(&text.writer, trace.nameText(), &trace.rule);
                try texts.append(scratch, text.written());
            }
            try specs.append(scratch, .{ .digital = plot.digital, .group = std.mem.sliceTo(&plot.group, 0), .auto_y = plot.auto_y, .traces = texts.items });
        }
        for (self.restore.items) |saved| {
            var texts: std.ArrayList([]const u8) = .empty;
            for (saved.traces.items) |text| try texts.append(scratch, text);
            try specs.append(scratch, .{ .digital = saved.digital, .group = saved.group, .auto_y = saved.auto_y, .traces = texts.items });
        }
        try panel_state.writePlots(writer, .{ .following = self.following, .span_ps = self.span_ps, .plots = specs.items });
    }

    /// Replaces the plots by those of `state`; the signals are looked up by label as soon as a run has them.
    pub fn loadState(self: *Panel, state: panel_state.PlotsState) !void {
        self.clear();
        self.following = state.following;
        self.span_ps = state.span_ps;
        for (state.plots) |spec| {
            var saved: SavedPlot = .{ .digital = spec.digital, .group = try self.gpa.dupe(u8, spec.group), .auto_y = spec.auto_y };
            errdefer saved.deinit(self.gpa);
            for (spec.traces) |text| {
                const copy = try self.gpa.dupe(u8, text);
                errdefer self.gpa.free(copy);
                try saved.traces.append(self.gpa, copy);
            }
            try self.restore.append(self.gpa, saved);
        }
    }

    /// Adds the saved signals whose label a source of the run now carries. Not to be called with the data lock held.
    fn resolveRestored(self: *Panel, session: *Session) void {
        if (self.restore.items.len == 0) return;
        {
            session.data.lock();
            defer session.data.unlock();
            const count = session.data.sources.items.len;
            if (count == self.restore_sources_seen) return;
            self.restore_sources_seen = count;
        }
        var plot_index: usize = 0;
        while (plot_index < self.restore.items.len) {
            const saved = &self.restore.items[plot_index];
            var i: usize = 0;
            while (i < saved.traces.items.len) {
                const parsed = view_rule.parse(saved.traces.items[i]) catch {
                    self.gpa.free(saved.traces.orderedRemove(i));
                    continue;
                };
                const source = self.findSource(session, parsed.expression) orelse {
                    i += 1;
                    continue;
                };
                const target = self.savedPlotIndex(saved) orelse {
                    i += 1;
                    continue;
                };
                self.addTrace(session, source, target, "", parsed.rule);
                self.gpa.free(saved.traces.orderedRemove(i));
            }
            if (saved.traces.items.len == 0) {
                saved.deinit(self.gpa);
                _ = self.restore.orderedRemove(plot_index);
            } else plot_index += 1;
        }
    }

    fn findSource(self: *const Panel, session: *Session, label: []const u8) ?u16 {
        _ = self;
        session.data.lock();
        defer session.data.unlock();
        for (session.data.sources.items, 0..) |source, id| {
            if (std.mem.eql(u8, source.label, label)) return @intCast(id);
        }
        return null;
    }

    /// Index of the plot made for `saved`, made on first use.
    fn savedPlotIndex(self: *Panel, saved: *SavedPlot) ?usize {
        if (saved.plot_id) |id| {
            for (self.plots.items, 0..) |plot, index| if (plot.id == id) return index;
        }
        var plot: Plot = .{ .id = self.next_plot_id, .digital = saved.digital, .auto_y = saved.auto_y };
        const length = @min(saved.group.len, view_rule.group_len - 1);
        @memcpy(plot.group[0..length], saved.group[0..length]);
        self.plots.append(self.gpa, plot) catch return null;
        saved.plot_id = self.next_plot_id;
        self.next_plot_id += 1;
        return self.plots.items.len - 1;
    }

    // Frame.

    pub fn draw(self: *Panel, session: *Session, snapshot: *const session_mod.Snapshot) void {
        self.drawToolbar(session);
        const avail = zgui.getContentRegionAvail();
        if (snapshot.state == .idle or snapshot.state == .connecting) {
            widgets.textDim("No run.", .{});
            return;
        }
        self.resolveRestored(session);
        if (self.plots.items.len == 0) {
            widgets.textDim("Drag a signal here from the Signals panel (or double-click it there).", .{});
            const area = zgui.getContentRegionAvail();
            zgui.dummy(.{ .w = area[0], .h = @max(area[1], 40) });
            if (zgui.beginDragDropTarget()) {
                if (zgui.acceptDragDropPayload(payload_type, .{})) |payload| {
                    self.pending.append(self.gpa, .{ .plot = null, .source = sourceOf(payload) }) catch {};
                }
                if (zgui.acceptDragDropPayload(watch_payload_type, .{})) |payload| {
                    self.dropped_watches.append(self.gpa, .{ .plot = null, .watch = watchOf(payload) }) catch {};
                }
                zgui.endDragDropTarget();
            }
        } else {
            self.drawLocked(session, avail[0], avail[1]);
        }
        // Drops and subscriptions touch the data lock themselves.
        for (self.pending.items) |dropped_signal| self.addSignal(session, dropped_signal.source, dropped_signal.plot);
        self.pending.clearRetainingCapacity();
        for (self.pending_subscriptions.items) |id| session.subscribe(id);
        self.pending_subscriptions.clearRetainingCapacity();
    }

    fn watchOf(payload: *const zgui.Payload) u32 {
        const bytes: [*]const u8 = @ptrCast(payload.data.?);
        return std.mem.readInt(u32, bytes[0..4], .little);
    }

    fn sourceOf(payload: *const zgui.Payload) u16 {
        const bytes: [*]const u8 = @ptrCast(payload.data.?);
        return std.mem.readInt(u16, bytes[0..2], .little);
    }

    fn drawToolbar(self: *Panel, session: *Session) void {
        if (zgui.checkbox("Follow", .{ .v = &self.following })) {
            if (self.following) self.span_ps = @max(self.x_max - self.x_min, 1);
        }
        zgui.sameLine(.{});
        if (self.following) {
            var span_ms = self.span_ps / 1e9;
            zgui.setNextItemWidth(110);
            if (zgui.inputDouble("span ms", .{ .v = &span_ms, .cfmt = "%.6g" }) and span_ms > 0) self.span_ps = span_ms * 1e9;
            zgui.sameLine(.{});
        }
        if (zgui.button("Fit", .{})) self.fit(session);
        zgui.sameLine(.{});
        if (zgui.button("Cursor", .{})) {
            self.cursor_set = true;
            self.cursor_ps = @round((self.x_min + self.x_max) / 2);
        }
        zgui.sameLine(.{});
        if (zgui.button("Clear", .{})) self.clear();
        zgui.setNextItemWidth(110);
        if (zgui.sliderInt("depth M", .{ .v = &self.depth_millions, .min = 1, .max = 16 })) {
            session.data.lock();
            session.data.setDepth(@as(usize, @intCast(self.depth_millions)) << 20);
            session.data.unlock();
        }
        zgui.sameLine(.{});
        widgets.textDim("{d:.1} M samples, {d:.0} MiB", .{
            @as(f64, @floatFromInt(self.samples_held)) / 1e6,
            @as(f64, @floatFromInt(self.bytes_held)) / (1 << 20),
        });
    }

    /// Shows everything held, stops following.
    fn fit(self: *Panel, session: *Session) void {
        session.data.lock();
        defer session.data.unlock();
        var first: ?u64 = null;
        for (self.plots.items) |plot| for (plot.traces.items) |trace| {
            if (trace.source >= session.data.histories.items.len) continue;
            const h = session.data.histories.items[trace.source] orelse continue;
            const t = h.firstTime() orelse continue;
            first = if (first) |f| @min(f, t) else t;
        };
        const end: f64 = @floatFromInt(session.data.end_ps);
        const begin: f64 = @floatFromInt(first orelse 0);
        self.x_min = begin;
        self.x_max = @max(end, begin + 1);
        self.following = false;
    }

    fn drawLocked(self: *Panel, session: *Session, width: f32, height: f32) void {
        const data = &session.data;
        data.lock();
        defer data.unlock();

        self.content_width = width;
        self.prune(data);
        const line = zgui.getTextLineHeightWithSpacing();
        const readout_height: f32 = if (self.cursor_set) @min(line * (@as(f32, @floatFromInt(self.traceCount())) + 1.5), 7 * line) else 0;
        const chips_height = line * 1.3;
        const plot_count: f32 = @floatFromInt(self.plots.items.len);
        const plots_height = @max(height - readout_height - 4, 60);
        const each = @max(plots_height / plot_count - chips_height, 70);

        // Window of the frame.
        const now: f64 = @floatFromInt(data.end_ps);
        if (self.following) {
            self.x_max = now;
            self.x_min = now - @max(self.span_ps, 1);
        }
        if (!(self.x_max > self.x_min)) self.x_max = self.x_min + 1;
        const expected_min = self.x_min;
        const expected_max = self.x_max;
        self.reduce(data, @max((self.width_override orelse width) - plot_margin, 32));

        for (self.plots.items, 0..) |*plot, plot_index| {
            self.drawPlot(data, plot, plot_index, width, each, chips_height);
        }

        // The user moved the window: stop following (links write the new range back to x_min / x_max).
        if (self.following and (@abs(self.x_min - expected_min) > 0.5 or @abs(self.x_max - expected_max) > 0.5)) {
            self.following = false;
        }
        if (self.cursor_set) self.drawReadout(data, readout_height);
    }

    fn traceCount(self: *const Panel) usize {
        var count: usize = 0;
        for (self.plots.items) |plot| count += plot.traces.items.len;
        return count;
    }

    /// Drops traces whose source changed under them (a new run) and asks for the subscription of the others.
    fn prune(self: *Panel, data: *watch_data.Data) void {
        var plot_index: usize = 0;
        while (plot_index < self.plots.items.len) {
            const plot = &self.plots.items[plot_index];
            var i: usize = 0;
            while (i < plot.traces.items.len) {
                const trace = &plot.traces.items[i];
                const stale = trace.source >= data.sources.items.len or
                    !std.mem.eql(u8, data.sources.items[trace.source].label, trace.nameText());
                if (stale) {
                    trace.points.deinit(self.gpa);
                    _ = plot.traces.orderedRemove(i);
                    continue;
                }
                if (!data.isSubscribed(trace.source)) self.pending_subscriptions.append(self.gpa, trace.source) catch {};
                i += 1;
            }
            if (plot.traces.items.len == 0) {
                plot.deinit(self.gpa);
                _ = self.plots.orderedRemove(plot_index);
            } else plot_index += 1;
        }
    }

    // Reduction.

    fn reduce(self: *Panel, data: *watch_data.Data, plot_width: f32) void {
        self.jobs.clearRetainingCapacity();
        var samples: usize = 0;
        var bytes: usize = 0;
        var window_samples: usize = 0;
        for (data.histories.items) |slot| if (slot) |h| {
            samples += h.count;
            bytes += h.bytes();
        };
        self.samples_held = samples;
        self.bytes_held = bytes;
        for (self.plots.items) |*plot| {
            for (plot.traces.items, 0..) |*trace, lane| {
                const source = data.histories.items[trace.source] orelse continue;
                const mapping: history.Mapping = if (plot.digital)
                    .{ .lane = @as(f64, @floatFromInt(lane)) * lane_pitch }
                else
                    .{ .scale = trace.rule.scale, .offset = trace.rule.offset };
                const shape: history.Shape = if (plot.digital) .digital else .analog;
                const columns: usize = @intFromFloat(@max(plot_width / @as(f32, if (plot.digital) digital_pixels_per_column else analog_pixels_per_column), 8));
                const key: Key = .{
                    .version = data.version,
                    .t0 = self.x_min,
                    .t1 = self.x_max,
                    .columns = columns,
                    .mapping = mapping,
                    .shape = shape,
                    .valid = true,
                };
                if (trace.key.eql(key)) continue;
                trace.key = key;
                window_samples += source.count;
                self.jobs.append(self.gpa, .{
                    .source = source,
                    .source_id = trace.source,
                    .trace = trace,
                    .shape = shape,
                    .mapping = mapping,
                    .t0 = self.x_min,
                    .t1 = self.x_max,
                    .columns = columns,
                }) catch {};
            }
        }
        if (self.jobs.items.len == 0) {
            self.reduction_ns = 0;
            return;
        }
        const started = std.Io.Clock.awake.now(data.io);
        // Threads pay off for a cold start (first frame, new zoom level); with warm column caches the work is
        // far below the cost of starting them.
        const span = self.x_max - self.x_min;
        const cold = @abs(span - self.reduced_span) > span * 0.001;
        self.reduced_span = span;
        const heavy = window_samples >= parallel_threshold and (cold or self.work_ns > parallel_work_ns);
        const worker_count = if (heavy) @min(self.workers, self.jobs.items.len) else 1;
        if (worker_count <= 1) {
            runJobs(data.io, self.gpa, self.jobs.items, 0, 1);
        } else {
            var threads: [max_workers]std.Thread = undefined;
            var spawned: usize = 0;
            for (1..worker_count) |worker| {
                threads[spawned] = std.Thread.spawn(.{}, runJobs, .{ data.io, self.gpa, self.jobs.items, worker, worker_count }) catch break;
                spawned += 1;
            }
            runJobs(data.io, self.gpa, self.jobs.items, 0, worker_count);
            // A worker that did not start leaves its share undone.
            for (spawned + 1..worker_count) |worker| runJobs(data.io, self.gpa, self.jobs.items, worker, worker_count);
            for (threads[0..spawned]) |thread| thread.join();
        }
        self.work_ns = 0;
        for (self.jobs.items) |job| self.work_ns += job.ns;
        self.reduction_ns = @intCast(started.untilNow(data.io, .awake).toNanoseconds());
    }

    fn runJobs(io: std.Io, gpa: std.mem.Allocator, jobs: []Job, first: usize, stride: usize) void {
        for (jobs) |*job| {
            if (job.source_id % stride != first) continue;
            const started = std.Io.Clock.awake.now(io);
            job.source.decimate(gpa, job.t0, job.t1, job.columns, job.shape, job.mapping, &job.trace.points) catch {
                job.trace.key.valid = false;
            };
            job.ns = @intCast(started.untilNow(io, .awake).toNanoseconds());
        }
    }

    // Drawing.

    fn drawPlot(self: *Panel, data: *watch_data.Data, plot: *Plot, plot_index: usize, width: f32, height: f32, chips_height: f32) void {
        _ = chips_height;
        zgui.pushIntId(@intCast(plot.id));
        defer zgui.popId();
        var removed_trace: ?usize = null;
        for (plot.traces.items, 0..) |*trace, i| {
            var chip: [max_name + 8:0]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&chip, "{s} x##{d}", .{ trace.displayText(), trace.source }, 0) catch continue;
            // Chips wrap like text: on the same line when the next one fits in the panel.
            if (i > 0) {
                const next_width = zgui.calcTextSize(text, .{})[0] + 2 * zgui.getStyle().frame_padding[0] + zgui.getStyle().item_spacing[0];
                if (zgui.getCursorPosX() + next_width < zgui.getWindowWidth()) zgui.sameLine(.{});
            }
            if (zgui.smallButton(text)) removed_trace = i;
            if (zgui.beginPopupContextItem()) {
                zgui.textUnformatted(trace.displayText());
                if (!plot.digital) {
                    zgui.setNextItemWidth(120);
                    _ = zgui.inputDouble("scale", .{ .v = &trace.rule.scale, .cfmt = "%.6g" });
                    zgui.setNextItemWidth(120);
                    _ = zgui.inputDouble("offset", .{ .v = &trace.rule.offset, .cfmt = "%.6g" });
                    zgui.setNextItemWidth(120);
                    _ = zgui.inputText("unit", .{ .buf = trace.rule.unit[0..view_rule.unit_len :0] });
                }
                if (zgui.smallButton("Remove")) {
                    removed_trace = i;
                    zgui.closeCurrentPopup();
                }
                zgui.endPopup();
            }
        }
        if (!plot.digital) {
            zgui.sameLine(.{});
            _ = zgui.checkbox("auto y", .{ .v = &plot.auto_y });
        }
        if (removed_trace) |i| {
            plot.traces.items[i].points.deinit(self.gpa);
            _ = plot.traces.orderedRemove(i);
        }

        // Margin around auto-fitted data so edge curves are not clipped by the frame.
        zgui.plot.pushStyleVar2f(.{ .idx = .fit_padding, .v = .{ 0, 0.08 } });
        defer zgui.plot.popStyleVar(.{});
        if (!zgui.plot.beginPlot("##plot", .{ .w = width, .h = height, .flags = .{ .no_title = true } })) return;
        defer zgui.plot.endPlot();
        zgui.plot.setupAxis(.x1, .{ .flags = .{ .no_label = true } });
        zgui.plot.setupAxisFormat(.x1, formatTime, null);
        c2kPlot_SetupAxisLinks(0, &self.x_min, &self.x_max);
        if (plot.digital) {
            const lanes: f64 = @floatFromInt(@max(plot.traces.items.len, 1));
            zgui.plot.setupAxis(.y1, .{ .flags = .{ .lock_min = true, .lock_max = true, .no_tick_labels = true, .no_grid_lines = true, .no_tick_marks = true } });
            zgui.plot.setupAxisLimits(.y1, .{ .min = -0.4, .max = (lanes - 1) * lane_pitch + 1.4, .cond = .always });
        } else {
            zgui.plot.setupAxis(.y1, .{ .flags = .{ .auto_fit = plot.auto_y, .range_fit = plot.auto_y } });
            if (plot.box_range_y) |range| {
                zgui.plot.setupAxisLimits(.y1, .{ .min = range[0], .max = range[1], .cond = .always });
                plot.box_range_y = null;
            }
        }
        zgui.plot.setupLegend(.north_west, .{});

        for (plot.traces.items, 0..) |*trace, i| {
            var label: [max_name + 24:0]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&label, "{s}##t{d}", .{ trace.displayText(), i }, 0) catch continue;
            if (trace.rule.color) |color| zgui.plot.setNextLineStyle(.{ .col = color });
            zgui.plot.plotLine(text, f64, .{ .xv = trace.points.xs.items, .yv = trace.points.ys.items });
        }
        self.drawStops(data);
        if (self.cursor_set) {
            const color = [4]f32{ 1, 0.85, 0.2, 1 };
            _ = c2kPlot_DragLineX(@intCast(plot.id), &self.cursor_ps, &color, 1.5);
        }
        if (!plot.digital and plot.auto_y) {
            trackBoxSelect(plot);
            // A wheel or drag on the Y axis strip is ignored while auto-fitting: turn it off so the next frame zooms or pans Y.
            if (c2kPlot_YAxisGesture()) plot.auto_y = false;
        }
        if (zgui.plot.isPlotHovered() and zgui.isMouseClicked(.middle)) {
            self.cursor_ps = @max(@round(zgui.plot.getPlotMousePos(.{})[0]), 0);
            self.cursor_set = true;
        }
        if (c2kPlot_BeginDragDropTargetPlot()) {
            if (zgui.acceptDragDropPayload(payload_type, .{})) |payload| {
                self.pending.append(self.gpa, .{ .plot = plot_index, .source = sourceOf(payload) }) catch {};
            }
            if (zgui.acceptDragDropPayload(watch_payload_type, .{})) |payload| {
                self.dropped_watches.append(self.gpa, .{ .plot = plot_index, .watch = watchOf(payload) }) catch {};
            }
            zgui.endDragDropTarget();
        }
    }

    /// Makes a box-select zoom vertically under `auto y`: ImPlot only applies its horizontal extent then. A box
    /// that is tall enough turns `auto y` off and sets the Y range to the box.
    fn trackBoxSelect(plot: *Plot) void {
        if (zgui.plot.isPlotHovered() and zgui.isMouseClicked(.right)) {
            plot.box_start = .{ zgui.getMousePos()[1], zgui.plot.getPlotMousePos(.{})[1] };
        }
        const start = plot.box_start orelse return;
        if (zgui.isMouseClicked(.left)) plot.box_start = null; // cancels the box
        if (!zgui.isMouseReleased(.right)) return;
        plot.box_start = null;
        if (zgui.isKeyDown(.left_alt) or zgui.isKeyDown(.right_alt)) return; // horizontal-only box
        if (@abs(zgui.getMousePos()[1] - start[0]) <= 2) return;
        const end = zgui.plot.getPlotMousePos(.{})[1];
        plot.box_range_y = .{ @min(start[1], end), @max(start[1], end) };
        plot.auto_y = false;
    }

    /// Times at which the run stopped, as vertical lines.
    fn drawStops(self: *Panel, data: *watch_data.Data) void {
        if (data.stops.items.len == 0) return;
        self.stops_scratch.clearRetainingCapacity();
        for (data.stops.items) |stop| self.stops_scratch.append(self.gpa, @floatFromInt(stop)) catch return;
        zgui.plot.pushStyleColor4f(.{ .idx = .line, .c = .{ 0.9, 0.35, 0.35, 0.6 } });
        defer zgui.plot.popStyleColor(.{});
        c2kPlot_PlotInfLinesX("##stops", self.stops_scratch.items.ptr, @intCast(self.stops_scratch.items.len));
    }

    fn drawReadout(self: *Panel, data: *watch_data.Data, height: f32) void {
        const time_ps: u64 = @intFromFloat(@min(@max(self.cursor_ps, 0), 1.8e19));
        var buffer: [48]u8 = undefined;
        zgui.text("cursor {d} ps  ({s})", .{ time_ps, units.timeText(&buffer, @floatFromInt(time_ps)) });
        if (!zgui.beginChild("##readout", .{ .h = @max(height - zgui.getTextLineHeightWithSpacing(), 20) })) {
            zgui.endChild();
            return;
        }
        defer zgui.endChild();
        for (self.plots.items) |plot| for (plot.traces.items) |trace| {
            const h = data.histories.items[trace.source] orelse continue;
            const unit = trace.rule.unitText();
            if (h.valueAt(time_ps)) |raw| {
                const shown = if (plot.digital) raw else trace.rule.shown(raw);
                zgui.text("{s}: {d:.6} {s}", .{ trace.displayText(), shown, unit });
            } else {
                zgui.text("{s}: no value", .{trace.displayText()});
            }
            if (h.nearestEdge(time_ps)) |edge| {
                zgui.sameLine(.{});
                const delta: i128 = @as(i128, edge) - @as(i128, time_ps);
                widgets.textDim("   nearest edge {d} ps ({d} ps from cursor)", .{ edge, delta });
            }
        };
    }
};

fn formatTime(value: f64, buffer: []u8, user_data: ?*anyopaque) [:0]u8 {
    _ = user_data;
    return units.timeText(buffer, value);
}
