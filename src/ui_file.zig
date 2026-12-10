//! UI file (`ui.toml`): what the UI of a debug session drives and draws, kept
//! apart from the board file, which describes the board alone.
//!
//! ```toml
//! inputs = ["analog.A2", "gpio.GPIO8"]   # pins the UI drives (one source per pin)
//! can = ["MCANA"]                        # CAN buses the CAN panel shows and sends on
//! can_db = "commands.kcd"                # signal database (KCD) naming and decoding the frames
//! preloaded_signals = ["gpio.GPIO23",    # signals the UI plots at start (labels as `--plot`);
//!   { signal = "buck.il1", label = "Inductor current" }]   # a table gives the name shown
//!
//! [view]                           # panels shown (true) or hidden (false) at start
//! source = false
//!
//! [[component]]                    # a part of the board the UI draws
//! kind = "led"                     # led, button (drives its pin) or segment7 (pins a to g, then dp)
//! pin = "GPIO23"                   # pins = [...] for segment7
//! label = "LED1"                   # default: the pin
//! active_low = false               # lit / pressed when the pin is low
//! ```
//!
//! The file is loaded after the board: its inputs become stimuli of pins of
//! the built board, so a pin must have no other source there. A bus listed in
//! `can` needs a node on the board (`[[can]]` entry without `script`), through
//! which the UI sends.
//!
//! @date: 04.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const board_mod = @import("board/root.zig");
const models = @import("board/models.zig");
const toml = @import("board/toml.zig");
const analog_mod = @import("analog.zig");
const can_kcd = @import("can_db/kcd.zig");
const ui_inputs = @import("ui_inputs.zig");
const ui_can = @import("ui_can.zig");

const Board = board_mod.Board;
const Diagnostic = toml.Diagnostic;

/// Name of the UI file looked up next to the board file.
pub const default_name = "ui.toml";

/// A panel the UI file forces shown or hidden at start.
pub const ViewEntry = struct {
    /// Panel name, as in the layout file. The UI checks it.
    name: []const u8,
    shown: bool,
};

/// A signal the UI plots at start.
pub const PreloadedSignal = struct {
    /// Label of the signal in the run.
    signal: []const u8,
    /// Name the UI shows instead; empty for `signal`.
    label: []const u8 = "",
};

/// What the UI file gives the run. Lives as long as the board.
pub const Loaded = struct {
    /// Signals the UI plots at start.
    preloaded_signals: []const PreloadedSignal = &.{},
    /// Panels forced shown or hidden at start; the others follow availability.
    view: []const ViewEntry = &.{},
    /// Pins the UI drives and parts it draws, with the other inputs of the board.
    inputs: ui_inputs.Wiring = .{},
    can: ui_can.Wiring = .{},
};

/// Loads the UI file `source` on `board`: the inputs become stimuli of their
/// pins. Rejected files are described in `diag` (`error.InvalidInput`).
pub fn load(board: *Board, source: []const u8, files: ?models.Files, diag: *Diagnostic) !Loaded {
    return loadFor(board, source, files, diag, false);
}

/// `load` for a run that may be under a lockstep master (`lockstep`): the master
/// drives the pins and the CAN buses, so the features that drive them
/// (`inputs`, `can`, `can_db`, button components) are rejected.
pub fn loadFor(board: *Board, source: []const u8, files: ?models.Files, diag: *Diagnostic, lockstep: bool) !Loaded {
    const arena = board.arena.allocator();
    const root: toml.Fields = .{ .table = try toml.parse(arena, source, diag), .diag = diag, .context = "ui file" };
    var state: State = .{ .board = board, .diag = diag, .lockstep = lockstep };
    if (lockstep) for ([_][]const u8{ "inputs", "can", "can_db" }) |key| {
        if (root.table.get(key)) |entry|
            return diag.fail(entry.line, "{s}: not available under --lockstep (the master drives the pins and the CAN buses)", .{key});
    };
    if (root.table.get("inputs")) |entry| try state.addInputs(entry);
    const can = try state.canWiring(root.table, files);
    const preloaded = try preloadedSignals(arena, root.table, diag);
    const view = try viewEntries(arena, root, diag);
    const component_tables = try root.tables("component");
    try root.finish();
    try state.addComponents(component_tables);
    if (state.added.items.len != 0) {
        const merged = try arena.alloc(analog_mod.Entry, board.analog.entries.len + state.added.items.len);
        @memcpy(merged[0..board.analog.entries.len], board.analog.entries);
        @memcpy(merged[board.analog.entries.len..], state.added.items);
        board.analog.entries = merged;
    }
    const slots = state.slots.items;
    const components = state.components.items;
    return .{ .inputs = .{ .slots = slots, .foreign = try foreignInputs(board, slots), .components = components }, .can = can, .preloaded_signals = preloaded, .view = view };
}

/// Reads `preloaded_signals`: signal labels, or `{ signal, label }` tables.
fn preloadedSignals(arena: std.mem.Allocator, table: *toml.Table, diag: *Diagnostic) ![]const PreloadedSignal {
    const entry = table.get("preloaded_signals") orelse return &.{};
    const items = switch (entry.value) {
        .array => |array| array.items.items,
        else => return diag.fail(entry.line, "preloaded_signals: expected an array of signal names", .{}),
    };
    const signals = try arena.alloc(PreloadedSignal, items.len);
    for (items, signals, 0..) |item, *preloaded, index| {
        preloaded.* = switch (item) {
            .string => |text| .{ .signal = text },
            .table => |sub| blk: {
                const fields: toml.Fields = .{ .table = sub, .diag = diag, .context = "preloaded_signals" };
                const signal = try fields.string("signal") orelse
                    return diag.fail(entry.line, "preloaded_signals: a table needs 'signal'", .{});
                const label = try fields.string("label") orelse "";
                if (fields.table.find("label") != null and label.len == 0)
                    return diag.fail(entry.line, "preloaded_signals: empty label for '{s}'", .{signal});
                try fields.finish();
                break :blk .{ .signal = signal, .label = label };
            },
            else => return diag.fail(entry.line, "preloaded_signals: expected signal names (\"gpio.GPIO23\") or {{ signal, label }} tables", .{}),
        };
        if (preloaded.signal.len == 0) return diag.fail(entry.line, "preloaded_signals: empty signal name", .{});
        for (signals[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.signal, preloaded.signal))
                return diag.fail(entry.line, "preloaded_signals: duplicate signal '{s}'", .{preloaded.signal});
        }
    }
    return signals;
}

/// Reads `[view]`: one boolean per panel.
fn viewEntries(arena: std.mem.Allocator, root: toml.Fields, diag: *Diagnostic) ![]const ViewEntry {
    const table = try root.subTable("view") orelse return &.{};
    const entries = try arena.alloc(ViewEntry, table.entries.items.len);
    for (table.entries.items, entries) |*entry, *out| {
        entry.used = true;
        out.* = .{ .name = entry.key, .shown = switch (entry.value) {
            .boolean => |flag| flag,
            else => return diag.fail(entry.line, "view.{s}: expected a boolean, got {s}", .{ entry.key, entry.value.typeName() }),
        } };
    }
    return entries;
}

const State = struct {
    board: *Board,
    diag: *Diagnostic,
    /// Run under a lockstep master.
    lockstep: bool = false,
    slots: std.ArrayList(ui_inputs.Slot) = .empty,
    /// Analog stimuli to add to the board's.
    added: std.ArrayList(analog_mod.Entry) = .empty,
    components: std.ArrayList(ui_inputs.Component) = .empty,

    fn addInputs(self: *State, entry: *toml.Entry) !void {
        const board = self.board;
        const diag = self.diag;
        const arena = board.arena.allocator();
        for (try board.nameList(entry, "inputs", diag)) |name| {
            for (self.slots.items) |other| {
                if (std.mem.eql(u8, other.name, name)) return diag.fail(entry.line, "inputs: '{s}' listed twice", .{name});
            }
            const dot = std.mem.indexOfScalar(u8, name, '.') orelse
                return diag.fail(entry.line, "inputs: '{s}' is not an input (gpio.GPIO<n> or analog.<pin>, e.g. analog.A2)", .{name});
            const kind = name[0..dot];
            const pin_name = name[dot + 1 ..];
            if (std.mem.eql(u8, kind, "gpio")) {
                const pin = try board.gpioPin(pin_name, "inputs", entry.line, diag);
                const input = try arena.create(ui_inputs.GpioInput);
                input.* = .{ .gpa = arena };
                try board.attachGpioInput(pin, input.driver(), "inputs", entry.line, diag);
                board.gpio_inputs.items[board.gpio_inputs.items.len - 1].live = true;
                try self.slots.append(arena, .{ .name = name, .driver = .{ .gpio = input } });
            } else if (std.mem.eql(u8, kind, "analog")) {
                const pin = try board.analogPin(arena, pin_name, entry.line, diag);
                for (board.analog.entries) |other| {
                    if (std.mem.eql(u8, other.pin, pin)) return diag.fail(entry.line, "inputs: pin {s} already has a stimulus in the board file ([analog], [lockstep] or a participant)", .{pin});
                }
                for (self.added.items) |other| {
                    if (std.mem.eql(u8, other.pin, pin)) return diag.fail(entry.line, "inputs: pin {s} listed twice", .{pin});
                }
                const scale = board.scaleOf(pin);
                const input = try arena.create(ui_inputs.AnalogInput);
                input.* = .{ .gpa = arena };
                if (scale) |known| input.idle = known.microUnits(analog_mod.idle_uv);
                input.trace(try board.analogSignal(pin_name, scale, input.idle));
                const pin_z = try arena.allocSentinel(u8, pin.len, 0);
                @memcpy(pin_z, pin);
                try self.added.append(arena, .{ .pin = pin, .scale = scale, .source = .{ .plugin = .{ .driver = input.driver(), .pin = pin_z } } });
                try self.slots.append(arena, .{ .name = name, .driver = .{ .analog = input }, .scale = scale });
            } else {
                return diag.fail(entry.line, "inputs: '{s}' is not an input (gpio.GPIO<n> or analog.<pin>, e.g. analog.A2)", .{name});
            }
        }
    }

    /// Reads `can` (modules) and `can_db` (KCD file).
    fn canWiring(self: *State, table: *toml.Table, files: ?models.Files) !ui_can.Wiring {
        const board = self.board;
        const diag = self.diag;
        const arena = board.arena.allocator();
        var buses: std.ArrayList([]const u8) = .empty;
        if (table.get("can")) |entry| {
            for (try board.nameList(entry, "can", diag)) |name| {
                const module = board.canModuleName(name) orelse
                    return diag.fail(entry.line, "can: unknown CAN module '{s}' (CAN modules: {f})", .{ name, board_mod.CanModuleList{ .device = board.device } });
                for (buses.items) |other| {
                    if (std.mem.eql(u8, other, module)) return diag.fail(entry.line, "can: '{s}' listed twice", .{name});
                }
                if (board.canSender(module) == null)
                    return diag.fail(entry.line, "can: {s} has no node in the board file (add a [[can]] entry with bus = \"{s}\" and no script)", .{ module, module });
                try buses.append(arena, module);
            }
        }
        var database: ?*const can_kcd.Database = null;
        if (table.get("can_db")) |entry| {
            const path = switch (entry.value) {
                .string => |text| text,
                else => return diag.fail(entry.line, "can_db: expected a file name", .{}),
            };
            if (buses.items.len == 0) return diag.fail(entry.line, "can_db: needs 'can' (the buses it describes)", .{});
            const reader = files orelse return diag.fail(entry.line, "can_db: files are not available here", .{});
            const text = reader.read(arena, path) catch |err|
                return diag.fail(entry.line, "can_db: {s}: {t}", .{ path, err });
            const parsed = try arena.create(can_kcd.Database);
            var error_line: usize = 0;
            parsed.* = can_kcd.Database.parse(arena, text, &error_line) catch |err|
                return diag.fail(entry.line, "can_db: {s}, line {d}: {t}", .{ path, error_line, err });
            database = parsed;
        }
        return .{ .buses = buses.items, .database = database };
    }

    /// Reads the `[[component]]` entries: parts the UI draws. A button gets
    /// its pin as an input of the UI.
    fn addComponents(self: *State, tables: []const toml.Value) !void {
        const board = self.board;
        const diag = self.diag;
        const arena = board.arena.allocator();
        for (tables) |value| {
            const line = value.table.line;
            const fields: toml.Fields = .{ .table = value.table, .diag = diag, .context = "component" };
            const kind_name = try fields.string("kind") orelse return diag.fail(line, "component: missing 'kind' (led, button or segment7)", .{});
            const kind = std.meta.stringToEnum(ui_inputs.Component.Type, kind_name) orelse
                return diag.fail(value.table.find("kind").?.line, "component.kind: unknown kind '{s}' (led, button, segment7)", .{kind_name});
            const active_low = try fields.boolean("active_low") orelse false;
            var pins: std.ArrayList([]const u8) = .empty;
            const single = kind != .segment7;
            if (single) {
                const name = try fields.string("pin") orelse return diag.fail(line, "component: a {s} needs 'pin' (GPIO<n>)", .{kind_name});
                const number = try board.gpioPin(name, "component.pin", value.table.find("pin").?.line, diag);
                try pins.append(arena, try std.fmt.allocPrint(arena, "gpio.GPIO{d}", .{number}));
            } else {
                const entry = value.table.get("pins") orelse return diag.fail(line, "component: a segment7 needs 'pins' (8 pins: a to g, then dp)", .{});
                for (try board.nameList(entry, "component.pins", diag)) |name| {
                    const number = try board.gpioPin(name, "component.pins", entry.line, diag);
                    try pins.append(arena, try std.fmt.allocPrint(arena, "gpio.GPIO{d}", .{number}));
                }
                if (pins.items.len != 8) return diag.fail(entry.line, "component.pins: a segment7 has 8 pins (a to g, then dp), got {d}", .{pins.items.len});
            }
            const label = try fields.string("label") orelse if (single) pins.items[0]["gpio.".len..] else "7-segment";
            try fields.finish();
            if (kind == .button) {
                const pin_line = value.table.find("pin").?.line;
                if (self.lockstep) return diag.fail(pin_line, "component: a button drives its pin, not available under --lockstep (the master drives the pins)", .{});
                const pin = try board.gpioPin(pins.items[0]["gpio.".len..], "component.pin", pin_line, diag);
                const input = try arena.create(ui_inputs.GpioInput);
                // Released: high on an active-low button.
                input.* = .{ .gpa = arena, .level_now = active_low };
                try board.attachGpioInput(pin, input.driver(), "component.pin", pin_line, diag);
                board.gpio_inputs.items[board.gpio_inputs.items.len - 1].live = true;
                try self.slots.append(arena, .{ .name = pins.items[0], .driver = .{ .gpio = input } });
            }
            try self.components.append(arena, .{ .kind = kind, .label = label, .pins = pins.items, .active_low = active_low });
        }
    }
};

/// Every input of the board that is not one of `slots`, to list read-only.
fn foreignInputs(board: *Board, slots: []const ui_inputs.Slot) ![]const ui_inputs.Foreign {
    const arena = board.arena.allocator();
    var foreign: std.ArrayList(ui_inputs.Foreign) = .empty;
    for (board.gpio_inputs.items) |input| {
        const owned = for (slots) |slot| {
            if (slot.driver == .gpio and slot.driver.gpio.driver().ptr == input.driver.ptr) break true;
        } else false;
        if (owned) continue;
        const owner: ui_inputs.Owner = for (board.lockstep.inputs) |slot| {
            if (slot.driver == .gpio and slot.driver.gpio.driver().ptr == input.driver.ptr) break .lockstep;
        } else .board;
        try foreign.append(arena, .{ .name = try std.fmt.allocPrint(arena, "gpio.GPIO{d}", .{input.pin}), .kind = .gpio, .owner = owner });
    }
    for (board.analog.entries) |entry| {
        var owner: ui_inputs.Owner = .board;
        if (entry.source == .plugin) {
            const ptr = entry.source.plugin.driver.ptr;
            for (slots) |slot| {
                if (slot.driver == .analog and slot.driver.analog.driver().ptr == ptr) owner = .ui;
            }
            for (board.lockstep.inputs) |slot| {
                if (slot.driver == .analog and slot.driver.analog.driver().ptr == ptr) owner = .lockstep;
            }
        }
        if (owner == .ui) continue;
        try foreign.append(arena, .{
            .name = try std.fmt.allocPrint(arena, "analog.{s}", .{entry.pin}),
            .kind = .analog,
            .owner = owner,
            .unit = if (entry.scale) |scale| scale.unit else null,
        });
    }
    return foreign.items;
}

const testing = std.testing;

const TestFiles = struct {
    var marker: u8 = 0;

    fn read(_: *anyopaque, _: std.mem.Allocator, path: []const u8) anyerror![]const u8 {
        if (std.mem.eql(u8, path, "ui.kcd")) return "<NetworkDefinition><Bus name=\"CANA\"><Message id=\"0x110\" length=\"2\"><Signal name=\"x\" offset=\"0\" length=\"8\"/></Message></Bus></NetworkDefinition>";
        return error.FileNotFound;
    }

    fn files() models.Files {
        return .{ .ctx = &marker, .read_fn = read };
    }
};

const test_registry: models.Registry = .{ .native = &.{}, .plugins = &.{}, .files = TestFiles.files() };

const board_head = "preset = 'LAUNCHXL-F280049C'\n";

fn loadBoard(source: []const u8) !*Board {
    var diag: Diagnostic = .{};
    return Board.load(testing.allocator, source, test_registry, &diag);
}

fn expectRejected(board_source: []const u8, source: []const u8, line: u32, message: []const u8) !void {
    const board = try loadBoard(board_source);
    defer board.destroy();
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidInput, load(board, source, TestFiles.files(), &diag));
    try testing.expectEqualStrings(message, diag.message);
    try testing.expectEqual(line, diag.line);
}

test "inputs are stimuli of their pins, the others are listed read-only" {
    const board = try loadBoard(
        \\preset = "LAUNCHXL-F280049C"
        \\[analog_scale]
        \\A2 = { unit = "A", gain = 0.1, offset = 1.7 }
        \\[analog]
        \\A3 = 1000
        \\[gpio]
        \\GPIO9 = 1
    );
    defer board.destroy();
    var diag: Diagnostic = .{};
    const loaded = try load(board, "inputs = ['analog.A2', 'gpio.GPIO8']\n", null, &diag);
    try testing.expectEqual(@as(usize, 2), loaded.inputs.slots.len);
    try testing.expectEqualStrings("A", loaded.inputs.slots[0].scale.?.unit);
    try testing.expectEqual(@as(usize, 2), loaded.inputs.foreign.len);
    try testing.expectEqualStrings("gpio.GPIO9", loaded.inputs.foreign[0].name);
    try testing.expectEqual(ui_inputs.Owner.board, loaded.inputs.foreign[0].owner);
    try testing.expectEqualStrings("analog.A3", loaded.inputs.foreign[1].name);
    const input = loaded.inputs.slots[0].driver.analog;
    try input.push(10, 8_000_000, 0, 100);
    try testing.expectEqual(@as(i64, 2_500_000), board.analog.pinMicrovolts("A2", 50));
}

test "CAN buses need a node of the board, and the database" {
    const board = try loadBoard(board_head ++ "[[can]]\nbus = 'CANA'\n");
    defer board.destroy();
    var diag: Diagnostic = .{};
    const loaded = try load(board, "can = ['CANA']\ncan_db = 'ui.kcd'\n", TestFiles.files(), &diag);
    try testing.expectEqual(@as(usize, 1), loaded.can.buses.len);
    try testing.expect(loaded.can.database.?.busFor("CANA").?.find(0x110, false) != null);
    try testing.expect(board.canSender("CANA") != null);
}

test "rejected CAN entries" {
    const node = board_head ++ "[[can]]\nbus = 'CANA'\n";
    try expectRejected(node, "can = ['MCANZ']\n", 1, "can: unknown CAN module 'MCANZ' (CAN modules: CANA, CANB)");
    try expectRejected(node, "can = ['CANA', 'CANA']\n", 1, "can: 'CANA' listed twice");
    try expectRejected(node, "can = ['CANB']\n", 1, "can: CANB has no node in the board file (add a [[can]] entry with bus = \"CANB\" and no script)");
    try expectRejected(node, "can_db = 'ui.kcd'\n", 1, "can_db: needs 'can' (the buses it describes)");
    try expectRejected(node, "can = ['CANA']\ncan_db = 'nope.kcd'\n", 2, "can_db: nope.kcd: FileNotFound");
}

test "lockstep rejects the features that drive pins and buses" {
    const board = try loadBoard(board_head);
    defer board.destroy();
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidInput, loadFor(board, "inputs = ['gpio.GPIO8']\n", null, &diag, true));
    try testing.expectEqualStrings("inputs: not available under --lockstep (the master drives the pins and the CAN buses)", diag.message);
    try testing.expectError(error.InvalidInput, loadFor(board, "[[component]]\nkind = 'button'\npin = 'GPIO1'\n", null, &diag, true));
    _ = try loadFor(board, "[[component]]\nkind = 'led'\npin = 'GPIO1'\n", null, &diag, true);
}

test "rejected inputs" {
    try expectRejected(board_head ++ "[gpio]\nGPIO8 = 1\n", "inputs = ['gpio.GPIO8']\n", 1, "inputs: GPIO8 already has a source");
    try expectRejected(board_head ++ "[analog]\nA2 = 1000\n", "inputs = ['analog.A2']\n", 1, "inputs: pin A2/B6 already has a stimulus in the board file ([analog], [lockstep] or a participant)");
    try expectRejected(board_head ++ "[lockstep]\ninputs = ['analog.A2']\n", "inputs = ['analog.A2']\n", 1, "inputs: pin A2/B6 already has a stimulus in the board file ([analog], [lockstep] or a participant)");
    try expectRejected(board_head, "inputs = ['gpio.GPIO8', 'gpio.GPIO8']\n", 1, "inputs: 'gpio.GPIO8' listed twice");
    try expectRejected(board_head, "inputs = ['dac.DACA']\n", 1, "inputs: 'dac.DACA' is not an input (gpio.GPIO<n> or analog.<pin>, e.g. analog.A2)");
    try expectRejected(board_head, "\ninput = []\n", 2, "ui file: unknown key 'input'");
}

test "preloaded signals and view" {
    const board = try loadBoard(board_head);
    defer board.destroy();
    var diag: Diagnostic = .{};
    const loaded = try load(board, "preloaded_signals = ['gpio.GPIO23', 'x.y']\n[view]\nsource = false\ncan = true\n", null, &diag);
    try testing.expectEqual(@as(usize, 2), loaded.preloaded_signals.len);
    try testing.expectEqualStrings("x.y", loaded.preloaded_signals[1].signal);
    try testing.expectEqualStrings("", loaded.preloaded_signals[1].label);
    try testing.expectEqual(@as(usize, 2), loaded.view.len);
    try testing.expectEqualStrings("source", loaded.view[0].name);
    try testing.expect(!loaded.view[0].shown);
    try testing.expect(loaded.view[1].shown);
}

test "preloaded signal labels" {
    const board = try loadBoard(board_head);
    defer board.destroy();
    var diag: Diagnostic = .{};
    const loaded = try load(board, "preloaded_signals = ['a.b', { signal = 'x.y', label = 'Current' }]\n", null, &diag);
    try testing.expectEqualStrings("a.b", loaded.preloaded_signals[0].signal);
    try testing.expectEqualStrings("x.y", loaded.preloaded_signals[1].signal);
    try testing.expectEqualStrings("Current", loaded.preloaded_signals[1].label);
}

test "rejected preloaded signals and view" {
    try expectRejected(board_head, "preloaded_signals = [{ label = 'a' }]\n", 1, "preloaded_signals: a table needs 'signal'");
    try expectRejected(board_head, "preloaded_signals = [{ signal = 'a', label = '' }]\n", 1, "preloaded_signals: empty label for 'a'");
    try expectRejected(board_head, "preloaded_signals = [{ signal = 'a', name = 'b' }]\n", 1, "preloaded_signals: unknown key 'name'");
    try expectRejected(board_head, "preloaded_signals = ['a', { signal = 'a' }]\n", 1, "preloaded_signals: duplicate signal 'a'");
    try expectRejected(board_head, "preloaded_signals = 'a'\n", 1, "preloaded_signals: expected an array of signal names");
    try expectRejected(board_head, "preloaded_signals = [1]\n", 1, "preloaded_signals: expected signal names (\"gpio.GPIO23\") or { signal, label } tables");
    try expectRejected(board_head, "preloaded_signals = ['']\n", 1, "preloaded_signals: empty signal name");
    try expectRejected(board_head, "[view]\nsource = 'no'\n", 2, "view.source: expected a boolean, got a string");
    try expectRejected(board_head, "view = 1\n", 1, "ui file.view: expected a table, got an integer");
}

test "component entries: LED, button input, 7-segment" {
    const board = try loadBoard(board_head);
    defer board.destroy();
    var diag: Diagnostic = .{};
    const loaded = try load(board,
        \\[[component]]
        \\kind = "led"
        \\pin = "GPIO23"
        \\label = "LED1"
        \\active_low = true
        \\
        \\[[component]]
        \\kind = "button"
        \\pin = "GPIO12"
        \\active_low = true
        \\
        \\[[component]]
        \\kind = "segment7"
        \\pins = ["GPIO1", "GPIO2", "GPIO3", "GPIO4", "GPIO5", "GPIO6", "GPIO7", "GPIO8"]
    , null, &diag);
    const components = loaded.inputs.components;
    try testing.expectEqual(@as(usize, 3), components.len);
    try testing.expectEqualStrings("LED1", components[0].label);
    try testing.expectEqualStrings("gpio.GPIO23", components[0].pins[0]);
    try testing.expect(components[0].active_low);
    try testing.expectEqualStrings("GPIO12", components[1].label);
    try testing.expectEqual(@as(usize, 1), loaded.inputs.slots.len);
    try testing.expectEqualStrings("gpio.GPIO12", loaded.inputs.slots[0].name);
    try testing.expect(loaded.inputs.slots[0].driver.gpio.level_now);
    try testing.expectEqual(@as(usize, 8), components[2].pins.len);
}

test "rejected components" {
    const head = "[[component]]\n";
    try expectRejected(board_head, head ++ "pin = 'GPIO1'\n", 1, "component: missing 'kind' (led, button or segment7)");
    try expectRejected(board_head, head ++ "kind = 'lamp'\n", 2, "component.kind: unknown kind 'lamp' (led, button, segment7)");
    try expectRejected(board_head, head ++ "kind = 'led'\n", 1, "component: a led needs 'pin' (GPIO<n>)");
    try expectRejected(board_head, head ++ "kind = 'segment7'\npins = ['GPIO1']\n", 3, "component.pins: a segment7 has 8 pins (a to g, then dp), got 1");
    try expectRejected(board_head, head ++ "kind = 'led'\npin = 'LED'\n", 3, "component.pin.LED: not a GPIO pin (GPIO<n>, e.g. GPIO12)");
    try expectRejected(board_head ++ "[gpio]\nGPIO12 = 1\n", head ++ "kind = 'button'\npin = 'GPIO12'\n", 3, "component.pin: GPIO12 already has a source");
}

test "a node without script acknowledges frames with no UI attached" {
    const can = @import("vbus/can/bus.zig");
    const board = try loadBoard(board_head ++ "[[can]]\nbus = 'CANA'\n");
    defer board.destroy();
    var bus: can.Bus = .init("CANA", .{});
    defer bus.deinit(testing.allocator);
    _ = try bus.attach(testing.allocator, board.can_nodes[0].node);
    const Transmitter = struct {
        frame: can.Frame = .classic(0x100, false, &.{1}),
        sent: bool = false,

        pub fn nextTx(self: *@This()) ?can.TxRequest {
            if (self.sent) return null;
            return .{ .frame = &self.frame, .ready_ps = 0 };
        }
        pub fn onTxDone(self: *@This(), _: can.Time, _: *const can.Frame, acked: bool) void {
            self.sent = acked;
        }
        pub fn onRx(_: *@This(), _: can.Time, _: *const can.Frame) void {}
    };
    var transmitter: Transmitter = .{};
    _ = try bus.attach(testing.allocator, .of(Transmitter, &transmitter));
    bus.advance(.{ .cycle = 0, .ps = 10_000_000_000 });
    try testing.expect(transmitter.sent);
}
