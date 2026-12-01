//! Control-flow history panel: the last taken branches, calls, returns and
//! interrupt entries of the stopped program, newest first, with the function
//! names of both ends. Clicking an address opens its source.
//!
//! The entries come from the emulator's `c2k/controlFlowHistory` request; the
//! source panel owns the requests, this module parses and draws the rows.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;
const zgui = @import("zgui");

pub const Entry = struct {
    cycle: u64,
    kind: []u8,
    /// `0x......`.
    source: []u8,
    target: []u8,
    /// Function names with offset, empty when unknown.
    source_name: []u8,
    target_name: []u8,

    pub fn deinit(self: Entry, gpa: std.mem.Allocator) void {
        gpa.free(self.kind);
        gpa.free(self.source);
        gpa.free(self.target);
        gpa.free(self.source_name);
        gpa.free(self.target_name);
    }
};

pub fn freeEntries(gpa: std.mem.Allocator, entries: *std.ArrayList(Entry)) void {
    for (entries.items) |entry| entry.deinit(gpa);
    entries.clearRetainingCapacity();
}

fn text(object: json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

/// Replaces `entries` by those of the `body` of a `c2k/controlFlowHistory` answer (oldest first there).
pub fn parse(gpa: std.mem.Allocator, body: []const u8, entries: *std.ArrayList(Entry)) void {
    const parsed = json.parseFromSlice(json.Value, gpa, body, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const list = parsed.value.object.get("entries") orelse return;
    if (list != .array) return;
    freeEntries(gpa, entries);
    for (list.array.items) |item| {
        if (item != .object) continue;
        const object = item.object;
        const cycle: u64 = if (object.get("cycle")) |value| (if (value == .integer and value.integer >= 0) @intCast(value.integer) else 0) else 0;
        const entry: Entry = .{
            .cycle = cycle,
            .kind = gpa.dupe(u8, text(object, "kind")) catch continue,
            .source = gpa.dupe(u8, text(object, "source")) catch continue,
            .target = gpa.dupe(u8, text(object, "target")) catch continue,
            .source_name = gpa.dupe(u8, text(object, "sourceName")) catch continue,
            .target_name = gpa.dupe(u8, text(object, "targetName")) catch continue,
        };
        entries.append(gpa, entry) catch entry.deinit(gpa);
    }
}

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

const testing = std.testing;

test "parse keeps the entries and their names" {
    var entries: std.ArrayList(Entry) = .empty;
    defer {
        freeEntries(testing.allocator, &entries);
        entries.deinit(testing.allocator);
    }
    parse(testing.allocator,
        \\{"entries":[{"cycle":10,"kind":"call","source":"0x008010","target":"0x008100","targetName":"foo"},
        \\{"cycle":20,"kind":"return","source":"0x008110","target":"0x008014","sourceName":"foo+0x10"}]}
    , &entries);
    try testing.expectEqual(2, entries.items.len);
    try testing.expectEqual(10, entries.items[0].cycle);
    try testing.expectEqualStrings("foo", entries.items[0].target_name);
    try testing.expectEqualStrings("", entries.items[0].source_name);
    try testing.expectEqualStrings("0x008014", entries.items[1].target);
    parse(testing.allocator, "{\"entries\":[]}", &entries);
    try testing.expectEqual(0, entries.items.len);
}
