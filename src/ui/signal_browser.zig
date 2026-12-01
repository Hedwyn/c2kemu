//! Signal browser: every source of the run grouped by scope, with a search
//! box; a source is dragged into a plot, or double-clicked to add it to the
//! last plot. Also takes the expression of a firmware variable to follow.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const zgui = @import("zgui");
const plot_panel = @import("plot_panel.zig");
const session_mod = @import("session.zig");
const watch_panel = @import("watch_panel.zig");
const widgets = @import("widgets.zig");

const Session = session_mod.Session;

/// Rows listed at most when a search matches many sources.
const max_matches = 300;

pub const Browser = struct {
    gpa: std.mem.Allocator,
    filter: [64:0]u8 = std.mem.zeroes([64:0]u8),
    variable: [96:0]u8 = std.mem.zeroes([96:0]u8),
    /// Distinct scopes in order of appearance, for the run `scopes_generation` stands for.
    scopes: std.ArrayList([]u8) = .empty,
    scopes_generation: u64 = std.math.maxInt(u64),
    scopes_sources: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Browser {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Browser) void {
        self.clearScopes();
        self.scopes.deinit(self.gpa);
    }

    fn clearScopes(self: *Browser) void {
        for (self.scopes.items) |scope| self.gpa.free(scope);
        self.scopes.clearRetainingCapacity();
    }

    pub fn draw(self: *Browser, session: *Session, panel: *plot_panel.Panel, watches: *watch_panel.Watches) void {
        if (!session.active()) {
            widgets.textDim("No run.", .{});
            return;
        }
        // Actions are taken after the data lock is released: they lock it themselves.
        var added_id: ?u16 = null;
        var unfollowed_id: ?u16 = null;
        var watched_id: ?u16 = null;

        zgui.setNextItemWidth(-1);
        _ = zgui.inputTextWithHint("##filter", .{ .hint = "search signals", .buf = &self.filter });
        zgui.setNextItemWidth(-70);
        const entered = zgui.inputTextWithHint("##variable", .{ .hint = "watch variable (mc.state)", .buf = &self.variable, .flags = .{ .enter_returns_true = true } });
        zgui.sameLine(.{});
        if (zgui.button("Watch", .{}) or entered) {
            const text = std.mem.sliceTo(&self.variable, 0);
            if (text.len > 0) session.watchVariable(text, 0);
            self.variable[0] = 0;
        }
        zgui.separator();

        {
            session.data.lock();
            defer session.data.unlock();
            const data = &session.data;
            const filter = std.mem.sliceTo(&self.filter, 0);
            if (filter.len > 0) {
                var shown: usize = 0;
                for (data.sources.items) |source| {
                    if (!containsIgnoreCase(source.label, filter)) continue;
                    if (shown == max_matches) {
                        widgets.textDim("more matches: refine the search", .{});
                        break;
                    }
                    shown += 1;
                    drawRow(data.isSubscribed(source.id), source.id, source.label, &added_id, &unfollowed_id, &watched_id);
                }
            } else {
                self.refreshScopes(data);
                for (self.scopes.items) |scope| {
                    var label: [160:0]u8 = undefined;
                    const text = std.fmt.bufPrintSentinel(&label, "{s}", .{scope}, 0) catch continue;
                    if (!zgui.treeNode(text)) continue;
                    defer zgui.treePop();
                    for (data.sources.items) |source| {
                        if (!std.mem.eql(u8, source.scope, scope)) continue;
                        drawRow(data.isSubscribed(source.id), source.id, source.name, &added_id, &unfollowed_id, &watched_id);
                    }
                }
            }
        }
        if (added_id) |id| panel.addSignal(session, id, null);
        if (unfollowed_id) |id| session.unsubscribe(id);
        if (watched_id) |id| {
            var label: [128]u8 = undefined;
            var length: usize = 0;
            {
                session.data.lock();
                defer session.data.unlock();
                if (id < session.data.sources.items.len) {
                    const text = session.data.sources.items[id].label;
                    length = @min(text.len, label.len);
                    @memcpy(label[0..length], text[0..length]);
                }
            }
            _ = watches.user().add(label[0..length]);
        }
    }

    fn refreshScopes(self: *Browser, data: *const @import("watch_data.zig").Data) void {
        if (self.scopes_generation == data.run_generation and self.scopes_sources == data.sources.items.len) return;
        self.clearScopes();
        for (data.sources.items) |source| {
            var known = false;
            for (self.scopes.items) |scope| {
                if (std.mem.eql(u8, scope, source.scope)) {
                    known = true;
                    break;
                }
            }
            if (known) continue;
            const copy = self.gpa.dupe(u8, source.scope) catch continue;
            self.scopes.append(self.gpa, copy) catch self.gpa.free(copy);
        }
        self.scopes_generation = data.run_generation;
        self.scopes_sources = data.sources.items.len;
    }
};

fn drawRow(subscribed: bool, id: u16, text: []const u8, added_id: *?u16, unfollowed_id: *?u16, watched_id: *?u16) void {
    var label: [200:0]u8 = undefined;
    const row = std.fmt.bufPrintSentinel(&label, "{s}{s}##{d}", .{ if (subscribed) "* " else "  ", text, id }, 0) catch return;
    _ = zgui.selectable(row, .{ .flags = .{ .allow_double_click = true } });
    if (zgui.isItemHovered(.{}) and zgui.isMouseDoubleClicked(.left)) added_id.* = id;
    if (zgui.beginPopupContextItem()) {
        if (zgui.menuItem("Add to plot", .{})) added_id.* = id;
        if (zgui.menuItem("Add to watch", .{})) watched_id.* = id;
        if (subscribed and zgui.menuItem("Stop following", .{})) unfollowed_id.* = id;
        zgui.endPopup();
    }
    if (zgui.beginDragDropSource(.{})) {
        var bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &bytes, id, .little);
        _ = zgui.setDragDropPayload(plot_panel.payload_type, &bytes, .once);
        zgui.textUnformatted(text);
        zgui.endDragDropSource();
    }
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

test "search ignores case" {
    try std.testing.expect(containsIgnoreCase("epwm1.SOCA", "soca"));
    try std.testing.expect(!containsIgnoreCase("epwm1.SOCA", "gpio"));
}
