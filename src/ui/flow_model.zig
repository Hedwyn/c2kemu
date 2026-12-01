//! Entries of the control-flow history panel and their parsing from the
//! `c2k/controlFlowHistory` answer. Kept apart from the panel so it is unit tested.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;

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

/// Index of the newest interrupt entry of `entries` (oldest first): the instruction a trap was taken at is its
/// source. Null when the history holds none.
pub fn lastInterrupt(entries: []const Entry) ?usize {
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        if (std.mem.eql(u8, entries[index].kind, "interrupt")) return index;
    }
    return null;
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

test "lastInterrupt finds the newest interrupt entry" {
    var entries: std.ArrayList(Entry) = .empty;
    defer {
        freeEntries(testing.allocator, &entries);
        entries.deinit(testing.allocator);
    }
    try testing.expect(lastInterrupt(entries.items) == null);
    parse(testing.allocator,
        \\{"entries":[{"cycle":1,"kind":"interrupt","source":"0x1","target":"0x2"},
        \\{"cycle":2,"kind":"call","source":"0x3","target":"0x4"},
        \\{"cycle":3,"kind":"interrupt","source":"0x5","target":"0x6"},
        \\{"cycle":4,"kind":"return","source":"0x7","target":"0x8"}]}
    , &entries);
    try testing.expectEqual(2, lastInterrupt(entries.items).?);
}
