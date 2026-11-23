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
const analog_start_volts = "1.65";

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

    const bindings = try probeBindings(io, arena, emulators.items[0].path, firmware.?, board.?, extra_args.items);

    var files: std.ArrayList(File) = .empty;
    try files.append(arena, .{ .path = "modelDescription.xml", .data = try modelDescription(arena, identifier, bindings, firmware_bytes, board_bytes) });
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
    var args_text: std.ArrayList(u8) = .empty;
    try args_text.appendSlice(arena, "{resources}/firmware.out\n--board\n{resources}/board.toml\n");
    for (extra_args.items) |argument| try args_text.print(arena, "{s}\n", .{argument});
    try files.append(arena, .{ .path = "resources/c2k_fmu.args", .data = args_text.items });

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
fn probeBindings(io: Io, arena: std.mem.Allocator, emulator: []const u8, firmware: []const u8, board: []const u8, extra: []const []const u8) !Bindings {
    const socket_path = try std.fmt.allocPrint(arena, "/tmp/c2k-fmu-pack-{d}.sock", .{std.os.linux.getpid()});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ emulator, firmware, "--board", board });
    try argv.appendSlice(arena, extra);
    try argv.appendSlice(arena, &.{ "--lockstep", try std.fmt.allocPrint(arena, "unix:{s}", .{socket_path}), "--lockstep_timeout", "0s" });
    var child = try std.process.spawn(io, .{ .argv = argv.items, .stdin = .ignore, .stdout = .ignore, .stderr = .inherit });
    var waited_ms: u64 = 0;
    const stream = while (true) {
        if (lockstep.transport.connect(io, .{ .unix = socket_path })) |stream| break stream else |_| {
            if (waited_ms > 20_000) {
                child.kill(io);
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

fn modelDescription(arena: std.mem.Allocator, identifier: []const u8, bindings: Bindings, firmware: []const u8, board: []const u8) ![]const u8 {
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
        \\    <Unit name="s"><BaseUnit s="1"/></Unit>
        \\  </UnitDefinitions>
        \\  <DefaultExperiment startTime="0"/>
        \\  <ModelVariables>
        \\    <Float64 name="time" valueReference="{[time]d}" causality="independent" variability="continuous" unit="s" description="Simulation time"/>
        \\
    , .{ .id = identifier, .token = token, .time = time_reference });

    for (bindings.inputs, 0..) |binding, number| switch (binding.kind) {
        .gpio => try xml.print(arena, "    <Boolean name=\"{s}\" valueReference=\"{d}\" causality=\"input\" start=\"false\" description=\"Pin level\"/>\n", .{ binding.name, number }),
        .analog => try xml.print(arena, "    <Float64 name=\"{s}\" valueReference=\"{d}\" causality=\"input\" start=\"{s}\" unit=\"V\" description=\"Pin voltage\"/>\n", .{ binding.name, number, analog_start_volts }),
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
