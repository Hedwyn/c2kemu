//! Control-flow history panel: the last taken branches, calls, returns and
//! interrupt entries of the stopped program, newest first, with the function
//! names of both ends. Clicking an address opens its source.
//!
//! The entries come from the emulator's `c2k/controlFlowHistory` request; the
//! source panel owns the requests, `flow_model.zig` parses the answer.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const zgui = @import("zgui");
const model = @import("flow_model.zig");

pub const Entry = model.Entry;
pub const freeEntries = model.freeEntries;
pub const parse = model.parse;

/// Address (`0x......`) the user clicked, if any.
pub const Click = struct { address: []const u8 };

/// Draws the entries, newest first. Returns the address clicked, valid until `entries` changes.
pub fn draw(entries: []const Entry) ?Click {
    if (entries.len == 0) {
        zgui.textUnformatted("No history (the emulator keeps it with --history N)");
        return null;
    }
    if (!zgui.beginTable("##flow", .{ .column = 4, .flags = .{ .row_bg = true, .sizing = .fixed_fit, .scroll_y = true } })) return null;
    defer zgui.endTable();
    zgui.tableSetupColumn("Cycle", .{});
    zgui.tableSetupColumn("Kind", .{});
    zgui.tableSetupColumn("From", .{ .flags = .{ .width_stretch = true } });
    zgui.tableSetupColumn("To", .{ .flags = .{ .width_stretch = true } });
    zgui.tableSetupScrollFreeze(0, 1);
    zgui.tableHeadersRow();
    var clicked: ?Click = null;
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        const entry = entries[index];
        zgui.tableNextRow(.{});
        _ = zgui.tableNextColumn();
        var label: [48:0]u8 = undefined;
        zgui.textUnformatted(std.fmt.bufPrint(&label, "{d}", .{entry.cycle}) catch "");
        _ = zgui.tableNextColumn();
        zgui.textUnformatted(entry.kind);
        inline for (.{ .{ entry.source, entry.source_name, "from" }, .{ entry.target, entry.target_name, "to" } }) |end| {
            _ = zgui.tableNextColumn();
            var cell: [160:0]u8 = undefined;
            const shown = if (end[1].len > 0) end[1] else end[0];
            const cell_text: [:0]const u8 = std.fmt.bufPrintSentinel(&cell, "{s}##{s}{d}", .{ shown, end[2], index }, 0) catch "";
            if (zgui.selectable(cell_text, .{})) clicked = .{ .address = end[0] };
        }
    }
    return clicked;
}
