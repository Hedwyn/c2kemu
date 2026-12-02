//! Board file: the off-chip hardware around the emulated device, loaded with
//! `--board <file>`.
//!
//! Firmware runs against a board, not a bare chip: the crystal sets its clocks,
//! external parts sit on its buses, the reset pin can be pulled at any time.
//! The board file describes that hardware. On-chip configuration (pin muxing,
//! peripheral setup) is not part of it: firmware applies it itself through
//! register writes.
//!
//! ```toml
//! device = "F28P65x"               # emulated device (default: the preset's, else F28P65x)
//! preset = "LAUNCHXL-F28P65X"      # defaults (crystal, device), overridden by the file
//!
//! [clock]
//! xtal_hz = 20_000_000             # crystal on X1/X2, 0 for none
//!
//! [[reset]]                        # external reset stimulus
//! at = "250ms"                     # emulated time
//! source = "xrs"                   # xrs (XRSn pin, default) or por (power cycle)
//!
//! [[participant]]                  # one per bus participant
//! bus = "i2c.I2CA"
//! role = "target"                  # target (default) or tap
//! address = 0x50                   # targets only, 7-bit
//! model = "eeprom_24xx"            # native model or compiled-in plugin
//! fault = "none"                   # none, absent, nack, stuck_busy
//! params = { part = "24AA256UID", file = "eeprom.bin" }
//!
//! [gpio]                           # levels applied to GPIO pins from outside
//! GPIO7 = 1                        # constant: 1 (pulled up, released) or 0
//! GPIO12 = { freq_hz = 1000 }      # square wave, 50 % duty by default
//! GPIO13 = { freq_hz = 50, duty_pct = 25 }
//!
//! [[participant]]                  # a plugin can drive a pin as well
//! bus = "gpio.GPIO20"
//! model = "debounced_button"
//!
//! [identity]                      # device identification registers (defaults: the device's)
//! package = "QFP100"               # package named by the device (pin count)
//! qualification = "TMS"            # TMX, TMP or TMS
//! revision = 2                     # REVID
//! uid = 0x1234_5678                # unique ID
//!
//! [otp]                            # TI OTP trim words (defaults: representative trims, F28004x)
//! key = 0x7700                     # trimmed-device key (anything else: INL trims not loaded)
//! adca_offset = 0x1C0E             # ADC offset trim word, upper byte: internal 3.3 V reference
//! adca_inl2 = 0x0003_0001          # values loaded into INLTRIM2 / INLTRIM3 (also adcb_*, adcc_*)
//! adca_inl3 = 0x0002_0004
//!
//! [analog_scale]                   # optional conditioning: pin V = offset + quantity * gain
//! C0 = { unit = "V", full_scale = 893.0, offset = 0.04 }
//! B3 = { unit = "A", gain = 0.0222, offset = 1.78 }
//!
//! [analog]                         # voltages on the analog pins, in millivolts (units of the quantity on scaled pins)
//! seed = 1                         # noise generator seed (default 0)
//! A0 = 1650                        # constant
//! A1 = { from_mv = 0, to_mv = 3300, period = "10ms" }   # repeating ramp
//! B3 = { table = [["0s", 0], ["1ms", 1000], ["2ms", 500]], noise_mv = 3 }
//! B4 = { source = "plugin", model = "thermistor", params = { beta = 3950 } }
//!
//! [[can]]                          # one per scripted node on a CAN bus
//! bus = "MCANA"                    # CAN module (MCANA, CANA, ...)
//! bit_rate = 500_000               # bus nominal bit rate (default 500000), same for every node of the bus
//! script = "traffic.log"           # candump log replayed by the node
//! timing = "absolute"              # absolute (default: stamps are emulated times) or relative (to the first frame)
//! offset = "10ms"                  # added to every frame time (default 0s)
//! interface = "can0"               # replays the lines of this interface only (default: all)
//! repeat = "100ms"                 # plays the script again every period (keep-alive frames)
//! log = "rx.log"                   # candump log of the frames the node receives
//!
//! [lockstep]                       # what a lockstep master drives and watches
//! inputs = ["analog.A2", "gpio.GPIO8"]   # pins it stimulates (one source per pin)
//! outputs = ["epwm1.A", "gpio.GPIO12"]   # traced signals it receives
//! can = ["MCANA"]                        # CAN buses it sends frames on and receives from
//! sample_stops = ["analog.A2"]           # analog inputs the run returns for before each conversion
//!
//! [ui]                             # pins the UI of a debug session drives (one source per pin)
//! inputs = ["analog.A2", "gpio.GPIO8"]
//! can = ["MCANA"]                  # CAN buses the UI shows and sends on
//! can_db = "commands.kcd"          # signal database (KCD) naming and decoding the frames
//!
//! [[component]]                    # a part of the board the UI draws
//! kind = "led"                     # led, button (drives its pin) or segment7 (pins a to g, then dp)
//! pin = "GPIO23"                   # pins = [...] for segment7
//! label = "LED1"                   # default: the pin
//! active_low = false               # lit / pressed when the pin is low
//! ```
//!
//! Buses are those of the device: `i2c.<name>` for its I2C modules (`i2c.I2CA`),
//! `can.<name>` for its CAN modules (scripted nodes with `[[can]]`),
//! `gpio.GPIO<n>` for the pins an outside source can drive (one source per pin).
//! Unknown keys, buses, models and model parameters are rejected. The same model
//! can be instantiated any number of times. The board owns the virtual buses and
//! the model instances; pin aliases are meant to be added as a `[pins]` table.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Allocator = std.mem.Allocator;
const clocks = @import("../clocks.zig");
const device_mod = @import("../device/root.zig");
const reset = @import("../reset.zig");
const timebase = @import("../timebase.zig");
const i2c = @import("../vbus/i2c/bus.zig");
const analog_mod = @import("../analog.zig");
const gpio_input = @import("../gpio_input.zig");
const pin_tap = @import("../pin_tap.zig");
const plugin_signals = @import("../plugin_signals.zig");
const devid = @import("../devid.zig");
const ti_otp = @import("../ti_otp.zig");
const lockstep = @import("../lockstep/root.zig");
const ui_inputs = @import("../ui_inputs.zig");
const ui_can = @import("../ui_can.zig");
const can_kcd = @import("../can_db/kcd.zig");
const can_scripted = @import("../vbus/can/scripted.zig");
const can_bus = @import("../vbus/can/bus.zig");

pub const toml = @import("toml.zig");
pub const models = @import("models.zig");
pub const plugins = @import("plugins.zig");

pub const Diagnostic = toml.Diagnostic;

/// Board defaults selected by `preset`.
pub const Preset = struct {
    name: []const u8,
    /// Device fitted on the board, used when the file names none.
    device: *const device_mod.Device,
    xtal_hz: u64,
};

pub const presets = [_]Preset{
    .{ .name = "LAUNCHXL-F28P65X", .device = &device_mod.f28p65x, .xtal_hz = clocks.default_xtal_hz },
    .{ .name = "LAUNCHXL-F280049C", .device = &device_mod.f280049, .xtal_hz = 20_000_000 },
};

comptime {
    for (device_mod.all) |device| std.debug.assert(presetByName(device.default_preset) != null);
}

pub fn presetByName(name: []const u8) ?*const Preset {
    for (&presets) |*preset| {
        if (std.mem.eql(u8, preset.name, name)) return preset;
    }
    return null;
}

/// Reset applied by the board at a given emulated time.
pub const ResetStimulus = struct {
    at_ps: u64,
    /// `.xrs` (reset pin pulled) or `.por` (power cycle).
    cause: reset.Cause,
};

/// Node on the CAN bus of a module: a scripted node (`[[can]]`) or a plugin
/// (participant with role `node`).
pub const CanNode = struct {
    /// CAN module, which names its bus (`MCANA`).
    bus: []const u8,
    node: can_bus.Node,
    /// The script of a scripted node.
    scripted: ?*can_scripted.ScriptedNode = null,
    /// File the received frames of a scripted node are logged to.
    log_path: ?[]const u8 = null,
};

/// Observer on the CAN bus of a module (participant with role `tap`).
pub const CanTap = struct {
    bus: []const u8,
    tap: can_bus.Tap,
};

/// Bit rate of a CAN bus, set by a `[[can]]` entry.
/// Conditioning of one analog pin group.
pub const ScaleEntry = struct {
    pin: []const u8,
    scale: analog_mod.Scale,
};

const CanRate = struct { bus: []const u8, rate: u32 };

pub const Board = struct {
    /// Owns the board, its model instances and its tables.
    arena: std.heap.ArenaAllocator,
    device: *const device_mod.Device,
    xtal_hz: u64,
    /// By time.
    resets: []const ResetStimulus,
    /// One per I2C module of the device, in the device's order.
    i2c_buses: []i2c.Bus,
    /// Overrides of the device identification registers.
    identity: devid.Overrides = .{},
    otp: ti_otp.Overrides = .{},
    /// Voltages on the analog pins.
    analog: analog_mod.Analog = .{},
    /// Conditioning of the pins that have one (`[analog_scale]`).
    analog_scales: []const ScaleEntry = &.{},
    /// Sources of the levels of GPIO pins, with their next edges.
    gpio_inputs: std.ArrayList(gpio_input.Input) = .empty,
    /// Taps on pins and analog outputs; the run connects it to the trace bus.
    taps: pin_tap.Dispatcher = .{},
    /// Signals published by plugins; the run connects it to the trace bus.
    signals: plugin_signals.Registry = .{},
    /// What a lockstep master drives and watches (`[lockstep]`).
    lockstep: lockstep.Wiring = .{},
    /// What the UI of a debug session drives (`[ui]`).
    ui: ui_inputs.Wiring = .{},
    /// CAN buses and signal database of the UI (`[ui]`).
    ui_can: ui_can.Wiring = .{},
    /// Nodes of the CAN buses: `[[can]]` entries, then plugins.
    can_nodes: []const CanNode = &.{},
    can_taps: []const CanTap = &.{},
    /// Bit rates set by `[[can]]` entries, one per bus.
    can_rates: []const CanRate = &.{},
    participant_count: usize = 0,
    /// Run by `destroy`, last registered first.
    cleanups: std.ArrayList(models.Cleanup) = .empty,

    /// Loads the board file `source`, instantiating its participants from
    /// `registry`. Rejected boards are described in `diag`
    /// (`error.InvalidInput`).
    pub fn load(gpa: Allocator, source: []const u8, registry: models.Registry, diag: *Diagnostic) !*Board {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        const self = arena_state.allocator().create(Board) catch |err| {
            arena_state.deinit();
            return err;
        };
        // The arena lives in the board from here on.
        self.* = .{
            .arena = arena_state,
            .device = device_mod.default,
            .xtal_hz = 0,
            .resets = &.{},
            .i2c_buses = &.{},
        };
        errdefer self.destroy();
        try self.build(source, registry, diag);
        return self;
    }

    pub fn destroy(self: *Board) void {
        var index = self.cleanups.items.len;
        while (index > 0) {
            index -= 1;
            const cleanup = self.cleanups.items[index];
            cleanup.func(cleanup.ctx);
        }
        var arena_state = self.arena;
        arena_state.deinit();
    }

    /// I2C bus by name (`I2CA`).
    pub fn i2cBus(self: *Board, name: []const u8) ?*i2c.Bus {
        for (self.i2c_buses) |*bus| {
            if (std.mem.eql(u8, bus.name, name)) return bus;
        }
        return null;
    }

    /// Attaches `tap` to I2C bus `name` (`I2CA`), which must exist. The tap
    /// must outlive the board.
    pub fn attachI2cTap(self: *Board, name: []const u8, tap: i2c.Tap) !void {
        try self.i2cBus(name).?.attachTap(self.arena.allocator(), tap);
    }

    /// Saves the state of every participant; returns the first error once all
    /// have been tried.
    pub fn persist(self: *const Board) anyerror!void {
        var first_err: ?anyerror = null;
        for (self.i2c_buses) |*bus| bus.persist() catch |err| {
            first_err = first_err orelse err;
        };
        if (first_err) |err| return err;
    }

    /// The GPIO pin sources, to start and apply as time passes. Valid until
    /// the board is destroyed.
    pub fn gpioInputs(self: *Board) gpio_input.Inputs {
        return .{ .entries = self.gpio_inputs.items };
    }

    pub fn resetSchedule(self: *const Board) ResetSchedule {
        return .{ .stimuli = self.resets };
    }

    fn addIdentity(self: *Board, table: *toml.Table, diag: *Diagnostic) !void {
        const fields: toml.Fields = .{ .table = table, .diag = diag, .context = "identity" };
        const identity = self.device.peripherals.identity;
        if (try fields.string("package")) |name| {
            self.identity.package = identity.packageByName(name) orelse
                return diag.fail(table.find("package").?.line, "identity.package: unknown package '{s}' (packages: {f})", .{ name, PackageList{ .identity = identity } });
        }
        if (try fields.string("qualification")) |name| {
            self.identity.qualification = devid.Qualification.byName(name) orelse
                return diag.fail(table.find("qualification").?.line, "identity.qualification: expected TMX, TMP or TMS, got '{s}'", .{name});
        }
        if (try fields.integer("revision")) |number| {
            self.identity.revid = std.math.cast(u16, number) orelse
                return diag.fail(table.find("revision").?.line, "identity.revision: out of range (0 to 65535)", .{});
        }
        if (try fields.integer("uid")) |number| {
            self.identity.uid = std.math.cast(u64, number) orelse
                return diag.fail(table.find("uid").?.line, "identity.uid: negative", .{});
        }
        try fields.finish();
    }

    fn addOtp(self: *Board, table: *toml.Table, diag: *Diagnostic) !void {
        const fields: toml.Fields = .{ .table = table, .diag = diag, .context = "otp" };
        if (self.device.ti_otp == null) return diag.fail(table.line, "otp: the device has no modelled TI OTP trims", .{});
        if (try fields.integer("key")) |number| {
            self.otp.key = std.math.cast(u16, number) orelse
                return diag.fail(table.find("key").?.line, "otp.key: out of range (0 to 65535)", .{});
        }
        inline for (.{ "adca", "adcb", "adcc" }, 0..) |prefix, module| {
            if (try fields.integer(prefix ++ "_offset")) |number| {
                self.otp.offset[module] = std.math.cast(u16, number) orelse
                    return diag.fail(table.find(prefix ++ "_offset").?.line, "otp." ++ prefix ++ "_offset: out of range (0 to 65535)", .{});
            }
            if (try fields.integer(prefix ++ "_inl2")) |number| {
                self.otp.inl2[module] = std.math.cast(u32, number) orelse
                    return diag.fail(table.find(prefix ++ "_inl2").?.line, "otp." ++ prefix ++ "_inl2: out of range (0 to 4294967295)", .{});
            }
            if (try fields.integer(prefix ++ "_inl3")) |number| {
                self.otp.inl3[module] = std.math.cast(u32, number) orelse
                    return diag.fail(table.find(prefix ++ "_inl3").?.line, "otp." ++ prefix ++ "_inl3: out of range (0 to 4294967295)", .{});
            }
        }
        try fields.finish();
    }

    fn build(self: *Board, source: []const u8, registry: models.Registry, diag: *Diagnostic) !void {
        const arena = self.arena.allocator();
        const root: toml.Fields = .{ .table = try toml.parse(arena, source, diag), .diag = diag, .context = "board" };

        var xtal_hz: ?u64 = null;
        if (try root.string("preset")) |name| {
            const preset = presetByName(name) orelse return diag.fail(root.table.find("preset").?.line, "unknown preset '{s}' (presets: {f})", .{ name, PresetList{} });
            xtal_hz = preset.xtal_hz;
            self.device = preset.device;
        }
        if (try root.string("device")) |name| {
            self.device = device_mod.byName(name) orelse
                return diag.fail(root.table.find("device").?.line, "unknown device '{s}' (devices: {f})", .{ name, device_mod.NameList{} });
        }
        const instances = self.device.peripherals.i2c;
        self.i2c_buses = try arena.alloc(i2c.Bus, instances.len);
        for (self.i2c_buses, instances) |*bus, entry| bus.* = .init(entry.name);
        if (try root.subTable("clock")) |table| {
            const clock: toml.Fields = .{ .table = table, .diag = diag, .context = "clock" };
            if (try clock.integer("xtal_hz")) |hz| {
                xtal_hz = std.math.cast(u64, hz) orelse return diag.fail(table.find("xtal_hz").?.line, "clock.xtal_hz: negative frequency", .{});
            }
            try clock.finish();
        }
        self.xtal_hz = xtal_hz orelse return diag.fail(0, "no crystal frequency: set clock.xtal_hz or a preset", .{});

        if (try root.subTable("identity")) |table| try self.addIdentity(table, diag);
        if (try root.subTable("otp")) |table| try self.addOtp(table, diag);
        if (try root.subTable("analog_scale")) |table| try self.addAnalogScales(table, diag);
        if (try root.subTable("analog")) |table| try self.addAnalog(table, registry, diag);
        if (try root.subTable("gpio")) |table| try self.addGpio(table, diag);
        if (try root.subTable("lockstep")) |table| try self.addLockstep(table, diag);
        if (try root.subTable("ui")) |table| try self.addUi(table, registry, diag);

        const reset_tables = try root.tables("reset");
        const participant_tables = try root.tables("participant");
        const can_tables = try root.tables("can");
        const component_tables = try root.tables("component");
        try root.finish();
        try self.addComponents(component_tables, diag);

        const resets = try arena.alloc(ResetStimulus, reset_tables.len);
        for (resets, reset_tables) |*stimulus, value| {
            const fields: toml.Fields = .{ .table = value.table, .diag = diag, .context = "reset" };
            const at = try fields.string("at") orelse return diag.fail(value.table.line, "reset: missing 'at'", .{});
            const at_ps = timebase.parseDuration(at) catch
                return diag.fail(value.table.find("at").?.line, "reset.at: invalid duration '{s}' (e.g. 10s, 250ms, 50us)", .{at});
            const source_name = try fields.string("source") orelse "xrs";
            const cause: reset.Cause = if (std.mem.eql(u8, source_name, "xrs"))
                .xrs
            else if (std.mem.eql(u8, source_name, "por"))
                .por
            else
                return diag.fail(value.table.find("source").?.line, "reset.source: unknown source '{s}' (xrs, por)", .{source_name});
            try fields.finish();
            stimulus.* = .{ .at_ps = at_ps, .cause = cause };
        }
        std.mem.sort(ResetStimulus, resets, {}, earlier);
        self.resets = resets;

        for (participant_tables) |value| try self.addParticipant(value.table, registry, diag);
        try self.addCanNodes(can_tables, registry, diag);
    }

    /// Reads the `[[can]]` entries.
    fn addCanNodes(self: *Board, tables: []const toml.Value, registry: models.Registry, diag: *Diagnostic) !void {
        const arena = self.arena.allocator();
        var nodes: std.ArrayList(CanNode) = .empty;
        var rates: std.ArrayList(CanRate) = .empty;
        for (tables) |value| {
            const table = value.table;
            const fields: toml.Fields = .{ .table = table, .diag = diag, .context = "can" };
            const bus_text = try fields.string("bus") orelse return diag.fail(table.line, "can: missing 'bus'", .{});
            const bus_line = table.find("bus").?.line;
            const bus_name = if (std.mem.startsWith(u8, bus_text, "can.")) bus_text["can.".len..] else bus_text;
            const module_name = self.canModuleName(bus_name) orelse
                return diag.fail(bus_line, "can.bus: unknown CAN module '{s}' (CAN modules: {f})", .{ bus_text, CanModuleList{ .device = self.device } });
            // The bit rate belongs to the bus: nodes that set it must agree.
            if (try fields.integer("bit_rate")) |number| {
                const line = table.find("bit_rate").?.line;
                const rate = std.math.cast(u32, number) orelse return diag.fail(line, "can.bit_rate: out of range", .{});
                if (rate == 0) return diag.fail(line, "can.bit_rate: must be positive", .{});
                for (rates.items) |other| {
                    if (std.mem.eql(u8, other.bus, module_name) and other.rate != rate)
                        return diag.fail(line, "can.bit_rate: {d} differs from {d}, set by another node of {s}", .{ rate, other.rate, module_name });
                }
                try rates.append(arena, .{ .bus = module_name, .rate = rate });
            }
            const script_path = try fields.string("script") orelse return diag.fail(table.line, "can: missing 'script'", .{});
            var options: can_scripted.ScriptedNode.Options = .{};
            if (try fields.string("timing")) |name| {
                options.timing = std.meta.stringToEnum(can_scripted.ScriptedNode.Timing, name) orelse
                    return diag.fail(table.find("timing").?.line, "can.timing: unknown timing '{s}' (absolute, relative)", .{name});
            }
            if (try fields.string("offset")) |text| options.offset_ps = timebase.parseDuration(text) catch
                return diag.fail(table.find("offset").?.line, "can.offset: invalid duration '{s}' (e.g. 10ms, 250us)", .{text});
            options.interface = try fields.string("interface");
            if (try fields.string("repeat")) |text| {
                options.period_ps = timebase.parseDuration(text) catch
                    return diag.fail(table.find("repeat").?.line, "can.repeat: invalid duration '{s}' (e.g. 100ms, 250us)", .{text});
                if (options.period_ps == 0) return diag.fail(table.find("repeat").?.line, "can.repeat: the period must be positive", .{});
            }
            const log_path = try fields.string("log");
            try fields.finish();

            const files = registry.files orelse return diag.fail(table.find("script").?.line, "can.script: files are not available here", .{});
            const text = files.read(arena, script_path) catch |err|
                return diag.fail(table.find("script").?.line, "can.script: {s}: {t}", .{ script_path, err });
            var error_line: usize = 0;
            const node = try arena.create(can_scripted.ScriptedNode);
            node.* = can_scripted.ScriptedNode.parse(arena, text, options, &error_line) catch |err| switch (err) {
                error.PeriodTooShort => return diag.fail(table.find("repeat").?.line, "can.repeat: the period must exceed the time from the first frame of {s} to the last", .{script_path}),
                error.OutOfMemory => return err,
                else => return diag.fail(table.find("script").?.line, "can.script: {s}, line {d}: {t}", .{ script_path, error_line, err }),
            };
            node.record = false;
            node.log_interface = module_name;
            try nodes.append(arena, .{ .bus = module_name, .node = .of(can_scripted.ScriptedNode, node), .scripted = node, .log_path = log_path });
        }
        self.can_rates = rates.items;
        // Plugin nodes, added by the participants, come after.
        try nodes.appendSlice(arena, self.can_nodes);
        self.can_nodes = nodes.items;
    }

    /// Nominal bit rate of the bus of module `name`.
    pub fn canBitRate(self: *const Board, name: []const u8) u32 {
        for (self.can_rates) |entry| if (std.mem.eql(u8, entry.bus, name)) return entry.rate;
        return default_can_bit_rate;
    }

    /// Name of the CAN module `name` (`MCANA`), ignoring case.
    fn canModuleName(self: *const Board, name: []const u8) ?[]const u8 {
        inline for (.{ self.device.peripherals.mcan, self.device.peripherals.dcan }) |list| {
            for (list) |entry| if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.name;
        }
        return null;
    }

    /// Reads the `[gpio]` section.
    fn addGpio(self: *Board, table: *toml.Table, diag: *Diagnostic) !void {
        const arena = self.arena.allocator();
        for (table.entries.items) |*entry| {
            entry.used = true;
            const pin = try self.gpioPin(entry.key, "gpio", entry.line, diag);
            const context = try std.fmt.allocPrint(arena, "gpio.{s}", .{entry.key});
            const driver: gpio_input.Driver = switch (entry.value) {
                .integer => |level| blk: {
                    if (level != 0 and level != 1) return diag.fail(entry.line, "{s}: expected 0 or 1, got {d}", .{ context, level });
                    break :blk try self.constantDriver(level == 1);
                },
                .boolean => |level| try self.constantDriver(level),
                .table => |sub| blk: {
                    const fields: toml.Fields = .{ .table = sub, .diag = diag, .context = context };
                    const freq = try fields.integer("freq_hz") orelse return diag.fail(sub.line, "{s}: missing 'freq_hz'", .{context});
                    const duty = try fields.integer("duty_pct") orelse 50;
                    try fields.finish();
                    if (freq <= 0) return diag.fail(sub.find("freq_hz").?.line, "{s}.freq_hz: must be above 0", .{context});
                    if (duty < 1 or duty > 99) {
                        const line = if (sub.find("duty_pct")) |found| found.line else sub.line;
                        return diag.fail(line, "{s}.duty_pct: must be within 1 and 99 (0 and 1 are constants)", .{context});
                    }
                    const wave = gpio_input.square(@intCast(freq), @intCast(duty)) orelse
                        return diag.fail(sub.find("freq_hz").?.line, "{s}.freq_hz: {d} Hz is too fast for the time resolution", .{ context, freq });
                    const stored = try arena.create(gpio_input.Square);
                    stored.* = wave;
                    break :blk .of(gpio_input.Square, stored);
                },
                else => return diag.fail(entry.line, "{s}: expected 0, 1 or a table, got {s}", .{ context, entry.value.typeName() }),
            };
            try self.attachGpioInput(pin, driver, "gpio", entry.line, diag);
        }
    }

    /// Reads the `[lockstep]` section: the inputs become stimuli of their pins
    /// (fed by the master), the outputs are names of traced signals, checked
    /// when the run connects them to the trace bus.
    fn addLockstep(self: *Board, table: *toml.Table, diag: *Diagnostic) !void {
        const arena = self.arena.allocator();
        const fields: toml.Fields = .{ .table = table, .diag = diag, .context = "lockstep" };
        var slots: std.ArrayList(lockstep.session.InputSlot) = .empty;
        var added: std.ArrayList(analog_mod.Entry) = .empty;
        // Binding name of each of `added`.
        var added_names: std.ArrayList([]const u8) = .empty;
        if (table.get("inputs")) |entry| {
            for (try self.nameList(entry, "lockstep.inputs", diag)) |name| {
                for (slots.items) |other| {
                    if (std.mem.eql(u8, other.name, name)) return diag.fail(entry.line, "lockstep.inputs: '{s}' listed twice", .{name});
                }
                const dot = std.mem.indexOfScalar(u8, name, '.') orelse
                    return diag.fail(entry.line, "lockstep.inputs: '{s}' is not an input (gpio.GPIO<n> or analog.<pin>, e.g. analog.A2)", .{name});
                const kind = name[0..dot];
                const pin_name = name[dot + 1 ..];
                if (std.mem.eql(u8, kind, "gpio")) {
                    const pin = try self.gpioPin(pin_name, "lockstep.inputs", entry.line, diag);
                    const input = try arena.create(lockstep.session.GpioInput);
                    input.* = .{ .gpa = arena };
                    try self.attachGpioInput(pin, input.driver(), "lockstep.inputs", entry.line, diag);
                    self.gpio_inputs.items[self.gpio_inputs.items.len - 1].live = true;
                    try slots.append(arena, .{ .name = name, .driver = .{ .gpio = input } });
                } else if (std.mem.eql(u8, kind, "analog")) {
                    const pin = try self.analogPin(arena, pin_name, entry.line, diag);
                    for (self.analog.entries) |other| {
                        if (std.mem.eql(u8, other.pin, pin)) return diag.fail(entry.line, "lockstep.inputs: pin {s} already has a stimulus in [analog]", .{pin});
                    }
                    for (added.items) |other| {
                        if (std.mem.eql(u8, other.pin, pin)) return diag.fail(entry.line, "lockstep.inputs: pin {s} listed twice", .{pin});
                    }
                    const scale = self.scaleOf(pin);
                    const input = try arena.create(lockstep.session.AnalogInput);
                    input.* = .{ .gpa = arena };
                    if (scale) |known| input.idle = known.microUnits(analog_mod.idle_uv);
                    const pin_z = try arena.allocSentinel(u8, pin.len, 0);
                    @memcpy(pin_z, pin);
                    try added.append(arena, .{ .pin = pin, .scale = scale, .source = .{ .plugin = .{ .driver = input.driver(), .pin = pin_z } } });
                    try added_names.append(arena, name);
                    try slots.append(arena, .{ .name = name, .driver = .{ .analog = input } });
                } else {
                    return diag.fail(entry.line, "lockstep.inputs: '{s}' is not an input (gpio.GPIO<n> or analog.<pin>, e.g. analog.A2)", .{name});
                }
            }
        }
        if (table.get("sample_stops")) |entry| {
            for (try self.nameList(entry, "lockstep.sample_stops", diag)) |name| {
                const index = for (added_names.items, 0..) |other, i| {
                    if (std.mem.eql(u8, other, name)) break i;
                } else return diag.fail(entry.line, "lockstep.sample_stops: '{s}' is not an analog input of the master (list it in inputs)", .{name});
                added.items[index].sample_stop = true;
            }
        }
        var outputs: []const []const u8 = &.{};
        if (table.get("outputs")) |entry| {
            outputs = try self.nameList(entry, "lockstep.outputs", diag);
            for (outputs, 0..) |name, index| {
                if (std.mem.indexOfScalar(u8, name, '.') == null) {
                    return diag.fail(entry.line, "lockstep.outputs: '{s}' is not a traced signal (<scope>.<name>, e.g. epwm1.A)", .{name});
                }
                for (outputs[0..index]) |other| {
                    if (std.mem.eql(u8, other, name)) return diag.fail(entry.line, "lockstep.outputs: '{s}' listed twice", .{name});
                }
            }
        }
        var ports: std.ArrayList(*lockstep.CanPort) = .empty;
        if (table.get("can")) |entry| {
            for (try self.nameList(entry, "lockstep.can", diag)) |name| {
                const bus_name = if (std.mem.startsWith(u8, name, "can.")) name["can.".len..] else name;
                const module_name = self.canModuleName(bus_name) orelse
                    return diag.fail(entry.line, "lockstep.can: unknown CAN module '{s}' (CAN modules: {f})", .{ name, CanModuleList{ .device = self.device } });
                for (ports.items) |other| {
                    if (std.mem.eql(u8, other.name, module_name)) return diag.fail(entry.line, "lockstep.can: '{s}' listed twice", .{name});
                }
                const port = try arena.create(lockstep.CanPort);
                port.* = .{ .gpa = arena, .name = module_name };
                try ports.append(arena, port);
            }
        }
        try fields.finish();
        if (added.items.len != 0) {
            const merged = try arena.alloc(analog_mod.Entry, self.analog.entries.len + added.items.len);
            @memcpy(merged[0..self.analog.entries.len], self.analog.entries);
            @memcpy(merged[self.analog.entries.len..], added.items);
            self.analog.entries = merged;
        }
        self.lockstep = .{ .inputs = slots.items, .outputs = outputs, .can = ports.items };
    }

    /// Reads the `[ui]` section: the inputs become stimuli of their pins, fed
    /// by the UI of a debug session.
    fn addUi(self: *Board, table: *toml.Table, registry: models.Registry, diag: *Diagnostic) !void {
        const arena = self.arena.allocator();
        const fields: toml.Fields = .{ .table = table, .diag = diag, .context = "ui" };
        var slots: std.ArrayList(ui_inputs.Slot) = .empty;
        var added: std.ArrayList(analog_mod.Entry) = .empty;
        if (table.get("inputs")) |entry| {
            for (try self.nameList(entry, "ui.inputs", diag)) |name| {
                for (slots.items) |other| {
                    if (std.mem.eql(u8, other.name, name)) return diag.fail(entry.line, "ui.inputs: '{s}' listed twice", .{name});
                }
                const dot = std.mem.indexOfScalar(u8, name, '.') orelse
                    return diag.fail(entry.line, "ui.inputs: '{s}' is not an input (gpio.GPIO<n> or analog.<pin>, e.g. analog.A2)", .{name});
                const kind = name[0..dot];
                const pin_name = name[dot + 1 ..];
                if (std.mem.eql(u8, kind, "gpio")) {
                    const pin = try self.gpioPin(pin_name, "ui.inputs", entry.line, diag);
                    const input = try arena.create(ui_inputs.GpioInput);
                    input.* = .{ .gpa = arena };
                    try self.attachGpioInput(pin, input.driver(), "ui.inputs", entry.line, diag);
                    self.gpio_inputs.items[self.gpio_inputs.items.len - 1].live = true;
                    try slots.append(arena, .{ .name = name, .driver = .{ .gpio = input } });
                } else if (std.mem.eql(u8, kind, "analog")) {
                    const pin = try self.analogPin(arena, pin_name, entry.line, diag);
                    for (self.analog.entries) |other| {
                        if (std.mem.eql(u8, other.pin, pin)) return diag.fail(entry.line, "ui.inputs: pin {s} already has a stimulus in [analog] or [lockstep]", .{pin});
                    }
                    for (added.items) |other| {
                        if (std.mem.eql(u8, other.pin, pin)) return diag.fail(entry.line, "ui.inputs: pin {s} listed twice", .{pin});
                    }
                    const scale = self.scaleOf(pin);
                    const input = try arena.create(ui_inputs.AnalogInput);
                    input.* = .{ .gpa = arena };
                    if (scale) |known| input.idle = known.microUnits(analog_mod.idle_uv);
                    const pin_z = try arena.allocSentinel(u8, pin.len, 0);
                    @memcpy(pin_z, pin);
                    try added.append(arena, .{ .pin = pin, .scale = scale, .source = .{ .plugin = .{ .driver = input.driver(), .pin = pin_z } } });
                    try slots.append(arena, .{ .name = name, .driver = .{ .analog = input }, .scale = scale });
                } else {
                    return diag.fail(entry.line, "ui.inputs: '{s}' is not an input (gpio.GPIO<n> or analog.<pin>, e.g. analog.A2)", .{name});
                }
            }
        }
        try self.addUiCan(table, registry, diag);
        try fields.finish();
        if (added.items.len != 0) {
            const merged = try arena.alloc(analog_mod.Entry, self.analog.entries.len + added.items.len);
            @memcpy(merged[0..self.analog.entries.len], self.analog.entries);
            @memcpy(merged[self.analog.entries.len..], added.items);
            self.analog.entries = merged;
        }
        self.ui = .{ .slots = slots.items };
    }

    /// Reads the CAN keys of `[ui]`: `can` (modules) and `can_db` (KCD file).
    fn addUiCan(self: *Board, table: *toml.Table, registry: models.Registry, diag: *Diagnostic) !void {
        const arena = self.arena.allocator();
        var buses: std.ArrayList([]const u8) = .empty;
        if (table.get("can")) |entry| {
            for (try self.nameList(entry, "ui.can", diag)) |name| {
                const module = self.canModuleName(name) orelse
                    return diag.fail(entry.line, "ui.can: unknown CAN module '{s}' (CAN modules: {f})", .{ name, CanModuleList{ .device = self.device } });
                for (buses.items) |other| {
                    if (std.mem.eql(u8, other, module)) return diag.fail(entry.line, "ui.can: '{s}' listed twice", .{name});
                }
                try buses.append(arena, module);
            }
        }
        var database: ?*const can_kcd.Database = null;
        if (table.get("can_db")) |entry| {
            const path = switch (entry.value) {
                .string => |text| text,
                else => return diag.fail(entry.line, "ui.can_db: expected a file name", .{}),
            };
            if (buses.items.len == 0) return diag.fail(entry.line, "ui.can_db: needs 'can' (the buses it describes)", .{});
            const files = registry.files orelse return diag.fail(entry.line, "ui.can_db: files are not available here", .{});
            const text = files.read(arena, path) catch |err|
                return diag.fail(entry.line, "ui.can_db: {s}: {t}", .{ path, err });
            const parsed = try arena.create(can_kcd.Database);
            var error_line: usize = 0;
            parsed.* = can_kcd.Database.parse(arena, text, &error_line) catch |err|
                return diag.fail(entry.line, "ui.can_db: {s}, line {d}: {t}", .{ path, error_line, err });
            database = parsed;
        }
        self.ui_can = .{ .buses = buses.items, .database = database };
    }

    /// Reads the `[[component]]` entries: parts the UI draws. A button gets
    /// its pin as an input of the UI.
    fn addComponents(self: *Board, tables: []const toml.Value, diag: *Diagnostic) !void {
        const arena = self.arena.allocator();
        var components: std.ArrayList(ui_inputs.Component) = .empty;
        var slots: std.ArrayList(ui_inputs.Slot) = .empty;
        try slots.appendSlice(arena, self.ui.slots);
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
                const number = try self.gpioPin(name, "component.pin", value.table.find("pin").?.line, diag);
                try pins.append(arena, try std.fmt.allocPrint(arena, "gpio.GPIO{d}", .{number}));
            } else {
                const entry = value.table.get("pins") orelse return diag.fail(line, "component: a segment7 needs 'pins' (8 pins: a to g, then dp)", .{});
                for (try self.nameList(entry, "component.pins", diag)) |name| {
                    const number = try self.gpioPin(name, "component.pins", entry.line, diag);
                    try pins.append(arena, try std.fmt.allocPrint(arena, "gpio.GPIO{d}", .{number}));
                }
                if (pins.items.len != 8) return diag.fail(entry.line, "component.pins: a segment7 has 8 pins (a to g, then dp), got {d}", .{pins.items.len});
            }
            const label = try fields.string("label") orelse if (single) pins.items[0]["gpio.".len..] else "7-segment";
            try fields.finish();
            if (kind == .button) {
                const pin = try self.gpioPin(pins.items[0]["gpio.".len..], "component.pin", value.table.find("pin").?.line, diag);
                const input = try arena.create(ui_inputs.GpioInput);
                // Released: high on an active-low button.
                input.* = .{ .gpa = arena, .level_now = active_low };
                try self.attachGpioInput(pin, input.driver(), "component.pin", value.table.find("pin").?.line, diag);
                self.gpio_inputs.items[self.gpio_inputs.items.len - 1].live = true;
                try slots.append(arena, .{ .name = pins.items[0], .driver = .{ .gpio = input } });
            }
            try components.append(arena, .{ .kind = kind, .label = label, .pins = pins.items, .active_low = active_low });
        }
        self.ui.slots = slots.items;
        self.ui.components = components.items;
    }

    /// The UI wiring with every other input of the board listed read-only.
    /// Call once the board is loaded; the lists live as long as the board.
    pub fn uiWiring(self: *Board) !ui_inputs.Wiring {
        const arena = self.arena.allocator();
        var foreign: std.ArrayList(ui_inputs.Foreign) = .empty;
        for (self.gpio_inputs.items) |input| {
            const owned = for (self.ui.slots) |slot| {
                if (slot.driver == .gpio and slot.driver.gpio.driver().ptr == input.driver.ptr) break true;
            } else false;
            if (owned) continue;
            const owner: ui_inputs.Owner = for (self.lockstep.inputs) |slot| {
                if (slot.driver == .gpio and slot.driver.gpio.driver().ptr == input.driver.ptr) break .lockstep;
            } else .board;
            try foreign.append(arena, .{ .name = try std.fmt.allocPrint(arena, "gpio.GPIO{d}", .{input.pin}), .kind = .gpio, .owner = owner });
        }
        for (self.analog.entries) |entry| {
            var owner: ui_inputs.Owner = .board;
            if (entry.source == .plugin) {
                const ptr = entry.source.plugin.driver.ptr;
                for (self.ui.slots) |slot| {
                    if (slot.driver == .analog and slot.driver.analog.driver().ptr == ptr) owner = .ui;
                }
                for (self.lockstep.inputs) |slot| {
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
        return .{ .slots = self.ui.slots, .foreign = foreign.items, .components = self.ui.components };
    }

    /// The strings of the array `entry`.
    fn nameList(self: *Board, entry: *toml.Entry, context: []const u8, diag: *Diagnostic) ![]const []const u8 {
        const list = switch (entry.value) {
            .array => |array| array.items.items,
            else => return diag.fail(entry.line, "{s}: expected an array of names", .{context}),
        };
        const result = try self.arena.allocator().alloc([]const u8, list.len);
        for (list, result) |item, *name| switch (item) {
            .string => |text| name.* = text,
            else => return diag.fail(entry.line, "{s}: expected names (\"analog.A2\")", .{context}),
        };
        return result;
    }

    fn constantDriver(self: *Board, level: bool) !gpio_input.Driver {
        const stored = try self.arena.allocator().create(gpio_input.Constant);
        stored.* = .{ .value = level };
        return .of(gpio_input.Constant, stored);
    }

    /// Pin number of `GPIO<n>` (`key`), which the device must have.
    fn gpioPin(self: *Board, key: []const u8, context: []const u8, line: u32, diag: *Diagnostic) !u8 {
        const digits = if (std.mem.startsWith(u8, key, "GPIO")) key["GPIO".len..] else "";
        const number = std.fmt.parseInt(u8, digits, 10) catch return diag.fail(line, "{s}.{s}: not a GPIO pin (GPIO<n>, e.g. GPIO12)", .{ context, key });
        if (self.device.peripherals.gpio.ports >> @intCast(number / 32) & 1 == 0)
            return diag.fail(line, "{s}.{s}: the device has no such pin", .{ context, key });
        return number;
    }

    fn attachGpioInput(self: *Board, pin: u8, driver: gpio_input.Driver, context: []const u8, line: u32, diag: *Diagnostic) !void {
        for (self.gpio_inputs.items) |other| {
            if (other.pin == pin) return diag.fail(line, "{s}: GPIO{d} already has a source", .{ context, pin });
        }
        try self.gpio_inputs.append(self.arena.allocator(), .{ .pin = pin, .driver = driver });
    }

    /// Reads the `[analog]` section.
    fn addAnalog(self: *Board, table: *toml.Table, registry: models.Registry, diag: *Diagnostic) !void {
        const arena = self.arena.allocator();
        const fields: toml.Fields = .{ .table = table, .diag = diag, .context = "analog" };
        if (try fields.integer("seed")) |seed| self.analog.seed = @bitCast(seed);
        var entries: std.ArrayList(analog_mod.Entry) = .empty;
        for (table.entries.items) |*entry| {
            if (entry.used) continue;
            entry.used = true;
            const pin = try self.analogPin(arena, entry.key, entry.line, diag);
            for (entries.items) |other| {
                if (std.mem.eql(u8, other.pin, pin)) return diag.fail(entry.line, "analog.{s}: pin {s} already has a stimulus", .{ entry.key, pin });
            }
            const field_context = try std.fmt.allocPrint(arena, "analog.{s}", .{entry.key});
            const scale = self.scaleOf(pin);
            var parsed: analog_mod.Entry = .{ .pin = pin, .source = undefined, .scale = scale };
            switch (entry.value) {
                .integer => |number| parsed.source = .{ .constant = if (scale != null)
                    try microUnits(@floatFromInt(number), entry.line, diag)
                else
                    try millivolts(number, entry.line, diag) },
                .float => |number| {
                    if (scale == null) return diag.fail(entry.line, "analog.{s}: expected integer millivolts (pin {s} has no [analog_scale]), got a float", .{ entry.key, pin });
                    parsed.source = .{ .constant = try microUnits(number, entry.line, diag) };
                },
                .table => |sub| {
                    const sub_fields: toml.Fields = .{ .table = sub, .diag = diag, .context = field_context };
                    if (try sub_fields.integer("noise_mv")) |noise| {
                        parsed.noise_uv = std.math.cast(u32, noise * 1000) orelse
                            return diag.fail(sub.find("noise_mv").?.line, "{s}.noise_mv: out of range", .{field_context});
                    }
                    const quantity_keys = [_][]const u8{ "value", "from", "to" };
                    const pin_keys = [_][]const u8{ "mv", "from_mv", "to_mv" };
                    for (if (scale != null) pin_keys else quantity_keys) |key| {
                        if (sub.find(key)) |wrong| {
                            if (scale) |known| return diag.fail(wrong.line, "{s}.{s}: pin {s} has a scale: give its values in {s} ('value', 'from', 'to', 'table')", .{ field_context, key, pin, known.unit });
                            return diag.fail(wrong.line, "{s}.{s}: pin {s} has no [analog_scale]: give millivolts ('mv', 'from_mv', 'to_mv', 'table')", .{ field_context, key, pin });
                        }
                    }
                    if (sub.find("source") != null) {
                        parsed.source = try self.analogPlugin(arena, sub, pin, field_context, registry, diag);
                    } else if (sub.find("table") != null) {
                        parsed.source = .{ .table = try analogTable(arena, sub, field_context, scale != null, diag) };
                    } else if (sub.find("period") != null) {
                        const period = try sub_fields.string("period") orelse unreachable;
                        const period_ps = timebase.parseDuration(period) catch
                            return diag.fail(sub.find("period").?.line, "{s}.period: invalid duration '{s}' (e.g. 10ms)", .{ field_context, period });
                        if (scale != null) {
                            const from = try sub_fields.real("from") orelse return diag.fail(sub.line, "{s}: missing 'from'", .{field_context});
                            const to = try sub_fields.real("to") orelse return diag.fail(sub.line, "{s}: missing 'to'", .{field_context});
                            parsed.source = .{ .ramp = .{
                                .from_uv = try microUnits(from, sub.line, diag),
                                .to_uv = try microUnits(to, sub.line, diag),
                                .period_ps = period_ps,
                            } };
                        } else {
                            const from_mv = try sub_fields.integer("from_mv") orelse return diag.fail(sub.line, "{s}: missing 'from_mv'", .{field_context});
                            const to_mv = try sub_fields.integer("to_mv") orelse return diag.fail(sub.line, "{s}: missing 'to_mv'", .{field_context});
                            parsed.source = .{ .ramp = .{
                                .from_uv = try millivolts(from_mv, sub.line, diag),
                                .to_uv = try millivolts(to_mv, sub.line, diag),
                                .period_ps = period_ps,
                            } };
                        }
                    } else if (scale) |known| {
                        const value = try sub_fields.real("value") orelse
                            return diag.fail(sub.line, "{s}: expected 'value' (in {s}), 'period' (ramp) or 'table'", .{ field_context, known.unit });
                        parsed.source = .{ .constant = try microUnits(value, sub.line, diag) };
                    } else {
                        const mv = try sub_fields.integer("mv") orelse
                            return diag.fail(sub.line, "{s}: expected 'mv', 'period' (ramp) or 'table'", .{field_context});
                        parsed.source = .{ .constant = try millivolts(mv, sub.line, diag) };
                    }
                    try sub_fields.finish();
                },
                else => return diag.fail(entry.line, "analog.{s}: expected millivolts or a table, got {s}", .{ entry.key, entry.value.typeName() }),
            }
            try entries.append(arena, parsed);
        }
        self.analog.entries = entries.items;
    }

    /// Source of an `[analog]` entry given by a plugin:
    /// `{ source = "plugin", model = "<name>", params = { ... } }`.
    fn analogPlugin(
        self: *Board,
        arena: Allocator,
        sub: *toml.Table,
        pin: []const u8,
        context: []const u8,
        registry: models.Registry,
        diag: *Diagnostic,
    ) !analog_mod.Source {
        const fields: toml.Fields = .{ .table = sub, .diag = diag, .context = context };
        const kind = try fields.string("source") orelse unreachable;
        if (!std.mem.eql(u8, kind, "plugin"))
            return diag.fail(sub.find("source").?.line, "{s}.source: unknown source '{s}' (plugin)", .{ context, kind });
        const model_name = try fields.string("model") orelse return diag.fail(sub.line, "{s}: missing 'model'", .{context});
        const params_table = try fields.subTable("params") orelse empty: {
            const empty = try arena.create(toml.Table);
            empty.* = .{ .line = sub.line, .origin = .inline_table };
            break :empty empty;
        };
        const model = registry.find(model_name) orelse return diag.fail(
            sub.find("model").?.line,
            "unknown model '{s}' (native models: {f}; compiled-in plugins: {f})",
            .{ model_name, models.NameList{ .models = registry.native }, models.NameList{ .models = registry.plugins } },
        );
        const build_fn = model.analog_input orelse return diag.fail(sub.line, "model '{s}' cannot drive an analog pin", .{model_name});
        const params: models.Params = .{ .table = params_table, .diag = diag, .context = model_name };
        const driver = try self.instantiate(analog_mod.Driver, build_fn, model, params, sub.line);
        self.participant_count += 1;
        const pin_z = try arena.allocSentinel(u8, pin.len, 0);
        @memcpy(pin_z, pin);
        return .{ .plugin = .{ .driver = driver, .pin = pin_z } };
    }

    /// Pin group (or single channel) named by `key`, a channel such as `A2` of
    /// an ADC the device has.
    fn analogPin(self: *Board, arena: Allocator, key: []const u8, line: u32, diag: *Diagnostic) ![]const u8 {
        const set = self.device.peripherals.adc;
        const valid = key.len >= 2 and key.len <= 3 and std.ascii.isAlphabetic(key[0]) and
            std.ascii.toUpper(key[0]) - 'A' < set.modules.len and
            (std.fmt.parseInt(u8, key[1..], 10) catch 16) < 16;
        if (!valid) return diag.fail(line, "analog.{s}: not an analog pin (ADC channel names such as A0 to A15, ADCs: {f})", .{ key, device_mod.InstanceList{ .instances = set.modules } });
        for (set.pin_groups) |group| {
            if (analog_mod.memberOf(group, key)) return group;
        }
        return std.ascii.allocUpperString(arena, key);
    }

    /// Scale of the pin group `pin`, null when it has none.
    fn scaleOf(self: *const Board, pin: []const u8) ?analog_mod.Scale {
        for (self.analog_scales) |entry| {
            if (std.mem.eql(u8, entry.pin, pin)) return entry.scale;
        }
        return null;
    }

    /// Reads the `[analog_scale]` section.
    fn addAnalogScales(self: *Board, table: *toml.Table, diag: *Diagnostic) !void {
        const arena = self.arena.allocator();
        var scales: std.ArrayList(ScaleEntry) = .empty;
        for (table.entries.items) |*entry| {
            entry.used = true;
            const pin = try self.analogPin(arena, entry.key, entry.line, diag);
            for (scales.items) |other| {
                if (std.mem.eql(u8, other.pin, pin)) return diag.fail(entry.line, "analog_scale.{s}: pin {s} already has a scale", .{ entry.key, pin });
            }
            const sub = switch (entry.value) {
                .table => |sub| sub,
                else => return diag.fail(entry.line, "analog_scale.{s}: expected a table, got {s}", .{ entry.key, entry.value.typeName() }),
            };
            const context = try std.fmt.allocPrint(arena, "analog_scale.{s}", .{entry.key});
            try scales.append(arena, .{ .pin = pin, .scale = try parseScale(arena, sub, context, diag) });
        }
        self.analog_scales = scales.items;
    }

    /// `{ unit = "V", gain = 0.0022, offset = 0.04 }`, or `full_scale` (the
    /// quantity that puts the pin at 3.3 V) in place of `gain`.
    pub fn parseScale(arena: Allocator, sub: *toml.Table, context: []const u8, diag: *Diagnostic) !analog_mod.Scale {
        const fields: toml.Fields = .{ .table = sub, .diag = diag, .context = context };
        const unit = try fields.string("unit") orelse return diag.fail(sub.line, "{s}: missing 'unit' (e.g. \"V\", \"A\")", .{context});
        if (!std.mem.eql(u8, unit, "V") and !std.mem.eql(u8, unit, "A"))
            return diag.fail(sub.find("unit").?.line, "{s}.unit: '{s}' is not a unit (V or A)", .{ context, unit });
        const offset = try fields.real("offset") orelse 0;
        const gain = try fields.real("gain");
        const full_scale = try fields.real("full_scale");
        if (!std.math.isFinite(offset) or offset < 0 or offset >= 3.3)
            return diag.fail(sub.line, "{s}.offset: {d} V is outside the pin span (0 V to 3.3 V)", .{ context, offset });
        const resolved: f64 = if (gain != null and full_scale != null)
            return diag.fail(sub.line, "{s}: give either 'gain' or 'full_scale', not both", .{context})
        else if (gain) |value| value
        else if (full_scale) |span| blk: {
            if (!(span > 0) or !std.math.isFinite(span)) return diag.fail(sub.find("full_scale").?.line, "{s}.full_scale: must be positive", .{context});
            break :blk (3.3 - offset) / span;
        } else return diag.fail(sub.line, "{s}: missing 'gain' (pin volts per {s}) or 'full_scale'", .{ context, unit });
        if (resolved == 0 or !std.math.isFinite(resolved)) return diag.fail(sub.line, "{s}.gain: must be non-zero", .{context});
        try fields.finish();
        return .{ .unit = try arena.dupe(u8, unit), .gain = resolved, .offset = offset };
    }

    /// Micro-units of a quantity given in units.
    fn microUnits(value: f64, line: u32, diag: *Diagnostic) !i64 {
        if (!std.math.isFinite(value) or @abs(value) > 1e9) return diag.fail(line, "analog: {d} out of range", .{value});
        return @intFromFloat(@round(value * 1e6));
    }

    fn millivolts(mv: i64, line: u32, diag: *Diagnostic) !i64 {
        if (mv < -10_000 or mv > 10_000) return diag.fail(line, "analog: {d} mV out of range", .{mv});
        return mv * 1000;
    }

    fn analogTable(arena: Allocator, sub: *toml.Table, context: []const u8, scaled: bool, diag: *Diagnostic) ![]const analog_mod.Point {
        const entry = sub.get("table").?;
        const rows = switch (entry.value) {
            .array => |array| array.items.items,
            else => return diag.fail(entry.line, "{s}.table: expected an array of [time, mV] pairs", .{context}),
        };
        const points = try arena.alloc(analog_mod.Point, rows.len);
        for (points, rows, 0..) |*point, row, i| {
            const pair = switch (row) {
                .array => |array| array.items.items,
                else => return diag.fail(entry.line, "{s}.table: expected [time, mV] pairs", .{context}),
            };
            const numeric = pair.len == 2 and (pair[1] == .integer or (scaled and pair[1] == .float));
            if (pair.len != 2 or pair[0] != .string or !numeric)
                return diag.fail(entry.line, "{s}.table: expected [\"time\", {s}] pairs", .{ context, if (scaled) "value" else "mV" });
            point.* = .{
                .time_ps = timebase.parseDuration(pair[0].string) catch
                    return diag.fail(entry.line, "{s}.table: invalid time '{s}'", .{ context, pair[0].string }),
                .uv = if (!scaled)
                    try millivolts(pair[1].integer, entry.line, diag)
                else
                    try microUnits(if (pair[1] == .integer) @floatFromInt(pair[1].integer) else pair[1].float, entry.line, diag),
            };
            if (i > 0 and point.time_ps < points[i - 1].time_ps) return diag.fail(entry.line, "{s}.table: times must not decrease", .{context});
        }
        return points;
    }

    fn addParticipant(self: *Board, table: *toml.Table, registry: models.Registry, diag: *Diagnostic) !void {
        const arena = self.arena.allocator();
        const fields: toml.Fields = .{ .table = table, .diag = diag, .context = "participant" };
        const bus_name = try fields.string("bus") orelse return diag.fail(table.line, "participant: missing 'bus'", .{});
        const model_name = try fields.string("model") orelse return diag.fail(table.line, "participant: missing 'model'", .{});
        const role_name = try fields.string("role") orelse "target";
        const address = try fields.integer("address");
        const fault_name = try fields.string("fault");
        const params_table = try fields.subTable("params") orelse empty: {
            const empty = try arena.create(toml.Table);
            empty.* = .{ .line = table.line, .origin = .inline_table };
            break :empty empty;
        };
        const pins_entry = table.get("pins");
        try fields.finish();

        const bus_line = table.find("bus").?.line;
        if (std.mem.eql(u8, bus_name, "analog") or std.mem.startsWith(u8, bus_name, "analog.")) {
            if (address != null) return diag.fail(table.find("address").?.line, "participant.address: analog outputs have no address", .{});
            if (fault_name != null) return diag.fail(table.find("fault").?.line, "participant.fault: analog outputs have no fault", .{});
            if (!std.mem.eql(u8, role_name, "tap"))
                return diag.fail(table.find("role").?.line, "participant.role: an analog output takes taps only (role = \"tap\")", .{});
            try self.addPinTap(.analog, table, bus_name, pins_entry, model_name, params_table, registry, diag);
            return;
        }
        if (std.mem.eql(u8, bus_name, "gpio") or std.mem.startsWith(u8, bus_name, "gpio.")) {
            if (address != null) return diag.fail(table.find("address").?.line, "participant.address: GPIO pins have no address", .{});
            if (fault_name != null) return diag.fail(table.find("fault").?.line, "participant.fault: GPIO pins have no fault", .{});
            if (std.mem.eql(u8, role_name, "tap")) {
                try self.addPinTap(.gpio, table, bus_name, pins_entry, model_name, params_table, registry, diag);
                return;
            }
            if (pins_entry) |entry| return diag.fail(entry.line, "participant.pins: only for taps", .{});
            if (std.mem.eql(u8, bus_name, "gpio")) return diag.fail(bus_line, "participant.bus: 'gpio' needs role 'tap'; an input is on one pin (gpio.GPIO<n>)", .{});
            if (table.find("role")) |role_entry| if (!std.mem.eql(u8, role_name, "input"))
                return diag.fail(role_entry.line, "participant.role: unknown role '{s}' for a GPIO pin (input, tap)", .{role_name});
            const pin = try self.gpioPin(bus_name["gpio.".len..], "participant.bus", bus_line, diag);
            const model = registry.find(model_name) orelse return diag.fail(
                table.find("model").?.line,
                "unknown model '{s}' (native models: {f}; compiled-in plugins: {f})",
                .{ model_name, models.NameList{ .models = registry.native }, models.NameList{ .models = registry.plugins } },
            );
            const build_fn = model.gpio_input orelse return diag.fail(table.line, "model '{s}' cannot drive a GPIO pin", .{model_name});
            const params: models.Params = .{ .table = params_table, .diag = diag, .context = model_name };
            const driver = try self.instantiate(gpio_input.Driver, build_fn, model, params, table.line);
            try self.attachGpioInput(pin, driver, "participant", bus_line, diag);
            self.participant_count += 1;
            return;
        }
        if (pins_entry) |entry| return diag.fail(entry.line, "participant.pins: only for taps on pins and analog outputs", .{});
        const bus = if (std.mem.startsWith(u8, bus_name, "i2c.")) self.i2cBus(bus_name["i2c.".len..]) else null;
        const i2c_bus = bus orelse {
            if (self.isCanBus(bus_name)) {
                try self.addCanParticipant(table, bus_name, role_name, address, fault_name, model_name, params_table, registry, diag);
                return;
            }
            return diag.fail(bus_line, "unknown bus '{s}' (buses: {f})", .{ bus_name, BusList{ .device = self.device } });
        };

        const model = registry.find(model_name) orelse return diag.fail(
            table.find("model").?.line,
            "unknown model '{s}' (native models: {f}; compiled-in plugins: {f})",
            .{ model_name, models.NameList{ .models = registry.native }, models.NameList{ .models = registry.plugins } },
        );
        const params: models.Params = .{ .table = params_table, .diag = diag, .context = model_name };

        if (std.mem.eql(u8, role_name, "target")) {
            const raw_address = address orelse return diag.fail(table.line, "participant: missing 'address' for an I2C target", .{});
            const target_address = std.math.cast(i2c.Address, raw_address) orelse
                return diag.fail(table.find("address").?.line, "participant.address: 0x{x} is not a 7-bit I2C address", .{raw_address});
            var fault: i2c.Fault = .none;
            if (fault_name) |name| fault = std.meta.stringToEnum(i2c.Fault, name) orelse
                return diag.fail(table.find("fault").?.line, "participant.fault: unknown fault '{s}' (none, absent, nack, stuck_busy)", .{name});
            const build_fn = model.i2c_target orelse return diag.fail(table.line, "model '{s}' cannot be an I2C target", .{model_name});
            const target = try self.instantiate(i2c.Target, build_fn, model, params, table.line);
            i2c_bus.attach(target_address, target) catch
                return diag.fail(table.line, "address 0x{x:0>2} of {s} already taken", .{ target_address, bus_name });
            i2c_bus.setFault(target_address, fault);
        } else if (std.mem.eql(u8, role_name, "tap")) {
            if (address != null) return diag.fail(table.find("address").?.line, "participant.address: taps have no address", .{});
            if (fault_name != null) return diag.fail(table.find("fault").?.line, "participant.fault: taps have no fault", .{});
            const build_fn = model.i2c_tap orelse return diag.fail(table.line, "model '{s}' cannot be an I2C tap", .{model_name});
            const tap = try self.instantiate(i2c.Tap, build_fn, model, params, table.line);
            try i2c_bus.attachTap(arena, tap);
        } else {
            return diag.fail(table.find("role").?.line, "participant.role: unknown role '{s}' for an I2C bus (target, tap)", .{role_name});
        }
        self.participant_count += 1;
    }

    const TapKind = enum { gpio, analog };

    /// Taps of the pins listed by `pins_entry` (`bus = "gpio"` or
    /// `"analog"`), or of the pin of `bus_name` (`gpio.GPIO<n>`,
    /// `analog.DACA`): one instance observing all of them.
    fn addPinTap(
        self: *Board,
        kind: TapKind,
        table: *toml.Table,
        bus_name: []const u8,
        pins_entry: ?*toml.Entry,
        model_name: []const u8,
        params_table: *toml.Table,
        registry: models.Registry,
        diag: *Diagnostic,
    ) !void {
        const arena = self.arena.allocator();
        const bus_line = table.find("bus").?.line;
        const prefix = @tagName(kind);
        var names: std.ArrayList([]const u8) = .empty;
        if (std.mem.eql(u8, bus_name, prefix)) {
            const entry = pins_entry orelse return diag.fail(table.line, "participant: missing 'pins' for a tap on '{s}'", .{prefix});
            const list = switch (entry.value) {
                .array => |array| array.items.items,
                else => return diag.fail(entry.line, "participant.pins: expected an array of pin names", .{}),
            };
            if (list.len == 0) return diag.fail(entry.line, "participant.pins: no pin", .{});
            for (list) |item| switch (item) {
                .string => |name| try names.append(arena, name),
                else => return diag.fail(entry.line, "participant.pins: expected pin names (\"{s}\")", .{if (kind == .gpio) "GPIO12" else "DACA"}),
            };
        } else {
            if (pins_entry) |entry| return diag.fail(entry.line, "participant.pins: not with a pin in 'bus' (use bus = \"{s}\")", .{prefix});
            try names.append(arena, bus_name[prefix.len + 1 ..]);
        }
        const model = registry.find(model_name) orelse return diag.fail(
            table.find("model").?.line,
            "unknown model '{s}' (native models: {f}; compiled-in plugins: {f})",
            .{ model_name, models.NameList{ .models = registry.native }, models.NameList{ .models = registry.plugins } },
        );
        const build_fn = switch (kind) {
            .gpio => model.pin_tap orelse return diag.fail(table.line, "model '{s}' cannot tap GPIO pins", .{model_name}),
            .analog => model.analog_output_tap orelse return diag.fail(table.line, "model '{s}' cannot tap analog outputs", .{model_name}),
        };
        const pins_line = if (pins_entry) |entry| entry.line else bus_line;
        for (names.items, 0..) |name, i| {
            switch (kind) {
                .gpio => _ = try self.gpioPin(name, "participant.pins", pins_line, diag),
                .analog => {
                    const found = for (self.device.peripherals.dac.modules) |module| {
                        if (std.mem.eql(u8, module.name, name)) break true;
                    } else false;
                    if (!found) return diag.fail(pins_line, "participant.pins.{s}: not an analog output of the device (outputs: {f})", .{ name, DacList{ .device = self.device } });
                },
            }
            for (names.items[0..i]) |other| {
                if (std.mem.eql(u8, other, name)) return diag.fail(bus_line, "participant.pins: {s} listed twice", .{name});
            }
        }
        const params: models.Params = .{ .table = params_table, .diag = diag, .context = model_name };
        const tap = try self.instantiate(pin_tap.Tap, build_fn, model, params, table.line);
        for (names.items) |name| {
            const name_z = try arena.dupeSentinel(u8, name, 0);
            try self.taps.add(arena, if (kind == .gpio) "gpio" else "dac", name_z, tap);
        }
        self.participant_count += 1;
    }

    /// Whether `bus_name` is `can.<name>` of a CAN module of the device.
    /// Participant on a CAN bus: a node (default) or a tap, built by a plugin.
    fn addCanParticipant(
        self: *Board,
        table: *toml.Table,
        bus_name: []const u8,
        role_name: []const u8,
        address: ?i64,
        fault_name: ?[]const u8,
        model_name: []const u8,
        params_table: *toml.Table,
        registry: models.Registry,
        diag: *Diagnostic,
    ) !void {
        const arena = self.arena.allocator();
        if (address != null) return diag.fail(table.find("address").?.line, "participant.address: CAN nodes have no address", .{});
        if (fault_name != null) return diag.fail(table.find("fault").?.line, "participant.fault: not available for CAN nodes", .{});
        const module_name = self.canModuleName(bus_name["can.".len..]).?;
        const role = if (table.find("role") == null) "node" else role_name;
        const model = registry.find(model_name) orelse return diag.fail(
            table.find("model").?.line,
            "unknown model '{s}' (native models: {f}; compiled-in plugins: {f})",
            .{ model_name, models.NameList{ .models = registry.native }, models.NameList{ .models = registry.plugins } },
        );
        const params: models.Params = .{ .table = params_table, .diag = diag, .context = model_name };
        if (std.mem.eql(u8, role, "node")) {
            const build_fn = model.can_node orelse return diag.fail(table.line, "model '{s}' cannot be a CAN node", .{model_name});
            const node = try self.instantiate(can_bus.Node, build_fn, model, params, table.line);
            const nodes = try arena.alloc(CanNode, self.can_nodes.len + 1);
            @memcpy(nodes[0..self.can_nodes.len], self.can_nodes);
            nodes[self.can_nodes.len] = .{ .bus = module_name, .node = node };
            self.can_nodes = nodes;
        } else if (std.mem.eql(u8, role, "tap")) {
            const build_fn = model.can_tap orelse return diag.fail(table.line, "model '{s}' cannot be a CAN tap", .{model_name});
            const tap = try self.instantiate(can_bus.Tap, build_fn, model, params, table.line);
            const taps = try arena.alloc(CanTap, self.can_taps.len + 1);
            @memcpy(taps[0..self.can_taps.len], self.can_taps);
            taps[self.can_taps.len] = .{ .bus = module_name, .tap = tap };
            self.can_taps = taps;
        } else {
            return diag.fail(table.find("role").?.line, "participant.role: unknown role '{s}' for a CAN bus (node, tap)", .{role_name});
        }
        self.participant_count += 1;
    }

    fn isCanBus(self: *const Board, bus_name: []const u8) bool {
        if (!std.mem.startsWith(u8, bus_name, "can.")) return false;
        const name = bus_name["can.".len..];
        inline for (.{ self.device.peripherals.mcan, self.device.peripherals.dcan }) |list| {
            for (list) |entry| if (std.mem.eql(u8, entry.name, name)) return true;
        }
        return false;
    }

    /// Builds a model instance; its parameters must all be read.
    fn instantiate(
        self: *Board,
        comptime T: type,
        build_fn: *const fn (models.Build) models.BuildError!T,
        model: *const models.Model,
        params: models.Params,
        line: u32,
    ) !T {
        const instance = build_fn(.{
            .model = model,
            .arena = self.arena.allocator(),
            .params = params,
            .cleanups = &self.cleanups,
            .taps = &self.taps,
            .signals = &self.signals,
        }) catch |err| switch (err) {
            error.InvalidInput, error.OutOfMemory => |e| return e,
            else => return params.diag.fail(line, "{s}: {t}", .{ params.context, err }),
        };
        try params.finish();
        return instance;
    }
};

/// Requests the board's resets as emulated time reaches them.
pub const ResetSchedule = struct {
    stimuli: []const ResetStimulus,
    next_index: usize = 0,

    /// Time of the next reset, null when none is left.
    pub fn nextPs(self: *const ResetSchedule) ?u64 {
        return if (self.next_index < self.stimuli.len) self.stimuli[self.next_index].at_ps else null;
    }

    /// Requests every reset due at `now_ps` from `controller`.
    pub fn apply(self: *ResetSchedule, now_ps: u64, controller: *reset.Controller) void {
        while (self.nextPs()) |at_ps| {
            if (at_ps > now_ps) return;
            controller.requestReset(self.stimuli[self.next_index].cause);
            self.next_index += 1;
        }
    }
};

fn earlier(_: void, a: ResetStimulus, b: ResetStimulus) bool {
    return a.at_ps < b.at_ps;
}

/// Analog output names of a device, comma-separated, for diagnostics.
const DacList = struct {
    device: *const device_mod.Device,

    pub fn format(self: DacList, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const modules = self.device.peripherals.dac.modules;
        if (modules.len == 0) return writer.writeAll("none");
        for (modules, 0..) |module, i| {
            if (i != 0) try writer.writeAll(", ");
            try writer.writeAll(module.name);
        }
    }
};

const PresetList = struct {
    pub fn format(_: PresetList, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (presets, 0..) |preset, i| {
            if (i != 0) try writer.writeAll(", ");
            try writer.writeAll(preset.name);
        }
    }
};

/// Package names of a device, comma-separated, for diagnostics.
const PackageList = struct {
    identity: devid.Identity,

    pub fn format(self: PackageList, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.identity.packages, 0..) |package, i| {
            if (i > 0) try writer.writeAll(", ");
            try writer.writeAll(package.name);
        }
    }
};

/// Board file names of the device's buses (`i2c.I2CA, i2c.I2CB`).
pub const BusList = struct {
    device: *const device_mod.Device,

    pub fn format(self: BusList, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{f}", .{device_mod.InstanceList{ .instances = self.device.peripherals.i2c, .prefix = "i2c." }});
        const peripherals = self.device.peripherals;
        for ([_][]const device_mod.Instance{ peripherals.mcan, peripherals.dcan }) |list| {
            if (list.len != 0) try writer.print(", {f}", .{device_mod.InstanceList{ .instances = list, .prefix = "can." }});
        }
    }
};

/// Bit rate of a CAN bus no node of the board file sets.
pub const default_can_bit_rate: u32 = 500_000;

/// CAN module names (`MCANA, MCANB`).
const CanModuleList = struct {
    device: *const device_mod.Device,

    pub fn format(self: CanModuleList, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const peripherals = self.device.peripherals;
        var first = true;
        for ([_][]const device_mod.Instance{ peripherals.mcan, peripherals.dcan }) |list| {
            if (list.len == 0) continue;
            if (!first) try writer.writeAll(", ");
            first = false;
            try writer.print("{f}", .{device_mod.InstanceList{ .instances = list }});
        }
    }
};

const testing = std.testing;

/// Register file: `size` bytes, the first byte written after a start sets the
/// pointer.
const TestRegisters = struct {
    data: []u8,
    pointer: usize = 0,
    pointer_set: bool = false,

    fn create(build: models.Build) models.BuildError!i2c.Target {
        const params = build.params;
        const size = try params.integer("size") orelse 16;
        if (size <= 0 or size > 256) return params.diag.fail(params.table.find("size").?.line, "size out of range", .{});
        const fill = try params.integer("fill") orelse 0;
        if (try params.boolean("broken") orelse false) return error.DeviceBroken;
        const self = try build.arena.create(TestRegisters);
        self.* = .{ .data = try build.arena.alloc(u8, @intCast(size)) };
        @memset(self.data, @truncate(@as(u64, @bitCast(fill))));
        return .of(TestRegisters, self);
    }

    pub fn onStart(self: *TestRegisters, _: i2c.Time, _: i2c.Direction) bool {
        self.pointer_set = false;
        return true;
    }

    pub fn onWrite(self: *TestRegisters, _: i2c.Time, value: u8) bool {
        if (self.pointer_set) {
            self.data[self.pointer % self.data.len] = value;
            self.pointer += 1;
        } else {
            self.pointer = value;
            self.pointer_set = true;
        }
        return true;
    }

    pub fn onRead(self: *TestRegisters, _: i2c.Time, _: bool) u8 {
        defer self.pointer += 1;
        return self.data[self.pointer % self.data.len];
    }
};

const TestCounter = struct {
    events: u32 = 0,

    /// Set when the board releases an instance.
    var released = false;

    fn create(build: models.Build) models.BuildError!i2c.Tap {
        const self = try build.arena.create(TestCounter);
        self.* = .{};
        try build.onDestroy(self, release);
        return .of(TestCounter, self);
    }

    fn release(_: *anyopaque) void {
        released = true;
    }

    pub fn onEvent(self: *TestCounter, _: i2c.Time, _: *const i2c.Event) void {
        self.events += 1;
    }
};

/// GPIO input held high.
const TestHigh = struct {
    var constant: gpio_input.Constant = .{ .value = true };

    fn create(_: models.Build) models.BuildError!gpio_input.Driver {
        return .of(gpio_input.Constant, &constant);
    }
};

/// Pin tap counting changes.
const TestEdges = struct {
    changes: u32 = 0,

    fn create(build: models.Build) models.BuildError!pin_tap.Tap {
        const self = try build.arena.create(TestEdges);
        self.* = .{};
        return .{ .ptr = self, .vtable = &.{ .on_change = onChange } };
    }

    fn onChange(ptr: *anyopaque, _: pin_tap.Time, _: [:0]const u8, _: u64) void {
        const self: *TestEdges = @ptrCast(@alignCast(ptr));
        self.changes += 1;
    }
};

/// Analog output tap counting changes.
const TestVolts = struct {
    fn create(build: models.Build) models.BuildError!pin_tap.Tap {
        const self = try build.arena.create(TestEdges);
        self.* = .{};
        return .{ .ptr = self, .vtable = &.{ .on_change = TestEdges.onChange } };
    }
};

/// Script files of the tests: `keep.log` (a frame at 1 ms and one at 2 ms),
/// `bad.log` (an invalid line 2).
const TestScripts = struct {
    var marker: u8 = 0;

    fn read(_: *anyopaque, _: Allocator, path: []const u8) anyerror![]const u8 {
        if (std.mem.eql(u8, path, "keep.log")) return "(0.001000) can0 100#01\n(0.002000) can0 101#02\n";
        if (std.mem.eql(u8, path, "ui.kcd")) return "<NetworkDefinition><Bus name=\"CANA\"><Message id=\"0x110\" length=\"2\"><Signal name=\"x\" offset=\"0\" length=\"8\"/></Message></Bus></NetworkDefinition>";
        if (std.mem.eql(u8, path, "bad.log")) return "(0.001000) can0 100#01\n(0.002000) can0 101#0\n";
        return error.FileNotFound;
    }
};

const test_registry: models.Registry = .{
    .files = .{ .ctx = &TestScripts.marker, .read_fn = TestScripts.read },
    .native = &.{
        .{ .name = "registers", .i2c_target = TestRegisters.create },
        .{ .name = "high", .gpio_input = TestHigh.create },
    },
    .plugins = &.{
        .{ .name = "counter", .i2c_tap = TestCounter.create },
        .{ .name = "edges", .pin_tap = TestEdges.create },
        .{ .name = "volts", .analog_output_tap = TestVolts.create },
    },
};

fn timeAt(ps: u64) i2c.Time {
    return .{ .cycle = ps / 1000, .ps = ps };
}

fn expectRejected(source: []const u8, line: u32, message: []const u8) !void {
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidInput, Board.load(testing.allocator, source, test_registry, &diag));
    try testing.expectEqualStrings(message, diag.message);
    try testing.expectEqual(line, diag.line);
}

test "crystal, resets and participants on the I2C buses" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F28P65X"
        \\[clock]
        \\xtal_hz = 20_000_000
        \\
        \\[[reset]]
        \\at = "250ms"
        \\source = "por"
        \\[[reset]]
        \\at = "10ms"
        \\
        \\[[participant]]
        \\bus = "i2c.I2CA"
        \\address = 0x50
        \\model = "registers"
        \\params = { size = 32, fill = 0xAA }
        \\
        \\[[participant]]
        \\bus = "i2c.I2CA"
        \\address = 0x51
        \\model = "registers"
        \\fault = "nack"
        \\
        \\[[participant]]
        \\bus = "i2c.I2CA"
        \\role = "tap"
        \\model = "counter"
        \\
        \\[[participant]]
        \\bus = "i2c.I2CB"
        \\address = 0x50
        \\model = "registers"
    , test_registry, &diag);

    try testing.expectEqual(20_000_000, board.xtal_hz);
    try testing.expectEqual(4, board.participant_count);
    try testing.expectEqualSlices(ResetStimulus, &.{
        .{ .at_ps = 10 * 1_000_000_000, .cause = .xrs },
        .{ .at_ps = 250 * 1_000_000_000, .cause = .por },
    }, board.resets);

    const bus_a = board.i2cBus("I2CA").?;
    try testing.expectEqual(.ack, bus_a.start(timeAt(0), 0x50, .write));
    try testing.expectEqual(.ack, bus_a.writeByte(timeAt(1), 0x04));
    try testing.expectEqual(.ack, bus_a.start(timeAt(2), 0x50, .read));
    try testing.expectEqual(0xAA, bus_a.readByte(timeAt(3), false));
    bus_a.stop(timeAt(4));
    try testing.expectEqual(.nack, bus_a.start(timeAt(5), 0x51, .write));
    bus_a.stop(timeAt(6));
    const counter: *TestCounter = @ptrCast(@alignCast(bus_a.taps.items[0].ctx));
    try testing.expectEqual(7, counter.events);

    // A separate instance of the same model on I2CB.
    const bus_b = board.i2cBus("I2CB").?;
    try testing.expectEqual(.ack, bus_b.start(timeAt(7), 0x50, .read));
    try testing.expectEqual(0x00, bus_b.readByte(timeAt(8), false));
    try board.persist();
    TestCounter.released = false;
    board.destroy();
    try testing.expect(TestCounter.released);
}

test "preset alone" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator, "preset = 'LAUNCHXL-F28P65X'\n", .{ .native = models.native, .plugins = &.{} }, &diag);
    defer board.destroy();
    try testing.expectEqual(clocks.default_xtal_hz, board.xtal_hz);
    try testing.expectEqual(0, board.participant_count);
    try testing.expectEqual(device_mod.default, board.device);
}

test "device selection" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator, "device = 'F28P65x'\npreset = 'LAUNCHXL-F28P65X'\n", .{ .native = models.native, .plugins = &.{} }, &diag);
    defer board.destroy();
    try testing.expectEqual(&device_mod.f28p65x, board.device);
}

test "preset device, overridden by the device key" {
    var diag: Diagnostic = .{};
    const launchpad = try Board.load(testing.allocator, "preset = 'LAUNCHXL-F280049C'\n", .{ .native = models.native, .plugins = &.{} }, &diag);
    defer launchpad.destroy();
    try testing.expectEqual(&device_mod.f280049, launchpad.device);
    try testing.expectEqual(20_000_000, launchpad.xtal_hz);
    try testing.expectEqual(1, launchpad.i2c_buses.len);
    const custom = try Board.load(testing.allocator, "device = 'F280041'\npreset = 'LAUNCHXL-F280049C'\n", .{ .native = models.native, .plugins = &.{} }, &diag);
    defer custom.destroy();
    try testing.expectEqual(&device_mod.f280041, custom.device);
    try expectRejected("preset = 'LAUNCHXL-F280049C'\n[[participant]]\nbus = 'i2c.I2CB'\nmodel = 'registers'\naddress = 0x50\n", 3, "unknown bus 'i2c.I2CB' (buses: i2c.I2CA, can.CANA, can.CANB)");
}

test "rejected boards" {
    try expectRejected("[clock]\n", 0, "no crystal frequency: set clock.xtal_hz or a preset");
    try expectRejected("preset = 'X'\n", 1, "unknown preset 'X' (presets: LAUNCHXL-F28P65X, LAUNCHXL-F280049C)");
    try expectRejected("preset = 'LAUNCHXL-F28P65X'\ndevice = 'F2837xD'\n", 2, "unknown device 'F2837xD' (devices: F28P65x, F280049, F280041)");
    try expectRejected("[clock]\nxtal_hz = 1\nxtal = 2\n", 3, "clock: unknown key 'xtal'");
    try expectRejected("preset = 'LAUNCHXL-F28P65X'\n[[participants]]\n", 2, "board: unknown key 'participants'");
    try expectRejected("preset = 'LAUNCHXL-F28P65X'\n[[reset]]\nat = '10'\n", 3, "reset.at: invalid duration '10' (e.g. 10s, 250ms, 50us)");
    try expectRejected("preset = 'LAUNCHXL-F28P65X'\n[[reset]]\nat = '1s'\nsource = 'nmi'\n", 4, "reset.source: unknown source 'nmi' (xrs, por)");

    const head = "preset = 'LAUNCHXL-F28P65X'\n[[participant]]\n";
    try expectRejected(head ++ "bus = 'i2c.I2CC'\nmodel = 'registers'\n", 3, "unknown bus 'i2c.I2CC' (buses: i2c.I2CA, i2c.I2CB, can.MCANA, can.MCANB, can.CANA)");
    try expectRejected(head ++ "bus = 'can.MCANA'\nmodel = 'registers'\n", 2, "model 'registers' cannot be a CAN node");
    try expectRejected(head ++ "bus = 'i2c.I2CA'\nmodel = 'eeprom'\naddress = 0x50\n", 4, "unknown model 'eeprom' (native models: registers, high; compiled-in plugins: counter, edges, volts)");
    try expectRejected(head ++ "bus = 'i2c.I2CA'\nmodel = 'registers'\naddress = 0x50\nspeed = 1\n", 6, "participant: unknown key 'speed'");
    try expectRejected(head ++ "bus = 'i2c.I2CA'\nmodel = 'registers'\n", 2, "participant: missing 'address' for an I2C target");
    try expectRejected(head ++ "bus = 'i2c.I2CA'\nmodel = 'registers'\naddress = 0x80\n", 5, "participant.address: 0x80 is not a 7-bit I2C address");
    try expectRejected(head ++ "bus = 'i2c.I2CA'\nmodel = 'registers'\naddress = 0x50\nfault = 'x'\n", 6, "participant.fault: unknown fault 'x' (none, absent, nack, stuck_busy)");
    try expectRejected(head ++ "bus = 'i2c.I2CA'\nmodel = 'counter'\naddress = 0x50\n", 2, "model 'counter' cannot be an I2C target");
    try expectRejected(head ++ "bus = 'i2c.I2CA'\nmodel = 'counter'\nrole = 'tap'\naddress = 0x50\n", 6, "participant.address: taps have no address");
    try expectRejected(head ++ "bus = 'i2c.I2CA'\nmodel = 'counter'\nrole = 'node'\n", 5, "participant.role: unknown role 'node' for an I2C bus (target, tap)");
    try expectRejected(head ++ "bus = 'i2c.I2CA'\nmodel = 'registers'\naddress = 0x50\nparams = { size = 8, mode = 1 }\n", 6, "registers: unknown key 'mode'");
    try expectRejected(head ++ "bus = 'i2c.I2CA'\nmodel = 'registers'\naddress = 0x50\nparams = { size = 'big' }\n", 6, "registers.size: expected an integer, got a string");
    try expectRejected(head ++ "bus = 'i2c.I2CA'\nmodel = 'registers'\naddress = 0x50\nparams = { broken = true }\n", 2, "registers: DeviceBroken");
    try expectRejected(head ++ "bus = 'i2c.I2CA'\nmodel = 'registers'\naddress = 0x50\n" ++
        "[[participant]]\nbus = 'i2c.I2CA'\nmodel = 'registers'\naddress = 0x50\n", 6, "address 0x50 of i2c.I2CA already taken");
}

test "analog stimuli: constant, ramp, table, noise, pin groups" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F280049C"
        \\[analog]
        \\seed = 5
        \\A0 = 1000
        \\B6 = { from_mv = 0, to_mv = 3300, period = "10ms", noise_mv = 2 }
        \\C0 = { table = [["0s", 0], ["1ms", 1000]] }
        \\A3 = { mv = 500 }
    , test_registry, &diag);
    defer board.destroy();
    const inputs = board.analog;
    try testing.expectEqual(5, inputs.seed);
    try testing.expectEqual(1_000_000, inputs.microvolts(0, 0, 0));
    // A2 and B6 are one pin on the F28004x: the stimulus given as B6 reaches ADCA's channel 2.
    const ramp = inputs.microvolts(0, 2, 5_000_000_000);
    try testing.expect(ramp > 1_648_000 and ramp < 1_652_000);
    try testing.expectEqual(500_000, inputs.microvolts(0, 3, 0));
    try testing.expectEqual(500_000, inputs.microvolts(2, 0, 500_000_000));
    try testing.expectEqual(analog_mod.idle_uv, inputs.microvolts(1, 5, 0));
}

test "scaled analog pins: divider, biased current, clamp" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F280049C"
        \\[analog_scale]
        \\C0 = { unit = "V", full_scale = 893.0, offset = 0.04 }
        \\B3 = { unit = "A", gain = 0.0222, offset = 1.78 }
        \\A0 = { unit = "V", gain = 0.00825 }
        \\[analog]
        \\C0 = 400
        \\B3 = { table = [["0s", 0], ["1ms", 20.5]] }
        \\A0 = { from = 0, to = 800, period = "10ms" }
        \\A1 = { mv = 12 }
    , test_registry, &diag);
    defer board.destroy();
    const inputs = board.analog;
    // 400 V on a divider of 893 V full scale and 40 mV offset.
    const divided: i64 = @intFromFloat(@round(40_000 + 400.0 * (3.3 - 0.04) / 893.0 * 1e6));
    try testing.expectEqual(divided, inputs.microvolts(2, 0, 0));
    // 0 A sits at the mid-point, 20.5 A above it.
    try testing.expectEqual(1_780_000, inputs.pinMicrovolts("B3", 0));
    try testing.expectEqual(1_780_000 + 455_100, inputs.pinMicrovolts("B3", 1_000_000_000));
    // The ramp reaches 400 V at mid-period; the pin never leaves 0 V to 3.3 V.
    try testing.expectEqual(3_300_000, inputs.pinMicrovolts("A0", 4_999_000_000 + 1_000_000));
    try testing.expectEqual(1_000_000 * 12, inputs.pinMicrovolts("A1", 0) * 1000);
}

test "scaled analog pins: lockstep input idles at mid-scale and carries quantity units" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F280049C"
        \\[analog_scale]
        \\A2 = { unit = "A", gain = 0.1, offset = 1.7 }
        \\[lockstep]
        \\inputs = ["analog.A2"]
    , test_registry, &diag);
    defer board.destroy();
    // No value yet: the pin idles at 1.65 V, that is -0.5 A.
    try testing.expectEqual(analog_mod.idle_uv, board.analog.pinMicrovolts("A2", 0));
    const input = board.lockstep.inputs[0].driver.analog;
    try input.push(0, 3_000_000, 0, 1_000);
    try testing.expectEqual(2_000_000, board.analog.pinMicrovolts("A2", 10));
    try testing.expectEqual(-500_000, input.idle);
}

test "rejected analog scales and stimuli of scaled pins" {
    const head = "preset = 'LAUNCHXL-F280049C'\n[analog_scale]\n";
    try expectRejected(head ++ "A0 = { gain = 1 }\n", 3, "analog_scale.A0: missing 'unit' (e.g. \"V\", \"A\")");
    try expectRejected(head ++ "A0 = { unit = 'W', gain = 1 }\n", 3, "analog_scale.A0.unit: 'W' is not a unit (V or A)");
    try expectRejected(head ++ "A0 = { unit = 'V' }\n", 3, "analog_scale.A0: missing 'gain' (pin volts per V) or 'full_scale'");
    try expectRejected(head ++ "A0 = { unit = 'V', gain = 1, full_scale = 2 }\n", 3, "analog_scale.A0: give either 'gain' or 'full_scale', not both");
    try expectRejected(head ++ "A0 = { unit = 'V', gain = 1, offset = 4 }\n", 3, "analog_scale.A0.offset: 4 V is outside the pin span (0 V to 3.3 V)");
    try expectRejected(head ++ "A0 = 3\n", 3, "analog_scale.A0: expected a table, got an integer");
    try expectRejected(head ++ "A2 = { unit = 'V', gain = 1 }\nB6 = { unit = 'V', gain = 1 }\n", 4, "analog_scale.B6: pin A2/B6 already has a scale");
    const scaled = head ++ "A0 = { unit = 'V', gain = 1 }\n[analog]\n";
    try expectRejected(scaled ++ "A0 = { mv = 5 }\n", 5, "analog.A0.mv: pin A0/B15/C15 has a scale: give its values in V ('value', 'from', 'to', 'table')");
    try expectRejected(scaled ++ "A1 = { value = 5 }\n", 5, "analog.A1.value: pin A1/B7 has no [analog_scale]: give millivolts ('mv', 'from_mv', 'to_mv', 'table')");
    try expectRejected(scaled ++ "A1 = 1.5\n", 5, "analog.A1: expected integer millivolts (pin A1/B7 has no [analog_scale]), got a float");
}

test "rejected analog stimuli" {
    const head = "preset = 'LAUNCHXL-F280049C'\n[analog]\n";
    try expectRejected(head ++ "D0 = 1\n", 3, "analog.D0: not an analog pin (ADC channel names such as A0 to A15, ADCs: ADCA, ADCB, ADCC)");
    try expectRejected(head ++ "A16 = 1\n", 3, "analog.A16: not an analog pin (ADC channel names such as A0 to A15, ADCs: ADCA, ADCB, ADCC)");
    try expectRejected(head ++ "A2 = 1\nB6 = 2\n", 4, "analog.B6: pin A2/B6 already has a stimulus");
    try expectRejected(head ++ "A0 = 'high'\n", 3, "analog.A0: expected millivolts or a table, got a string");
    try expectRejected(head ++ "A0 = { period = '1ms', from_mv = 0 }\n", 3, "analog.A0: missing 'to_mv'");
    try expectRejected(head ++ "A0 = { volts = 1 }\n", 3, "analog.A0: expected 'mv', 'period' (ramp) or 'table'");
    try expectRejected(head ++ "A0 = { table = [[\"1ms\", 0], [\"0s\", 1]] }\n", 3, "analog.A0.table: times must not decrease");
}

test "reset schedule" {
    var ctl: reset.Controller = .{};
    var schedule: ResetSchedule = .{ .stimuli = &.{
        .{ .at_ps = 100, .cause = .xrs },
        .{ .at_ps = 100, .cause = .por },
        .{ .at_ps = 500, .cause = .xrs },
    } };
    schedule.apply(99, &ctl);
    try testing.expectEqual(null, ctl.request);
    try testing.expectEqual(100, schedule.nextPs());
    schedule.apply(100, &ctl);
    try testing.expectEqual(.por, ctl.request);
    try testing.expectEqual(500, schedule.nextPs());
    ctl.reset(.power_on);
    schedule.apply(1000, &ctl);
    try testing.expectEqual(.xrs, ctl.request);
    try testing.expectEqual(null, schedule.nextPs());
}

test {
    testing.refAllDecls(@This());
}

test "gpio inputs: constants and square waves from the board file" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F28P65X"
        \\[gpio]
        \\GPIO7 = 1
        \\GPIO8 = 0
        \\GPIO12 = { freq_hz = 1000 }
        \\GPIO40 = { freq_hz = 1000, duty_pct = 25 }
    , test_registry, &diag);
    defer board.destroy();
    var pins: @import("../gpio.zig").Gpio = .{};
    var inputs = board.gpioInputs();
    inputs.start(&pins);
    try testing.expect(pins.pinLevel(7));
    try testing.expect(!pins.pinLevel(8));
    try testing.expect(pins.pinLevel(12));
    try testing.expect(pins.pinLevel(40));
    try testing.expectEqual(250_000_000, inputs.nextPs());
    inputs.apply(.{ .cycle = 1, .ps = 250_000_000 }, &pins);
    try testing.expect(pins.pinLevel(12));
    try testing.expect(!pins.pinLevel(40));
    inputs.apply(.{ .cycle = 2, .ps = 500_000_000 }, &pins);
    try testing.expect(!pins.pinLevel(12));
}

test "rejected gpio inputs" {
    const head = "preset = 'LAUNCHXL-F280049C'\n[gpio]\n";
    try expectRejected(head ++ "LED = 1\n", 3, "gpio.LED: not a GPIO pin (GPIO<n>, e.g. GPIO12)");
    try expectRejected(head ++ "GPIO100 = 1\n", 3, "gpio.GPIO100: the device has no such pin");
    try expectRejected(head ++ "GPIO7 = 2\n", 3, "gpio.GPIO7: expected 0 or 1, got 2");
    try expectRejected(head ++ "GPIO7 = 'high'\n", 3, "gpio.GPIO7: expected 0, 1 or a table, got a string");
    try expectRejected(head ++ "GPIO7 = { duty_pct = 50 }\n", 3, "gpio.GPIO7: missing 'freq_hz'");
    try expectRejected(head ++ "GPIO7 = { freq_hz = 0 }\n", 3, "gpio.GPIO7.freq_hz: must be above 0");
    try expectRejected(head ++ "GPIO7 = { freq_hz = 10, duty_pct = 100 }\n", 3, "gpio.GPIO7.duty_pct: must be within 1 and 99 (0 and 1 are constants)");
    try expectRejected(head ++ "GPIO7 = { freq_hz = 10, speed = 1 }\n", 3, "gpio.GPIO7: unknown key 'speed'");
    try expectRejected(head ++ "[[participant]]\nbus = 'gpio.GPIO7'\nmodel = 'registers'\n", 3, "model 'registers' cannot drive a GPIO pin");
    try expectRejected(head ++ "GPIO7 = 1\n[[participant]]\nbus = 'gpio.GPIO7'\nmodel = 'high'\n", 5, "participant: GPIO7 already has a source");
    try expectRejected(head ++ "[[participant]]\nbus = 'gpio.GPIO7'\nmodel = 'high'\naddress = 0x50\n", 6, "participant.address: GPIO pins have no address");
    try expectRejected(head ++ "[[participant]]\nbus = 'gpio.GPIO7'\nmodel = 'high'\nrole = 'node'\n", 6, "participant.role: unknown role 'node' for a GPIO pin (input, tap)");
}

test "lockstep section: inputs become stimuli of their pins, outputs are names" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F280049C"
        \\[analog]
        \\A3 = 1000
        \\[lockstep]
        \\inputs = ["analog.A2", "gpio.GPIO8"]
        \\outputs = ["epwm1.A", "gpio.GPIO0"]
    , test_registry, &diag);
    defer board.destroy();
    try testing.expectEqual(@as(usize, 2), board.lockstep.inputs.len);
    try testing.expectEqualStrings("gpio.GPIO8", board.lockstep.inputs[1].name);
    try testing.expectEqual(@as(usize, 1), board.gpio_inputs.items.len);
    try testing.expectEqual(@as(u8, 8), board.gpio_inputs.items[0].pin);
    // The scripted pin stays, the master's pin joins it.
    try testing.expectEqual(@as(usize, 2), board.analog.entries.len);
    try testing.expectEqual(analog_mod.idle_uv, board.analog.pinMicrovolts("A2", 0));
    const input = board.lockstep.inputs[0].driver.analog;
    try input.push(10, 1_234_000, 0, 100);
    try testing.expectEqual(@as(i64, 1_234_000), board.analog.pinMicrovolts("A2", 50));
    try testing.expectEqualStrings("gpio.GPIO0", board.lockstep.outputs[1]);
}

test "ui section: inputs are stimuli of their pins, the others are listed read-only" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F280049C"
        \\[analog_scale]
        \\A2 = { unit = "A", gain = 0.1, offset = 1.7 }
        \\[analog]
        \\A3 = 1000
        \\[gpio]
        \\GPIO9 = 1
        \\[ui]
        \\inputs = ["analog.A2", "gpio.GPIO8"]
    , test_registry, &diag);
    defer board.destroy();
    try testing.expectEqual(@as(usize, 2), board.ui.slots.len);
    try testing.expectEqualStrings("A", board.ui.slots[0].scale.?.unit);
    const wiring = try board.uiWiring();
    try testing.expectEqual(@as(usize, 2), wiring.foreign.len);
    try testing.expectEqualStrings("gpio.GPIO9", wiring.foreign[0].name);
    try testing.expectEqual(ui_inputs.Owner.board, wiring.foreign[0].owner);
    try testing.expectEqualStrings("analog.A3", wiring.foreign[1].name);
    const input = board.ui.slots[0].driver.analog;
    try input.push(10, 8_000_000, 0, 100);
    try testing.expectEqual(@as(i64, 2_500_000), board.analog.pinMicrovolts("A2", 50));
}

test "ui section: CAN buses and database" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F280049C"
        \\[ui]
        \\can = ["CANA"]
        \\can_db = "ui.kcd"
    , test_registry, &diag);
    defer board.destroy();
    try testing.expectEqual(@as(usize, 1), board.ui_can.buses.len);
    const database = board.ui_can.database.?;
    try testing.expect(database.busFor("CANA").?.find(0x110, false) != null);
}

test "ui section: rejected CAN entries" {
    const head = "preset = 'LAUNCHXL-F280049C'\n";
    try expectRejected(head ++ "[ui]\ncan = ['MCANZ']\n", 3, "ui.can: unknown CAN module 'MCANZ' (CAN modules: CANA, CANB)");
    try expectRejected(head ++ "[ui]\ncan = ['CANA', 'CANA']\n", 3, "ui.can: 'CANA' listed twice");
    try expectRejected(head ++ "[ui]\ncan_db = 'ui.kcd'\n", 3, "ui.can_db: needs 'can' (the buses it describes)");
    try expectRejected(head ++ "[ui]\ncan = ['CANA']\ncan_db = 'nope.kcd'\n", 4, "ui.can_db: nope.kcd: FileNotFound");
}

test "ui section: rejected entries" {
    const head = "preset = 'LAUNCHXL-F280049C'\n";
    try expectRejected(head ++ "[gpio]\nGPIO8 = 1\n[ui]\ninputs = ['gpio.GPIO8']\n", 5, "ui.inputs: GPIO8 already has a source");
    try expectRejected(head ++ "[analog]\nA2 = 1000\n[ui]\ninputs = ['analog.A2']\n", 5, "ui.inputs: pin A2/B6 already has a stimulus in [analog] or [lockstep]");
    try expectRejected(head ++ "[lockstep]\ninputs = ['analog.A2']\n[ui]\ninputs = ['analog.A2']\n", 5, "ui.inputs: pin A2/B6 already has a stimulus in [analog] or [lockstep]");
    try expectRejected(head ++ "[ui]\ninputs = ['gpio.GPIO8', 'gpio.GPIO8']\n", 3, "ui.inputs: 'gpio.GPIO8' listed twice");
    try expectRejected(head ++ "[ui]\ninputs = ['dac.DACA']\n", 3, "ui.inputs: 'dac.DACA' is not an input (gpio.GPIO<n> or analog.<pin>, e.g. analog.A2)");
    try expectRejected(head ++ "[ui]\ninput = []\n", 3, "ui: unknown key 'input'");
}

test "component entries: LED, button input, 7-segment" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F280049C"
        \\[[component]]
        \\kind = "led"
        \\pin = "GPIO23"
        \\label = "LED1"
        \\active_low = true
        \\[[component]]
        \\kind = "button"
        \\pin = "GPIO12"
        \\active_low = true
        \\[[component]]
        \\kind = "segment7"
        \\pins = ["GPIO0", "GPIO1", "GPIO2", "GPIO3", "GPIO4", "GPIO5", "GPIO6", "GPIO7"]
    , test_registry, &diag);
    defer board.destroy();
    try testing.expectEqual(@as(usize, 3), board.ui.components.len);
    try testing.expectEqualStrings("LED1", board.ui.components[0].label);
    try testing.expectEqualStrings("gpio.GPIO23", board.ui.components[0].pins[0]);
    try testing.expect(board.ui.components[0].active_low);
    try testing.expectEqualStrings("GPIO12", board.ui.components[1].label);
    // Only the button takes its pin; it idles released (high, active low).
    try testing.expectEqual(@as(usize, 1), board.ui.slots.len);
    try testing.expectEqualStrings("gpio.GPIO12", board.ui.slots[0].name);
    try testing.expect(board.ui.slots[0].driver.gpio.level_now);
    try testing.expectEqual(@as(usize, 8), board.ui.components[2].pins.len);
}

test "component entries: rejected" {
    const head = "preset = 'LAUNCHXL-F280049C'\n[[component]]\n";
    try expectRejected(head ++ "pin = 'GPIO1'\n", 2, "component: missing 'kind' (led, button or segment7)");
    try expectRejected(head ++ "kind = 'lamp'\n", 3, "component.kind: unknown kind 'lamp' (led, button, segment7)");
    try expectRejected(head ++ "kind = 'led'\n", 2, "component: a led needs 'pin' (GPIO<n>)");
    try expectRejected(head ++ "kind = 'segment7'\npins = ['GPIO1']\n", 4, "component.pins: a segment7 has 8 pins (a to g, then dp), got 1");
    try expectRejected(head ++ "kind = 'led'\npin = 'LED'\n", 4, "component.pin.LED: not a GPIO pin (GPIO<n>, e.g. GPIO12)");
    try expectRejected("preset = 'LAUNCHXL-F280049C'\n[gpio]\nGPIO12 = 1\n[[component]]\nkind = 'button'\npin = 'GPIO12'\n", 6, "component.pin: GPIO12 already has a source");
}

test "lockstep section: sample_stops marks the pin of an analog input" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F280049C"
        \\[lockstep]
        \\inputs = ["analog.A2", "analog.A3"]
        \\sample_stops = ["analog.A2"]
    , test_registry, &diag);
    defer board.destroy();
    try testing.expect(board.analog.stopsSampling(0, 2));
    try testing.expect(!board.analog.stopsSampling(0, 3));
    // The pin is shared with ADCB: A2/B6.
    try testing.expect(board.analog.stopsSampling(1, 6));
}

test "lockstep section: rejected entries" {
    const head = "preset = 'LAUNCHXL-F280049C'\n";
    try expectRejected(head ++ "[gpio]\nGPIO8 = 1\n[lockstep]\ninputs = ['gpio.GPIO8']\n", 5, "lockstep.inputs: GPIO8 already has a source");
    try expectRejected(head ++ "[analog]\nA2 = 1000\n[lockstep]\ninputs = ['analog.A2']\n", 5, "lockstep.inputs: pin A2/B6 already has a stimulus in [analog]");
    try expectRejected(head ++ "[lockstep]\ninputs = ['gpio.GPIO8', 'gpio.GPIO8']\n", 3, "lockstep.inputs: 'gpio.GPIO8' listed twice");
    try expectRejected(head ++ "[lockstep]\ninputs = ['dac.DACA']\n", 3, "lockstep.inputs: 'dac.DACA' is not an input (gpio.GPIO<n> or analog.<pin>, e.g. analog.A2)");
    try expectRejected(head ++ "[lockstep]\ninputs = ['analog.Q9']\n", 3, "analog.Q9: not an analog pin (ADC channel names such as A0 to A15, ADCs: ADCA, ADCB, ADCC)");
    try expectRejected(head ++ "[lockstep]\noutputs = ['epwm1']\n", 3, "lockstep.outputs: 'epwm1' is not a traced signal (<scope>.<name>, e.g. epwm1.A)");
    try expectRejected(head ++ "[lockstep]\ninputs = ['analog.A2']\nsample_stops = ['analog.A3']\n", 4, "lockstep.sample_stops: 'analog.A3' is not an analog input of the master (list it in inputs)");
    try expectRejected(head ++ "[lockstep]\ninputs = ['gpio.GPIO8']\nsample_stops = ['gpio.GPIO8']\n", 4, "lockstep.sample_stops: 'gpio.GPIO8' is not an analog input of the master (list it in inputs)");
    try expectRejected(head ++ "[lockstep]\noutputs = 3\n", 3, "lockstep.outputs: expected an array of names");
    try expectRejected(head ++ "[lockstep]\noutput = []\n", 3, "lockstep: unknown key 'output'");
}

test "pin taps" {
    var diag: Diagnostic = .{};
    const head = "preset = 'LAUNCHXL-F280049C'\n";
    const registry: models.Registry = .{ .native = models.native, .plugins = test_registry.plugins };
    const board = try Board.load(testing.allocator, head ++
        "[[participant]]\nbus = 'gpio'\npins = ['GPIO1', 'GPIO20']\nmodel = 'edges'\nrole = 'tap'\n" ++
        "[[participant]]\nbus = 'gpio.GPIO7'\nmodel = 'edges'\nrole = 'tap'\n", registry, &diag);
    defer board.destroy();
    const entries = board.taps.entries.items;
    try testing.expectEqual(3, entries.len);
    try testing.expectEqualStrings("GPIO1", entries[0].name);
    try testing.expectEqualStrings("GPIO20", entries[1].name);
    // One instance for the pins of an entry.
    try testing.expectEqual(entries[0].tap.ptr, entries[1].tap.ptr);
    try testing.expect(entries[1].tap.ptr != entries[2].tap.ptr);
    try testing.expectEqualStrings("gpio", entries[2].scope);
    try testing.expectEqualStrings("GPIO7", entries[2].name);
    try testing.expectEqual(2, board.participant_count);
}

test "rejected pin taps" {
    const head = "preset = 'LAUNCHXL-F280049C'\n";
    const tap = "[[participant]]\nmodel = 'edges'\nrole = 'tap'\n";
    try expectRejected(head ++ "[[participant]]\nbus = 'gpio'\nmodel = 'high'\nrole = 'tap'\npins = ['GPIO1']\n", 2, "model 'high' cannot tap GPIO pins");
    try expectRejected(head ++ tap ++ "bus = 'gpio'\n", 2, "participant: missing 'pins' for a tap on 'gpio'");
    try expectRejected(head ++ tap ++ "bus = 'gpio'\npins = 'GPIO1'\n", 6, "participant.pins: expected an array of pin names");
    try expectRejected(head ++ tap ++ "bus = 'gpio'\npins = []\n", 6, "participant.pins: no pin");
    try expectRejected(head ++ tap ++ "bus = 'gpio'\npins = [1]\n", 6, "participant.pins: expected pin names (\"GPIO12\")");
    try expectRejected(head ++ tap ++ "bus = 'gpio'\npins = ['LED']\n", 6, "participant.pins.LED: not a GPIO pin (GPIO<n>, e.g. GPIO12)");
    try expectRejected(head ++ tap ++ "bus = 'gpio'\npins = ['GPIO900']\n", 6, "participant.pins.GPIO900: not a GPIO pin (GPIO<n>, e.g. GPIO12)");
    try expectRejected(head ++ tap ++ "bus = 'gpio'\npins = ['GPIO1', 'GPIO1']\n", 5, "participant.pins: GPIO1 listed twice");
    try expectRejected(head ++ tap ++ "bus = 'gpio.GPIO1'\npins = ['GPIO1']\n", 6, "participant.pins: not with a pin in 'bus' (use bus = \"gpio\")");
    try expectRejected(head ++ "[[participant]]\nbus = 'gpio'\nmodel = 'high'\n", 3, "participant.bus: 'gpio' needs role 'tap'; an input is on one pin (gpio.GPIO<n>)");
    try expectRejected(head ++ "[[participant]]\nbus = 'gpio.GPIO1'\nmodel = 'high'\npins = ['GPIO1']\n", 5, "participant.pins: only for taps");
    try expectRejected(head ++ "[[participant]]\nbus = 'i2c.I2CA'\nmodel = 'counter'\nrole = 'tap'\npins = ['GPIO1']\n", 6, "participant.pins: only for taps on pins and analog outputs");
}

test "otp overrides" {
    var diag: toml.Diagnostic = .{};
    const board = try Board.load(testing.allocator, "preset = 'LAUNCHXL-F280049C'\n[otp]\nkey = 0\nadcb_offset = 0x1234\nadcc_inl3 = 0xAABBCCDD\n", .{ .native = models.native, .plugins = &.{} }, &diag);
    defer board.destroy();
    try testing.expectEqual(0, board.otp.key.?);
    try testing.expectEqual(0x1234, board.otp.offset[1].?);
    try testing.expectEqual(null, board.otp.offset[0]);
    try testing.expectEqual(0xAABBCCDD, board.otp.inl3[2].?);
    try expectRejected("preset = 'LAUNCHXL-F280049C'\n[otp]\nadca_offset = 70000\n", 3, "otp.adca_offset: out of range (0 to 65535)");
    try expectRejected("preset = 'LAUNCHXL-F280049C'\n[otp]\nfoo = 1\n", 3, "otp: unknown key 'foo'");
}

test "identity overrides" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator, "preset = 'LAUNCHXL-F280049C'\n[identity]\npackage = 'lqfp64'\nqualification = 'TMX'\nrevision = 4\nuid = 0x1234\n", .{ .native = models.native, .plugins = &.{} }, &diag);
    defer board.destroy();
    try testing.expectEqual(2, board.identity.package.?);
    try testing.expectEqual(.tmx, board.identity.qualification.?);
    try testing.expectEqual(4, board.identity.revid.?);
    try testing.expectEqual(0x1234, board.identity.uid.?);
    try expectRejected("preset = 'LAUNCHXL-F280049C'\n[identity]\npackage = 'DIP8'\n", 3, "identity.package: unknown package 'DIP8' (packages: VQFN56, LQFP64-Q100, LQFP64, LQFP100)");
    try expectRejected("preset = 'LAUNCHXL-F280049C'\n[identity]\nqualification = 'X'\n", 3, "identity.qualification: expected TMX, TMP or TMS, got 'X'");
}

test "scripted CAN nodes" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F28P65X"
        \\[[can]]
        \\bus = "MCANA"
        \\script = "keep.log"
        \\repeat = "10ms"
        \\offset = "5ms"
        \\log = "rx.log"
        \\[[can]]
        \\bus = "can.MCANA"
        \\bit_rate = 250_000
        \\script = "keep.log"
        \\timing = "relative"
        \\interface = "can0"
    , test_registry, &diag);
    defer board.destroy();
    try testing.expectEqual(2, board.can_nodes.len);
    try testing.expectEqualStrings("MCANA", board.can_nodes[0].bus);
    // The rate belongs to the bus, whichever node sets it.
    try testing.expectEqual(250_000, board.canBitRate("MCANA"));
    try testing.expectEqual(default_can_bit_rate, board.canBitRate("MCANB"));
    try testing.expectEqualStrings("rx.log", board.can_nodes[0].log_path.?);
    try testing.expectEqual(null, board.can_nodes[1].log_path);
    const first = board.can_nodes[0].scripted.?;
    try testing.expectEqual(10_000_000_000, first.period_ps);
    try testing.expectEqual(6_000_000_000, first.nextFramePs());
    try testing.expectEqual(0, board.can_nodes[1].scripted.?.nextFramePs());
    try testing.expect(!first.record);
}

test "scripted CAN nodes: rejected entries" {
    const head = "preset = 'LAUNCHXL-F28P65X'\n[[can]]\n";
    try expectRejected(head ++ "script = 'keep.log'\n", 2, "can: missing 'bus'");
    try expectRejected(head ++ "bus = 'MCANA'\n", 2, "can: missing 'script'");
    try expectRejected(head ++ "bus = 'MCANZ'\nscript = 'keep.log'\n", 3, "can.bus: unknown CAN module 'MCANZ' (CAN modules: MCANA, MCANB, CANA)");
    try expectRejected(head ++ "bus = 'MCANA'\nscript = 'nothing.log'\n", 4, "can.script: nothing.log: FileNotFound");
    try expectRejected(head ++ "bus = 'MCANA'\nscript = 'bad.log'\n", 4, "can.script: bad.log, line 2: InvalidFrame");
    try expectRejected(head ++ "bus = 'MCANA'\nscript = 'keep.log'\nrepeat = '1ms'\n", 5, "can.repeat: the period must exceed the time from the first frame of keep.log to the last");
    try expectRejected(head ++ "bus = 'MCANA'\nscript = 'keep.log'\nrepeat = '0s'\n", 5, "can.repeat: the period must be positive");
    try expectRejected(head ++ "bus = 'MCANA'\nscript = 'keep.log'\ntiming = 'later'\n", 5, "can.timing: unknown timing 'later' (absolute, relative)");
    try expectRejected(head ++ "bus = 'MCANA'\nscript = 'keep.log'\nbit_rate = 0\n", 5, "can.bit_rate: must be positive");
    try expectRejected(
        head ++ "bus = 'MCANA'\nbit_rate = 500_000\nscript = 'keep.log'\n[[can]]\nbus = 'MCANA'\nbit_rate = 250_000\nscript = 'keep.log'\n",
        8,
        "can.bit_rate: 250000 differs from 500000, set by another node of MCANA",
    );
}

test "lockstep CAN buses" {
    var diag: Diagnostic = .{};
    const board = try Board.load(testing.allocator,
        \\preset = "LAUNCHXL-F28P65X"
        \\[lockstep]
        \\can = ["MCANA", "can.CANA"]
    , test_registry, &diag);
    defer board.destroy();
    try testing.expectEqual(2, board.lockstep.can.len);
    try testing.expectEqualStrings("MCANA", board.lockstep.can[0].name);
    try testing.expectEqualStrings("CANA", board.lockstep.can[1].name);
    try expectRejected("preset = 'LAUNCHXL-F28P65X'\n[lockstep]\ncan = ['MCANZ']\n", 3, "lockstep.can: unknown CAN module 'MCANZ' (CAN modules: MCANA, MCANB, CANA)");
    try expectRejected("preset = 'LAUNCHXL-F28P65X'\n[lockstep]\ncan = ['MCANA', 'can.MCANA']\n", 3, "lockstep.can: 'can.MCANA' listed twice");
}
