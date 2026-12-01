//! Line log of the console panel: emulator messages (DAP `output` events),
//! typed expressions and their results. Bounded: the oldest lines go first.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const Category = enum {
    /// Messages of the emulator and log points.
    console,
    /// Text printed by the emulated program (when the run provides it) and emulator stdout.
    stdout,
    stderr,
    /// Expression typed by the user.
    input,
    result,
    failure,
};

pub const Line = struct {
    category: Category,
    text: []u8,
};

pub const Log = struct {
    gpa: std.mem.Allocator,
    lines: std.ArrayList(Line) = .empty,
    /// Incremented at each change, for the panel to follow the end.
    generation: u64 = 0,
    max_lines: usize = 5000,

    pub fn init(gpa: std.mem.Allocator) Log {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Log) void {
        self.clear();
        self.lines.deinit(self.gpa);
    }

    pub fn clear(self: *Log) void {
        for (self.lines.items) |line| self.gpa.free(line.text);
        self.lines.clearRetainingCapacity();
        self.generation +%= 1;
    }

    /// Appends `text`, one line per `\n` (a final newline ends the last line instead of starting another). Every
    /// call starts a new line: a partial line is not completed by the next call.
    pub fn add(self: *Log, category: Category, text: []const u8) void {
        var rest = text;
        while (true) {
            const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
            const piece = std.mem.trimEnd(u8, rest[0..end], "\r");
            if (end < rest.len or piece.len > 0) self.append(category, piece);
            if (end >= rest.len) break;
            rest = rest[end + 1 ..];
            if (rest.len == 0) break;
        }
        self.generation +%= 1;
    }

    fn append(self: *Log, category: Category, piece: []const u8) void {
        if (self.lines.items.len >= self.max_lines) {
            // Drops a tenth at once, so that the shift is not paid at every line.
            const dropped = @max(1, self.max_lines / 10);
            for (self.lines.items[0..dropped]) |line| self.gpa.free(line.text);
            std.mem.copyForwards(Line, self.lines.items, self.lines.items[dropped..]);
            self.lines.shrinkRetainingCapacity(self.lines.items.len - dropped);
        }
        const copy = self.gpa.dupe(u8, piece) catch return;
        self.lines.append(self.gpa, .{ .category = category, .text = copy }) catch self.gpa.free(copy);
    }
};

const testing = std.testing;

test "add splits lines and keeps a final partial line" {
    var log: Log = .init(testing.allocator);
    defer log.deinit();
    log.add(.console, "one\ntwo\n");
    log.add(.stdout, "three");
    log.add(.stdout, "\n\nfive\r\n");
    // A partial line is not joined with the next call: every call starts a new line.
    try testing.expectEqual(6, log.lines.items.len);
    try testing.expectEqualStrings("one", log.lines.items[0].text);
    try testing.expectEqualStrings("three", log.lines.items[2].text);
    try testing.expectEqualStrings("", log.lines.items[3].text);
    try testing.expectEqualStrings("", log.lines.items[4].text);
    try testing.expectEqualStrings("five", log.lines.items[5].text);
    try testing.expectEqual(Category.stdout, log.lines.items[5].category);
}

test "the oldest lines are dropped past the limit" {
    var log: Log = .init(testing.allocator);
    defer log.deinit();
    log.max_lines = 10;
    for (0..25) |index| {
        var buffer: [8]u8 = undefined;
        log.add(.console, std.fmt.bufPrint(&buffer, "{d}", .{index}) catch "");
    }
    try testing.expect(log.lines.items.len <= 10);
    try testing.expectEqualStrings("24", log.lines.items[log.lines.items.len - 1].text);
}
