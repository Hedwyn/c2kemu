//! Peripheral register data of the Peripheral registers panel: the instances
//! of the device and the registers of one instance with their values, parsed
//! from the `c2k/peripherals` and `c2k/peripheralRegisters` answers, and the
//! change since the previous stop. Kept apart from the panel so it is unit tested.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;

pub const Register = struct {
    name: []u8,
    /// `0x......` word address.
    address: []u8,
    width: u8,
    reset: u32,
    read_only: u32,
    w1c: u32,
    write_only: u32,
    /// Null when the register could not be read.
    value: ?u32 = null,
    /// Value at the previous stop, null before a second read.
    previous: ?u32 = null,

    pub fn changed(self: Register) bool {
        const before = self.previous orelse return false;
        return self.value != before;
    }

    pub fn deinit(self: Register, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        gpa.free(self.address);
    }
};

pub const Instance = struct {
    peripheral: []u8,
    name: []u8,
    /// `0x......` word address.
    base: []u8,
    register_count: usize,
    registers: std.ArrayList(Register) = .empty,
    /// Stop the values were read at; `maxInt` when never read.
    stop: u32 = std.math.maxInt(u32),
    /// The panel shows the instance: its values are read at each stop.
    open: bool = false,
    /// Stop an answer was asked for.
    asked_stop: u32 = std.math.maxInt(u32),

    pub fn deinit(self: *Instance, gpa: std.mem.Allocator) void {
        gpa.free(self.peripheral);
        gpa.free(self.name);
        gpa.free(self.base);
        self.clearRegisters(gpa);
        self.registers.deinit(gpa);
    }

    fn clearRegisters(self: *Instance, gpa: std.mem.Allocator) void {
        for (self.registers.items) |register| register.deinit(gpa);
        self.registers.clearRetainingCapacity();
    }
};

pub fn freeInstances(gpa: std.mem.Allocator, list: *std.ArrayList(Instance)) void {
    for (list.items) |*instance| instance.deinit(gpa);
    list.clearRetainingCapacity();
}

fn text(object: json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

fn number(object: json.ObjectMap, key: []const u8) ?u32 {
    const value = object.get(key) orelse return null;
    return if (value == .integer and value.integer >= 0) std.math.cast(u32, value.integer) else null;
}

/// Replaces `list` by the instances of a `c2k/peripherals` body.
pub fn parseInstances(gpa: std.mem.Allocator, body: []const u8, list: *std.ArrayList(Instance)) void {
    const parsed = json.parseFromSlice(json.Value, gpa, body, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const items = parsed.value.object.get("instances") orelse return;
    if (items != .array) return;
    freeInstances(gpa, list);
    for (items.array.items) |item| {
        if (item != .object) continue;
        var instance: Instance = .{
            .peripheral = gpa.dupe(u8, text(item.object, "peripheral")) catch continue,
            .name = gpa.dupe(u8, text(item.object, "instance")) catch continue,
            .base = gpa.dupe(u8, text(item.object, "base")) catch continue,
            .register_count = number(item.object, "registers") orelse 0,
        };
        list.append(gpa, instance) catch instance.deinit(gpa);
    }
}

/// Stores the registers of a `c2k/peripheralRegisters` body in `instance`, read at `stop`. The values of an
/// earlier stop become the previous ones; a second answer for the same stop only refreshes the values.
pub fn parseRegisters(gpa: std.mem.Allocator, body: []const u8, instance: *Instance, stop: u32) void {
    const parsed = json.parseFromSlice(json.Value, gpa, body, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const items = parsed.value.object.get("registers") orelse return;
    if (items != .array) return;
    const keep_previous = instance.registers.items.len == items.array.items.len;
    const roll = keep_previous and instance.stop != stop;
    if (!keep_previous) instance.clearRegisters(gpa);
    for (items.array.items, 0..) |item, index| {
        if (item != .object) continue;
        const object = item.object;
        const value = number(object, "value");
        if (keep_previous) {
            const register = &instance.registers.items[index];
            if (roll) register.previous = register.value;
            register.value = value;
            continue;
        }
        const register: Register = .{
            .name = gpa.dupe(u8, text(object, "name")) catch continue,
            .address = gpa.dupe(u8, text(object, "address")) catch continue,
            .width = @intCast(number(object, "width") orelse 16),
            .reset = number(object, "reset") orelse 0,
            .read_only = number(object, "readOnly") orelse 0,
            .w1c = number(object, "w1c") orelse 0,
            .write_only = number(object, "writeOnly") orelse 0,
            .value = value,
        };
        instance.registers.append(gpa, register) catch register.deinit(gpa);
    }
    instance.stop = stop;
}

/// Short access note of a register: `RO` when every bit is read-only, `W1C`, `WO`, or empty.
pub fn accessNote(register: Register) []const u8 {
    const all: u32 = if (register.width == 32) 0xFFFF_FFFF else 0xFFFF;
    if (register.read_only == all) return "RO";
    if (register.write_only == all) return "WO";
    if (register.w1c != 0) return "W1C";
    return "";
}

const testing = std.testing;

test "parseInstances lists the instances" {
    var list: std.ArrayList(Instance) = .empty;
    defer {
        freeInstances(testing.allocator, &list);
        list.deinit(testing.allocator);
    }
    parseInstances(testing.allocator,
        \\{"instances":[{"peripheral":"EPWM","instance":"EPWM1","base":"0x004000","registers":5},
        \\{"peripheral":"SPI","instance":"SPIA","base":"0x006100","registers":3}]}
    , &list);
    try testing.expectEqual(2, list.items.len);
    try testing.expectEqualStrings("SPIA", list.items[1].name);
    try testing.expectEqual(5, list.items[0].register_count);
}

test "registers roll to previous at a new stop only" {
    var instance: Instance = .{
        .peripheral = try testing.allocator.dupe(u8, "EPWM"),
        .name = try testing.allocator.dupe(u8, "EPWM1"),
        .base = try testing.allocator.dupe(u8, "0x4000"),
        .register_count = 1,
    };
    defer instance.deinit(testing.allocator);
    const first =
        \\{"registers":[{"name":"TBCTL","address":"0x004000","width":16,"value":131,"reset":131,"readOnly":0,"w1c":0,"writeOnly":0}]}
    ;
    parseRegisters(testing.allocator, first, &instance, 1);
    try testing.expectEqual(1, instance.registers.items.len);
    try testing.expect(!instance.registers.items[0].changed());
    const second =
        \\{"registers":[{"name":"TBCTL","address":"0x004000","width":16,"value":7,"reset":131,"readOnly":0,"w1c":0,"writeOnly":0}]}
    ;
    parseRegisters(testing.allocator, second, &instance, 2);
    try testing.expectEqual(7, instance.registers.items[0].value.?);
    try testing.expectEqual(131, instance.registers.items[0].previous.?);
    try testing.expect(instance.registers.items[0].changed());
    // Refresh at the same stop keeps the comparison with the earlier stop.
    parseRegisters(testing.allocator, second, &instance, 2);
    try testing.expectEqual(131, instance.registers.items[0].previous.?);
}

test "accessNote" {
    const base: Register = .{ .name = &.{}, .address = &.{}, .width = 16, .reset = 0, .read_only = 0, .w1c = 0, .write_only = 0 };
    var register = base;
    try testing.expectEqualStrings("", accessNote(register));
    register.read_only = 0xFFFF;
    try testing.expectEqualStrings("RO", accessNote(register));
    register = base;
    register.w1c = 0x10;
    try testing.expectEqualStrings("W1C", accessNote(register));
}
