//! Call stack panel: the frames of the stopped program, innermost first.
//! Picking a frame selects it in the shared state, which the source view and
//! the locals follow.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const zgui = @import("zgui");
const debug_state = @import("debug_state.zig");
const session_mod = @import("session.zig");

/// File name of `path` without directories.
fn baseName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

pub fn draw(state: *debug_state.State, snapshot: *const session_mod.Snapshot) void {
    if (snapshot.state != .held) {
        zgui.textUnformatted(if (snapshot.state == .running) "Running" else "No stopped program");
        return;
    }
    if (state.frames.items.len == 0) {
        zgui.textUnformatted("No frames");
        return;
    }
    if (!zgui.beginTable("##stack", .{ .column = 3, .flags = .{ .row_bg = true, .sizing = .fixed_fit, .scroll_y = true } })) return;
    defer zgui.endTable();
    zgui.tableSetupColumn("#", .{});
    zgui.tableSetupColumn("Function", .{ .flags = .{ .width_stretch = true } });
    zgui.tableSetupColumn("Location", .{ .flags = .{ .width_stretch = true } });
    zgui.tableSetupScrollFreeze(0, 1);
    zgui.tableHeadersRow();
    var clicked: ?usize = null;
    for (state.frames.items, 0..) |frame, index| {
        zgui.tableNextRow(.{});
        _ = zgui.tableNextColumn();
        var label: [32:0]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&label, "{d}##frame{d}", .{ index, index }, 0) catch continue;
        if (zgui.selectable(text, .{ .selected = index == state.selected, .flags = .{ .span_all_columns = true } })) clicked = index;
        _ = zgui.tableNextColumn();
        zgui.textUnformatted(frame.name);
        _ = zgui.tableNextColumn();
        if (frame.path.len > 0) {
            var place: [192]u8 = undefined;
            zgui.textUnformatted(std.fmt.bufPrint(&place, "{s}:{d}", .{ baseName(frame.path), frame.line }) catch baseName(frame.path));
        } else {
            zgui.textUnformatted(frame.reference);
        }
    }
    if (clicked) |index| state.select(index);
}

const testing = std.testing;

test "baseName" {
    try testing.expectEqualStrings("main.c", baseName("/a/b/main.c"));
    try testing.expectEqualStrings("main.c", baseName("main.c"));
}
