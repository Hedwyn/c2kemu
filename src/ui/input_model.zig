//! Inputs of the board data of the Inputs panel: the pins the emulator lists
//! with their owner, range and value, parsed from the `c2k/inputs/list` answer.
//! Kept apart from the panel so it is unit tested.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;

pub const Kind = enum { gpio, analog };
pub const Owner = enum { ui, lockstep, board };

pub const Input = struct {
    name: []u8,
    kind: Kind,
    owner: Owner,
    /// Unit of the quantity of a scaled analog pin, empty for volts.
    unit: []u8,
    min: f64,
    max: f64,
    /// Value shown and sent: last one set by this UI.
    value: f64,

    pub fn deinit(self: Input, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.unit);
    }

    /// The UI may change the pin.
    pub fn editable(self: Input) bool {
        return self.owner == .ui;
    }
};

/// A part of the board drawn by the Board panel.
pub const Component = struct {
    pub const Type = enum { led, button, segment7 };

    kind: Type,
    label: []u8,
    /// Binding names of the pins (`gpio.GPIO23`): one, or eight (a to g, dp) for a 7-segment display.
    pins: [][]u8,
    active_low: bool,

    pub fn deinit(self: Component, gpa: std.mem.Allocator) void {
        gpa.free(self.label);
        for (self.pins) |pin| gpa.free(pin);
        gpa.free(self.pins);
    }
};

pub fn freeComponents(gpa: std.mem.Allocator, list: *std.ArrayList(Component)) void {
    for (list.items) |component| component.deinit(gpa);
    list.clearRetainingCapacity();
}

/// Replaces `list` by the components of a `c2k/inputs/list` body.
pub fn parseComponents(gpa: std.mem.Allocator, body: []const u8, list: *std.ArrayList(Component)) void {
    const parsed = json.parseFromSlice(json.Value, gpa, body, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const items = parsed.value.object.get("components") orelse return;
    if (items != .array) return;
    freeComponents(gpa, list);
    for (items.array.items) |item| {
        if (item != .object) continue;
        const object = item.object;
        const kind = std.meta.stringToEnum(Component.Type, text(object, "kind")) orelse continue;
        const names = object.get("pins") orelse continue;
        if (names != .array) continue;
        const pins = gpa.alloc([]u8, names.array.items.len) catch continue;
        var made: usize = 0;
        for (names.array.items) |name| {
            if (name != .string) break;
            pins[made] = gpa.dupe(u8, name.string) catch break;
            made += 1;
        }
        const component: Component = .{
            .kind = kind,
            .label = gpa.dupe(u8, text(object, "label")) catch "",
            .pins = pins[0..made],
            .active_low = if (object.get("activeLow")) |flag| flag == .bool and flag.bool else false,
        };
        const complete = made == names.array.items.len and component.label.len != 0;
        if (!complete) {
            component.deinit(gpa);
            continue;
        }
        list.append(gpa, component) catch component.deinit(gpa);
    }
}

pub fn freeInputs(gpa: std.mem.Allocator, list: *std.ArrayList(Input)) void {
    for (list.items) |input| input.deinit(gpa);
    list.clearRetainingCapacity();
}

fn number(object: json.ObjectMap, key: []const u8) f64 {
    const value = object.get(key) orelse return 0;
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |x| x,
        else => 0,
    };
}

fn text(object: json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

/// Replaces `list` by the inputs of a `c2k/inputs/list` body.
pub fn parseInputs(gpa: std.mem.Allocator, body: []const u8, list: *std.ArrayList(Input)) void {
    const parsed = json.parseFromSlice(json.Value, gpa, body, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const items = parsed.value.object.get("inputs") orelse return;
    if (items != .array) return;
    freeInputs(gpa, list);
    for (items.array.items) |item| {
        if (item != .object) continue;
        const object = item.object;
        const kind = std.meta.stringToEnum(Kind, text(object, "kind")) orelse continue;
        const owner = std.meta.stringToEnum(Owner, text(object, "owner")) orelse continue;
        const input: Input = .{
            .name = gpa.dupe(u8, text(object, "name")) catch continue,
            .kind = kind,
            .owner = owner,
            .unit = gpa.dupe(u8, text(object, "unit")) catch continue,
            .min = number(object, "min"),
            .max = number(object, "max"),
            .value = number(object, "value"),
        };
        list.append(gpa, input) catch input.deinit(gpa);
    }
}

const testing = std.testing;

test "parseInputs lists pins with owner and range" {
    var list: std.ArrayList(Input) = .empty;
    defer {
        freeInputs(testing.allocator, &list);
        list.deinit(testing.allocator);
    }
    parseInputs(testing.allocator,
        \\{"inputs":[{"name":"analog.A2","kind":"analog","owner":"ui","unit":"A","min":-17,"max":16,"value":8},
        \\{"name":"gpio.GPIO8","kind":"gpio","owner":"board","unit":null,"min":0,"max":1,"value":0}]}
    , &list);
    try testing.expectEqual(2, list.items.len);
    try testing.expect(list.items[0].editable());
    try testing.expectEqualStrings("A", list.items[0].unit);
    try testing.expectEqual(@as(f64, -17), list.items[0].min);
    try testing.expect(!list.items[1].editable());
    try testing.expectEqual(Kind.gpio, list.items[1].kind);
}

test "parseComponents lists LEDs, buttons and displays" {
    var list: std.ArrayList(Component) = .empty;
    defer {
        freeComponents(testing.allocator, &list);
        list.deinit(testing.allocator);
    }
    parseComponents(testing.allocator,
        \\{"inputs":[],"components":[{"kind":"led","label":"LED1","pins":["gpio.GPIO23"],"activeLow":true},
        \\{"kind":"button","label":"B","pins":["gpio.GPIO12"],"activeLow":false}]}
    , &list);
    try testing.expectEqual(2, list.items.len);
    try testing.expectEqual(Component.Type.led, list.items[0].kind);
    try testing.expect(list.items[0].active_low);
    try testing.expectEqualStrings("gpio.GPIO12", list.items[1].pins[0]);
}

test "unknown owners are skipped" {
    var list: std.ArrayList(Input) = .empty;
    defer {
        freeInputs(testing.allocator, &list);
        list.deinit(testing.allocator);
    }
    parseInputs(testing.allocator, "{\"inputs\":[{\"name\":\"gpio.GPIO8\",\"kind\":\"gpio\",\"owner\":\"x\"}]}", &list);
    try testing.expectEqual(0, list.items.len);
}
