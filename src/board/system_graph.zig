//! Graph of what the board file and the UI file declare around the emulated device, for the System panel.
//!
//! The board file says what surrounds the device (stimuli, plugins, buses, resets), but it is read as text. This
//! module turns the loaded files into a graph the UI can draw: connectors on the chip, one per named thing the
//! files declare, blocks wired to them (stimuli, plugin models, buses, the lockstep master, board parts, the reset
//! script), and static facts as strings for the inspector. It is a diagram of the configuration, not a netlist:
//! nothing is drawn that no file declares, and no component values are involved.
//!
//! The graph is a pure function of the loaded board and UI file. Placement of the connectors and the blocks is up
//! to the UI.
//!
//! @date: 04.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Allocator = std.mem.Allocator;
const board_mod = @import("root.zig");
const toml = @import("toml.zig");
const manifest_mod = @import("manifest.zig");
const c2k = @import("c2k_plugin");
const analog_mod = @import("../analog.zig");
const ui_file = @import("../ui_file.zig");
const ui_inputs = @import("../ui_inputs.zig");

const Board = board_mod.Board;

/// What a connector of the chip is. Fixes its colour and the edge it sits on.
pub const ConnectorKind = enum { adc, dac, gpio, pwm, bus, system };

pub const NodeKind = enum {
    /// Constant, ramp or table sources of `[analog]`, constant or square waves of `[gpio]`, pins the UI drives.
    stimulus,
    /// One per plugin model, whatever the number of entries.
    plugin,
    /// A CAN bus with its scripted nodes and the UI.
    bus,
    /// The lockstep master.
    master,
    /// Components of the UI file.
    parts,
    /// The `[[reset]]` script.
    reset,
};

/// Seen from the device.
pub const Direction = enum { to_chip, from_chip, both };

pub const Fact = struct {
    key: []const u8,
    value: []const u8,
};

pub const Connector = struct {
    /// Unique, `<kind>.<name>`: `analog.A2/B6`, `gpio.GPIO8`, `dac.DACA`, `epwm1.A`, `bus.I2CA`, `system.XRSn`.
    key: []const u8,
    /// Shown next to the connector.
    label: []const u8,
    kind: ConnectorKind,
    facts: []const Fact,
};

/// What a plugin computes, from its manifest: the connectors of its inputs feed those of its outputs.
pub const Flow = struct {
    label: []const u8,
    /// Indexes in `Graph.connectors`.
    from: []const u32,
    to: []const u32,
};

pub const Node = struct {
    kind: NodeKind,
    title: []const u8,
    facts: []const Fact,
    /// From the manifest of a plugin; null without one.
    display_name: ?[]const u8 = null,
    /// Manifest kind (`plant`, `memory`...).
    class: ?[]const u8 = null,
    description: ?[]const u8 = null,
    flows: []const Flow = &.{},
};

pub const Wire = struct {
    /// Index in `Graph.nodes`.
    node: u32,
    /// Index in `Graph.connectors`.
    connector: u32,
    direction: Direction,
};

pub const Graph = struct {
    arena: std.heap.ArenaAllocator,
    /// Device name (`F280049`).
    chip_name: []const u8,
    chip_facts: []const Fact,
    /// In order of appearance in the files.
    connectors: []const Connector,
    nodes: []const Node,
    wires: []const Wire,

    pub fn deinit(self: *Graph) void {
        self.arena.deinit();
    }

    /// Whether the files declare nothing around the device.
    pub fn isEmpty(self: *const Graph) bool {
        return self.connectors.len == 0;
    }

    /// Index of the connector `key`.
    pub fn connectorIndex(self: *const Graph, key: []const u8) ?u32 {
        for (self.connectors, 0..) |connector, index| {
            if (std.mem.eql(u8, connector.key, key)) return @intCast(index);
        }
        return null;
    }
};

/// A CAN module bridged to a host interface by `--can`.
pub const HostCan = struct { module: []const u8, interface: []const u8 };

/// Builds the graph of `board` and the UI file `ui` loaded on it.
pub fn build(gpa: Allocator, board: *const Board, ui: ui_file.Loaded) Allocator.Error!Graph {
    return buildWithHosts(gpa, board, ui, &.{});
}

/// As `build`, with the host CAN interfaces of the run drawn on the buses they are bridged to. `module` is the
/// module name as the device spells it (`MCANA`).
pub fn buildWithHosts(gpa: Allocator, board: *const Board, ui: ui_file.Loaded, hosts: []const HostCan) Allocator.Error!Graph {
    var builder: Builder = .{ .arena = .init(gpa), .board = board, .ui = ui, .hosts = hosts };
    errdefer builder.arena.deinit();
    return builder.run();
}

const FactList = std.ArrayList(Fact);

const ConnectorBuild = struct {
    key: []const u8,
    label: []const u8,
    kind: ConnectorKind,
    facts: FactList = .empty,
};

const NodeBuild = struct {
    kind: NodeKind,
    title: []const u8,
    facts: FactList = .empty,
    display_name: ?[]const u8 = null,
    class: ?[]const u8 = null,
    description: ?[]const u8 = null,
    flows: std.ArrayList(Flow) = .empty,
};

/// Who feeds an input of the board.
const Owner = union(enum) {
    board,
    ui,
    lockstep,
    /// The plugin model.
    plugin: []const u8,
};

const Builder = struct {
    arena: std.heap.ArenaAllocator,
    board: *const Board,
    ui: ui_file.Loaded,
    hosts: []const HostCan = &.{},
    connectors: std.ArrayList(ConnectorBuild) = .empty,
    nodes: std.ArrayList(NodeBuild) = .empty,
    wires: std.ArrayList(Wire) = .empty,

    fn run(self: *Builder) Allocator.Error!Graph {
        const gpa = self.arena.allocator();
        try self.analogPins();
        try self.gpioPins();
        try self.plugins();
        try self.lockstep();
        try self.canBuses();
        try self.parts();
        try self.system();

        const chip_facts = try self.chipFacts();
        const connectors = try gpa.alloc(Connector, self.connectors.items.len);
        for (connectors, self.connectors.items) |*out, item| {
            out.* = .{ .key = item.key, .label = item.label, .kind = item.kind, .facts = item.facts.items };
        }
        const nodes = try gpa.alloc(Node, self.nodes.items.len);
        for (nodes, self.nodes.items) |*out, item| out.* = .{
            .kind = item.kind,
            .title = item.title,
            .facts = item.facts.items,
            .display_name = item.display_name,
            .class = item.class,
            .description = item.description,
            .flows = item.flows.items,
        };
        return .{
            .arena = self.arena,
            .chip_name = self.board.device.name,
            .chip_facts = chip_facts,
            .connectors = connectors,
            .nodes = nodes,
            .wires = self.wires.items,
        };
    }

    fn print(self: *Builder, comptime format: []const u8, args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), format, args);
    }

    fn fact(self: *Builder, list: *FactList, key: []const u8, value: []const u8) Allocator.Error!void {
        for (list.items) |other| if (std.mem.eql(u8, other.key, key)) return;
        try list.append(self.arena.allocator(), .{ .key = key, .value = value });
    }

    /// Index of the connector `key`, added when it is new. A connector declared in several places is one connector.
    fn connector(self: *Builder, kind: ConnectorKind, key: []const u8, label: []const u8) Allocator.Error!u32 {
        for (self.connectors.items, 0..) |other, index| {
            if (std.mem.eql(u8, other.key, key)) return @intCast(index);
        }
        try self.connectors.append(self.arena.allocator(), .{ .key = key, .label = label, .kind = kind });
        return @intCast(self.connectors.items.len - 1);
    }

    fn connectorFact(self: *Builder, index: u32, key: []const u8, value: []const u8) Allocator.Error!void {
        try self.fact(&self.connectors.items[index].facts, key, value);
    }

    /// Index of the node of `kind` titled `title`, added when it is new.
    fn node(self: *Builder, kind: NodeKind, title: []const u8) Allocator.Error!u32 {
        for (self.nodes.items, 0..) |other, index| {
            if (other.kind == kind and std.mem.eql(u8, other.title, title)) return @intCast(index);
        }
        try self.nodes.append(self.arena.allocator(), .{ .kind = kind, .title = title });
        return @intCast(self.nodes.items.len - 1);
    }

    fn nodeFact(self: *Builder, index: u32, key: []const u8, value: []const u8) Allocator.Error!void {
        try self.fact(&self.nodes.items[index].facts, key, value);
    }

    /// Wires `node_index` to `connector_index`; wires of both directions between the two become one.
    fn wire(self: *Builder, node_index: u32, connector_index: u32, direction: Direction) Allocator.Error!void {
        for (self.wires.items) |*other| {
            if (other.node == node_index and other.connector == connector_index) {
                if (other.direction != direction) other.direction = .both;
                return;
            }
        }
        try self.wires.append(self.arena.allocator(), .{ .node = node_index, .connector = connector_index, .direction = direction });
    }

    /// The pin group of the analog pin `name` (`A2` is in `A2/B6`).
    fn pinGroup(self: *Builder, name: []const u8) Allocator.Error![]const u8 {
        for (self.board.device.peripherals.adc.pin_groups) |group| {
            if (analog_mod.memberOf(group, name)) return group;
        }
        return std.ascii.allocUpperString(self.arena.allocator(), name);
    }

    fn adcConnector(self: *Builder, group: []const u8) Allocator.Error!u32 {
        const index = try self.connector(.adc, try self.print("analog.{s}", .{group}), group);
        if (self.board.scaleOf(group)) |scale| {
            try self.connectorFact(index, "Unit", scale.unit);
            try self.connectorFact(index, "Scale", try self.print("{d} V/{s}, offset {d} V", .{ scale.gain, scale.unit, scale.offset }));
        }
        return index;
    }

    fn gpioConnector(self: *Builder, pin: []const u8) Allocator.Error!u32 {
        return self.connector(.gpio, try self.print("gpio.{s}", .{pin}), pin);
    }

    fn dacConnector(self: *Builder, name: []const u8) Allocator.Error!u32 {
        return self.connector(.dac, try self.print("dac.{s}", .{name}), name);
    }

    fn busConnector(self: *Builder, name: []const u8) Allocator.Error!u32 {
        return self.connector(.bus, try self.print("bus.{s}", .{name}), name);
    }

    fn pinName(self: *Builder, number: u8) Allocator.Error![]const u8 {
        return self.print("GPIO{d}", .{number});
    }

    fn analogOwner(self: *Builder, entry: analog_mod.Entry) Owner {
        if (entry.source != .plugin) return .board;
        const ptr = entry.source.plugin.driver.ptr;
        for (self.ui.inputs.slots) |slot| {
            if (slot.driver == .analog and slot.driver.analog.driver().ptr == ptr) return .ui;
        }
        for (self.board.lockstep.inputs) |slot| {
            if (slot.driver == .analog and slot.driver.analog.driver().ptr == ptr) return .lockstep;
        }
        for (self.board.plugin_uses.items) |use| {
            if (use.attachment == .analog_input and std.mem.eql(u8, use.ports[0], entry.pin)) return .{ .plugin = use.model };
        }
        return .board;
    }

    /// Text of a value of an analog source: micro-units of the quantity on a scaled pin, microvolts otherwise.
    fn analogValue(self: *Builder, entry: analog_mod.Entry, micro: i64) Allocator.Error![]const u8 {
        const value: f64 = @floatFromInt(micro);
        if (entry.scale) |scale| return self.print("{d} {s}", .{ value / 1e6, scale.unit });
        return self.print("{d} mV", .{value / 1e3});
    }

    fn sourceText(self: *Builder, entry: analog_mod.Entry) Allocator.Error![]const u8 {
        return switch (entry.source) {
            .constant => |micro| self.print("constant {s}", .{try self.analogValue(entry, micro)}),
            .ramp => |ramp| self.print("ramp {s} to {s} every {d} ms", .{
                try self.analogValue(entry, ramp.from_uv),
                try self.analogValue(entry, ramp.to_uv),
                @as(f64, @floatFromInt(ramp.period_ps)) / 1e9,
            }),
            .table => |points| self.print("table, {d} points", .{points.len}),
            .plugin => "plugin",
        };
    }

    /// ADC channels: the `[analog]` entries, then the scales without one.
    fn analogPins(self: *Builder) Allocator.Error!void {
        var stimuli: ?u32 = null;
        var ui_node: ?u32 = null;
        for (self.board.analog.entries) |entry| {
            const index = try self.adcConnector(entry.pin);
            switch (self.analogOwner(entry)) {
                .board => {
                    const stimulus = stimuli orelse try self.node(.stimulus, "Analog stimuli");
                    stimuli = stimulus;
                    const text = try self.sourceText(entry);
                    try self.nodeFact(stimulus, entry.pin, text);
                    try self.connectorFact(index, "Source", text);
                    try self.wire(stimulus, index, .to_chip);
                },
                .ui => {
                    const input = ui_node orelse try self.node(.stimulus, "UI inputs");
                    ui_node = input;
                    try self.nodeFact(input, entry.pin, "analog");
                    try self.connectorFact(index, "Source", "UI");
                    try self.wire(input, index, .to_chip);
                },
                .lockstep => {
                    const master = try self.masterNode();
                    try self.nodeFact(master, entry.pin, "drives");
                    try self.connectorFact(index, "Source", "lockstep master");
                    try self.wire(master, index, .to_chip);
                },
                .plugin => |model| {
                    try self.connectorFact(index, "Source", try self.print("plugin {s}", .{model}));
                    try self.wire(try self.pluginNode(model), index, .to_chip);
                },
            }
        }
        for (self.board.analog_scales) |entry| _ = try self.adcConnector(entry.pin);
    }

    fn masterNode(self: *Builder) Allocator.Error!u32 {
        return self.node(.master, "Lockstep master");
    }

    fn pluginNode(self: *Builder, model: []const u8) Allocator.Error!u32 {
        const index = try self.node(.plugin, model);
        try self.nodeFact(index, "Model", model);
        return index;
    }

    fn gpioOwner(self: *Builder, input_index: usize) Owner {
        const input = self.board.gpio_inputs.items[input_index];
        for (self.ui.inputs.slots) |slot| {
            if (slot.driver == .gpio and slot.driver.gpio.driver().ptr == input.driver.ptr) return .ui;
        }
        for (self.board.lockstep.inputs) |slot| {
            if (slot.driver == .gpio and slot.driver.gpio.driver().ptr == input.driver.ptr) return .lockstep;
        }
        for (self.board.gpio_declarations.items) |declaration| {
            if (declaration.pin == input.pin) return .board;
        }
        for (self.board.plugin_uses.items) |use| {
            if (use.attachment != .gpio_input) continue;
            const pin = std.fmt.parseInt(u8, use.ports[0]["GPIO".len..], 10) catch continue;
            if (pin == input.pin) return .{ .plugin = use.model };
        }
        return .board;
    }

    /// Whether a component of the UI file draws pin `number`.
    fn hasComponent(self: *Builder, number: u8) bool {
        for (self.ui.inputs.components) |component| {
            for (component.pins) |pin| {
                const parsed = std.fmt.parseInt(u8, pin["gpio.GPIO".len..], 10) catch continue;
                if (parsed == number) return true;
            }
        }
        return false;
    }

    /// GPIO pins with a source: the board's, the plugins', the master's and the UI's.
    fn gpioPins(self: *Builder) Allocator.Error!void {
        var stimuli: ?u32 = null;
        var ui_node: ?u32 = null;
        for (self.board.gpio_inputs.items, 0..) |input, input_index| {
            const name = try self.pinName(input.pin);
            const index = try self.gpioConnector(name);
            switch (self.gpioOwner(input_index)) {
                .board => {
                    const stimulus = stimuli orelse try self.node(.stimulus, "GPIO stimuli");
                    stimuli = stimulus;
                    var text: []const u8 = "constant";
                    for (self.board.gpio_declarations.items) |declaration| {
                        if (declaration.pin != input.pin) continue;
                        text = switch (declaration.shape) {
                            .constant => |level| if (level) "constant 1" else "constant 0",
                            .square => |wave| try self.print("square {d} Hz, duty {d} %", .{ wave.freq_hz, wave.duty_pct }),
                        };
                    }
                    try self.nodeFact(stimulus, name, text);
                    try self.connectorFact(index, "Source", text);
                    try self.wire(stimulus, index, .to_chip);
                },
                .ui => {
                    try self.connectorFact(index, "Source", "UI");
                    if (self.hasComponent(input.pin)) continue;
                    const input_node = ui_node orelse try self.node(.stimulus, "UI inputs");
                    ui_node = input_node;
                    try self.nodeFact(input_node, name, "gpio");
                    try self.wire(input_node, index, .to_chip);
                },
                .lockstep => {
                    const master_node = try self.masterNode();
                    try self.nodeFact(master_node, name, "drives");
                    try self.connectorFact(index, "Source", "lockstep master");
                    try self.wire(master_node, index, .to_chip);
                },
                .plugin => |model| {
                    try self.connectorFact(index, "Source", try self.print("plugin {s}", .{model}));
                    try self.wire(try self.pluginNode(model), index, .to_chip);
                },
            }
        }
    }

    fn paramsText(self: *Builder, params: *const toml.Table) Allocator.Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        const gpa = self.arena.allocator();
        for (params.entries.items) |entry| {
            if (text.items.len != 0) try text.appendSlice(gpa, ", ");
            try text.appendSlice(gpa, entry.key);
            try text.appendSlice(gpa, " = ");
            switch (entry.value) {
                .string => |value| try text.appendSlice(gpa, value),
                .integer => |value| try text.print(gpa, "{d}", .{value}),
                .float => |value| try text.print(gpa, "{d}", .{value}),
                .boolean => |value| try text.appendSlice(gpa, if (value) "true" else "false"),
                .array, .table => try text.appendSlice(gpa, "..."),
            }
        }
        return text.items;
    }

    /// Plugin models: one block per model, wired to every port its instances use.
    fn plugins(self: *Builder) Allocator.Error!void {
        for (self.board.plugin_uses.items) |use| {
            const block = try self.pluginNode(use.model);
            const direction: Direction = switch (use.attachment) {
                .analog_input, .gpio_input => .to_chip,
                .gpio_tap, .analog_tap, .i2c_tap, .can_tap => .from_chip,
                .i2c_target, .can_node => .both,
            };
            const ports = try std.mem.join(self.arena.allocator(), ", ", use.ports);
            const role = switch (use.attachment) {
                .analog_input => "input",
                .gpio_input => "input",
                .gpio_tap, .analog_tap, .i2c_tap, .can_tap => "tap",
                .i2c_target => "target",
                .can_node => "node",
            };
            const where = if (use.address) |address| try self.print("{s} @ 0x{x:0>2}", .{ ports, address }) else ports;
            try self.nodeFact(block, try self.print("{s} {s}", .{ role, where }), try self.paramsText(use.params));
            for (use.ports) |port| {
                const index = try self.useConnector(use, port);
                if (use.address) |address| {
                    try self.connectorFact(index, try self.print("Target @ 0x{x:0>2}", .{address}), use.model);
                }
                try self.wire(block, index, direction);
            }
        }
        for (self.board.plugin_uses.items) |use| {
            const manifest = use.manifest orelse continue;
            const block = try self.pluginNode(use.model);
            if (self.nodes.items[block].display_name != null) continue;
            try self.mergeManifest(block, manifest);
        }
    }

    fn useConnector(self: *Builder, use: board_mod.PluginUse, port: []const u8) Allocator.Error!u32 {
        return switch (use.attachment) {
            .analog_input => try self.adcConnector(port),
            .gpio_input, .gpio_tap => try self.gpioConnector(port),
            .analog_tap => try self.dacConnector(port),
            .i2c_target, .i2c_tap, .can_node, .can_tap => try self.busConnector(port),
        };
    }

    fn roleOf(attachment: board_mod.Attachment) c2k.Role {
        return switch (attachment) {
            .analog_input => .analog_input,
            .gpio_input => .gpio_input,
            .gpio_tap => .pin_tap,
            .analog_tap => .analog_output_tap,
            .i2c_target => .i2c_target,
            .i2c_tap => .i2c_tap,
            .can_node => .can_node,
            .can_tap => .can_tap,
        };
    }

    /// The connectors the instances of the plugin `model` have for `role`.
    fn roleConnectors(self: *Builder, model: []const u8, role: c2k.Role) Allocator.Error![]const u32 {
        var list: std.ArrayList(u32) = .empty;
        for (self.board.plugin_uses.items) |use| {
            if (!std.mem.eql(u8, use.model, model) or roleOf(use.attachment) != role) continue;
            for (use.ports) |port| {
                const index = try self.useConnector(use, port);
                if (std.mem.indexOfScalar(u32, list.items, index) == null) try list.append(self.arena.allocator(), index);
            }
        }
        return list.items;
    }

    /// Name, kind, description, ports, signal labels and flows of a plugin's manifest into its block.
    fn mergeManifest(self: *Builder, block: u32, manifest: *const manifest_mod.Manifest) Allocator.Error!void {
        const gpa = self.arena.allocator();
        const item = &self.nodes.items[block];
        item.display_name = manifest.name;
        item.class = @tagName(manifest.kind);
        if (manifest.description.len != 0) item.description = manifest.description;
        for (manifest.ports) |port| {
            try self.nodeFact(block, try self.print("Port {s} {s}", .{ @tagName(port.role), port.name }), port.meaning);
        }
        for (manifest.signals) |signal| {
            const text = if (signal.unit.len != 0 and signal.label.len != 0)
                try self.print("{s} ({s})", .{ signal.label, signal.unit })
            else if (signal.label.len != 0) signal.label else signal.unit;
            try self.nodeFact(block, try self.print("Signal {s}.{s}", .{ item.title, signal.name }), text);
        }
        for (manifest.flows) |flow| {
            const from = try self.roleConnectors(item.title, flow.from);
            const to = try self.roleConnectors(item.title, flow.to);
            // A flow whose ends the board file does not use draws nothing.
            if (from.len == 0 or to.len == 0) continue;
            try self.nodes.items[block].flows.append(gpa, .{ .label = flow.label, .from = from, .to = to });
        }
    }

    /// The master: pins it drives are wired by the pin loops; the outputs it watches and its CAN buses here.
    fn lockstep(self: *Builder) Allocator.Error!void {
        const wiring = self.board.lockstep;
        if (wiring.isEmpty()) return;
        const block = try self.masterNode();
        for (wiring.outputs) |name| {
            const dot = std.mem.indexOfScalar(u8, name, '.').?;
            const scope = name[0..dot];
            const signal = name[dot + 1 ..];
            const index = if (std.mem.startsWith(u8, scope, "epwm"))
                try self.connector(.pwm, name, name)
            else if (std.mem.eql(u8, scope, "gpio"))
                try self.gpioConnector(signal)
            else if (std.mem.eql(u8, scope, "dac"))
                try self.dacConnector(signal)
            else {
                try self.nodeFact(block, name, "watches");
                continue;
            };
            try self.nodeFact(block, name, "watches");
            try self.wire(block, index, .from_chip);
        }
        for (wiring.can) |port| {
            const index = try self.busConnector(port.name);
            try self.nodeFact(block, port.name, "frames");
            try self.wire(block, index, .both);
        }
    }

    /// One block per CAN bus the files give a node (`[[can]]`) or the UI.
    fn canBuses(self: *Builder) Allocator.Error!void {
        for (self.board.can_nodes) |entry| {
            if (entry.scripted == null and entry.sender == null) continue;
            const index = try self.busConnector(entry.bus);
            const block = try self.node(.bus, entry.bus);
            const rate = try self.print("{d} bit/s", .{self.board.canBitRate(entry.bus)});
            try self.connectorFact(index, "Bit rate", rate);
            try self.nodeFact(block, "Bit rate", rate);
            if (entry.script_path) |path| try self.nodeFact(block, "Script", path);
            if (entry.log_path) |path| try self.nodeFact(block, "Log", path);
            if (entry.sender != null) try self.nodeFact(block, "Node", "acknowledges, sends for the UI");
            try self.wire(block, index, .both);
        }
        for (self.hosts) |host| {
            const index = try self.busConnector(host.module);
            const block = try self.node(.bus, host.interface);
            try self.nodeFact(block, "Host CAN", try self.print("{s} <-> {s}", .{ host.module, host.interface }));
            try self.wire(block, index, .both);
        }
        for (self.ui.can.buses) |name| {
            const index = try self.busConnector(name);
            const block = try self.node(.bus, name);
            try self.nodeFact(block, "UI", "listens and sends");
            try self.wire(block, index, .both);
        }
    }

    /// Components of the UI file.
    fn parts(self: *Builder) Allocator.Error!void {
        var block: ?u32 = null;
        for (self.ui.inputs.components) |component| {
            const parts_node = block orelse try self.node(.parts, "Board parts");
            block = parts_node;
            const direction: Direction = if (component.kind == .button) .to_chip else .from_chip;
            var pins: std.ArrayList(u8) = .empty;
            for (component.pins, 0..) |pin, i| {
                const name = pin["gpio.".len..];
                if (i != 0) try pins.appendSlice(self.arena.allocator(), ", ");
                try pins.appendSlice(self.arena.allocator(), name);
                try self.wire(parts_node, try self.gpioConnector(name), direction);
            }
            try self.nodeFact(parts_node, component.label, try self.print("{s} on {s}", .{ @tagName(component.kind), pins.items }));
        }
    }

    /// The crystal (`[clock]`) and the reset pin (`[[reset]]`).
    fn system(self: *Builder) Allocator.Error!void {
        if (self.board.clock_declared) {
            const index = try self.connector(.system, "system.X1X2", "X1/X2");
            try self.connectorFact(index, "Crystal", try self.hertz(self.board.xtal_hz));
        }
        if (self.board.resets.len != 0) {
            const index = try self.connector(.system, "system.XRSn", "XRSn");
            const block = try self.node(.reset, "Reset script");
            for (self.board.resets) |stimulus| {
                const at = try self.print("at {d} ms", .{@as(f64, @floatFromInt(stimulus.at_ps)) / 1e9});
                const cause = @tagName(stimulus.cause);
                try self.nodeFact(block, at, cause);
                try self.connectorFact(index, at, cause);
            }
            try self.wire(block, index, .to_chip);
        }
    }

    fn hertz(self: *Builder, hz: u64) Allocator.Error![]const u8 {
        if (hz != 0 and hz % 1_000_000 == 0) return self.print("{d} MHz", .{hz / 1_000_000});
        if (hz != 0 and hz % 1_000 == 0) return self.print("{d} kHz", .{hz / 1_000});
        return self.print("{d} Hz", .{hz});
    }

    fn chipFacts(self: *Builder) Allocator.Error![]const Fact {
        const device = self.board.device;
        var list: FactList = .empty;
        var core: std.ArrayList(u8) = .empty;
        const gpa = self.arena.allocator();
        try core.appendSlice(gpa, "C28x");
        var extensions = device.cpu_extensions.iterator();
        while (extensions.next()) |extension| try core.print(gpa, " + {s}", .{@tagName(extension)});
        try self.fact(&list, "Core", core.items);
        try self.fact(&list, "Crystal", try self.hertz(self.board.xtal_hz));
        try self.fact(&list, "Flash banks", try self.print("{d}", .{device.flash.bank_count}));
        const identity = device.peripherals.identity;
        const package = identity.packages[self.board.identity.package orelse identity.default_package];
        try self.fact(&list, "Package", package.name);
        return list.items;
    }
};

const testing = std.testing;

const models = board_mod.models;
const pin_tap = @import("../pin_tap.zig");
const i2c = @import("../vbus/i2c/bus.zig");

/// Model with an analog input and a pin tap, like a plant.
const TestPlant = struct {
    var constant: TestPlant = .{};
    unused: u8 = 0,

    pub fn microvolts(_: *TestPlant, _: u64, _: [*:0]const u8) i64 {
        return 0;
    }

    pub fn trend(_: *TestPlant, _: u64, _: [*:0]const u8) analog_mod.Trend {
        return .{ .slope = 0, .until_ps = null };
    }

    fn analogInput(build_info: models.Build) models.BuildError!analog_mod.Driver {
        _ = try build_info.params.string("quantity");
        return analog_mod.Driver.of(TestPlant, &constant);
    }

    fn onChange(_: *anyopaque, _: pin_tap.Time, _: [:0]const u8, _: u64) void {}

    fn tap(_: models.Build) models.BuildError!pin_tap.Tap {
        return .{ .ptr = &constant, .vtable = &.{ .on_change = onChange } };
    }
};

const test_registry: models.Registry = .{
    .native = &.{},
    .plugins = &.{
        .{ .name = "plant", .analog_input = TestPlant.analogInput, .pin_tap = TestPlant.tap },
    },
};

const board_head = "preset = 'LAUNCHXL-F280049C'\n";

fn loadBoard(source: []const u8) !*Board {
    var diag: board_mod.Diagnostic = .{};
    return Board.load(testing.allocator, source, test_registry, &diag);
}

fn connectorOf(graph: *const Graph, key: []const u8) ?Connector {
    const index = graph.connectorIndex(key) orelse return null;
    return graph.connectors[index];
}

fn nodeIndex(graph: *const Graph, kind: NodeKind, title: []const u8) ?u32 {
    for (graph.nodes, 0..) |item, index| {
        if (item.kind == kind and std.mem.eql(u8, item.title, title)) return @intCast(index);
    }
    return null;
}

fn wireOf(graph: *const Graph, node_index: u32, key: []const u8) ?Wire {
    const connector_index = graph.connectorIndex(key) orelse return null;
    for (graph.wires) |item| {
        if (item.node == node_index and item.connector == connector_index) return item;
    }
    return null;
}

fn factOf(facts: []const Fact, key: []const u8) ?[]const u8 {
    for (facts) |item| if (std.mem.eql(u8, item.key, key)) return item.value;
    return null;
}

test "a board file without anything declared draws only the chip" {
    const board = try loadBoard(board_head);
    defer board.destroy();
    var graph = try build(testing.allocator, board, .{});
    defer graph.deinit();
    try testing.expect(graph.isEmpty());
    try testing.expectEqualStrings("F280049", graph.chip_name);
    try testing.expectEqualStrings("20 MHz", factOf(graph.chip_facts, "Crystal").?);
}

test "stimuli: analog sources with their scale, GPIO constants and square waves" {
    const board = try loadBoard(board_head ++
        \\[analog_scale]
        \\A2 = { unit = "A", gain = 0.1, offset = 1.7 }
        \\B3 = { unit = "V", full_scale = 893.0, offset = 0.04 }
        \\[analog]
        \\A2 = { table = [["0s", 0], ["1ms", 8]] }
        \\A3 = { from_mv = 0, to_mv = 3300, period = "10ms" }
        \\[gpio]
        \\GPIO8 = 1
        \\GPIO12 = { freq_hz = 1000, duty_pct = 25 }
    );
    defer board.destroy();
    var graph = try build(testing.allocator, board, .{});
    defer graph.deinit();

    const a2 = connectorOf(&graph, "analog.A2/B6").?;
    try testing.expectEqual(ConnectorKind.adc, a2.kind);
    try testing.expectEqualStrings("A2/B6", a2.label);
    try testing.expectEqualStrings("A", factOf(a2.facts, "Unit").?);
    try testing.expectEqualStrings("table, 2 points", factOf(a2.facts, "Source").?);
    try testing.expectEqualStrings("ramp 0 mV to 3300 mV every 10 ms", factOf(connectorOf(&graph, "analog.A3").?.facts, "Source").?);
    // A scale without a stimulus still declares the pin.
    try testing.expect(connectorOf(&graph, "analog.B3") != null);
    try testing.expectEqualStrings("constant 1", factOf(connectorOf(&graph, "gpio.GPIO8").?.facts, "Source").?);
    try testing.expectEqualStrings("square 1000 Hz, duty 25 %", factOf(connectorOf(&graph, "gpio.GPIO12").?.facts, "Source").?);

    const analog_block = nodeIndex(&graph, .stimulus, "Analog stimuli").?;
    try testing.expectEqual(Direction.to_chip, wireOf(&graph, analog_block, "analog.A2/B6").?.direction);
    try testing.expect(wireOf(&graph, nodeIndex(&graph, .stimulus, "GPIO stimuli").?, "gpio.GPIO12") != null);
    try testing.expectEqual(@as(usize, 5), graph.connectors.len);
}

test "one block per plugin model; pins, no bus SDA/SCL" {
    const board = try loadBoard(board_head ++
        \\[analog]
        \\A2 = { source = "plugin", model = "plant", params = { quantity = "sense" } }
        \\A3 = { source = "plugin", model = "plant" }
        \\[gpio]
        \\GPIO8 = 1
        \\[[participant]]
        \\bus = "gpio"
        \\role = "tap"
        \\pins = ["GPIO0", "GPIO2"]
        \\model = "plant"
    );
    defer board.destroy();
    var graph = try build(testing.allocator, board, .{});
    defer graph.deinit();

    const block = nodeIndex(&graph, .plugin, "plant").?;
    var plugin_nodes: usize = 0;
    for (graph.nodes) |item| {
        if (item.kind == .plugin) plugin_nodes += 1;
    }
    try testing.expectEqual(@as(usize, 1), plugin_nodes);
    try testing.expectEqual(Direction.to_chip, wireOf(&graph, block, "analog.A2/B6").?.direction);
    try testing.expectEqual(Direction.to_chip, wireOf(&graph, block, "analog.A3").?.direction);
    try testing.expectEqual(Direction.from_chip, wireOf(&graph, block, "gpio.GPIO0").?.direction);
    try testing.expectEqual(Direction.from_chip, wireOf(&graph, block, "gpio.GPIO2").?.direction);
    try testing.expectEqualStrings("plugin plant", factOf(connectorOf(&graph, "analog.A3").?.facts, "Source").?);
    try testing.expectEqualStrings("quantity = sense", factOf(graph.nodes[block].facts, "input A2/B6").?);
    // Four connectors the plugin touches and the constant of GPIO8.
    try testing.expectEqual(@as(usize, 5), graph.connectors.len);
}

test "lockstep master: inputs, outputs and CAN buses" {
    const board = try loadBoard(board_head ++
        \\[analog_scale]
        \\A2 = { unit = "A", gain = 0.1, offset = 1.7 }
        \\[[can]]
        \\bus = "CANA"
        \\bit_rate = 250000
        \\[lockstep]
        \\inputs = ["analog.A2", "gpio.GPIO8"]
        \\outputs = ["epwm1.A", "gpio.GPIO12", "dac.DACA", "cmpss1.trip"]
        \\can = ["CANA"]
    );
    defer board.destroy();
    var graph = try build(testing.allocator, board, .{});
    defer graph.deinit();

    const master = nodeIndex(&graph, .master, "Lockstep master").?;
    try testing.expectEqual(Direction.to_chip, wireOf(&graph, master, "analog.A2/B6").?.direction);
    try testing.expectEqual(Direction.to_chip, wireOf(&graph, master, "gpio.GPIO8").?.direction);
    try testing.expectEqual(ConnectorKind.pwm, connectorOf(&graph, "epwm1.A").?.kind);
    try testing.expectEqual(Direction.from_chip, wireOf(&graph, master, "epwm1.A").?.direction);
    try testing.expectEqual(Direction.from_chip, wireOf(&graph, master, "gpio.GPIO12").?.direction);
    try testing.expectEqual(Direction.from_chip, wireOf(&graph, master, "dac.DACA").?.direction);
    // A signal without a connector kind stays a fact of the master.
    try testing.expectEqualStrings("watches", factOf(graph.nodes[master].facts, "cmpss1.trip").?);
    // The bus port of the module is one connector, wired both ways by the master and the node of the file.
    try testing.expectEqual(Direction.both, wireOf(&graph, master, "bus.CANA").?.direction);
    const bus = nodeIndex(&graph, .bus, "CANA").?;
    try testing.expectEqualStrings("250000 bit/s", factOf(graph.nodes[bus].facts, "Bit rate").?);
    try testing.expectEqual(@as(usize, 1), blk: {
        var count: usize = 0;
        for (graph.connectors) |item| {
            if (std.mem.eql(u8, item.key, "bus.CANA")) count += 1;
        }
        break :blk count;
    });
}

test "UI file: components, inputs and the CAN bus; a pin declared twice is one connector" {
    const board = try loadBoard(board_head ++ "[[can]]\nbus = 'CANA'\n[gpio]\nGPIO12 = 1\n");
    defer board.destroy();
    var diag: board_mod.Diagnostic = .{};
    const loaded = try ui_file.load(board,
        \\inputs = ["analog.A2", "gpio.GPIO8"]
        \\can = ["CANA"]
        \\[[component]]
        \\kind = "led"
        \\pin = "GPIO23"
        \\label = "LED1"
        \\[[component]]
        \\kind = "button"
        \\pin = "GPIO9"
    , null, &diag);
    var graph = try build(testing.allocator, board, loaded);
    defer graph.deinit();

    const parts = nodeIndex(&graph, .parts, "Board parts").?;
    try testing.expectEqual(Direction.from_chip, wireOf(&graph, parts, "gpio.GPIO23").?.direction);
    try testing.expectEqual(Direction.to_chip, wireOf(&graph, parts, "gpio.GPIO9").?.direction);
    try testing.expectEqualStrings("led on GPIO23", factOf(graph.nodes[parts].facts, "LED1").?);
    const ui = nodeIndex(&graph, .stimulus, "UI inputs").?;
    try testing.expect(wireOf(&graph, ui, "analog.A2/B6") != null);
    try testing.expect(wireOf(&graph, ui, "gpio.GPIO8") != null);
    // The button pin is drawn by its component only.
    try testing.expect(wireOf(&graph, ui, "gpio.GPIO9") == null);
    try testing.expectEqualStrings("UI", factOf(connectorOf(&graph, "analog.A2/B6").?.facts, "Source").?);
    const bus = nodeIndex(&graph, .bus, "CANA").?;
    try testing.expectEqualStrings("listens and sends", factOf(graph.nodes[bus].facts, "UI").?);
    try testing.expect(connectorOf(&graph, "gpio.GPIO12") != null);
}

test "clock and resets" {
    const board = try loadBoard(board_head ++
        \\[clock]
        \\xtal_hz = 10_000_000
        \\[[reset]]
        \\at = "250ms"
        \\source = "por"
    );
    defer board.destroy();
    var graph = try build(testing.allocator, board, .{});
    defer graph.deinit();
    try testing.expectEqualStrings("10 MHz", factOf(connectorOf(&graph, "system.X1X2").?.facts, "Crystal").?);
    try testing.expectEqualStrings("por", factOf(connectorOf(&graph, "system.XRSn").?.facts, "at 250 ms").?);
    try testing.expect(wireOf(&graph, nodeIndex(&graph, .reset, "Reset script").?, "system.XRSn") != null);
}

test "a preset crystal alone draws no clock connector" {
    const board = try loadBoard(board_head);
    defer board.destroy();
    var graph = try build(testing.allocator, board, .{});
    defer graph.deinit();
    try testing.expect(connectorOf(&graph, "system.X1X2") == null);
}

/// Stand-ins for the plugins of `examples/control_loop/board_plant.toml`.
const PlantStand = struct {
    var instance: TestPlant = .{};

    fn analogInput(build_info: models.Build) models.BuildError!analog_mod.Driver {
        const params = build_info.params;
        _ = try params.string("quantity");
        _ = try params.integer("r_mohm");
        _ = try params.string("trace");
        return analog_mod.Driver.of(TestPlant, &instance);
    }
};

const EepromStand = struct {
    var instance: EepromStand = .{};
    unused: u8 = 0,

    fn create(build_info: models.Build) models.BuildError!i2c.Target {
        _ = try build_info.params.string("part");
        return .of(EepromStand, &instance);
    }

    pub fn onStart(_: *EepromStand, _: i2c.Time, _: i2c.Direction) bool {
        return true;
    }
    pub fn onWrite(_: *EepromStand, _: i2c.Time, _: u8) bool {
        return true;
    }
    pub fn onRead(_: *EepromStand, _: i2c.Time, _: bool) u8 {
        return 0;
    }
};

test "board_plant.toml: the chip shows its pins and the bus, one plant block, the EEPROM on I2CA" {
    const registry: models.Registry = .{
        .native = &.{},
        .plugins = &.{
            .{ .name = "buck_plant", .analog_input = PlantStand.analogInput, .pin_tap = TestPlant.tap },
            .{ .name = "eeprom_24xx", .i2c_target = EepromStand.create },
        },
    };
    var diag: board_mod.Diagnostic = .{};
    const board = Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F280049C"
        \\[analog]
        \\A2 = { source = "plugin", model = "buck_plant", params = { quantity = "sense", r_mohm = 1200, trace = "buck_plant.vcd" } }
        \\A3 = { source = "plugin", model = "buck_plant", params = { quantity = "vout", r_mohm = 1, trace = "x" } }
        \\A4 = { source = "plugin", model = "buck_plant", params = { quantity = "il1", r_mohm = 1, trace = "x" } }
        \\[gpio]
        \\GPIO8 = 1
        \\[[participant]]
        \\bus = "gpio"
        \\role = "tap"
        \\pins = ["GPIO0", "GPIO2", "GPIO4"]
        \\model = "buck_plant"
        \\[[participant]]
        \\bus = "i2c.I2CA"
        \\address = 0x50
        \\model = "eeprom_24xx"
        \\params = { part = "24LC256" }
    , registry, &diag) catch |err| {
        std.debug.print("{t} line {d}: {s}\n", .{ err, diag.line, diag.message });
        return err;
    };
    defer board.destroy();
    var graph = try build(testing.allocator, board, .{});
    defer graph.deinit();

    const expected = [_][]const u8{ "analog.A2/B6", "analog.A3", "analog.A4/B8", "gpio.GPIO8", "gpio.GPIO0", "gpio.GPIO2", "gpio.GPIO4", "bus.I2CA" };
    try testing.expectEqual(expected.len, graph.connectors.len);
    for (expected) |key| try testing.expect(connectorOf(&graph, key) != null);
    const plant = nodeIndex(&graph, .plugin, "buck_plant").?;
    var plants: usize = 0;
    var wires_of_plant: usize = 0;
    for (graph.nodes) |item| {
        if (item.kind == .plugin and std.mem.eql(u8, item.title, "buck_plant")) plants += 1;
    }
    for (graph.wires) |item| {
        if (item.node == plant) wires_of_plant += 1;
    }
    try testing.expectEqual(@as(usize, 1), plants);
    try testing.expectEqual(@as(usize, 6), wires_of_plant);
    const eeprom = nodeIndex(&graph, .plugin, "eeprom_24xx").?;
    try testing.expectEqual(Direction.both, wireOf(&graph, eeprom, "bus.I2CA").?.direction);
    try testing.expectEqualStrings("eeprom_24xx", factOf(connectorOf(&graph, "bus.I2CA").?.facts, "Target @ 0x50").?);
}

const test_manifest: manifest_mod.Manifest = .{
    .name = "Buck converter",
    .description = "Buck stage",
    .kind = .plant,
    .flows = &.{
        .{ .from = .pin_tap, .to = .analog_input, .label = "gates to sense" },
        // The board file does not use this role: no arrow.
        .{ .from = .i2c_tap, .to = .analog_input, .label = "unused" },
    },
    .ports = &.{.{ .role = .analog_input, .name = "quantity", .meaning = "sense or vout" }},
    .signals = &.{},
};

test "a plugin manifest names the block and draws its flows" {
    const registry: models.Registry = .{
        .native = &.{},
        .plugins = &.{.{ .name = "plant", .analog_input = TestPlant.analogInput, .pin_tap = TestPlant.tap, .manifest = &test_manifest }},
    };
    var diag: board_mod.Diagnostic = .{};
    const board = try Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F280049C"
        \\[analog]
        \\A2 = { source = "plugin", model = "plant" }
        \\[[participant]]
        \\bus = "gpio"
        \\role = "tap"
        \\pins = ["GPIO0", "GPIO2"]
        \\model = "plant"
    , registry, &diag);
    defer board.destroy();
    var graph = try build(testing.allocator, board, .{});
    defer graph.deinit();
    const block = graph.nodes[nodeIndex(&graph, .plugin, "plant").?];
    // The block stays identified by its model; the manifest gives the display name.
    try testing.expectEqualStrings("plant", block.title);
    try testing.expectEqualStrings("Buck converter", block.display_name.?);
    try testing.expectEqualStrings("plant", block.class.?);
    try testing.expectEqualStrings("sense or vout", factOf(block.facts, "Port analog_input quantity").?);
    try testing.expectEqual(@as(usize, 1), block.flows.len);
    try testing.expectEqualStrings("gates to sense", block.flows[0].label);
    try testing.expectEqual(@as(usize, 2), block.flows[0].from.len);
    try testing.expectEqual(graph.connectorIndex("analog.A2/B6").?, block.flows[0].to[0]);
}

test "a plugin without a manifest draws as a block named after its model" {
    const board = try loadBoard(board_head ++ "[analog]\nA2 = { source = 'plugin', model = 'plant' }\n");
    defer board.destroy();
    var graph = try build(testing.allocator, board, .{});
    defer graph.deinit();
    const block = graph.nodes[nodeIndex(&graph, .plugin, "plant").?];
    try testing.expectEqual(null, block.display_name);
    try testing.expectEqual(@as(usize, 0), block.flows.len);
}

test "a host CAN interface is a block on the bus it is bridged to" {
    const board = try loadBoard(board_head ++ "[[can]]\nbus = 'CANA'\n");
    defer board.destroy();
    var graph = try buildWithHosts(testing.allocator, board, .{}, &.{.{ .module = "CANA", .interface = "can0" }});
    defer graph.deinit();
    const host = nodeIndex(&graph, .bus, "can0").?;
    try testing.expectEqualStrings("CANA <-> can0", factOf(graph.nodes[host].facts, "Host CAN").?);
    try testing.expectEqual(Direction.both, wireOf(&graph, host, "bus.CANA").?.direction);
    // The bus port is shared with the node of the file.
    var ports: usize = 0;
    for (graph.connectors) |item| {
        if (std.mem.eql(u8, item.key, "bus.CANA")) ports += 1;
    }
    try testing.expectEqual(@as(usize, 1), ports);
}
