//! Native UI: window, shell (top bar, status bar), panel layout and the link to
//! an emulator run. The panels are placeholders filled by the following
//! milestones; the shell and the layout are final.
//!
//! The render loop sleeps until an event arrives (input, or the session's
//! `wake`), draws a few more frames for the layout to settle, and runs
//! continuously only while the emulator runs.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const emu = @import("c2kemu");
const rl = @import("raylib");
const zgui = @import("zgui");
const layout = @import("layout.zig");
const layout_file = @import("layout_file.zig");
const availability = @import("availability.zig");

const session_mod = @import("session.zig");
const theme = @import("theme.zig");
const plot_panel = @import("plot_panel.zig");
const signal_browser = @import("signal_browser.zig");
const watch_panel = @import("watch_panel.zig");
const source_panel = @import("source_panel.zig");
const peripheral_panel = @import("peripheral_panel.zig");
const input_panel = @import("input_panel.zig");
const board_panel = @import("board_panel.zig");
const system_panel = @import("system_panel.zig");
const can_panel = @import("can_panel.zig");
const console_panel = @import("console_panel.zig");
const memory_panel = @import("memory_panel.zig");
const call_stack_panel = @import("call_stack_panel.zig");
const debug_state = @import("debug_state.zig");
const synthetic = @import("synthetic.zig");
const cycles = @import("cycles.zig");

const Session = session_mod.Session;

extern fn rlImGuiSetup(dark: bool) void;
extern fn rlImGuiBegin() void;
extern fn rlImGuiEnd() void;
extern fn rlImGuiShutdown() void;
/// Wakes `glfwWaitEvents` (the raylib event wait) from any thread.
extern fn glfwPostEmptyEvent() void;
/// Blocks until the window system or `glfwPostEmptyEvent` delivers an event.
extern fn glfwWaitEvents() void;

fn wake() void {
    glfwPostEmptyEvent();
}

const Panel = enum(u8) {
    source,
    console,
    plot,
    watch,
    signals,
    locals,
    registers,
    stack,
    breakpoints,
    flow,
    memory,
    postmortem,
    peripherals,
    inputs,
    board,
    can,
    system,

    fn title(self: Panel) [:0]const u8 {
        return switch (self) {
            .source => "Source",
            .console => "Console",
            .plot => "Plot",
            .watch => "Watch",
            .signals => "Signals",
            .locals => "Locals",
            .registers => "Registers",
            .stack => "Call stack",
            .breakpoints => "Breakpoints",
            .flow => "History",
            .memory => "Memory",
            .postmortem => "Post-mortem",
            .peripherals => "Peripherals",
            .inputs => "Inputs",
            .board => "Board",
            .can => "CAN",
            .system => "System",
        };
    }
};

/// Panel names in id order: how the layout file refers to panels.
const panel_names = blk: {
    const fields = std.meta.fieldNames(Panel);
    var names: [fields.len][]const u8 = undefined;
    for (fields, 0..) |field, i| names[i] = field;
    break :blk names;
};

const panel_count = panel_names.len;

fn panelIds() layout.PanelIds {
    return .{
        .source = @intFromEnum(Panel.source),
        .console = @intFromEnum(Panel.console),
        .plot = @intFromEnum(Panel.plot),
        .watch = @intFromEnum(Panel.watch),
        .signals = @intFromEnum(Panel.signals),
        .locals = @intFromEnum(Panel.locals),
        .registers = @intFromEnum(Panel.registers),
        .stack = @intFromEnum(Panel.stack),
        .breakpoints = @intFromEnum(Panel.breakpoints),
        .flow = @intFromEnum(Panel.flow),
        .memory = @intFromEnum(Panel.memory),
        .postmortem = @intFromEnum(Panel.postmortem),
        .peripherals = @intFromEnum(Panel.peripherals),
        .inputs = @intFromEnum(Panel.inputs),
        .board = @intFromEnum(Panel.board),
        .can = @intFromEnum(Panel.can),
        .system = @intFromEnum(Panel.system),
    };
}

/// Entries of the View menu.
const view_groups = [_]struct { title: [:0]const u8, panels: []const Panel }{
    .{ .title = "Code", .panels = &.{ .source, .flow, .postmortem } },
    .{ .title = "Data", .panels = &.{ .watch, .signals, .locals, .registers, .memory, .peripherals } },
    .{ .title = "Run", .panels = &.{ .console, .breakpoints, .stack } },
    .{ .title = "Co-simulation", .panels = &.{ .plot, .inputs, .board, .can, .system } },
};

/// Panels of the default tab group of `panel`, tried when a re-enabled panel has no remembered neighbour.
fn defaultGroup(panel: Panel) []const Panel {
    return switch (panel) {
        .stack, .breakpoints, .flow, .memory, .postmortem, .peripherals, .console => &.{ .stack, .breakpoints, .flow, .memory, .postmortem, .peripherals, .console },
        .watch, .locals, .registers, .signals, .inputs, .board, .can, .system => &.{ .watch, .locals, .registers, .signals, .inputs, .board, .can, .system },
        .source, .plot => &.{},
    };
}

/// A change of the visible panels, applied between frames: the tree is walked while panels are drawn.
const ViewChange = union(enum) {
    show: Panel,
    hide: Panel,
    show_all,
    reset,
};

const top_bar_height: f32 = 44;
const status_bar_height: f32 = 26;
/// Frames still drawn after the last input, for hover and pinned positions to settle.
const settle_frames = 3;
const max_recent = 8;

const path_len = 512;

const RunConfiguration = struct {
    image: [path_len:0]u8 = std.mem.zeroes([path_len:0]u8),
    board: [path_len:0]u8 = std.mem.zeroes([path_len:0]u8),
};

const speeds = [_]struct { label: [:0]const u8, factor: f64 }{
    .{ .label = "Maximum", .factor = 0 },
    .{ .label = "Real time", .factor = 1 },
    .{ .label = "x0.1", .factor = 0.1 },
    .{ .label = "x0.01", .factor = 0.01 },
};

/// A panel the UI file forces shown or hidden.
const ViewEntry = struct { name: []u8, shown: bool };

/// One-shot hiding of the panels without data, for a project opened without a layout file.
const Prune = struct {
    /// Armed at start; cleared once the panels were pruned.
    enabled: bool = false,
    asked: bool = false,
    tag: u32 = 0,
    /// `c2k/info` answered.
    answered: bool = false,
    has_lines: bool = false,
    has_variables: bool = false,
    /// `c2k/ui/config` asked and answered (or refused).
    config_tag: u32 = 0,
    config_answered: bool = false,
    /// Signals to plot from the UI file.
    preloaded: std.ArrayList(Preloaded) = .empty,
    /// Panels forced shown or hidden by the UI file.
    view: std.ArrayList(ViewEntry) = .empty,
    /// Frames since the run answered, for the missing-signal warning.
    frames_waiting: u32 = 0,

    const Preloaded = struct { label: []u8, display: []u8, plotted: bool = false, warned: bool = false };

    fn deinit(self: *Prune, gpa: std.mem.Allocator) void {
        for (self.preloaded.items) |item| {
            gpa.free(item.label);
            gpa.free(item.display);
        }
        self.preloaded.deinit(gpa);
        for (self.view.items) |item| gpa.free(item.name);
        self.view.deinit(gpa);
    }

    fn explicit(self: *const Prune, name: []const u8) ?bool {
        for (self.view.items) |item| {
            if (std.mem.eql(u8, item.name, name)) return item.shown;
        }
        return null;
    }
};

const App = struct {
    gpa: std.mem.Allocator,
    session: Session,
    tree: layout.Tree,
    rects: [64]layout.Rect = undefined,
    /// Split whose bar is being dragged.
    dragging: ?layout.NodeIndex = null,
    snapshot: session_mod.Snapshot = .{},
    open_form: RunConfiguration = .{},
    port_text: [8:0]u8 = std.mem.zeroes([8:0]u8),
    recent: [max_recent]RunConfiguration = undefined,
    recent_count: usize = 0,
    speed_index: usize = 0,
    open_requested: bool = false,
    attach_requested: bool = false,
    io: std.Io,
    /// Run registry directory (`c2kemu --observable`), null when unknown.
    registry_dir: ?[]u8 = null,
    /// Holds `runs`.
    registry_arena: std.heap.ArenaAllocator,
    /// Observable runs, as last listed.
    runs: []const emu.run_registry.Entry = &.{},
    /// Development aid: tab to bring forward in its group during the first frames.
    startup_panel: ?Panel = null,
    /// Panel to bring forward on this frame (a click-through of the System panel).
    select_panel: ?Panel = null,
    frame_count: u32 = 0,
    plots: plot_panel.Panel,
    browser: signal_browser.Browser,
    watches: watch_panel.Watches,
    source: source_panel.Panel,
    debug: debug_state.State,
    memory: memory_panel.Panel,
    console: console_panel.Panel,
    peripherals: peripheral_panel.Panel,
    inputs: input_panel.Panel,
    board: board_panel.Panel = .{},
    system: system_panel.Panel,
    can: can_panel.Panel,
    /// Per panel, a panel that shared its group when it was hidden: where it goes back to.
    peers: [panel_count]?u8 = @splat(null),
    view_change: ?ViewChange = null,
    prune: Prune = .{},

    fn isShown(self: *const App, panel: Panel) bool {
        return self.tree.findPanel(@intFromEnum(panel)) != null;
    }

    fn hidePanel(self: *App, panel: Panel) void {
        const id = @intFromEnum(panel);
        const index = self.tree.findPanel(id) orelse return;
        const leaf = self.tree.nodes.items[index].leaf;
        self.peers[id] = null;
        for (leaf.panels[0..leaf.panel_count]) |other| {
            if (other != id) {
                self.peers[id] = other;
                break;
            }
        }
        _ = self.tree.removePanel(self.gpa, id) catch {};
    }

    fn showPanel(self: *App, panel: Panel) void {
        const id = @intFromEnum(panel);
        if (self.isShown(panel)) return;
        // Each edge insertion adds two nodes to a tree solved into a fixed rectangle table.
        if (self.tree.nodes.items.len + 2 > self.rects.len) return;
        const target: layout.Target = target: {
            if (self.peers[id]) |peer| {
                if (self.tree.findPanel(peer)) |index| break :target .{ .leaf = index };
            }
            for (defaultGroup(panel)) |other| {
                if (self.tree.findPanel(@intFromEnum(other))) |index| break :target .{ .leaf = index };
            }
            break :target .{ .edge = switch (panel) {
                .source => .left,
                .plot => .right,
                else => .bottom,
            } };
        };
        _ = self.tree.insertPanel(self.gpa, id, target) catch {};
    }

    fn resetLayout(self: *App) void {
        const fresh = layout.defaultTree(self.gpa, panelIds()) catch return;
        self.tree.deinit(self.gpa);
        self.tree = fresh;
        self.peers = @splat(null);
    }

    fn applyViewChange(self: *App) void {
        const change = self.view_change orelse return;
        self.view_change = null;
        switch (change) {
            .show => |panel| self.showPanel(panel),
            .hide => |panel| self.hidePanel(panel),
            .show_all => for (view_groups) |group| for (group.panels) |panel| self.showPanel(panel),
            .reset => self.resetLayout(),
        }
    }

    fn remember(self: *App, entry: RunConfiguration) void {
        const image = std.mem.sliceTo(&entry.image, 0);
        // Most recent first, no duplicates.
        var kept: usize = 0;
        var i: usize = 0;
        while (i < self.recent_count) : (i += 1) {
            if (std.mem.eql(u8, std.mem.sliceTo(&self.recent[i].image, 0), image) and
                std.mem.eql(u8, std.mem.sliceTo(&self.recent[i].board, 0), std.mem.sliceTo(&entry.board, 0))) continue;
            self.recent[kept] = self.recent[i];
            kept += 1;
        }
        const count = @min(kept, max_recent - 1);
        std.mem.copyBackwards(RunConfiguration, self.recent[1 .. count + 1], self.recent[0..count]);
        self.recent[0] = entry;
        self.recent_count = count + 1;
    }

    fn startRun(self: *App, entry: RunConfiguration) void {
        const image = std.mem.sliceTo(&entry.image, 0);
        if (image.len == 0) return;
        const board = std.mem.sliceTo(&entry.board, 0);
        self.session.start(.{ .spawn = .{ .image = image, .board = if (board.len == 0) null else board } }) catch return;
        self.remember(entry);
        self.speed_index = 0;
    }

    fn attach(self: *App, port: u16) void {
        self.session.start(.{ .attach = port }) catch return;
        self.speed_index = 0;
    }

    /// Lists the observable runs again.
    fn refreshRuns(self: *App) void {
        _ = self.registry_arena.reset(.retain_capacity);
        self.runs = &.{};
        const directory = self.registry_dir orelse return;
        self.runs = emu.run_registry.list(self.registry_arena.allocator(), self.io, directory) catch &.{};
    }

    /// Attaches to the observable run `key` names (process id, name, or
    /// debug port), or to the debug port `key` when it is a number. False
    /// when it names nothing.
    fn attachTo(self: *App, key: []const u8) bool {
        self.refreshRuns();
        if (emu.run_registry.find(self.runs, key)) |entry| {
            self.attach(entry.dapPort);
            return true;
        }
        const port = std.fmt.parseInt(u16, key, 10) catch return false;
        self.attach(port);
        return true;
    }
};

const pinned_flags: zgui.WindowFlags = .{
    .no_title_bar = true,
    .no_resize = true,
    .no_move = true,
    .no_collapse = true,
    .no_saved_settings = true,
    .no_scrollbar = true,
    .no_docking = true,
};

fn runStateText(snapshot: *const session_mod.Snapshot) []const u8 {
    if (snapshot.state == .ended and snapshot.detached) return "detached";
    return switch (snapshot.state) {
        .idle => "no run",
        .connecting => "connecting",
        .held => "stopped",
        .running => "running",
        .ended => "ended",
        .failed => "failed",
    };
}

fn drawTopBar(app: *App, width: f32) void {
    zgui.setNextWindowPos(.{ .x = 0, .y = 0, .cond = .always });
    zgui.setNextWindowSize(.{ .w = width, .h = top_bar_height, .cond = .always });
    if (zgui.begin("##top", .{ .flags = pinned_flags })) {
        const state = app.snapshot.state;
        const linked = app.session.active();
        const held = state == .held;
        const running = state == .running;
        if (zgui.button("Open...", .{})) app.open_requested = true;
        zgui.sameLine(.{});
        if (zgui.button("Attach...", .{})) app.attach_requested = true;
        zgui.sameLine(.{});
        drawViewMenu(app);
        zgui.sameLine(.{ .spacing = 24 });

        zgui.beginDisabled(.{ .disabled = !held });
        theme.beginPrimary();
        if (zgui.button("Run", .{})) app.session.command(.run);
        theme.endPrimary();
        zgui.endDisabled();
        zgui.sameLine(.{});
        zgui.beginDisabled(.{ .disabled = !running });
        if (zgui.button("Pause", .{})) app.session.command(.pause);
        zgui.endDisabled();
        zgui.sameLine(.{});
        zgui.beginDisabled(.{ .disabled = !held });
        if (zgui.button("Over", .{})) app.session.command(.step_over);
        zgui.sameLine(.{});
        if (zgui.button("In", .{})) app.session.command(.step_in);
        zgui.sameLine(.{});
        if (zgui.button("Out", .{})) app.session.command(.step_out);
        zgui.sameLine(.{});
        if (zgui.button("Instr", .{})) app.session.command(.step_instruction);
        zgui.endDisabled();
        zgui.sameLine(.{});
        // The DAP adapter has no restart request: reset is a stop followed by a new run.
        zgui.beginDisabled(.{ .disabled = true });
        _ = zgui.button("Reset", .{});
        zgui.endDisabled();
        zgui.sameLine(.{});
        zgui.beginDisabled(.{ .disabled = !linked });
        // Stopping an attached run only detaches from it.
        if (zgui.button(if (app.session.origin_spawn) "Stop" else "Detach", .{})) app.session.command(.stop);
        zgui.endDisabled();
        zgui.sameLine(.{ .spacing = 24 });

        zgui.beginDisabled(.{ .disabled = !(linked and app.snapshot.speed_adjustable) });
        zgui.setNextItemWidth(110);
        if (zgui.beginCombo("Speed", .{ .preview_value = speeds[app.speed_index].label })) {
            for (speeds, 0..) |speed, index| {
                if (zgui.selectable(speed.label, .{ .selected = index == app.speed_index })) {
                    app.speed_index = index;
                    app.session.setSpeed(speed.factor);
                }
            }
            zgui.endCombo();
        }
        zgui.endDisabled();
    }
    zgui.end();
}

/// Button opening the list of panels, one checkbox each.
fn drawViewMenu(app: *App) void {
    if (zgui.button("View", .{})) zgui.openPopup("##view", .{});
    if (!zgui.beginPopup("##view", .{})) return;
    for (view_groups, 0..) |group, group_index| {
        if (group_index != 0) zgui.separator();
        zgui.textUnformatted(group.title);
        for (group.panels) |panel| {
            var shown = app.isShown(panel);
            var label: [48]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&label, "{s}##view{d}", .{ panel.title(), @intFromEnum(panel) }, 0) catch continue;
            if (zgui.checkbox(text, .{ .v = &shown })) {
                app.view_change = if (shown) .{ .show = panel } else .{ .hide = panel };
            }
        }
    }
    zgui.separator();
    if (zgui.selectable("Show all", .{})) app.view_change = .show_all;
    if (zgui.selectable("Reset layout", .{})) app.view_change = .reset;
    zgui.endPopup();
}

fn drawStatusBar(app: *App, width: f32, y: f32) void {
    zgui.setNextWindowPos(.{ .x = 0, .y = y, .cond = .always });
    zgui.setNextWindowSize(.{ .w = width, .h = status_bar_height, .cond = .always });
    if (zgui.begin("##status", .{ .flags = pinned_flags })) {
        const snap = &app.snapshot;
        const figures = snap.figures;
        var buffer: [256]u8 = undefined;
        const emulated_ms = @as(f64, @floatFromInt(figures.emulated_ps)) / 1e9;
        const line = std.fmt.bufPrint(&buffer, "{s}   |   t = {d:.3} ms   |   {d} cycles   |   SYSCLK {d:.1} MHz   |   wall/emulated {d:.2}   |   lag {d:.3} ms   |   dropped {d}", .{
            runStateText(snap),
            emulated_ms,
            figures.cycles,
            @as(f64, @floatFromInt(figures.sysclk_hz)) / 1e6,
            figures.wall_ratio,
            @as(f64, @floatFromInt(figures.lag_ps)) / 1e9,
            figures.dropped_samples,
        }) catch "";
        zgui.textUnformatted(line);
    }
    zgui.end();
}

fn drawPopups(app: *App) void {
    if (app.open_requested) {
        zgui.openPopup("Open image", .{});
        app.open_requested = false;
    }
    if (app.attach_requested) {
        app.refreshRuns();
        zgui.openPopup("Attach to a run", .{});
        app.attach_requested = false;
    }
    if (zgui.beginPopupModal("Open image", .{ .flags = .{ .always_auto_resize = true } })) {
        zgui.setNextItemWidth(520);
        _ = zgui.inputText("Image (.out, .hex)", .{ .buf = app.open_form.image[0..] });
        zgui.setNextItemWidth(520);
        _ = zgui.inputText("Board file (optional)", .{ .buf = app.open_form.board[0..] });
        if (app.recent_count != 0) {
            zgui.separator();
            zgui.textUnformatted("Recent");
            for (app.recent[0..app.recent_count], 0..) |entry, index| {
                var label: [path_len + 32]u8 = undefined;
                const image = std.mem.sliceTo(&entry.image, 0);
                const board = std.mem.sliceTo(&entry.board, 0);
                const text = std.fmt.bufPrintSentinel(&label, "{s}{s}{s}###recent{d}", .{ image, if (board.len != 0) "  +  " else "", board, index }, 0) catch continue;
                if (zgui.selectable(text, .{})) app.open_form = entry;
            }
        }
        zgui.separator();
        if (zgui.button("Start", .{})) {
            app.startRun(app.open_form);
            zgui.closeCurrentPopup();
        }
        zgui.sameLine(.{});
        if (zgui.button("Cancel", .{})) zgui.closeCurrentPopup();
        zgui.endPopup();
    }
    if (zgui.beginPopupModal("Attach to a run", .{ .flags = .{ .always_auto_resize = true } })) {
        zgui.textUnformatted("Observable runs (c2kemu --observable)");
        if (app.runs.len == 0) zgui.textUnformatted("    none running");
        const now_s = std.Io.Clock.real.now(app.io).toSeconds();
        for (app.runs, 0..) |entry, index| {
            var label: [2 * path_len + 128]u8 = undefined;
            var age: [32]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&label, "{s}    {s}{s}{s}    pid {d}, started {s} ago###run{d}", .{
                entry.name,
                entry.image,
                if (entry.board.len != 0) "  +  " else "",
                entry.board,
                entry.pid,
                formatAge(&age, now_s - entry.startTime),
                index,
            }, 0) catch continue;
            if (zgui.selectable(text, .{})) {
                app.attach(entry.dapPort);
                zgui.closeCurrentPopup();
            }
        }
        if (zgui.button("Refresh", .{})) app.refreshRuns();
        zgui.separator();
        zgui.textUnformatted("Debug port of a running emulator (c2kemu --dap <port>)");
        _ = zgui.inputText("Port", .{ .buf = app.port_text[0..], .flags = .{ .chars_decimal = true } });
        zgui.separator();
        if (zgui.button("Attach", .{})) {
            if (std.fmt.parseInt(u16, std.mem.sliceTo(&app.port_text, 0), 10)) |port| {
                app.attach(port);
                zgui.closeCurrentPopup();
            } else |_| {}
        }
        zgui.sameLine(.{});
        if (zgui.button("Cancel", .{})) zgui.closeCurrentPopup();
        zgui.endPopup();
    }
}

/// `12s`, `3m 05s`, `2h 10m`.
fn formatAge(buffer: []u8, seconds: i64) []const u8 {
    const s: u64 = @intCast(@max(seconds, 0));
    return (if (s < 60)
        std.fmt.bufPrint(buffer, "{d}s", .{s})
    else if (s < 3600)
        std.fmt.bufPrint(buffer, "{d}m {d:0>2}s", .{ s / 60, s % 60 })
    else
        std.fmt.bufPrint(buffer, "{d}h {d:0>2}m", .{ s / 3600, s / 60 % 60 })) catch "";
}

fn drawPanel(app: *App, panel: Panel) void {
    const snap = &app.snapshot;
    switch (panel) {
        .source => app.source.draw(&app.session, snap, &app.watches),
        .console => app.console.draw(&app.session, &app.debug, snap),
        .plot => app.plots.draw(&app.session, snap),
        .watch => app.watches.draw(.user, &app.session, &app.plots, snap),
        .locals => app.watches.draw(.locals, &app.session, &app.plots, snap),
        .registers => app.watches.draw(.registers, &app.session, &app.plots, snap),
        .stack => call_stack_panel.draw(&app.debug, snap),
        .breakpoints => app.source.drawBreakpoints(&app.session),
        .flow => app.source.drawFlow(&app.session),
        .memory => app.memory.draw(&app.session, snap),
        .postmortem => app.source.drawPostmortem(&app.session, snap),
        .peripherals => app.peripherals.draw(),
        .inputs => app.inputs.draw(&app.session),
        .board => app.board.draw(&app.inputs, &app.session),
        .can => app.can.draw(&app.session),
        .system => app.system.draw(&app.session, &app.inputs),
        .signals => app.browser.draw(&app.session, &app.plots, &app.watches),
    }
}

fn drawLeaf(app: *App, index: usize, leaf: layout.Node.Leaf, rect: layout.Rect) void {
    zgui.setNextWindowPos(.{ .x = rect.x, .y = rect.y, .cond = .always });
    zgui.setNextWindowSize(.{ .w = rect.w, .h = rect.h, .cond = .always });
    var id: [24]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&id, "##leaf{d}", .{index}, 0) catch return;
    var flags = pinned_flags;
    flags.no_scrollbar = false;
    if (zgui.begin(name, .{ .flags = flags })) {
        if (leaf.panel_count > 1) {
            if (zgui.beginTabBar("##tabs", .{})) {
                for (leaf.panels[0..leaf.panel_count]) |panel_id| {
                    const panel: Panel = @enumFromInt(panel_id);
                    const selected = (app.startup_panel == panel and app.frame_count < 5) or app.select_panel == panel;
                    var open = true;
                    if (zgui.beginTabItem(panel.title(), .{ .p_open = &open, .flags = .{ .set_selected = selected } })) {
                        drawPanel(app, panel);
                        zgui.endTabItem();
                    }
                    if (!open) app.view_change = .{ .hide = panel };
                }
                zgui.endTabBar();
            }
        } else if (leaf.activePanel()) |panel_id| {
            const panel: Panel = @enumFromInt(panel_id);
            zgui.textUnformatted(panel.title());
            zgui.sameLine(.{ .spacing = 12 });
            if (zgui.smallButton("x##close")) app.view_change = .{ .hide = panel };
            zgui.separator();
            drawPanel(app, panel);
        }
    }
    zgui.end();
}

/// Split bars live in one background window, behind the panels, so panel windows never cover them.
fn drawBars(app: *App, area: layout.Rect) void {
    zgui.setNextWindowPos(.{ .x = area.x, .y = area.y, .cond = .always });
    zgui.setNextWindowSize(.{ .w = area.w, .h = area.h, .cond = .always });
    zgui.pushStyleVar2f(.{ .idx = .window_padding, .v = .{ 0, 0 } });
    defer zgui.popStyleVar(.{});
    const flags: zgui.WindowFlags = .{
        .no_title_bar = true,
        .no_resize = true,
        .no_move = true,
        .no_collapse = true,
        .no_saved_settings = true,
        .no_scrollbar = true,
        .no_scroll_with_mouse = true,
        .no_background = true,
        .no_bring_to_front_on_focus = true,
        .no_nav_inputs = true,
        .no_nav_focus = true,
        .no_docking = true,
    };
    if (zgui.begin("##bars", .{ .flags = flags })) {
        var released = true;
        for (app.tree.nodes.items, 0..) |node, i| {
            if (node != .split) continue;
            const index: layout.NodeIndex = @intCast(i);
            const bar = app.tree.barRect(index, &app.rects);
            zgui.setCursorScreenPos(.{ bar.x, bar.y });
            var id: [24]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&id, "##bar{d}", .{i}, 0) catch continue;
            _ = zgui.invisibleButton(name, .{ .w = bar.w, .h = bar.h });
            if (zgui.isItemHovered(.{}) or zgui.isItemActive()) {
                zgui.setMouseCursor(if (node.split.axis == .horizontal) .resize_ew else .resize_ns);
            }
            if (zgui.isItemActive()) {
                released = false;
                app.dragging = index;
            }
        }
        if (released) app.dragging = null;
        if (app.dragging) |index| {
            const mouse = zgui.getMousePos();
            const split = app.tree.nodes.items[index].split;
            app.tree.dragBar(index, if (split.axis == .horizontal) mouse[0] else mouse[1], &app.rects);
        }
    }
    zgui.end();
}

fn frame(app: *App) void {
    app.frame_count +|= 1;
    app.applyViewChange();
    const display = zgui.io.getDisplaySize();
    app.snapshot = app.session.snapshot();
    app.watches.pump(&app.session, &app.plots, &app.snapshot);
    app.source.pump(&app.session, &app.snapshot);
    app.memory.pump(&app.session, &app.snapshot);
    app.console.pump(&app.session);
    app.peripherals.pump(&app.session, &app.snapshot);
    app.inputs.pump(&app.session, &app.snapshot);
    app.can.pump(&app.session, &app.snapshot);
    app.system.pump(&app.session, &app.snapshot);
    if (system_panel.open_request) |target| {
        system_panel.open_request = null;
        const panel: Panel = switch (target) {
            .can => .can,
            .console => .console,
        };
        app.showPanel(panel);
        app.select_panel = panel;
    }
    system_panel.wheel = rl.getMouseWheelMove();
    pruneEmptyPanels(app);
    const area: layout.Rect = .{
        .x = 0,
        .y = top_bar_height,
        .w = display[0],
        .h = @max(display[1] - top_bar_height - status_bar_height, 0),
    };
    app.tree.solve(area, &app.rects);

    drawBars(app, area);
    for (app.tree.nodes.items, 0..) |node, i| {
        if (node == .leaf) drawLeaf(app, i, node.leaf, app.rects[i]);
    }
    drawTopBar(app, display[0]);
    drawStatusBar(app, display[0], display[1] - status_bar_height);
    drawPopups(app);
    app.select_panel = null;
}

/// Once the run is linked and its lists answered, hides the panels that have nothing to show and says so in the
/// console. Runs once; the View menu brings the panels back.
fn pruneEmptyPanels(app: *App) void {
    const state = &app.prune;
    if (!state.enabled) return;
    if (app.snapshot.state != .held and app.snapshot.state != .running) return;
    if (!state.asked) {
        state.asked = true;
        state.tag = session_mod.debugTag(.info, 1);
        app.session.call("c2k/info", null, state.tag);
        state.config_tag = session_mod.debugTag(.info, 2);
        app.session.call("c2k/ui/config", null, state.config_tag);
    }
    var answers: std.ArrayList(session_mod.Answer) = .empty;
    defer answers.deinit(app.gpa);
    app.session.takeAnswers(&answers, .{ .debug = .info });
    defer for (answers.items) |answer| app.session.freeAnswer(answer);
    for (answers.items) |answer| {
        if (answer.tag == state.config_tag and state.config_tag != 0) {
            // An emulator without the request keeps the availability rule.
            state.config_answered = true;
            if (answer.ok) readUiConfig(app, answer.text);
            continue;
        }
        if (answer.tag != state.tag) continue;
        state.answered = true;
        // An emulator that cannot tell keeps every debug panel.
        state.has_lines = true;
        state.has_variables = true;
        if (!answer.ok) continue;
        const Info = struct { hasLines: bool = false, hasVariables: bool = false };
        const parsed = std.json.parseFromSlice(Info, app.gpa, answer.text, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        state.has_lines = parsed.value.hasLines;
        state.has_variables = parsed.value.hasVariables;
    }
    if (!state.answered or !state.config_answered or !app.inputs.listed or !app.can.listed or !app.system.listed) return;
    state.enabled = false;
    const facts: availability.Facts = .{
        .has_lines = state.has_lines,
        .has_variables = state.has_variables,
        .signal_count = app.snapshot.signal_count,
        .input_count = @intCast(app.inputs.inputs.items.len),
        .component_count = @intCast(app.inputs.components.items.len),
        .can_bus_count = if (app.can.catalog) |catalog| @intCast(catalog.buses.len) else 0,
        .system_item_count = app.system.itemCount(),
    };
    for (state.view.items) |item| {
        if (std.meta.stringToEnum(Panel, item.name) != null) continue;
        var buffer: [160]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, "ui file: [view] has no panel named '{s}', ignored", .{item.name}) catch continue;
        app.session.logLines(.console, line);
    }
    for (view_groups) |group| {
        for (group.panels) |panel| {
            switch (availability.decide(facts, @tagName(panel), state.explicit(@tagName(panel)))) {
                .keep => {},
                .show => {
                    if (app.isShown(panel)) continue;
                    app.showPanel(panel);
                    var buffer: [160]u8 = undefined;
                    const line = std.fmt.bufPrint(&buffer, "{s} panel shown: set by the UI file", .{panel.title()}) catch continue;
                    app.session.logLines(.console, line);
                },
                .hide => |reason| {
                    if (!app.isShown(panel)) continue;
                    app.hidePanel(panel);
                    var buffer: [160]u8 = undefined;
                    const line = std.fmt.bufPrint(&buffer, "{s} panel hidden: {s} (View menu restores it)", .{ panel.title(), reason }) catch continue;
                    app.session.logLines(.console, line);
                },
            }
        }
    }
}

/// Keeps the `preloadedSignals` (`signal`, optional `label`) and `view` of a `c2k/ui/config` body.
fn readUiConfig(app: *App, text: []const u8) void {
    const Config = struct { preloadedSignals: []const struct { signal: []const u8, label: []const u8 = "" } = &.{}, view: std.json.ArrayHashMap(bool) = .{} };
    const parsed = std.json.parseFromSlice(Config, app.gpa, text, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    const state = &app.prune;
    for (parsed.value.preloadedSignals) |preloaded| {
        const copy = app.gpa.dupe(u8, preloaded.signal) catch return;
        const display = app.gpa.dupe(u8, preloaded.label) catch return app.gpa.free(copy);
        state.preloaded.append(app.gpa, .{ .label = copy, .display = display }) catch {
            app.gpa.free(copy);
            return app.gpa.free(display);
        };
    }
    var entries = parsed.value.view.map.iterator();
    while (entries.next()) |entry| {
        const copy = app.gpa.dupe(u8, entry.key_ptr.*) catch return;
        state.view.append(app.gpa, .{ .name = copy, .shown = entry.value_ptr.* }) catch return app.gpa.free(copy);
    }
}

/// Variables and plots asked for on the command line, once the run lists its sources.
fn applyStartupPlots(app: *App, options: Options, plotted: *[max_plot_options]bool, variables_requested: *bool) void {
    if (!app.session.active() or app.snapshot.signal_count == 0) return;
    if (!variables_requested.*) {
        variables_requested.* = true;
        for (options.variables[0..options.variable_count]) |expression| app.session.watchVariable(expression, 0);
    }
    for (options.plots[0..options.plot_count], 0..) |label, i| {
        if (plotted[i]) continue;
        var found: ?u16 = null;
        {
            app.session.data.lock();
            defer app.session.data.unlock();
            for (app.session.data.sources.items) |source| {
                if (std.mem.eql(u8, source.label, label)) found = source.id;
            }
        }
        if (found) |id| {
            plotted[i] = true;
            app.plots.addSignal(&app.session, id, null);
        }
    }
    // Signals of the UI file: a plant signal shows up once its plugin is loaded, so a missing one is
    // reported after a while.
    const state = &app.prune;
    if (state.preloaded.items.len != 0) state.frames_waiting +|= 1;
    for (state.preloaded.items) |*item| {
        if (item.plotted) continue;
        var found: ?u16 = null;
        {
            app.session.data.lock();
            defer app.session.data.unlock();
            for (app.session.data.sources.items) |source| {
                if (std.mem.eql(u8, source.label, item.label)) found = source.id;
            }
        }
        if (found) |id| {
            item.plotted = true;
            app.plots.addLabeledTrace(&app.session, id, null, "", .{}, item.display);
        } else if (state.frames_waiting > preloaded_grace_frames and !item.warned) {
            item.warned = true;
            var buffer: [200]u8 = undefined;
            const line = std.fmt.bufPrint(&buffer, "ui file: preloaded signal '{s}' is not in the run's signal list", .{item.label}) catch continue;
            app.session.logLines(.console, line);
        }
    }
}

/// Frames a `preloaded_signals` name may stay unlisted before the console warns.
const preloaded_grace_frames = 300;

const synthetic_frames = 130;

/// Fills the data with synthetic sources and plots them all: digital ones in one plot, analog in another.
fn startSynthetic(app: *App, samples: usize) !void {
    try synthetic.fill(&app.session.data, samples);
    app.session.snapshot_state.state = .running;
    app.session.snapshot_state.signal_count = synthetic.source_count;
    for (0..synthetic.source_count) |i| {
        const digital = i % 2 == 0;
        // Digital first, then analog: two plots.
        _ = digital;
        app.plots.addSignal(&app.session, @intCast(i), null);
    }
    app.plots.following = false;
    app.plots.x_min = 0;
    app.plots.x_max = 1e12;
    app.plots.cursor_ps = 600_000_000_000;
    app.plots.cursor_set = true;
}

fn reportSynthetic(app: *App, frame_times: []const u64, build_times: []const u64, frame_cycles: []const u64) void {
    var cycle_total: u64 = 0;
    for (frame_cycles) |used| cycle_total += used;
    var build_total: u64 = 0;
    for (build_times) |ns| build_total += ns;
    std.debug.print("ImGui frame build {d:.2} ms, render submission {d:.2} ms\n", .{
        @as(f64, @floatFromInt(build_total)) / @as(f64, @floatFromInt(build_times.len)) / 1e6,
        (@as(f64, @floatFromInt(blk: {
            var all: u64 = 0;
            for (frame_times) |ns| all += ns;
            break :blk all;
        })) - @as(f64, @floatFromInt(build_total))) / @as(f64, @floatFromInt(build_times.len)) / 1e6,
    });
    var total: u64 = 0;
    var worst: u64 = 0;
    for (frame_times) |ns| {
        total += ns;
        worst = @max(worst, ns);
    }
    const mean = @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(frame_times.len)) / 1e6;
    const data = &app.session.data;
    var edge_text: [64]u8 = undefined;
    const edge = if (data.histories.items[0]) |h|
        (if (h.nearestEdge(synthetic.pulse_ps + 5_000)) |t| std.fmt.bufPrint(&edge_text, "{d} ps", .{t}) catch "?" else "none")
    else
        "none";
    std.debug.print(
        "synthetic: {d} traces, {d:.1} M samples held, {d:.2} GiB, plot {d:.0} px wide; frame mean {d:.2} ms, worst {d:.2} ms, {d:.2} M user cycles per frame; reduction {d:.2} ms; edge near the pulse {s}\n",
        .{
            synthetic.source_count,
            @as(f64, @floatFromInt(app.plots.samples_held)) / 1e6,
            @as(f64, @floatFromInt(app.plots.bytes_held)) / (1 << 30),
            app.plots.content_width,
            mean,
            @as(f64, @floatFromInt(worst)) / 1e6,
            @as(f64, @floatFromInt(cycle_total)) / @as(f64, @floatFromInt(frame_cycles.len)) / 1e6,
            @as(f64, @floatFromInt(app.plots.reduction_ns)) / 1e6,
            edge,
        },
    );
}

const Options = struct {
    image: ?[]const u8 = null,
    board: ?[]const u8 = null,
    /// `--attach [key]`: an observable run's process id, name or debug port
    /// (any debug port); empty: choose from the list of observable runs.
    attach: ?[]const u8 = null,
    /// Runs as soon as the emulator is at its entry point.
    run: bool = false,
    /// Development aid: save a screenshot after a few frames and exit.
    screenshot: ?[:0]const u8 = null,
    /// Sources to plot once the run lists them, by label (`gpio.GPIO0`, or a variable expression).
    plots: [max_plot_options][]const u8 = undefined,
    plot_count: usize = 0,
    /// Variables to watch at the start.
    variables: [max_plot_options][]const u8 = undefined,
    variable_count: usize = 0,
    /// Watches (expression and view rule) added at the start.
    watches: [max_plot_options][]const u8 = undefined,
    watch_count: usize = 0,
    /// Layout file to load and save instead of the one in the user config directory.
    layout: ?[]const u8 = null,
    /// Measurement: plots synthetic sources of this many samples each, prints frame times and exits.
    synthetic: ?usize = null,
    /// Breakpoints set at the start through the gutter code (`file:line`).
    breakpoints: [max_plot_options][]const u8 = undefined,
    breakpoint_count: usize = 0,
    /// Source view mode at the start: `source`, `disassembly` or `mixed`.
    source_mode: ?[]const u8 = null,
    /// Development aid: panel (`signals`, `watch`...) shown at start.
    startup_panel: ?[]const u8 = null,
    /// Peripheral instance whose registers are shown at the start.
    peripheral: ?[]const u8 = null,
    /// Measurement: plot width assumed for the number of points.
    plot_width: ?f32 = null,
    /// Measurement: time window of the synthetic run, in milliseconds.
    range_ms: ?[2]f64 = null,
};

const max_plot_options = 16;

fn parseOptions(args: []const [:0]const u8) !Options {
    var options: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--board") and i + 1 < args.len) {
            i += 1;
            options.board = args[i];
        } else if (std.mem.eql(u8, arg, "--attach")) {
            options.attach = "";
            if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
                i += 1;
                options.attach = args[i];
            }
        } else if (std.mem.eql(u8, arg, "--run")) {
            options.run = true;
        } else if (std.mem.eql(u8, arg, "--plot") and i + 1 < args.len and options.plot_count < max_plot_options) {
            i += 1;
            options.plots[options.plot_count] = args[i];
            options.plot_count += 1;
        } else if (std.mem.eql(u8, arg, "--var") and i + 1 < args.len and options.variable_count < max_plot_options) {
            i += 1;
            options.variables[options.variable_count] = args[i];
            options.variable_count += 1;
        } else if (std.mem.eql(u8, arg, "--watch") and i + 1 < args.len and options.watch_count < max_plot_options) {
            i += 1;
            options.watches[options.watch_count] = args[i];
            options.watch_count += 1;
        } else if (std.mem.eql(u8, arg, "--break") and i + 1 < args.len and options.breakpoint_count < max_plot_options) {
            i += 1;
            options.breakpoints[options.breakpoint_count] = args[i];
            options.breakpoint_count += 1;
        } else if (std.mem.eql(u8, arg, "--source-mode") and i + 1 < args.len) {
            i += 1;
            options.source_mode = args[i];
        } else if (std.mem.eql(u8, arg, "--peripheral") and i + 1 < args.len) {
            i += 1;
            options.peripheral = args[i];
        } else if (std.mem.eql(u8, arg, "--select") and i + 1 < args.len) {
            i += 1;
            options.startup_panel = args[i];
        } else if (std.mem.eql(u8, arg, "--plot-width") and i + 1 < args.len) {
            i += 1;
            options.plot_width = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, arg, "--range-ms") and i + 2 < args.len) {
            options.range_ms = .{ try std.fmt.parseFloat(f64, args[i + 1]), try std.fmt.parseFloat(f64, args[i + 2]) };
            i += 2;
        } else if (std.mem.eql(u8, arg, "--synthetic") and i + 1 < args.len) {
            i += 1;
            options.synthetic = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--layout") and i + 1 < args.len) {
            i += 1;
            options.layout = args[i];
        } else if (std.mem.eql(u8, arg, "--screenshot") and i + 1 < args.len) {
            i += 1;
            options.screenshot = args[i];
        } else if (options.image == null and !std.mem.startsWith(u8, arg, "--")) {
            options.image = arg;
        } else {
            std.debug.print("usage: c2kemu-ui [image [--board file] [--run]] [--attach [pid|name|port]] [--var expr]... [--watch text]... [--plot label]... [--break file:line]... [--source-mode source|disassembly|mixed] [--select panel] [--peripheral instance] [--layout file] [--synthetic samples [--plot-width px] [--range-ms from to]]\n", .{});
            return error.InvalidArguments;
        }
    }
    return options;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = try parseOptions(args);

    // HiDPI: window size and pointer in logical units, the framebuffer in pixels. Without the flag, raylib sized
    // the window in pixels while Wayland reported the pointer in logical units (150 % scaling: clicks landed 1.5
    // times off). With it raylib applies each platform's own rule (compositor scaling on Wayland, window scaled
    // to the monitor on Windows and X11).
    rl.setConfigFlags(.{ .window_resizable = true, .window_highdpi = true });
    rl.initWindow(1280, 800, "c2kemu-ui");
    defer rl.closeWindow();
    rl.setTargetFPS(60);
    rl.setExitKey(.null);

    // ImGui context first, its raylib backend adopts it; reverse order at shutdown.
    zgui.init(gpa);
    defer zgui.deinit();
    zgui.plot.init();
    defer zgui.plot.deinit();
    // Panel positions come from the layout, not from a settings file.
    zgui.io.setIniFilename(null);
    rlImGuiSetup(true);
    theme.apply();
    defer rlImGuiShutdown();

    var app: App = .{
        .gpa = gpa,
        .session = .init(gpa, init.io, wake),
        .plots = .init(gpa),
        .browser = .init(gpa),
        .watches = .init(gpa),
        .debug = .init(gpa),
        .memory = .init(gpa),
        .console = .init(gpa),
        .peripherals = .init(gpa),
        .inputs = .init(gpa),
        .system = .init(gpa),
        .can = try .init(gpa),
        .source = .init(gpa, init.io, init.environ_map.get("VISUAL") orelse init.environ_map.get("EDITOR") orelse ""),
        .tree = try layout.defaultTree(gpa, panelIds()),
        .io = init.io,
        .registry_arena = .init(gpa),
        .registry_dir = emu.run_registry.directory(gpa, init.environ_map) catch null,
    };
    defer app.registry_arena.deinit();
    defer if (app.registry_dir) |directory| gpa.free(directory);
    defer app.tree.deinit(gpa);
    defer app.plots.deinit();
    defer app.browser.deinit();
    defer app.debug.deinit();
    defer app.memory.deinit();
    defer app.console.deinit();
    defer app.peripherals.deinit();
    defer app.inputs.deinit();
    defer app.system.deinit();
    defer app.can.deinit();
    app.source.bind(&app.debug);
    app.watches.bind(&app.debug);
    defer app.watches.deinit();
    defer app.source.deinit();
    // Development aids (measurement, screenshots) neither read nor write the user's layout, unless asked to.
    // A project (image or attach) opened without a layout file starts from the default tree minus the panels
    // without data; only the bare UI and `--layout` involve a layout file.
    app.prune.enabled = (options.image != null or options.attach != null) and options.layout == null and
        options.synthetic == null and options.screenshot == null;
    defer app.prune.deinit(gpa);
    var persistence = Persistence.resolve(gpa, init.io, init.environ_map, options);
    defer if (persistence) |*found| found.deinit(gpa);
    if (persistence) |*found| loadLayout(&app, init.io, found);
    for (options.watches[0..options.watch_count]) |text| _ = app.watches.user().add(text);
    defer app.session.deinit();

    if (options.attach) |key| {
        // Without a key, or one naming nothing: the list of observable runs.
        if (key.len == 0) {
            app.attach_requested = true;
        } else if (!app.attachTo(key)) {
            std.debug.print("--attach {s}: no observable run with this process id, name or port\n", .{key});
            app.attach_requested = true;
        }
    } else if (options.image) |image| {
        var entry: RunConfiguration = .{};
        @memcpy(entry.image[0..@min(image.len, path_len)], image[0..@min(image.len, path_len)]);
        if (options.board) |board| @memcpy(entry.board[0..@min(board.len, path_len)], board[0..@min(board.len, path_len)]);
        app.open_form = entry;
        app.startRun(entry);
    }

    for (options.breakpoints[0..options.breakpoint_count]) |text| {
        const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse continue;
        const line = std.fmt.parseInt(u32, text[colon + 1 ..], 10) catch continue;
        app.source.addBreakpoint(text[0..colon], line);
    }
    if (options.peripheral) |name| app.peripherals.open_name = name;
    if (options.source_mode) |name| app.source.mode = std.meta.stringToEnum(source_panel.Mode, name) orelse .source;
    if (options.startup_panel) |name| app.startup_panel = std.meta.stringToEnum(Panel, name);
    app.plots.width_override = options.plot_width;
    if (options.synthetic) |samples| try startSynthetic(&app, samples);
    if (options.range_ms) |range| {
        app.plots.x_min = range[0] * 1e9;
        app.plots.x_max = range[1] * 1e9;
    }
    var counter = cycles.Counter.open();
    defer counter.close();
    var frame_cycles: [synthetic_frames]u64 = @splat(0);
    var frame_times: [synthetic_frames]u64 = undefined;
    var build_times: [synthetic_frames]u64 = undefined;
    var plotted: [max_plot_options]bool = @splat(false);
    var variables_requested = false;
    var settle: u8 = settle_frames;
    var last_generation: u64 = 0;
    var frames: u32 = 0;
    var started = false;
    while (!rl.windowShouldClose()) {
        // raylib's own event waiting does not sleep on Wayland (every swap queues a frame callback that
        // wakes it at once), so the loop waits here, before drawing, and draws only after an event.
        if (settle == 0 and app.snapshot.state != .running) glfwWaitEvents();
        rl.beginDrawing();
        rl.clearBackground(.{ .r = 11, .g = 12, .b = 16, .a = 255 });
        const frame_start = std.Io.Clock.awake.now(init.io);
        const cycles_before = counter.read() orelse 0;
        if (options.synthetic != null) app.session.data.version += 1; // data keeps arriving: reduce at every frame
        rlImGuiBegin();
        frame(&app);
        const build_ns: u64 = @intCast(frame_start.untilNow(init.io, .awake).toNanoseconds());
        rlImGuiEnd();
        if (options.synthetic != null and frames < synthetic_frames) {
            frame_cycles[frames] = (counter.read() orelse 0) -| cycles_before;
            frame_times[frames] = @intCast(frame_start.untilNow(init.io, .awake).toNanoseconds());
            build_times[frames] = build_ns;
        }
        applyStartupPlots(&app, options, &plotted, &variables_requested);
        if (options.run and !started and app.snapshot.state == .held) {
            started = true;
            app.session.command(.run);
        }

        const mouse_delta = rl.getMouseDelta();
        const active = mouse_delta.x != 0 or mouse_delta.y != 0 or rl.getMouseWheelMove() != 0 or
            rl.isMouseButtonDown(.left) or rl.isMouseButtonDown(.right) or rl.isWindowResized() or
            app.snapshot.generation != last_generation or zgui.isAnyItemActive();
        last_generation = app.snapshot.generation;
        if (active) settle = settle_frames else if (settle > 0) settle -= 1;

        frames += 1;
        if (options.synthetic != null) {
            if (frames == synthetic_frames) {
                reportSynthetic(&app, frame_times[10..], build_times[10..], frame_cycles[10..]);
                if (options.screenshot) |path| rl.takeScreenshot(path);
                rl.endDrawing();
                break;
            }
            rl.endDrawing();
            continue;
        }
        if (options.screenshot) |path| {
            // Once the run is linked and the picture stopped changing.
            const linked = app.snapshot.state != .idle and app.snapshot.state != .connecting;
            if (frames >= 30 and (settle == 0 or frames >= 240 and app.snapshot.state == .running) and (linked or options.image == null and options.attach == null)) {
                rl.takeScreenshot(path);
                rl.endDrawing();
                break;
            }
        }
        rl.endDrawing();
    }
    if (persistence) |*found| saveLayout(&app, init.io, found);
}

/// Where the layout of this run is kept, and what the file is checked against.
const Persistence = struct {
    path: []u8,
    image_name: []const u8,
    /// SHA-256 of the image; null when it could not be read.
    image_hash: ?[layout_file.hash_len]u8,

    fn resolve(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, options: Options) ?Persistence {
        const project = options.image != null or options.attach != null;
        if (options.layout == null and (project or options.synthetic != null or options.screenshot != null)) return null;
        const path = if (options.layout) |explicit|
            gpa.dupe(u8, explicit) catch return null
        else path: {
            const directory = (layout_file.directory(gpa, environ.get("XDG_CONFIG_HOME"), environ.get("HOME")) catch return null) orelse return null;
            defer gpa.free(directory);
            var buffer: [128]u8 = undefined;
            const name = layout_file.fileName(&buffer, null);
            break :path std.fs.path.join(gpa, &.{ directory, name }) catch return null;
        };
        var hash: ?[layout_file.hash_len]u8 = null;
        if (options.image) |image| {
            if (std.Io.Dir.cwd().readFileAlloc(io, image, gpa, .limited(64 << 20))) |bytes| {
                defer gpa.free(bytes);
                hash = layout_file.hashHex(bytes);
            } else |_| {}
        }
        return .{
            .path = path,
            .image_name = if (options.image) |image| std.fs.path.basename(image) else "",
            .image_hash = hash,
        };
    }

    fn deinit(self: *Persistence, gpa: std.mem.Allocator) void {
        gpa.free(self.path);
    }
};

/// Applies the saved layout of the file, if there is one. A missing file is the normal first run.
fn loadLayout(app: *App, io: std.Io, persistence: *const Persistence) void {
    const gpa = app.gpa;
    const text = std.Io.Dir.cwd().readFileAlloc(io, persistence.path, gpa, .limited(4 << 20)) catch return;
    defer gpa.free(text);
    var document = layout_file.Document.parse(gpa, text) catch {
        std.debug.print("layout file {s} is unreadable, using the default layout\n", .{persistence.path});
        return;
    };
    defer document.deinit();
    const entry = document.get(document.active) orelse return;
    var loaded = layout_file.readLayout(gpa, entry, &panel_names) catch {
        std.debug.print("layout {s} of {s} is invalid, using the default layout\n", .{ document.active, persistence.path });
        return;
    };
    defer loaded.deinit(gpa);
    if (loaded.tree.nodes.items.len > app.rects.len) {
        std.debug.print("layout {s} of {s} has too many panels, using the default layout\n", .{ document.active, persistence.path });
        return;
    }
    app.tree.deinit(gpa);
    app.tree = loaded.tree;
    loaded.tree = .{};
    app.watches.user().loadState(&app.session, loaded.watches);
    app.plots.loadState(loaded.plots) catch {};
    if (loaded.report.dropped_panels != 0) {
        std.debug.print("layout {s}: {d} unknown panel(s) ignored\n", .{ document.active, loaded.report.dropped_panels });
    }
    if (persistence.image_hash) |hash| {
        if (document.image_hash.len != 0 and !std.mem.eql(u8, document.image_hash, &hash)) {
            app.session.logLines(.console, "Layout was saved for another build of the image; watches may not resolve.");
        }
    }
}

/// Writes the layout in use into the file, next to the other named layouts it holds.
fn saveLayout(app: *App, io: std.Io, persistence: *const Persistence) void {
    const gpa = app.gpa;
    var document = existing: {
        if (std.Io.Dir.cwd().readFileAlloc(io, persistence.path, gpa, .limited(4 << 20))) |text| {
            defer gpa.free(text);
            if (layout_file.Document.parse(gpa, text)) |parsed| break :existing parsed else |_| {}
        } else |_| {}
        break :existing layout_file.Document.init(gpa) catch return;
    };
    defer document.deinit();
    var watches: std.Io.Writer.Allocating = .init(gpa);
    defer watches.deinit();
    var plots: std.Io.Writer.Allocating = .init(gpa);
    defer plots.deinit();
    var entry: std.Io.Writer.Allocating = .init(gpa);
    defer entry.deinit();
    var file: std.Io.Writer.Allocating = .init(gpa);
    defer file.deinit();
    app.watches.user().saveState(&watches.writer) catch return;
    app.plots.saveState(&plots.writer) catch return;
    layout_file.composeLayout(&entry.writer, &app.tree, &panel_names, watches.written(), plots.written()) catch return;
    document.put(document.active, entry.written()) catch return;
    document.setImage(persistence.image_name, if (persistence.image_hash) |*hash| hash else "") catch return;
    document.write(&file.writer) catch return;

    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(persistence.path)) |directory| cwd.createDirPath(io, directory) catch {};
    // Written aside then renamed, so a crash never leaves a half-written layout.
    const temporary = std.fmt.allocPrint(gpa, "{s}.tmp", .{persistence.path}) catch return;
    defer gpa.free(temporary);
    cwd.writeFile(io, .{ .sub_path = temporary, .data = file.written() }) catch |err| {
        std.debug.print("cannot save layout to {s}: {t}\n", .{ persistence.path, err });
        return;
    };
    cwd.rename(temporary, cwd, persistence.path, io) catch |err| {
        std.debug.print("cannot save layout to {s}: {t}\n", .{ persistence.path, err });
    };
}
