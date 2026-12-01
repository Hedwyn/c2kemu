//! Model of the watch panels that needs no GUI: how a value is shown under a
//! view rule, and the tree of members read from the debugger.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;
const view_rule = @import("view_rule.zig");

const ViewRule = view_rule.ViewRule;

// Text of values.

/// Integer a debugger value reads as (decimal, `0x` hexadecimal, `true` / `false`).
pub fn integerOf(text: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, text, " ");
    if (std.mem.eql(u8, trimmed, "true")) return 1;
    if (std.mem.eql(u8, trimmed, "false")) return 0;
    return std.fmt.parseInt(i64, trimmed, 0) catch null;
}

pub fn numberOf(text: []const u8) ?f64 {
    if (integerOf(text)) |value| return @floatFromInt(value);
    return std.fmt.parseFloat(f64, std.mem.trim(u8, text, " ")) catch null;
}

/// `raw`, the value text of the debugger, as the rule shows it. Text that is not a number is left as it is.
pub fn formatValue(buffer: []u8, raw: []const u8, rule: *const ViewRule) []const u8 {
    switch (rule.visualizer) {
        .bits => if (integerOf(raw)) |value| return formatBits(buffer, @bitCast(value), rule),
        .names => if (integerOf(raw)) |value| {
            for (rule.fieldList()) |*field| {
                if (field.low == value) return std.fmt.bufPrint(buffer, "{s} ({d})", .{ field.nameText(), value }) catch raw;
            }
            return std.fmt.bufPrint(buffer, "{d}", .{value}) catch raw;
        },
        else => {},
    }
    const scaled = rule.scale != 1 or rule.offset != 0;
    if (rule.format == .auto and !scaled and rule.unitText().len == 0) return raw;
    if (integerOf(raw)) |value| {
        const bits: u64 = @bitCast(value);
        // A negative value is shown with the width of the smallest C integer that holds it.
        const masked: u64 = if (value >= 0) bits else if (value >= -32768) bits & 0xffff else bits & 0xffff_ffff;
        switch (rule.format) {
            .hex => return std.fmt.bufPrint(buffer, "0x{X}", .{masked}) catch raw,
            .bin => return std.fmt.bufPrint(buffer, "0b{b}", .{masked}) catch raw,
            .char => {
                const code: u8 = @truncate(masked);
                if (code >= 32 and code < 127) return std.fmt.bufPrint(buffer, "'{c}' ({d})", .{ code, value }) catch raw;
                return std.fmt.bufPrint(buffer, "'\\x{x:0>2}' ({d})", .{ code, value }) catch raw;
            },
            .float => {
                const real: f64 = if (masked <= std.math.maxInt(u32))
                    @floatCast(@as(f32, @bitCast(@as(u32, @intCast(masked)))))
                else
                    @bitCast(masked);
                return shownNumber(buffer, real, rule, raw);
            },
            .dec, .auto => return shownNumber(buffer, @floatFromInt(value), rule, raw),
        }
    }
    if (numberOf(raw)) |real| return shownNumber(buffer, real, rule, raw);
    return raw;
}

fn shownNumber(buffer: []u8, raw_value: f64, rule: *const ViewRule, fallback: []const u8) []const u8 {
    var digits: [48]u8 = undefined;
    const printed = std.fmt.bufPrint(&digits, "{d:.4}", .{rule.shown(raw_value)}) catch return fallback;
    var text: []const u8 = printed;
    if (std.mem.indexOfScalar(u8, text, '.') != null) {
        text = std.mem.trimEnd(u8, text, "0");
        text = std.mem.trimEnd(u8, text, ".");
    }
    const unit = rule.unitText();
    return std.fmt.bufPrint(buffer, "{s}{s}{s}", .{ text, if (unit.len != 0) " " else "", unit }) catch fallback;
}

fn formatBits(buffer: []u8, value: u64, rule: *const ViewRule) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    for (rule.fieldList(), 0..) |*field, index| {
        const low: u6 = @intCast(field.low);
        const width: u7 = @intCast(field.high - field.low + 1);
        const mask: u64 = if (width >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
        writer.print("{s}{s}={d}", .{ if (index == 0) "" else " ", field.nameText(), (value >> low) & mask }) catch break;
    }
    return writer.buffered();
}

// Tree of a watch.

pub const Node = struct {
    name: []u8 = &.{},
    value: []u8 = &.{},
    type_name: []u8 = &.{},
    /// Expression that names the node, when the debugger gave one.
    eval_name: []u8 = &.{},
    /// `variablesReference` of the node (0 when it has no members) and of its parent, valid until the run resumes.
    reference: u32 = 0,
    parent_reference: u32 = 0,
    indexed: u32 = 0,
    expanded: bool = false,
    /// Value differs from the one at the previous stop.
    changed: bool = false,
    /// Members were read at the current stop.
    loaded: bool = false,
    /// Stop at which the members were asked for.
    requested: u32 = std.math.maxInt(u32),
    children: std.ArrayList(Node) = .empty,

    pub fn deinit(self: *Node, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.value);
        gpa.free(self.type_name);
        gpa.free(self.eval_name);
        self.clearChildren(gpa);
        self.children.deinit(gpa);
    }

    pub fn clearChildren(self: *Node, gpa: std.mem.Allocator) void {
        for (self.children.items) |*child| child.deinit(gpa);
        self.children.clearRetainingCapacity();
    }

    pub fn setValue(self: *Node, gpa: std.mem.Allocator, value: []const u8) !void {
        if (std.mem.eql(u8, self.value, value)) return;
        const copy = try gpa.dupe(u8, value);
        gpa.free(self.value);
        self.value = copy;
    }

    pub fn pathNode(self: *Node, path: []const u16) ?*Node {
        var node = self;
        for (path) |index| {
            if (index >= node.children.items.len) return null;
            node = &node.children.items[index];
        }
        return node;
    }
};

pub fn textOf(object: json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

pub fn countOf(object: json.ObjectMap, key: []const u8) u32 {
    const value = object.get(key) orelse return 0;
    return if (value == .integer and value.integer > 0) @intCast(@min(value.integer, std.math.maxInt(u32))) else 0;
}

/// Replaces the members of `node` by the `variables` of a `variables` response (`text` is the body). Members
/// of the same name keep their expanded state, and are marked changed when their value differs.
pub fn applyChildren(gpa: std.mem.Allocator, node: *Node, text: []const u8) !void {
    const parsed = try json.parseFromSlice(json.Value, gpa, text, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const list = parsed.value.object.get("variables") orelse return;
    if (list != .array) return;
    var fresh: std.ArrayList(Node) = .empty;
    errdefer {
        for (fresh.items) |*child| child.deinit(gpa);
        fresh.deinit(gpa);
    }
    for (list.array.items) |item| {
        if (item != .object) continue;
        var child: Node = .{
            .name = try gpa.dupe(u8, textOf(item.object, "name")),
            .value = &.{},
            .type_name = &.{},
            .eval_name = &.{},
            .parent_reference = node.reference,
            .reference = countOf(item.object, "variablesReference"),
            .indexed = countOf(item.object, "indexedVariables"),
        };
        errdefer child.deinit(gpa);
        child.value = try gpa.dupe(u8, textOf(item.object, "value"));
        child.type_name = try gpa.dupe(u8, textOf(item.object, "type"));
        child.eval_name = try gpa.dupe(u8, textOf(item.object, "evaluateName"));
        for (node.children.items) |*old| {
            if (!std.mem.eql(u8, old.name, child.name)) continue;
            child.expanded = old.expanded;
            child.changed = !std.mem.eql(u8, old.value, child.value);
            break;
        }
        try fresh.append(gpa, child);
    }
    node.clearChildren(gpa);
    node.children.deinit(gpa);
    node.children = fresh;
    node.loaded = true;
}

test "integers read as debuggers print them" {
    try std.testing.expectEqual(@as(?i64, 18), integerOf("18"));
    try std.testing.expectEqual(@as(?i64, 0x1F), integerOf(" 0x1F "));
    try std.testing.expectEqual(@as(?i64, -5), integerOf("-5"));
    try std.testing.expectEqual(@as(?i64, 1), integerOf("true"));
    try std.testing.expectEqual(@as(?i64, null), integerOf("{1, 2}"));
    try std.testing.expectEqual(@as(?i64, null), integerOf("1.5"));
}

test "formats follow the rule" {
    var buffer: [64]u8 = undefined;
    const hex = (try view_rule.parse("x [value: format=hex]")).rule;
    try std.testing.expectEqualStrings("0x12", formatValue(&buffer, "18", &hex));
    try std.testing.expectEqualStrings("0xFFFE", formatValue(&buffer, "-2", &hex));
    try std.testing.expectEqualStrings("{1, 2}", formatValue(&buffer, "{1, 2}", &hex));
    const bin = (try view_rule.parse("x [value: format=bin]")).rule;
    try std.testing.expectEqualStrings("0b101", formatValue(&buffer, "5", &bin));
    const char = (try view_rule.parse("x [value: format=char]")).rule;
    try std.testing.expectEqualStrings("'A' (65)", formatValue(&buffer, "65", &char));
    const real = (try view_rule.parse("x [value: format=float]")).rule;
    try std.testing.expectEqualStrings("1.5", formatValue(&buffer, "0x3FC00000", &real));
    const scaled = (try view_rule.parse("v [value: scale=0.01, unit=V]")).rule;
    try std.testing.expectEqualStrings("3 V", formatValue(&buffer, "300", &scaled));
    try std.testing.expectEqualStrings("0.5 V", formatValue(&buffer, "50", &scaled));
    const plain: ViewRule = .{};
    try std.testing.expectEqualStrings("42", formatValue(&buffer, "42", &plain));
}

test "bit fields and names" {
    var buffer: [96]u8 = undefined;
    const bits = (try view_rule.parse("s [bits: ready=0, mode=4..7]")).rule;
    try std.testing.expectEqualStrings("ready=1 mode=3", formatValue(&buffer, "0x31", &bits));
    const names = (try view_rule.parse("s [names: 0=IDLE, 1=RUN]")).rule;
    try std.testing.expectEqualStrings("RUN (1)", formatValue(&buffer, "1", &names));
    try std.testing.expectEqualStrings("7", formatValue(&buffer, "7", &names));
}

test "members replace the old ones and changes are flagged" {
    const gpa = std.testing.allocator;
    var node: Node = .{ .reference = 5 };
    defer node.deinit(gpa);
    try applyChildren(gpa, &node, "{\"variables\":[{\"name\":\"a\",\"value\":\"1\",\"type\":\"int\"},{\"name\":\"b\",\"value\":\"2\",\"variablesReference\":9}]}");
    try std.testing.expectEqual(@as(usize, 2), node.children.items.len);
    try std.testing.expect(!node.children.items[0].changed);
    try std.testing.expectEqual(@as(u32, 5), node.children.items[1].parent_reference);
    node.children.items[1].expanded = true;
    try applyChildren(gpa, &node, "{\"variables\":[{\"name\":\"a\",\"value\":\"3\"},{\"name\":\"b\",\"value\":\"2\",\"variablesReference\":11}]}");
    try std.testing.expect(node.children.items[0].changed);
    try std.testing.expect(!node.children.items[1].changed);
    try std.testing.expect(node.children.items[1].expanded);
    try std.testing.expectEqual(@as(u32, 11), node.children.items[1].reference);
}

