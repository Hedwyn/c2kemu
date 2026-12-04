//! Plugin manifest: an optional TOML text a plugin embeds to tell the UI what it is, which the System panel
//! draws in place of what the board file alone says (which pins a plugin is bound to, and the role).
//!
//! ```toml
//! name = "Buck converter"          # display name
//! description = "Three-phase buck stage with an RL load"
//! kind = "plant"                   # plant, memory, sensor, load, source, node or other
//!
//! [[flow]]                         # what the plugin computes: inputs it reads feed outputs it drives
//! from = "pin_tap"                 # role of the inputs
//! to = "analog_input"              # role of the outputs
//! label = "gates to current sense"
//!
//! [[port]]                         # what a role accepts
//! role = "analog_input"
//! name = "quantity"                # parameter or pin group
//! meaning = "sense, vout or il1"
//!
//! [[signal]]                       # signals the plugin registers
//! name = "il1_mA"
//! unit = "mA"
//! label = "inductor current"
//! ```
//!
//! Everything but `name` is optional. A manifest never changes behaviour: it is read once at start, checked
//! (unknown keys, roles the plugin does not have), and only merged into the graph of the System panel. That
//! signals are registered by the plugin is checked when the board is built, where its instances exist.
//!
//! @date: 04.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Allocator = std.mem.Allocator;
const c2k = @import("c2k_plugin");
const toml = @import("toml.zig");

pub const Kind = enum { plant, memory, sensor, load, source, node, other };

pub const Flow = struct {
    from: c2k.Role,
    to: c2k.Role,
    label: []const u8,
};

pub const Port = struct {
    role: c2k.Role,
    name: []const u8,
    meaning: []const u8,
};

pub const Signal = struct {
    name: []const u8,
    unit: []const u8,
    label: []const u8,
};

pub const Manifest = struct {
    name: []const u8,
    description: []const u8,
    kind: Kind,
    flows: []const Flow,
    ports: []const Port,
    signals: []const Signal,
};

/// Roles a plugin has, from its descriptor.
pub const Roles = std.EnumSet(c2k.Role);

pub fn rolesOf(descriptor: *const c2k.Plugin) Roles {
    var set: Roles = .{};
    if (descriptor.i2c_target != null) set.insert(.i2c_target);
    if (descriptor.i2c_tap != null) set.insert(.i2c_tap);
    if (descriptor.can_node != null) set.insert(.can_node);
    if (descriptor.can_tap != null) set.insert(.can_tap);
    if (descriptor.gpio_input != null) set.insert(.gpio_input);
    if (descriptor.analog_input != null) set.insert(.analog_input);
    if (descriptor.pin_tap != null) set.insert(.pin_tap);
    if (descriptor.analog_output_tap != null) set.insert(.analog_output_tap);
    return set;
}

/// The manifest embedded in `descriptor`, null when it has none. Rejected texts are described in `diag`
/// (`error.InvalidInput`), citing the plugin and the key.
pub fn load(arena: Allocator, descriptor: *const c2k.Plugin, diag: *toml.Diagnostic) !?*const Manifest {
    const bytes = descriptor.manifest orelse return null;
    return try parse(arena, bytes[0..descriptor.manifest_len], std.mem.span(descriptor.name), rolesOf(descriptor), diag);
}

/// Parses `text`, the manifest of the plugin `plugin`, which has `roles`.
pub fn parse(arena: Allocator, text: []const u8, plugin: []const u8, roles: Roles, diag: *toml.Diagnostic) !*const Manifest {
    const context = try std.fmt.allocPrint(arena, "plugin '{s}' manifest", .{plugin});
    const root: toml.Fields = .{ .table = try toml.parse(arena, text, diag), .diag = diag, .context = context };
    const name = try root.string("name") orelse return diag.fail(0, "{s}: missing 'name'", .{context});
    const description = try root.string("description") orelse "";
    var kind: Kind = .other;
    if (try root.string("kind")) |kind_name| {
        kind = std.meta.stringToEnum(Kind, kind_name) orelse
            return diag.fail(root.table.find("kind").?.line, "{s}.kind: unknown kind '{s}' (plant, memory, sensor, load, source, node, other)", .{ context, kind_name });
    }
    const flow_tables = try root.tables("flow");
    const port_tables = try root.tables("port");
    const signal_tables = try root.tables("signal");
    try root.finish();

    const flows = try arena.alloc(Flow, flow_tables.len);
    for (flows, flow_tables) |*flow, value| {
        const fields = try subFields(arena, value.table, diag, context, "flow");
        const from = try fields.string("from") orelse return diag.fail(value.table.line, "{s}.flow: missing 'from'", .{context});
        const to = try fields.string("to") orelse return diag.fail(value.table.line, "{s}.flow: missing 'to'", .{context});
        const label = try fields.string("label") orelse "";
        try fields.finish();
        flow.* = .{
            .from = try role(from, roles, value.table.find("from").?.line, diag, context, "flow.from"),
            .to = try role(to, roles, value.table.find("to").?.line, diag, context, "flow.to"),
            .label = label,
        };
    }
    const ports = try arena.alloc(Port, port_tables.len);
    for (ports, port_tables) |*port, value| {
        const fields = try subFields(arena, value.table, diag, context, "port");
        const role_name = try fields.string("role") orelse return diag.fail(value.table.line, "{s}.port: missing 'role'", .{context});
        const port_name = try fields.string("name") orelse return diag.fail(value.table.line, "{s}.port: missing 'name'", .{context});
        const meaning = try fields.string("meaning") orelse "";
        try fields.finish();
        port.* = .{ .role = try role(role_name, roles, value.table.find("role").?.line, diag, context, "port.role"), .name = port_name, .meaning = meaning };
    }
    const signals = try arena.alloc(Signal, signal_tables.len);
    for (signals, signal_tables, 0..) |*signal, value, index| {
        const fields = try subFields(arena, value.table, diag, context, "signal");
        const signal_name = try fields.string("name") orelse return diag.fail(value.table.line, "{s}.signal: missing 'name'", .{context});
        const unit = try fields.string("unit") orelse "";
        const label = try fields.string("label") orelse "";
        try fields.finish();
        for (signals[0..index]) |other| {
            if (std.mem.eql(u8, other.name, signal_name)) return diag.fail(value.table.line, "{s}.signal: '{s}' listed twice", .{ context, signal_name });
        }
        signal.* = .{ .name = signal_name, .unit = unit, .label = label };
    }
    const manifest = try arena.create(Manifest);
    manifest.* = .{ .name = name, .description = description, .kind = kind, .flows = flows, .ports = ports, .signals = signals };
    return manifest;
}

fn subFields(arena: Allocator, table: *toml.Table, diag: *toml.Diagnostic, context: []const u8, section: []const u8) !toml.Fields {
    return .{ .table = table, .diag = diag, .context = try std.fmt.allocPrint(arena, "{s}.{s}", .{ context, section }) };
}

fn role(text: []const u8, roles: Roles, line: u32, diag: *toml.Diagnostic, context: []const u8, key: []const u8) !c2k.Role {
    const found = std.meta.stringToEnum(c2k.Role, text) orelse
        return diag.fail(line, "{s}.{s}: unknown role '{s}'", .{ context, key, text });
    if (!roles.contains(found)) return diag.fail(line, "{s}.{s}: the plugin has no role '{s}'", .{ context, key, text });
    return found;
}

const testing = std.testing;

const plant_roles: Roles = .initMany(&.{ .analog_input, .pin_tap });

fn expectRejected(text: []const u8, line: u32, message: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: toml.Diagnostic = .{};
    try testing.expectError(error.InvalidInput, parse(arena_state.allocator(), text, "plant", plant_roles, &diag));
    try testing.expectEqualStrings(message, diag.message);
    try testing.expectEqual(line, diag.line);
}

test "a manifest with every section" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: toml.Diagnostic = .{};
    const manifest = try parse(arena_state.allocator(),
        \\name = "Buck"
        \\description = "Buck stage"
        \\kind = "plant"
        \\[[flow]]
        \\from = "pin_tap"
        \\to = "analog_input"
        \\label = "gates to sense"
        \\[[port]]
        \\role = "analog_input"
        \\name = "quantity"
        \\meaning = "sense, vout or il1"
        \\[[signal]]
        \\name = "il1_mA"
        \\unit = "mA"
        \\label = "inductor current"
    , "plant", plant_roles, &diag);
    try testing.expectEqualStrings("Buck", manifest.name);
    try testing.expectEqual(Kind.plant, manifest.kind);
    try testing.expectEqual(c2k.Role.pin_tap, manifest.flows[0].from);
    try testing.expectEqual(c2k.Role.analog_input, manifest.flows[0].to);
    try testing.expectEqualStrings("quantity", manifest.ports[0].name);
    try testing.expectEqualStrings("mA", manifest.signals[0].unit);
}

test "only the name is required" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: toml.Diagnostic = .{};
    const manifest = try parse(arena_state.allocator(), "name = \"Memory\"\n", "plant", plant_roles, &diag);
    try testing.expectEqual(Kind.other, manifest.kind);
    try testing.expectEqual(@as(usize, 0), manifest.flows.len);
}

test "rejected manifests cite the plugin and the key" {
    try expectRejected("description = \"x\"\n", 0, "plugin 'plant' manifest: missing 'name'");
    try expectRejected("name = \"x\"\ncolour = 1\n", 2, "plugin 'plant' manifest: unknown key 'colour'");
    try expectRejected("name = \"x\"\nkind = \"toaster\"\n", 2, "plugin 'plant' manifest.kind: unknown kind 'toaster' (plant, memory, sensor, load, source, node, other)");
    try expectRejected("name = \"x\"\n[[flow]]\nfrom = \"pin_tap\"\nto = \"i2c_target\"\n", 4, "plugin 'plant' manifest.flow.to: the plugin has no role 'i2c_target'");
    try expectRejected("name = \"x\"\n[[flow]]\nfrom = \"tap\"\nto = \"pin_tap\"\n", 3, "plugin 'plant' manifest.flow.from: unknown role 'tap'");
    try expectRejected("name = \"x\"\n[[flow]]\nfrom = \"pin_tap\"\nto = \"analog_input\"\nspeed = 1\n", 5, "plugin 'plant' manifest.flow: unknown key 'speed'");
    try expectRejected("name = \"x\"\n[[port]]\nname = \"q\"\n", 2, "plugin 'plant' manifest.port: missing 'role'");
    try expectRejected("name = \"x\"\n[[signal]]\nname = \"a\"\n[[signal]]\nname = \"a\"\n", 4, "plugin 'plant' manifest.signal: 'a' listed twice");
}

test "the roles of a descriptor" {
    const tap: c2k.PinTapOps = .{ .on_edge = undefined };
    const descriptor: c2k.Plugin = .{ .abi_version = c2k.abi_version, .name = "p", .create = undefined, .pin_tap = &tap };
    const roles = rolesOf(&descriptor);
    try testing.expect(roles.contains(.pin_tap));
    try testing.expect(!roles.contains(.analog_input));
}
