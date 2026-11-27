//! Packs the emulator as an FMI 3 co-simulation FMU: asks the emulator for the
//! bindings of the board file (the `[lockstep]` inputs and outputs), writes the
//! model description from them and zips it with the binaries and the firmware.
//!
//! ```
//! fmu_pack --output model.fmu --model-identifier c2k_fmu \
//!     --library x86_64-linux=zig-out/lib/libc2k_fmu.so \
//!     --emulator x86_64-linux=zig-out/bin/c2kemu \
//!     --firmware fw.out --board board.toml [--emulator-arg <arg>]...
//! ```
//!
//! The bindings are read by running the first `--emulator` (so it must
//! run on the machine that packs). Variables are numbered like `Layout` in
//! `src/fmu/fmi3.zig`.
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const emu = @import("c2kemu");

const Io = std.Io;
const lockstep = emu.lockstep;

/// Same numbering as `Layout` in `src/fmu/fmi3.zig`.
const output_base: u32 = 1000;
const clock_base: u32 = 2000;
/// The independent variable, never read.
const time_reference: u32 = 4000;
/// Mid-scale of an ADC pin, the value an analog input starts at.
const analog_start_volts = 1.65;

/// Conditioning of an analog input (`[analog_scale]`): the FMU variable is in
/// the unit of the quantity.
const InputScale = struct {
    pin: []const u8,
    unit: []const u8,
    /// Value of the quantity that puts the pin at mid-scale.
    start: f64,
};

/// File of one platform.
const Binary = struct {
    platform: []const u8,
    path: []const u8,
};

const File = struct {
    path: []const u8,
    data: []const u8,
    executable: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);

    var output: ?[]const u8 = null;
    var identifier: []const u8 = "c2k_fmu";
    var firmware: ?[]const u8 = null;
    var board: ?[]const u8 = null;
    var libraries: std.ArrayList(Binary) = .empty;
    var emulators: std.ArrayList(Binary) = .empty;
    var extra_args: std.ArrayList([]const u8) = .empty;
    var index: usize = 1;
    while (index < argv.len) : (index += 2) {
        if (index + 1 >= argv.len) return usage("missing value after {s}", .{argv[index]});
        const option = argv[index];
        const value = argv[index + 1];
        if (std.mem.eql(u8, option, "--output")) {
            output = value;
        } else if (std.mem.eql(u8, option, "--model-identifier")) {
            identifier = value;
        } else if (std.mem.eql(u8, option, "--firmware")) {
            firmware = value;
        } else if (std.mem.eql(u8, option, "--board")) {
            board = value;
        } else if (std.mem.eql(u8, option, "--emulator-arg")) {
            try extra_args.append(arena, value);
        } else if (std.mem.eql(u8, option, "--library") or std.mem.eql(u8, option, "--emulator")) {
            const equals = std.mem.indexOfScalar(u8, value, '=') orelse return usage("{s} expects platform=path", .{option});
            const slot: *std.ArrayList(Binary) = if (std.mem.eql(u8, option, "--library")) &libraries else &emulators;
            try slot.append(arena, .{ .platform = value[0..equals], .path = value[equals + 1 ..] });
        } else return usage("unknown option {s}", .{option});
    }
    if (output == null or firmware == null or board == null or libraries.items.len == 0 or libraries.items.len != emulators.items.len) {
        return usage("--output, --firmware, --board and one --library and --emulator per platform are required", .{});
    }

    const firmware_bytes = try Io.Dir.cwd().readFileAlloc(io, firmware.?, arena, .limited(256 << 20));
    const board_bytes = try Io.Dir.cwd().readFileAlloc(io, board.?, arena, .limited(1 << 20));

    var failure: []const u8 = "";
    const bindings = probeBindings(io, arena, emulators.items[0].path, firmware.?, board.?, extra_args.items, &failure) catch |err| {
        std.debug.print("fmu_pack: {s}", .{failure});
        return err;
    };

    var files: std.ArrayList(File) = .empty;
    try files.append(arena, .{ .path = "modelDescription.xml", .data = try modelDescription(arena, identifier, bindings, try inputScales(arena, board_bytes), firmware_bytes, board_bytes) });
    for (libraries.items) |library| {
        const emulator = for (emulators.items) |candidate| {
            if (std.mem.eql(u8, candidate.platform, library.platform)) break candidate;
        } else return usage("no --emulator for {s}", .{library.platform});
        const library_name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ identifier, libraryExtension(library.platform) });
        const emulator_name = if (std.mem.indexOf(u8, library.platform, "windows") != null) "c2kemu.exe" else "c2kemu";
        try files.append(arena, .{
            .path = try std.fmt.allocPrint(arena, "binaries/{s}/{s}", .{ library.platform, library_name }),
            .data = try Io.Dir.cwd().readFileAlloc(io, library.path, arena, .limited(256 << 20)),
        });
        try files.append(arena, .{
            .path = try std.fmt.allocPrint(arena, "binaries/{s}/{s}", .{ library.platform, emulator_name }),
            .data = try Io.Dir.cwd().readFileAlloc(io, emulator.path, arena, .limited(256 << 20)),
            .executable = true,
        });
    }
    try files.append(arena, .{ .path = "resources/firmware.out", .data = firmware_bytes });
    try files.append(arena, .{ .path = "resources/board.toml", .data = board_bytes });
    try files.append(arena, .{ .path = "resources/c2k_fmu.args", .data = try argumentsText(arena, extra_args.items) });

    try writeZip(io, arena, output.?, files.items);
}

fn usage(comptime format: []const u8, args: anytype) error{Usage} {
    std.debug.print("fmu_pack: " ++ format ++ "\n", args);
    return error.Usage;
}

fn libraryExtension(platform: []const u8) []const u8 {
    if (std.mem.indexOf(u8, platform, "windows") != null) return "dll";
    if (std.mem.indexOf(u8, platform, "darwin") != null) return "dylib";
    return "so";
}

const Bindings = struct {
    inputs: []const lockstep.protocol.InputBinding,
    outputs: []const lockstep.protocol.OutputBinding,
};

/// Runs the emulator with the board file and reads the bindings it offers.
/// An emulator that exits before it listens (unknown participant model, rejected
/// option, board error) is reported with its exit status and the end of its
/// output, which `failure` receives.
fn probeBindings(io: Io, arena: std.mem.Allocator, emulator: []const u8, firmware: []const u8, board: []const u8, extra: []const []const u8, failure: *[]const u8) !Bindings {
    const socket_path = try std.fmt.allocPrint(arena, "/tmp/c2k-fmu-pack-{d}.sock", .{std.os.linux.getpid()});
    const log_path = try std.fmt.allocPrint(arena, "/tmp/c2k-fmu-pack-{d}.log", .{std.os.linux.getpid()});
    defer Io.Dir.cwd().deleteFile(io, log_path) catch {};
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ emulator, firmware, "--board", board });
    try argv.appendSlice(arena, extra);
    try argv.appendSlice(arena, &.{ "--lockstep", try std.fmt.allocPrint(arena, "unix:{s}", .{socket_path}), "--lockstep_timeout", "0s" });
    const log_file = try Io.Dir.cwd().createFile(io, log_path, .{});
    var child = std.process.spawn(io, .{ .argv = argv.items, .stdin = .ignore, .stdout = .{ .file = log_file }, .stderr = .{ .file = log_file } }) catch |err| {
        log_file.close(io);
        failure.* = try std.fmt.allocPrint(arena, "cannot start {s} ({t})\n", .{ emulator, err });
        return err;
    };
    log_file.close(io);
    var waited_ms: u64 = 0;
    const stream = while (true) {
        if (lockstep.transport.connect(io, .{ .unix = socket_path })) |stream| break stream else |_| {
            var status: i32 = 0;
            if (std.os.linux.wait4(child.id.?, &status, std.os.linux.W.NOHANG, null) == child.id.?) {
                // Reaped here: nothing is left for `wait` or `kill`.
                child.id = null;
                failure.* = try std.fmt.allocPrint(arena, "the emulator exited before listening ({s}); its command line was:\n  {s}\n{s}", .{
                    try describeStatus(arena, @bitCast(status)),
                    try std.mem.join(arena, " ", argv.items),
                    try outputTail(io, arena, log_path),
                });
                return error.EmulatorExited;
            }
            if (waited_ms > 20_000) {
                child.kill(io);
                failure.* = try std.fmt.allocPrint(arena, "the emulator does not listen after 20 s\n{s}", .{try outputTail(io, arena, log_path)});
                return error.NoEmulator;
            }
            try io.sleep(.fromMilliseconds(10), .awake);
            waited_ms += 10;
        }
    };
    var link: lockstep.transport.StreamLink = undefined;
    link.init(io, stream);
    defer link.close();
    var client = try lockstep.client.Client.init(arena, link.link());
    client.bye();
    _ = child.wait(io) catch {};
    return .{ .inputs = client.inputs, .outputs = client.outputs };
}

/// Exit code or terminating signal of a child, from its wait status.
fn describeStatus(arena: std.mem.Allocator, status: u32) ![]const u8 {
    if (std.os.linux.W.IFEXITED(status)) return std.fmt.allocPrint(arena, "exit status {d}", .{std.os.linux.W.EXITSTATUS(status)});
    if (std.os.linux.W.IFSIGNALED(status)) return std.fmt.allocPrint(arena, "signal {d}", .{std.os.linux.W.TERMSIG(status)});
    return std.fmt.allocPrint(arena, "wait status {d}", .{status});
}

/// Last lines of the file, each indented, or nothing when it is empty.
fn outputTail(io: Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch return "";
    var lines: std.ArrayList([]const u8) = .empty;
    var iterator = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (iterator.next()) |line| try lines.append(arena, line);
    var tail: std.ArrayList(u8) = .empty;
    for (lines.items[lines.items.len -| output_tail_lines ..]) |line| {
        if (line.len > 0) try tail.print(arena, "  | {s}\n", .{line});
    }
    return tail.items;
}

const output_tail_lines = 8;

/// Text of `c2k_fmu.args`: the emulator command line, one argument per line.
fn argumentsText(arena: std.mem.Allocator, extra: []const []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "{resources}/firmware.out\n--board\n{resources}/board.toml\n");
    for (extra) |argument| try text.print(arena, "{s}\n", .{argument});
    return text.items;
}

/// Scales of the board file's `[analog_scale]` section, by pin name.
fn inputScales(arena: std.mem.Allocator, board: []const u8) ![]const InputScale {
    var diag: emu.board.Diagnostic = .{};
    const root = emu.board.toml.parse(arena, board, &diag) catch |err| {
        std.debug.print("fmu_pack: board file: {f}\n", .{diag});
        return err;
    };
    const section = root.get("analog_scale") orelse return &.{};
    const table = switch (section.value) {
        .table => |table| table,
        else => return &.{},
    };
    var scales: std.ArrayList(InputScale) = .empty;
    for (table.entries.items) |entry| {
        const sub = switch (entry.value) {
            .table => |sub| sub,
            else => continue,
        };
        const scale = emu.board.Board.parseScale(arena, sub, entry.key, &diag) catch |err| {
            std.debug.print("fmu_pack: board file: {f}\n", .{diag});
            return err;
        };
        try scales.append(arena, .{ .pin = entry.key, .unit = scale.unit, .start = (analog_start_volts - scale.offset) / scale.gain });
    }
    return scales.items;
}

/// Scale of the input `name` (`analog.A2`), null for a pin without one.
fn scaleOf(scales: []const InputScale, name: []const u8) ?InputScale {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return null;
    for (scales) |scale| {
        if (std.ascii.eqlIgnoreCase(scale.pin, name[dot + 1 ..])) return scale;
    }
    return null;
}

fn modelDescription(arena: std.mem.Allocator, identifier: []const u8, bindings: Bindings, scales: []const InputScale, firmware: []const u8, board: []const u8) ![]const u8 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(firmware);
    hasher.update(board);
    const token = hasher.final();

    var xml: std.ArrayList(u8) = .empty;
    try xml.print(arena,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<fmiModelDescription fmiVersion="3.0" modelName="{[id]s}" instantiationToken="c2k-{[token]x:0>16}" description="Emulated C2000 device in lockstep with the FMI master" generationTool="c2kemu fmu_pack">
        \\  <CoSimulation modelIdentifier="{[id]s}" needsExecutionTool="false" canBeInstantiatedOnlyOncePerProcess="false" canGetAndSetFMUState="false" canSerializeFMUState="false" canHandleVariableCommunicationStepSize="true" providesIntermediateUpdate="false" mightReturnEarlyFromDoStep="true" canReturnEarlyAfterIntermediateUpdate="false" hasEventMode="true"/>
        \\  <UnitDefinitions>
        \\    <Unit name="V"><BaseUnit kg="1" m="2" s="-3" A="-1"/></Unit>
        \\    <Unit name="A"><BaseUnit A="1"/></Unit>
        \\    <Unit name="s"><BaseUnit s="1"/></Unit>
        \\  </UnitDefinitions>
        \\  <DefaultExperiment startTime="0"/>
        \\  <ModelVariables>
        \\    <Float64 name="time" valueReference="{[time]d}" causality="independent" variability="continuous" unit="s" description="Simulation time"/>
        \\
    , .{ .id = identifier, .token = token, .time = time_reference });

    for (bindings.inputs, 0..) |binding, number| switch (binding.kind) {
        .gpio => try xml.print(arena, "    <Boolean name=\"{s}\" valueReference=\"{d}\" causality=\"input\" start=\"false\" description=\"Pin level\"/>\n", .{ binding.name, number }),
        .analog => if (scaleOf(scales, binding.name)) |scale| {
            try xml.print(arena, "    <Float64 name=\"{s}\" valueReference=\"{d}\" causality=\"input\" start=\"{d}\" unit=\"{s}\" description=\"Quantity behind the pin, in {s}\"/>\n", .{ binding.name, number, scale.start, scale.unit, scale.unit });
        } else try xml.print(arena, "    <Float64 name=\"{s}\" valueReference=\"{d}\" causality=\"input\" start=\"{d}\" unit=\"V\" description=\"Pin voltage\"/>\n", .{ binding.name, number, analog_start_volts }),
    };
    for (bindings.outputs, 0..) |binding, number| switch (binding.kind) {
        .wire => {
            if (binding.width != 1) {
                std.debug.print("fmu_pack: output {s} is {d} bits wide: only 1-bit signals and real signals are supported\n", .{ binding.name, binding.width });
                return error.UnsupportedOutput;
            }
            try xml.print(arena, "    <Boolean name=\"{s}\" valueReference=\"{d}\" causality=\"output\" variability=\"discrete\" description=\"Level at the end of the step\"/>\n", .{ binding.name, output_base + number });
        },
        .real => try xml.print(arena, "    <Float64 name=\"{s}\" valueReference=\"{d}\" causality=\"output\" variability=\"continuous\" unit=\"V\" description=\"Last value of the step\"/>\n", .{ binding.name, output_base + number }),
    };
    for (bindings.outputs, 0..) |binding, number| if (binding.kind == .wire) {
        try xml.print(arena, "    <Clock name=\"{s}.edge\" valueReference=\"{d}\" causality=\"output\" intervalVariability=\"triggered\" supportsFraction=\"true\" resolution=\"1000000000000\" description=\"Ticks at each edge of {s}\"/>\n", .{ binding.name, clock_base + number, binding.name });
    };
    try xml.appendSlice(arena, "  </ModelVariables>\n  <ModelStructure>\n");
    for (bindings.outputs, 0..) |binding, number| {
        try xml.print(arena, "    <Output valueReference=\"{d}\" dependencies=\"\"/>\n", .{output_base + number});
        if (binding.kind == .wire) try xml.print(arena, "    <Output valueReference=\"{d}\" dependencies=\"\"/>\n", .{clock_base + number});
    }
    // Outputs have no start value: the device computes them.
    for (bindings.outputs, 0..) |binding, number| {
        try xml.print(arena, "    <InitialUnknown valueReference=\"{d}\" dependencies=\"\"/>\n", .{output_base + number});
        if (binding.kind == .wire) try xml.print(arena, "    <InitialUnknown valueReference=\"{d}\" dependencies=\"\"/>\n", .{clock_base + number});
    }
    try xml.appendSlice(arena, "  </ModelStructure>\n</fmiModelDescription>\n");
    return xml.items;
}

/// Writes a zip of stored (uncompressed) entries.
fn writeZip(io: Io, arena: std.mem.Allocator, path: []const u8, files: []const File) !void {
    var zip: std.ArrayList(u8) = .empty;
    var directory: std.ArrayList(u8) = .empty;
    // 1980-01-01 00:00: archives are reproducible.
    const dos_time: u16 = 0;
    const dos_date: u16 = (0 << 9) | (1 << 5) | 1;
    for (files) |file| {
        const crc = std.hash.Crc32.hash(file.data);
        const offset: u32 = @intCast(zip.items.len);
        const size: u32 = @intCast(file.data.len);
        const name_length: u16 = @intCast(file.path.len);
        try putInts(&zip, arena, .{ @as(u32, 0x04034b50), @as(u16, 20), @as(u16, 0), @as(u16, 0), dos_time, dos_date, crc, size, size, name_length, @as(u16, 0) });
        try zip.appendSlice(arena, file.path);
        try zip.appendSlice(arena, file.data);
        // Version made by: Unix, so that the attributes carry the mode.
        const mode: u32 = if (file.executable) 0o100755 else 0o100644;
        try putInts(&directory, arena, .{ @as(u32, 0x02014b50), @as(u16, 3 << 8 | 20), @as(u16, 20), @as(u16, 0), @as(u16, 0), dos_time, dos_date, crc, size, size, name_length, @as(u16, 0), @as(u16, 0), @as(u16, 0), @as(u16, 0), mode << 16, offset });
        try directory.appendSlice(arena, file.path);
    }
    const directory_offset: u32 = @intCast(zip.items.len);
    try zip.appendSlice(arena, directory.items);
    const count: u16 = @intCast(files.len);
    try putInts(&zip, arena, .{ @as(u32, 0x06054b50), @as(u16, 0), @as(u16, 0), count, count, @as(u32, @intCast(directory.items.len)), directory_offset, @as(u16, 0) });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = zip.items });
}

/// Appends the fields little endian.
fn putInts(list: *std.ArrayList(u8), arena: std.mem.Allocator, fields: anytype) !void {
    inline for (fields) |field| {
        var bytes: [@sizeOf(@TypeOf(field))]u8 = undefined;
        std.mem.writeInt(@TypeOf(field), &bytes, field, .little);
        try list.appendSlice(arena, &bytes);
    }
}

test "argumentsText appends the extra arguments after the board" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text = try argumentsText(arena_state.allocator(), &.{ "--boot", "app" });
    try std.testing.expectEqualStrings("{resources}/firmware.out\n--board\n{resources}/board.toml\n--boot\napp\n", text);
}

test "probe of an emulator that exits names the status" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var failure: []const u8 = "";
    try std.testing.expectError(error.EmulatorExited, probeBindings(std.testing.io, arena_state.allocator(), "/bin/false", "fw.out", "board.toml", &.{}, &failure));
    try std.testing.expect(std.mem.indexOf(u8, failure, "exit status 1") != null);
}
