//! Logic of the source view that needs no UI toolkit: columns with tabs,
//! identifiers under the pointer, search in the text, lines with code and the
//! back/forward history. Kept apart from the panel so it is unit tested.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const lexer = @import("lexer.zig");

pub const tab_width = 4;

/// Visual column after `byte` when it starts at visual column `column`: tabs go to the next multiple of
/// `tab_width`, UTF-8 continuation bytes take no room.
pub fn advanceColumn(column: usize, byte: u8) usize {
    if (byte == '\t') return (column / tab_width + 1) * tab_width;
    if (byte & 0xC0 == 0x80) return column;
    return column + 1;
}

/// Visual width of `text` starting at column `column`.
pub fn visualEnd(column: usize, text: []const u8) usize {
    var at = column;
    for (text) |byte| at = advanceColumn(at, byte);
    return at;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// Word (identifier, with `.x` / `->x` members attached when `members`) around byte `offset` of `line`; null
/// when `offset` is not on one or the word starts with a digit.
pub fn wordAt(line: []const u8, offset: usize) ?[]const u8 {
    if (offset >= line.len or !isWordByte(line[offset])) return null;
    var start = offset;
    while (start > 0 and isWordByte(line[start - 1])) start -= 1;
    var end = offset;
    while (end < line.len and isWordByte(line[end])) end += 1;
    if (std.ascii.isDigit(line[start])) return null;
    return line[start..end];
}

/// Variable-like words of `line` (identifiers not followed by `(`, no keyword), unique, at most `out.len`.
pub fn lineVariables(line: []const u8, tokens: []const lexer.Token, out: [][]const u8) usize {
    var count: usize = 0;
    for (tokens) |token| {
        if (token.kind != .identifier) continue;
        const end = token.column + token.length;
        const word = line[token.column..@min(end, line.len)];
        var after = end;
        while (after < line.len and line[after] == ' ') after += 1;
        if (after < line.len and line[after] == '(') continue;
        const seen = for (out[0..count]) |known| {
            if (std.mem.eql(u8, known, word)) break true;
        } else false;
        if (seen) continue;
        if (count == out.len) break;
        out[count] = word;
        count += 1;
    }
    return count;
}

/// Whether `line` (1-based) is in `code_lines` (ascending).
pub fn hasCode(code_lines: []const u32, line: u32) bool {
    return std.sort.binarySearch(u32, code_lines, line, orderU32) != null;
}

fn orderU32(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

/// First line (0-based) after `from` (wrapping) whose text contains `needle`, ignoring case; null when none.
/// `backwards` looks at the lines before `from` instead. `from` itself is the last line looked at.
pub fn findLine(text: []const u8, lexed: lexer.Lexed, needle: []const u8, from: usize, backwards: bool) ?usize {
    const count = lexed.lineCount();
    if (needle.len == 0 or count == 0) return null;
    var step: usize = 1;
    while (step <= count) : (step += 1) {
        const line = if (backwards) (from + count - step % count) % count else (from + step) % count;
        if (std.ascii.findIgnoreCase(lexed.lineText(text, line), needle) != null) return line;
    }
    return null;
}

/// Positions visited with go-to, to come back to.
pub const History = struct {
    pub const Entry = struct { path: []const u8, line: u32 };
    const capacity = 32;

    entries: [capacity]Entry = undefined,
    count: usize = 0,
    /// Entry shown now: `entries[at]`, when `count > 0`.
    at: usize = 0,

    /// Records a new position, dropping what lies ahead (forward history). The path must outlive the history.
    pub fn visit(self: *History, entry: Entry) void {
        if (self.count > 0) {
            const here = self.entries[self.at];
            if (here.line == entry.line and std.mem.eql(u8, here.path, entry.path)) return;
            self.count = self.at + 1;
        }
        if (self.count == capacity) {
            std.mem.copyForwards(Entry, self.entries[0 .. capacity - 1], self.entries[1..capacity]);
            self.count -= 1;
        }
        self.entries[self.count] = entry;
        self.at = self.count;
        self.count += 1;
    }

    pub fn canGoBack(self: History) bool {
        return self.count > 0 and self.at > 0;
    }

    pub fn canGoForward(self: History) bool {
        return self.count > 0 and self.at + 1 < self.count;
    }

    pub fn back(self: *History) ?Entry {
        if (!self.canGoBack()) return null;
        self.at -= 1;
        return self.entries[self.at];
    }

    pub fn forward(self: *History) ?Entry {
        if (!self.canGoForward()) return null;
        self.at += 1;
        return self.entries[self.at];
    }
};

// Tests.

const testing = std.testing;

test "tabs go to the next stop" {
    try testing.expectEqual(@as(usize, 4), visualEnd(0, "\t"));
    try testing.expectEqual(@as(usize, 4), visualEnd(0, "ab\t"));
    try testing.expectEqual(@as(usize, 8), visualEnd(0, "abcd\t"));
    try testing.expectEqual(@as(usize, 1), visualEnd(0, "é"));
}

test "word under the pointer" {
    const line = "  x = state_1 + 42;";
    try testing.expectEqualStrings("state_1", wordAt(line, 8).?);
    try testing.expect(wordAt(line, 1) == null);
    try testing.expect(wordAt(line, 16) == null);
}

test "variables of a line" {
    const text = "total = scale * input + helper(input);";
    var lexed = try lexer.lex(testing.allocator, text, .c);
    defer lexed.deinit(testing.allocator);
    var out: [8][]const u8 = undefined;
    const count = lineVariables(text, lexed.tokensOf(0), &out);
    try testing.expectEqual(@as(usize, 3), count);
    try testing.expectEqualStrings("total", out[0]);
    try testing.expectEqualStrings("scale", out[1]);
    try testing.expectEqualStrings("input", out[2]);
}

test "lines with code" {
    const lines = [_]u32{ 3, 4, 9, 20 };
    try testing.expect(hasCode(&lines, 9));
    try testing.expect(!hasCode(&lines, 5));
    try testing.expect(!hasCode(&.{}, 1));
}

test "find wraps around, both ways" {
    const text = "alpha\nbeta\nGamma\nbeta again\n";
    var lexed = try lexer.lex(testing.allocator, text, .plain);
    defer lexed.deinit(testing.allocator);
    try testing.expectEqual(@as(?usize, 3), findLine(text, lexed, "beta", 1, false));
    try testing.expectEqual(@as(?usize, 1), findLine(text, lexed, "beta", 3, false));
    try testing.expectEqual(@as(?usize, 1), findLine(text, lexed, "beta", 3, true));
    try testing.expectEqual(@as(?usize, 2), findLine(text, lexed, "gamma", 0, false));
    try testing.expectEqual(@as(?usize, null), findLine(text, lexed, "delta", 0, false));
    // The line itself, when it is the only match, is found after a full turn.
    try testing.expectEqual(@as(?usize, 2), findLine(text, lexed, "gamma", 2, false));
}

test "history back, forward and truncation" {
    var history: History = .{};
    try testing.expect(history.back() == null);
    history.visit(.{ .path = "a.c", .line = 1 });
    history.visit(.{ .path = "a.c", .line = 1 });
    history.visit(.{ .path = "b.c", .line = 5 });
    history.visit(.{ .path = "b.c", .line = 9 });
    try testing.expectEqual(@as(u32, 5), history.back().?.line);
    try testing.expectEqual(@as(u32, 1), history.back().?.line);
    try testing.expect(history.back() == null);
    try testing.expectEqual(@as(u32, 5), history.forward().?.line);
    history.visit(.{ .path = "c.c", .line = 2 });
    try testing.expect(!history.canGoForward());
    try testing.expectEqual(@as(u32, 5), history.back().?.line);
}
