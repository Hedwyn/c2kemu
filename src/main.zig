//! Command-line entry point: loads a C28x executable into the memory of the
//! emulated device (F28P65x CPU1 unless the board file names another), along
//! with other program images (ELF, COFF or Intel hex, `--load`) and the flash
//! content saved by a previous run (`--flash_image`, saved again at the end),
//! prints its sections and global symbols, then runs it from its entry point
//! (the device's flash entry for flash images, as after a device reset, or the
//! image's own entry point, as after a debugger load or a bootloader jump) until a cycle budget or emulated time limit
//! is spent, an `ESTOP0`/`ESTOP1` is hit, optionally a given symbol is reached, or Ctrl-C
//! is pressed (exports are then finalized). Device resets (watchdog, simulated
//! resets) restart execution from that entry point without stopping the run.
//! GPIO pin changes can be printed as they happen, with their cycle count and
//! emulated time, and exported (`--export`, e.g. to a VCD file) along with
//! internal signals (SYSCLK, watchdog counter, CPU timer flags, resets, run
//! state, markers on symbols), to a file or streamed live to a viewer. A board
//! file (`--board`) describes the device and the hardware around it:
//! crystal frequency, external resets, parts on the virtual buses, native
//! models or plugins compiled into the executable (`--list_plugins`). Virtual
//! bus traffic can be printed as a transaction log (`--log_bus`); bus activity
//! signals are exported along with the other signals. CAN modules (MCAN,
//! DCAN) can be bridged to host CAN interfaces (`--can MCANA:vcan0`); the run
//! is then paced to real time. A debugger can drive the run over the Debug
//! Adapter Protocol (`--dap`): it then launches the program itself, or
//! attaches to the run of the command line. An observable run
//! (`--observable`) starts at once, as without a debugger, and lets debuggers
//! and the UI attach to it and detach from it while it goes on; `--ui` also
//! opens the UI on it.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const easycli = @import("parser");
const emu = @import("c2kemu");
const plugin_registry = @import("plugin_registry");

// Keeps the debug messages of dependencies (host CAN interfaces) out of the
// text output of debug builds.
pub const std_options: std.Options = .{ .log_level = .info };

/// The run is split in chunks of this many cycles; trace output is written
/// between chunks (5 ms of emulated time at 200 MHz).
const slice_cycles: u64 = 1_000_000;

/// Slices of runs paced to real time (`accurate` mode), between host CAN
/// interface polls, without `--real_time_resolution`. In emulated time:
/// SYSCLK goes from 10 MHz out of reset to 200 MHz.
const default_paced_slice_ps: u64 = 100_000_000;

/// Longest wait for a lockstep grant without `--lockstep_timeout`.
const default_lockstep_timeout_ns: u64 = 10_000_000_000;

/// Signals exported to VCD without `--vcd_signals`: pins, and markers, which
/// only exist when requested.
const default_vcd_signals = [_][]const u8{ "gpio.*", "marker.*" };

const Args = struct {
    program: ?[]const u8 = null,
};

const Options = struct {
    max_cycles: ?u64 = null,
    max_time: ?[]const u8 = null,
    boot: ?[]const u8 = null,
    stop_at: ?[]const u8 = null,
    log_pins: bool = false,
    log_bus: ?[]const u8 = null,
    @"export": ?[]const u8 = null,
    vcd: ?[]const u8 = null,
    vcd_signals: ?[]const u8 = null,
    vcd_mark: ?[]const u8 = null,
    flush_ms: u32 = 50,
    stats: bool = false,
    board: ?[]const u8 = null,
    list_plugins: bool = false,
    can: ?[]const u8 = null,
    can_bit_rate: u32 = 500_000,
    can_late_tolerance: ?[]const u8 = null,
    load: ?[]const u8 = null,
    flash_image: ?[]const u8 = null,
    real_time_mode: ?emu.pacing.Mode = null,
    real_time_resolution: ?[]const u8 = null,
    real_time_cpu: ?[]const u8 = null,
    lockstep: ?[]const u8 = null,
    lockstep_timeout: ?[]const u8 = null,
    dap: ?[]const u8 = null,
    history: u32 = 0,
    stop_on_null_exec: bool = false,
    watch_write: ?[]const u8 = null,
    observable: bool = false,
    ui: bool = false,
    // After `ui`: short flags come from name prefixes, `ui` must take `u` first.
    ui_file: ?[]const u8 = null,
    name: ?[]const u8 = null,
};

const arg_doc = [_]easycli.ArgInfo{
    .{ .name = "program", .help = "C28x executable (.out, ELF or COFF) or Intel hex image (hex2000 --romwidth=16 --memwidth=16) to load and run; with --dap, left out when the debugger launches the program" },
};

const opt_doc = [_]easycli.OptionInfo{
    .{ .name = "max_cycles", .help = "Stops the run after this many CPU cycles, 0 for no limit (default: no limit)" },
    .{ .name = "max_time", .help = "Stops the run after this much emulated time, e.g. 10s, 250ms, 50us" },
    .{ .name = "boot", .help = "Start address: flash (device flash entry, 0x80000 on F28P65x: device reset), app (entry point of the image: debugger load, or application started by a bootloader; elf is an alias), an address (e.g. 0x88000), auto (flash when the image programs the flash entry, app otherwise) (default: auto)" },
    .{ .name = "stop_at", .help = "Stops the run when execution reaches this symbol (e.g. main)" },
    .{ .name = "log_pins", .help = "Prints GPIO pin changes as they happen" },
    .{ .name = "log_bus", .help = "Prints the transactions of the board's virtual buses, comma-separated globs (e.g. i2c.*)" },
    .{ .name = "export", .help = "Exports traced signals, <kind>:<file|->, repeatable (e.g. vcd:blink.vcd)" },
    .{ .name = "vcd", .help = "Shorthand for --export vcd:<file>" },
    .{ .name = "vcd_signals", .help = "Signals exported to VCD, comma-separated globs (default: gpio.*,marker.*)" },
    .{ .name = "vcd_mark", .help = "Symbols pulsing a marker.<symbol> signal when execution reaches them, comma-separated" },
    .{ .name = "flush_ms", .help = "Wall-clock time between writes of exports streamed to stdout or a named pipe (default: 50)" },
    .{ .name = "stats", .help = "Prints executed instructions and emulation speed at the end of the run" },
    .{ .name = "board", .help = "Board file (TOML): device, crystal frequency, external resets, parts on the virtual buses" },
    .{ .name = "ui_file", .help = "UI file (TOML): pins the UI drives, parts it draws, CAN buses it shows (needs --board; default: ui.toml next to the board file, read by runs with --dap, --observable or --ui)" },
    .{ .name = "list_plugins", .help = "Lists the plugins compiled into the emulator (zig build -Dplugin=<file>) and exits" },
    .{ .name = "load", .help = "Other program image loaded after the program, executable or Intel hex, repeatable (e.g. a bootloader)" },
    .{ .name = "flash_image", .help = "Flash/OTP content file: restored before loading program images (when it exists), saved at the end of the run" },
    .{ .name = "can", .help = "Bridges CAN modules (MCAN, DCAN) to host SocketCAN interfaces, <module>:<interface>, comma-separated (e.g. MCANA:vcan0, CANA:vcan0); the run is paced to real time unless --real_time_mode fast" },
    .{ .name = "can_bit_rate", .help = "Windows (PCAN): bit rate of the host CAN channels opened by --can, in bit/s (default: 500000); ignored on Linux, where the interface sets it" },
    .{ .name = "can_late_tolerance", .help = "Lazy and accurate modes: how long past its due time a frame sent to the host may leave before it is reported late, e.g. 1ms (default: 1ms)" },
    .{ .name = "real_time_mode", .help = "How emulated time follows the wall clock: fast (no pacing), lazy (frozen only until frames sent to the host are due), accurate (within one slice of the wall clock), lockstep (an external master grants emulated time, set by --lockstep) (default: accurate with --can, lockstep with --lockstep, fast otherwise)" },
    .{ .name = "real_time_resolution", .help = "Lazy and accurate modes: emulated time between host interface polls (and pacing points, accurate), e.g. 100us (default: 100us)" },
    .{ .name = "real_time_cpu", .help = "Lazy and accurate modes: CPU the emulation thread is pinned to, the host I/O thread running on the other cores, or none (default: the CPU it starts on)" },
    .{ .name = "lockstep", .help = "Lockstep run mode: waits for a master that owns emulated time on a TCP port of the loopback interface (e.g. 5555, 0 for a free port) or a Unix socket (unix:<path>); the master grants \"run until t\", supplies pin levels and voltages and receives what the device drives (board file [lockstep] section). No wall clock: not combined with --can" },
    .{ .name = "lockstep_timeout", .help = "Lockstep mode: longest wait for the next grant before the run stops, e.g. 10s, 0s for none (default: 10s, none with --dap)" },
    .{ .name = "history", .help = "Keeps the last N taken branches, calls, returns and interrupt entries (rounded up to a power of two), printed with the stop of the run and with any fault report (default: 0, off; the fault report then has no history)" },
    .{ .name = "stop_on_null_exec", .help = "Stops the run before the CPU executes a zero word (a call through a null pointer, a return to address 0), reporting the jump that got there; keeps a history of 64 transfers unless --history asks for more" },
    .{ .name = "watch_write", .help = "Stops the run after an instruction writes one of these words, naming the writer, e.g. 0x9000, 0x9000+4 (4 words) or a symbol, comma-separated" },
    .{ .name = "dap", .help = "Serves a debugger (Debug Adapter Protocol) on stdio or on a local TCP port (e.g. 4711); the run waits at its entry point until the debugger is configured. Without a program, the debugger launches one (launch request, options under their command-line names); with a program, it attaches to it, and on a TCP port debuggers may detach and attach again. Not combined with --stop_at nor --vcd_mark; with --observable or --ui, the port is optional (a free one)" },
    .{ .name = "observable", .help = "The run starts at once, as without a debugger, and debuggers and the UI (c2kemu-ui --attach) attach to it and detach from it while it goes on; listed for c2kemu-ui under --name. C2KEMU_OBSERVABLE=1 in the environment does the same for runs without --dap" },
    .{ .name = "ui", .help = "As --observable, and opens c2kemu-ui on the run" },
    .{ .name = "name", .help = "With --observable or --ui: name the run is listed under (default: the program's file name)" },
};

const Parser = easycli.CliParser(.{
    .args = Args,
    .opts = Options,
    .opts_info = &opt_doc,
    .args_info = &arg_doc,
    .welcome_msg = "Loads a C28x executable into emulated C2000 device memory and runs it.",
});

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    const argv = try init.minimal.args.toSlice(arena);
    // Before the option parser, which requires a program.
    for (argv[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--list_plugins")) return listPlugins(io);
    }
    const export_specs = try exportSpecs(arena, argv);
    // Text output, the option parser's included, moves to stderr when an export
    // streams to stdout, or when stdout carries a debugger's messages.
    var exports_to_stdout = false;
    for (export_specs) |spec| exports_to_stdout = exports_to_stdout or spec.target == .stdout;
    const stdout_taken = exports_to_stdout or dapOnStdio(argv);
    // Streaming (no positional writes): lag warnings come from another writer
    // on the same file, which would otherwise overwrite them.
    var out_buffer: [4096]u8 = undefined;
    var out_file_writer: Io.File.Writer = .initStreaming(if (stdout_taken) .stderr() else .stdout(), io, &out_buffer);
    const out = &out_file_writer.interface;

    var arg_it: ArgList = .{ .args = argv };
    const parsed = try Parser.runStandaloneWithOptions(io, &arg_it, if (stdout_taken) out else null);
    try out.flush();
    const params = parsed orelse return;
    const config: Config = .{
        .options = params.options,
        .image_paths = if (params.args.program) |program| try imagePaths(arena, program, argv) else &.{},
        .export_specs = export_specs,
    };
    const observable = params.options.observable or params.options.ui or try observableFromEnvironment(out, init.environ_map, params);
    if (observable) return serveAttachable(io, arena, out, init.environ_map, config, .{
        .name = params.options.name orelse "",
        .ui = params.options.ui,
    });
    if (params.options.name != null) {
        try out.print("--name names an observable run: --observable, --ui or {s}=1\n", .{observable_variable});
        try out.flush();
        return;
    }
    if (params.options.dap) |text| return serveDebugger(io, arena, out, init.environ_map, text, config);
    if (params.args.program == null) {
        try out.print("missing program (or --dap, for a debugger to launch one)\n", .{});
        try out.flush();
        return;
    }
    var failure: Failure = .{};
    var session: Session = .{ .out = out, .failure = &failure };
    runSession(io, arena, config, &session) catch |err| switch (err) {
        error.SetupFailed => {
            try out.print("{s}\n", .{failure.message()});
            try out.flush();
        },
        else => return err,
    };
}

/// What to run: from the command line, or from a debugger's `launch` request.
const Config = struct {
    options: Options,
    /// The program, then the other images (`--load`), in order.
    image_paths: []const []const u8,
    export_specs: []const emu.data_backends.Spec,
};

/// Why a run could not be set up, for the user.
const Failure = struct {
    buffer: [1024]u8 = undefined,
    len: usize = 0,

    fn fail(self: *Failure, comptime fmt: []const u8, args: anytype) error{SetupFailed} {
        var w: Io.Writer = .fixed(&self.buffer);
        w.print(fmt, args) catch {};
        self.len = w.end;
        return error.SetupFailed;
    }

    fn message(self: *const Failure) []const u8 {
        return self.buffer[0..self.len];
    }
};

/// Where a run reports to.
const Session = struct {
    /// Text output.
    out: *Io.Writer,
    failure: *Failure,
    /// Set when a debugger drives the run.
    dap: ?*emu.dap.Server = null,
    /// Standard output carries the debugger's messages.
    stdout_taken: bool = false,
    /// The debugger was told the run started (`Server.started`).
    started: bool = false,
    /// `--observable`: the run starts without a debugger, which attaches and
    /// detaches while it goes on.
    observable: bool = false,
};

/// Loads the images of `config` into the emulated device and runs them.
/// Setup problems for the user return `error.SetupFailed`, explained in
/// `session.failure`.
fn runSession(io: Io, arena: std.mem.Allocator, config: Config, session: *Session) !void {
    const options = config.options;
    const out = session.out;
    const failure = session.failure;
    const export_specs = config.export_specs;
    const max_time_ps = if (options.max_time) |text| emu.timebase.parseDuration(text) catch
        return failure.fail("invalid --max_time {s}: expected a number with a unit, s, ms, us or ns (e.g. 10s)", .{text}) else null;
    const boot: emu.loader.Boot = if (options.boot) |text| emu.loader.Boot.parse(text) orelse
        return failure.fail("invalid --boot {s}: expected auto, flash, app or an address (e.g. 0x88000)", .{text}) else .auto;
    const paced_slice_ps: u64 = if (options.real_time_resolution) |text| emu.timebase.parseDuration(text) catch 0 else default_paced_slice_ps;
    if (paced_slice_ps == 0) {
        return failure.fail("invalid --real_time_resolution {s}: expected a non-zero number with a unit, s, ms, us or ns (e.g. 100us)", .{options.real_time_resolution.?});
    }
    const late_tx_tolerance_ns: i64 = if (options.can_late_tolerance) |text| blk: {
        const ps = emu.timebase.parseDuration(text) catch
            return failure.fail("invalid --can_late_tolerance {s}: expected a number with a unit, s, ms, us or ns (e.g. 1ms)", .{text});
        break :blk @intCast(ps / 1000);
    } else emu.vbus.can_bridge.default_late_tx_tolerance_ns;
    if (session.observable) {
        if (options.stop_on_null_exec or options.watch_write != null) return failure.fail("--stop_on_null_exec and --watch_write are not available with --observable (attach a debugger and set a data watchpoint instead)", .{});
    } else if (session.dap != null) {
        if (options.stop_at != null) return failure.fail("--stop_at is not available with a debugger (set a breakpoint instead)", .{});
        if (options.vcd_mark != null) return failure.fail("--vcd_mark is not available with a debugger", .{});
        if (options.stop_on_null_exec or options.watch_write != null) return failure.fail("--stop_on_null_exec and --watch_write are not available with a debugger (set a breakpoint or a data watchpoint instead)", .{});
        if (session.stdout_taken) for (export_specs) |spec| {
            if (spec.target == .stdout) return failure.fail("exports cannot stream to stdout with --dap stdio: it carries the debugger's messages", .{});
        };
    }
    const max_cycles: ?u64 = if (options.max_cycles) |count|
        (if (count == 0) null else count)
    else
        null;
    const vcd_signals = if (options.vcd_signals) |text| try emu.data_backends.parsePatterns(arena, text) else &default_vcd_signals;
    const mark_names = if (options.vcd_mark) |text| try emu.data_backends.parsePatterns(arena, text) else &.{};

    var diag: emu.board.Diagnostic = .{};
    const plugins = emu.board.plugins.toModels(arena, plugin_registry.descriptors, emu.board.models.native, &diag) catch |err| switch (err) {
        error.InvalidInput => return failure.fail("{f}", .{diag}),
        else => return err,
    };
    var board: ?*emu.board.Board = null;
    defer if (board) |b| b.destroy();
    if (options.board) |path| {
        const source = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err|
            return failure.fail("board file {s}: {t}", .{ path, err });
        var board_files: BoardFiles = .{ .io = io };
        const models: emu.board.models.Registry = .{ .native = emu.board.models.native, .plugins = plugins, .files = board_files.files() };
        board = emu.board.Board.load(arena, source, models, &diag) catch |err| switch (err) {
            error.InvalidInput => return failure.fail("board file {s}: {f}", .{ path, diag }),
            else => return err,
        };
    }
    // UI file, loaded on the built board: the inputs are stimuli of pins, which
    // must be attached before the run starts, whether a UI attaches later or not.
    // A plain headless run does not read it.
    var ui_loaded: emu.ui_file.Loaded = .{};
    if (options.ui_file != null and board == null) return failure.fail("--ui_file needs --board", .{});
    if (options.ui_file != null and options.lockstep != null) return failure.fail("--ui_file is not available with --lockstep: the master drives the pins and the CAN buses", .{});
    if (board) |b| if (options.lockstep == null and (options.ui_file != null or session.dap != null)) {
        const explicit = options.ui_file != null;
        const path = options.ui_file orelse try std.fs.path.join(arena, &.{ std.fs.path.dirname(options.board.?) orelse "", emu.ui_file.default_name });
        if (Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20))) |source| {
            var board_files: BoardFiles = .{ .io = io };
            ui_loaded = emu.ui_file.load(b, source, board_files.files(), &diag) catch |err| switch (err) {
                error.InvalidInput => return failure.fail("ui file {s}: {f}", .{ path, diag }),
                else => return err,
            };
        } else |err| switch (err) {
            error.FileNotFound => if (explicit) return failure.fail("--ui_file {s}: {t}", .{ path, err }),
            else => return failure.fail("ui file {s}: {t}", .{ path, err }),
        }
    };

    // The program, then each `--load`, in order.
    const image_paths = config.image_paths;
    const images = try arena.alloc(emu.loader.Image, image_paths.len);
    for (images, image_paths) |*image, path| {
        const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20)) catch |err|
            return failure.fail("{s}: {t}", .{ path, err });
        var hex_diag: emu.ihex.Diagnostic = .{};
        image.* = emu.loader.Image.parse(arena, path, bytes, &hex_diag) catch |err| {
            if (hex_diag.line != 0) return failure.fail("{s}: not a C28x executable nor an Intel hex image ({t}, line {d})", .{ path, err, hex_diag.line });
            return failure.fail("{s}: not a C28x executable nor an Intel hex image ({t})", .{ path, err });
        };
    }
    // Symbols (--stop_at, --vcd_mark, hooked functions) come from the first executable (ELF, COFF).
    const elf: emu.elf.Elf = for (images) |image| {
        if (image.elf) |elf| break elf;
    } else .{ .entry = 0, .sections = &.{}, .segments = &.{}, .symbols = &.{} };
    const device = if (board) |b| b.device else emu.device.default;
    var mem = try emu.memory.Memory.init(arena, device.regions);
    var periph: emu.peripherals.Peripherals = .{};
    try periph.attach(&mem, arena, &device.peripherals);
    periph.clocks.xtal_hz = emu.board.presetByName(device.default_preset).?.xtal_hz;
    if (device.ti_otp) |layout| emu.ti_otp.program(&mem, layout, (if (board) |b| b.otp else emu.ti_otp.Overrides{}).apply(.factory(layout))) catch |err|
        return failure.fail("{s}: TI OTP layout does not fit the device memory map ({t}, access at 0x{x:0>6})", .{ device.name, err, mem.fault_address });
    if (board) |b| {
        periph.clocks.xtal_hz = b.xtal_hz;
        periph.analog_inputs = b.analog;
        periph.setIdentity(b.identity);
        for (periph.i2cs(), b.i2c_buses) |*controller, *bus| controller.bus = bus;
    }
    // Lockstep: no wall clock, so nothing that runs on it.
    const lockstep_spec: ?emu.lockstep.transport.Endpoint = if (options.lockstep) |text| emu.lockstep.transport.Endpoint.parse(text) orelse
        return failure.fail("invalid --lockstep {s}: expected a TCP port (e.g. 5555, 0 for a free one) or unix:<path>", .{text}) else null;
    if (options.real_time_mode == .lockstep and options.lockstep == null) {
        return failure.fail("--real_time_mode lockstep needs --lockstep <port | unix:path>", .{});
    }
    if (options.lockstep != null) {
        if (options.real_time_mode) |mode| if (mode != .lockstep) {
            return failure.fail("--lockstep runs in the lockstep real-time mode, not {t}", .{mode});
        };
        if (options.can != null) return failure.fail("--can is not available with --lockstep: host CAN interfaces run on the wall clock", .{});
        if (options.real_time_resolution != null or options.real_time_cpu != null) {
            return failure.fail("--real_time_resolution and --real_time_cpu do not apply to --lockstep (no wall clock)", .{});
        }
    }
    const lockstep_timeout_ns: ?u64 = if (options.lockstep_timeout) |text| blk: {
        if (options.lockstep == null) return failure.fail("--lockstep_timeout needs --lockstep", .{});
        const ps = emu.timebase.parseDuration(text) catch
            return failure.fail("invalid --lockstep_timeout {s}: expected a number with a unit, s, ms, us or ns (e.g. 10s, 0s for none)", .{text});
        break :blk if (ps == 0) null else ps / 1000;
    } else if (session.dap != null and !session.observable) null else default_lockstep_timeout_ns;
    // Waiting for the master is the last step of the setup; the port is known
    // (and connections queue) from now on.
    var lockstep_listener: ?emu.lockstep.transport.Listener = null;
    defer if (lockstep_listener) |*listener| listener.close(io);
    if (lockstep_spec) |endpoint| {
        lockstep_listener = emu.lockstep.transport.Listener.open(io, endpoint) catch |err|
            return failure.fail("--lockstep {s}: {t}", .{ options.lockstep.?, err });
        switch (endpoint) {
            .tcp => try out.print("lockstep: waiting for the master on 127.0.0.1:{d}\n", .{lockstep_listener.?.port()}),
            .unix => |path| try out.print("lockstep: waiting for the master on {s}\n", .{path}),
        }
        try out.flush();
    }
    var can_network: emu.can_network.Network = .init(arena);
    if (board) |b| {
        for (b.can_nodes) |entry| {
            const link = try can_network.link(&periph, entry.bus, .{ .bit_rate = b.canBitRate(entry.bus) });
            _ = try link.bus.attach(arena, entry.node);
            if (entry.log_path) |path| can_network.openLog(io, entry.scripted.?, path) catch |err|
                return failure.fail("board file: can log {s}: {t}", .{ path, err });
        }
        // The master's CAN buses, in lockstep runs only.
        if (lockstep_spec != null) for (b.lockstep.can) |port| {
            const link = try can_network.link(&periph, port.name, .{ .bit_rate = b.canBitRate(port.name) });
            try port.attach(&link.bus);
        };
        for (b.can_taps) |entry| {
            const link = try can_network.link(&periph, entry.bus, .{ .bit_rate = b.canBitRate(entry.bus) });
            try link.bus.attachTap(arena, entry.tap);
        }
    }
    defer can_network.finishLogs(io) catch {};
    // CAN buses of the UI (UI file `can`). The UI sends through the node of the
    // board on each bus (`[[can]]` without script), which acknowledges the
    // frames of the device in every run, a UI attached or not. Not in a
    // lockstep run: the master owns the timeline and the traffic.
    var ui_can_state: emu.ui_can.Ui = undefined;
    var ui_can_active = false;
    defer if (ui_can_active) ui_can_state.deinit();
    if (lockstep_spec == null) if (board) |b| if (ui_loaded.can.buses.len != 0) {
        ui_can_state = try .init(std.heap.smp_allocator, io);
        ui_can_active = true;
        for (ui_loaded.can.buses) |name| {
            const link = try can_network.link(&periph, name, .{ .bit_rate = b.canBitRate(name) });
            // The controller of the device is the first node of its bus.
            try ui_can_state.connectNode(&link.bus, 0, b.canSender(name).?);
        }
    };
    var bridges: std.ArrayList(*CanBridge) = .empty;
    defer for (bridges.items) |bridge| bridge.host.close();
    if (options.can) |text| {
        const specs = try emu.data_backends.parsePatterns(arena, text);
        for (specs) |spec| {
            const bridge = openCanBridge(io, arena, &periph, &can_network, spec, options.real_time_mode != .fast, options.can_bit_rate) catch |err| switch (err) {
                error.UnknownModule => {
                    const set = &device.peripherals;
                    if (set.mcan.len != 0 and set.dcan.len != 0) {
                        return failure.fail("--can {s}: unknown module (CAN modules: {f}, {f})", .{ spec, emu.device.InstanceList{ .instances = set.mcan }, emu.device.InstanceList{ .instances = set.dcan } });
                    }
                    return failure.fail("--can {s}: unknown module (CAN modules: {f})", .{ spec, emu.device.InstanceList{ .instances = if (set.mcan.len != 0) set.mcan else set.dcan } });
                },
                else => return failure.fail("--can {s}: {s}", .{ spec, canOpenErrorText(err) }),
            };
            try bridges.append(arena, bridge);
        }
    }
    const real_time_mode: emu.pacing.Mode = if (lockstep_spec != null) .lockstep else options.real_time_mode orelse
        if (bridges.items.len != 0) .accurate else .fast;
    switch (real_time_mode) {
        .fast => if (bridges.items.len != 0) try out.print("warning: real-time mode fast with --can: the emulator and the host run on unrelated clocks\n", .{}),
        .lazy, .lockstep => {},
        .accurate => if (options.real_time_mode == null) try out.print("real-time mode: accurate (host CAN interface attached)\n", .{}),
    }
    // Paced runs: the emulation thread stays on one core (see `affinity.zig`).
    var placement: ?emu.affinity.Placement = null;
    if (real_time_mode.followsWallClock()) {
        const text = options.real_time_cpu;
        const pinned = text == null or !std.mem.eql(u8, text.?, "none");
        const cpu = if (text) |t| std.fmt.parseInt(usize, t, 10) catch null else emu.affinity.currentCpu();
        var unavailable = false;
        if (pinned) placement = if (cpu) |c| emu.affinity.plan(c) catch |err| blk: {
            unavailable = err == error.AffinityUnavailable;
            break :blk null;
        } else null;
        if (unavailable) try out.print("warning: real time: CPU affinity unavailable on this system, threads not pinned\n", .{});
        if (pinned and placement == null and !unavailable) {
            return failure.fail("invalid --real_time_cpu {s}: expected a CPU this process may run on, or none", .{text orelse "(default)"});
        }
        if (placement) |p| {
            try emu.affinity.pinCurrentThread(&emu.affinity.single(p.emulation_cpu));
            try out.print("real time: emulation thread on CPU {d}\n", .{p.emulation_cpu});
        }
    }
    if (options.flash_image) |path| {
        if (Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20))) |bytes| {
            emu.flash_image.restore(&mem, bytes) catch |err| return failure.fail("--flash_image {s}: {s}", .{ path, switch (err) {
                error.NotFlashImage => "not a flash image file",
                error.Truncated => "truncated",
                error.NotFlash => "content outside flash and OTP",
            } });
        } else |err| switch (err) {
            error.FileNotFound => try out.print("flash image {s}: new file, saved at the end of the run\n\n", .{path}),
            else => return err,
        }
    }
    for (images) |*image| try image.load(&mem);
    const entry = images[0].entryPoint(boot, device.flash_entry) catch |err| switch (err) {
        error.NoEntryPoint => return failure.fail("{s}: no entry point (Intel hex without start address), use --boot flash or --boot <address>", .{images[0].name}),
        else => return err,
    };

    try out.print("device: {s}\nentry point: 0x{x:0>6}\n", .{ device.name, entry });
    for (images) |image| {
        if (image_paths.len > 1) try out.print("\n{s}:", .{image.name});
        if (image.elf) |image_elf| {
            try out.print("\nsections (words):\n", .{});
            for (image_elf.sections) |section| {
                if (!section.isAlloc() or section.size_bytes == 0) continue;
                try out.print("  {s:<16} 0x{x:0>6} 0x{x:0>6}  {s}\n", .{ section.name, section.addr, section.sizeWords(), regionName(&mem, section.addr) });
            }
        } else {
            try out.print("\nblocks (words):\n", .{});
            for (image.blocks) |block| {
                try out.print("  0x{x:0>6} 0x{x:0>6}  {s}\n", .{ block.start, block.words.len, regionName(&mem, block.start) });
            }
        }
    }
    const overlaps = try emu.loader.findOverlaps(arena, images);
    for (overlaps) |overlap| try out.print("\n{s} overwrites {s} at 0x{x:0>6}-0x{x:0>6}", .{
        images[overlap.second].name,
        images[overlap.first].name,
        overlap.start,
        overlap.end - 1,
    });
    if (overlaps.len != 0) try out.print("\n", .{});

    try out.print("\nglobal symbols:\n", .{});
    for (elf.symbols) |symbol| {
        if (symbol.binding == .local) continue;
        if (symbol.isUndefined()) {
            try out.print("  {s:>8} {s}\n", .{ "UNDEFED", symbol.name });
        } else {
            try out.print("  0x{x:0>6} {s}{s}\n", .{ symbol.value, symbol.name, if (symbol.isAbsolute()) " (abs)" else "" });
        }
    }

    var stop_at: ?emu.memory.Address = null;
    if (options.stop_at) |name| {
        const symbol = elf.findSymbol(name) orelse return failure.fail("\nno symbol named {s}, not running", .{name});
        stop_at = @intCast(symbol.value);
    }
    const marks = try arena.alloc(emu.probes.Marker, mark_names.len);
    for (marks, mark_names) |*mark, name| {
        const symbol = elf.findSymbol(name) orelse return failure.fail("\nno symbol named {s}, not running", .{name});
        mark.* = .{ .name = name, .address = @intCast(symbol.value) };
    }

    if (board) |b| try out.print("\nboard: {s}, crystal {d} Hz, {d} participants, {d} scheduled resets\n", .{
        options.board.?,
        b.xtal_hz,
        b.participant_count,
        b.resets.len,
    });

    // Paced runs: the run's text output and exports are written by a background
    // thread, so that the emulation thread never blocks on them. The thread owns
    // `out` while it runs: during the run, text goes to `run_out`.
    const paced = real_time_mode.followsWallClock();
    var spool_thread: emu.util.SpoolThread = try .init();
    defer spool_thread.deinit(arena);
    if (placement) |p| spool_thread.cpus = p.io_cpus;
    if (placement) |p| if (session.dap) |server| server.placeThreads(p.io_cpus);
    var run_out_buffer: [4096]u8 = undefined;
    var run_out_spool: emu.util.Spool = .init(out, &run_out_buffer, if (paced) try arena.alloc(u8, 1 << 18) else &.{});
    if (paced) try spool_thread.add(arena, &run_out_spool);
    const run_out = if (paced) &run_out_spool.interface else out;

    const LogTap = emu.vbus.i2c_taps.LogTap;
    var bus_logs: std.ArrayList(*LogTap) = .empty;
    var can_logs: std.ArrayList(*emu.vbus.can_taps.LogTap) = .empty;
    if (options.log_bus) |text| {
        const patterns = try emu.data_backends.parsePatterns(arena, text);
        if (board) |b| for (b.i2c_buses) |*bus| {
            const selected = for (patterns) |pattern| {
                if (emu.trace.matches(pattern, .{ .scope = "i2c", .name = bus.name })) break true;
            } else false;
            if (!selected) continue;
            const log = try arena.create(LogTap);
            log.* = .init(arena, run_out, try std.fmt.allocPrint(arena, "i2c.{s}", .{bus.name}));
            try b.attachI2cTap(bus.name, .of(LogTap, log));
            try bus_logs.append(arena, log);
        };
        for (can_network.links.items) |link| {
            const selected = for (patterns) |pattern| {
                if (emu.trace.matches(pattern, .{ .scope = "can", .name = link.module.name })) break true;
            } else false;
            if (!selected) continue;
            const log = try arena.create(emu.vbus.can_taps.LogTap);
            log.* = .init(run_out, link.module.name);
            try link.bus.attachTap(arena, .of(emu.vbus.can_taps.LogTap, log));
            try can_logs.append(arena, log);
        }
        if (bus_logs.items.len + can_logs.items.len == 0) {
            try out.print("\n--log_bus {s}: no board bus matches (buses: {f})\n", .{ text, emu.board.BusList{ .device = device } });
        }
    }

    try out.print("\nrun:\n", .{});
    var cpu = emu.cpu.Cpu.init(&mem, entry);
    var history_ring: ?emu.debug_history.History = null;
    defer if (history_ring) |*ring| ring.deinit(arena);
    const history_len = if (options.history != 0) options.history else if (options.stop_on_null_exec) null_exec_history else 0;
    if (history_len != 0) {
        history_ring = try emu.debug_history.History.init(arena, history_len);
        cpu.enableHistory(&history_ring.?);
    }
    if (options.stop_on_null_exec) cpu.stopOnNullExec(true);
    var write_watches: emu.debug_points.Watches = .{};
    if (options.watch_write) |text| {
        var specs = std.mem.splitScalar(u8, text, ',');
        while (specs.next()) |spec| {
            const watch = parseWatch(spec, elf) orelse return failure.fail("--watch_write {s}: expected <address | symbol>[+<words>]", .{spec});
            try write_watches.items.append(arena, watch);
        }
        try mem.applyWatches(arena, &write_watches);
        cpu.trackWriter();
    }
    cpu.reset_controller = &periph.reset_controller;
    cpu.pie = &periph.pie;
    cpu.lpmcr = device.peripherals.lpmcr;
    cpu.extensions = device.cpu_extensions;
    var time: emu.timebase.TimeBase = .init(&cpu.cycles, periph.clocks.sysclkHz());
    periph.clocks.time_base = &time;
    can_network.setTimeBase(&time);
    var bus: emu.trace.Bus = .init(&time);
    // Levels applied from outside hold from the start, before the pin signals
    // are registered with their initial value.
    var gpio_inputs: emu.gpio_input.Inputs = if (board) |b| b.gpioInputs() else .{};
    gpio_inputs.start(&periph.gpio);
    // Every signal is registered before subscribers take the signal list.
    try periph.connect(arena, &bus);
    try mem.connect(arena, &bus);
    try cpu.connect(arena, &bus);
    // Flash API functions linked by the image run as the device's flash API model.
    var flash_api: ?FlashApiModel = if (device.flash_api) |api| switch (api) {
        .f28p65x_v3 => .{ .f28p65x_v3 = .{ .fsm = .init(device, &periph.clocks, periph.flashSemaphore()) } },
        .f28004x_f021 => .{ .f28004x_f021 = .{ .fsm = .init(device, &periph.clocks, periph.flashSemaphore()) } },
    } else null;
    var hook_table: emu.hooks.Table = .{};
    if (flash_api) |*api| switch (api.*) {
        inline else => |*model| {
            const flash_api_specs = model.specs();
            try hook_table.addSymbols(arena, &elf, &flash_api_specs);
            if (hook_table.hooks.items.len != 0) try out.print("flash API model: {d} functions hooked (hook.*)\n", .{hook_table.hooks.items.len});
        },
    };
    var device_cal: emu.ti_otp.DeviceCal = .{ .layout = undefined, .adc_bases = &.{} };
    const device_cal_handler: emu.hooks.Handler = if (device.ti_otp) |layout| blk: {
        device_cal = .{ .layout = layout, .adc_bases = try arena.alloc(emu.memory.Address, device.peripherals.adc.modules.len) };
        for (@constCast(device_cal.adc_bases), device.peripherals.adc.modules) |*base, module| base.* = module.base;
        break :blk device_cal.handler();
    } else emu.hooks.return_at_once;
    try hook_table.add(arena, .{ .name = "Device_cal", .address = device.device_cal, .handler = device_cal_handler });
    try hook_table.connect(arena, &bus);
    cpu.attachHooks(&hook_table);
    cpu.ti_otp_region = emu.ti_otp.region(device.regions);
    const run_state: emu.probes.RunState = try .connect(arena, &bus);
    const markers: emu.probes.Markers = try .connect(arena, &bus, marks);
    if (board) |b| for (b.i2c_buses) |*i2c_bus| {
        const SignalTap = emu.vbus.i2c_taps.SignalTap;
        const signals = try arena.create(SignalTap);
        signals.* = try .connect(arena, &bus, i2c_bus.name);
        try b.attachI2cTap(i2c_bus.name, .of(SignalTap, signals));
    };
    for (can_network.links.items) |link| {
        const SignalTap = emu.vbus.can_taps.SignalTap;
        const signals = try arena.create(SignalTap);
        signals.* = try .connect(arena, &bus, link.module.name);
        try link.bus.attachTap(arena, .of(SignalTap, signals));
    }
    if (board) |b| try b.taps.connect(arena, &bus);
    if (board) |b| try b.signals.connect(arena, &bus);
    if (board) |b| try b.analog_signals.connect(arena, &bus);
    var lockstep_session: emu.lockstep.Session = undefined;
    var lockstep_active = false;
    defer if (lockstep_active) lockstep_session.deinit();
    if (lockstep_spec != null) {
        const wiring: emu.lockstep.Wiring = if (board) |b| b.lockstep else .{};
        // The link comes with the master, once the setup is known to hold.
        lockstep_session = try .init(std.heap.smp_allocator, undefined, wiring, lockstep_timeout_ns);
        lockstep_active = true;
        lockstep_session.connect(&bus) catch |err| switch (err) {
            error.UnknownSignal => return failure.fail("board file [lockstep].outputs: unknown signal '{s}' (traced signals are listed in docs/reference/signals.md)", .{lockstep_session.unknown_output}),
            else => return err,
        };
    }
    var log_buffer: [256]emu.trace.Event = undefined;
    var pin_log: emu.trace.LogSubscriber = .init(run_out, bus.signals.items, &log_buffer);
    const log_pins = options.log_pins;
    if (log_pins) try bus.subscribe(arena, pin_log.registration(&.{"gpio.*"}));

    var date_buffer: [32]u8 = undefined;
    const backend_options: emu.data_backends.Options = .{
        .io = io,
        .signals = bus.signals.items,
        .vcd_signals = vcd_signals,
        .date = formatDate(io, &date_buffer),
        .flush_ms = options.flush_ms,
        .spool_thread = if (paced) &spool_thread else null,
    };
    const backends = try arena.alloc(emu.data_backends.Backend, export_specs.len);
    var backend_count: usize = 0;
    defer for (backends[0..backend_count]) |backend| backend.destroy(arena);
    for (export_specs) |spec| {
        backends[backend_count] = try .create(arena, spec, backend_options);
        backend_count += 1;
        try bus.subscribe(arena, backends[backend_count - 1].registration());
    }
    // Sample stream for a debugger front end: the signals it asks for are
    // selected later, between slices.
    var watch_hub: emu.data_backends.watch.Hub = undefined;
    var watch_active = false;
    defer if (watch_active) watch_hub.deinit();
    if (session.dap != null) {
        try watch_hub.init(std.heap.smp_allocator, io, &bus, paced, paced or lockstep_spec != null);
        watch_active = true;
        // The sender sorts and encodes the stream: not on the emulation core.
        if (placement) |p| watch_hub.io_cpus = p.io_cpus;
    }
    // Pins the UI of a debug session drives (UI file `inputs`).
    var pin_inputs: emu.ui_inputs.Inputs = undefined;
    var pin_inputs_active = false;
    defer if (pin_inputs_active) pin_inputs.deinit(std.heap.smp_allocator);
    if (session.dap != null) {
        pin_inputs = try .init(std.heap.smp_allocator, io, ui_loaded.inputs);
        pin_inputs_active = true;
    }
    var live_sampler: emu.live_watch.Sampler = undefined;
    if (session.dap != null) live_sampler = try .connect(arena, &bus, &mem);
    try bus.begin(arena);
    if (watch_active) try watch_hub.begin();

    // Debugger: owns the stops of the run.
    var control: emu.debug_control.Control = .init(std.heap.smp_allocator, io, &cpu);
    defer control.deinit();
    var probe_runner: ProbeRunner = .{ .markers = if (marks.len != 0) markers else null, .stop_at = stop_at };
    if (session.dap != null) {
        try control.attach();
        control.sampler = .{ .ctx = &live_sampler, .call = sampleTrigger };
        if (session.observable) {
            // Nobody attached yet: stops resume at once.
            control.setAttended(false);
            if (marks.len != 0 or stop_at != null) control.runner = probe_runner.runner();
        }
    }
    // Debug information of every executable image, for the debugger.
    var program: emu.debug_program.Program = .{};
    defer program.deinit(arena);
    if (session.dap != null) {
        var elfs: std.ArrayList(*const emu.elf.Elf) = .empty;
        for (images) |*image| if (image.elf) |*e| try elfs.append(arena, e);
        program = emu.debug_program.Program.init(arena, elfs.items) catch |err| blk: {
            try out.print("debug information unreadable ({t}): symbols and call stack unavailable\n", .{err});
            break :blk .{};
        };
    }

    var resets: emu.board.ResetSchedule = if (board) |b| b.resetSchedule() else .{ .stimuli = &.{} };
    var pacer: emu.pacing.Pacer = undefined;
    const run: Run = .{
        .cpu = &cpu,
        .time = &time,
        .bus = &bus,
        .out = run_out,
        .markers = if (marks.len != 0) markers else null,
        .pin_log = if (log_pins) &pin_log else null,
        .bus_logs = bus_logs.items,
        .can_logs = can_logs.items,
        .backends = backends,
        .export_specs = export_specs,
        .resets = &resets,
        .gpio_inputs = &gpio_inputs,
        .taps = if (board) |b| &b.taps else null,
        .analog_signals = if (board) |b| &b.analog_signals else null,
        .gpio = &periph.gpio,
        .reset_controller = &periph.reset_controller,
        .mem = &mem,
        .can_bridges = bridges.items,
        .pacer = if (paced) &pacer else null,
        .real_time_mode = real_time_mode,
        .paced_slice_ps = paced_slice_ps,
        .control = if (session.dap != null) &control else null,
        .lockstep = if (lockstep_active) &lockstep_session else null,
        .watch = if (watch_active) &watch_hub else null,
        .pin_inputs = if (pin_inputs_active) &pin_inputs else null,
        .can_ui = if (ui_can_active) &ui_can_state else null,
        .sampler = if (session.dap != null) &live_sampler else null,
        .observable = session.observable,
    };
    if (paced) for (bridges.items) |bridge| {
        bridge.node.timing = .{
            .pacer = &pacer,
            .mode = real_time_mode,
            .tx_delay_ps = if (real_time_mode == .accurate) paced_slice_ps else 0,
            .late_tx_tolerance_ns = late_tx_tolerance_ns,
            .on_lag = bridge.lag_log.handler(),
        };
    };
    var lockstep_stream: emu.lockstep.transport.StreamLink = undefined;
    var lockstep_connected = false;
    defer if (lockstep_connected) lockstep_stream.close();
    if (lockstep_listener) |*listener| {
        const stream = listener.accept(io) catch |err| return failure.fail("lockstep: accepting the master: {t}", .{err});
        lockstep_stream.init(io, stream);
        lockstep_connected = true;
        lockstep_session.link = lockstep_stream.link();
        lockstep_session.handshake() catch |err| switch (err) {
            error.Protocol => return failure.fail("lockstep: {s}", .{lockstep_session.failure.?.text()}),
            error.Disconnected => return failure.fail("lockstep: the master left during the handshake", .{}),
            error.GrantTimeout => return failure.fail("lockstep: no hello from the master within the timeout", .{}),
            else => return err,
        };
        try out.print("lockstep: master connected\n", .{});
        try out.flush();
    }
    catchInterrupt();
    const wall_start = Io.Clock.awake.now(io);
    pacer = .start(io, time.nowPs());
    var drain: BridgeDrain = .{ .bridges = bridges.items };
    pacer.idle_hook = .of(BridgeDrain, &drain);
    const host_nodes = try arena.alloc(*emu.vbus.can_bridge.HostBridge, bridges.items.len);
    for (bridges.items, host_nodes) |bridge, *node| node.* = &bridge.node;
    var host_io: emu.vbus.can_host_io.HostIo = try .init(io, arena, host_nodes);
    defer host_io.deinit();
    if (placement) |p| host_io.cpus = p.io_cpus;
    var read_barrier: emu.pacing.ReadBarrier = .{};
    if (real_time_mode == .accurate and bridges.items.len != 0) {
        pacer.read_barrier = &read_barrier;
        host_io.barrier = &read_barrier;
    }
    if (bridges.items.len != 0) try host_io.start();
    // What is buffered goes out first.
    try out.flush();
    // The debugger is told the run is over once its output is written.
    var exit_code: u32 = 1;
    defer if (session.dap) |server| {
        control.exit();
        server.ended(exit_code);
    };
    var system_graph: ?emu.system_graph.Graph = null;
    defer if (system_graph) |*graph| graph.deinit();
    if (session.dap) |server| {
        if (board) |b| {
            const hosts = try arena.alloc(emu.system_graph.HostCan, bridges.items.len);
            for (bridges.items, hosts) |bridge, *host| host.* = .{ .module = bridge.module, .interface = bridge.interface };
            system_graph = try emu.system_graph.buildWithHosts(std.heap.smp_allocator, b, ui_loaded, hosts);
            server.attachSystemGraph(&system_graph.?);
        }
        server.attachDevice(&device.peripherals);
        if (watch_active) server.attachWatch(&watch_hub, &live_sampler);
        if (pin_inputs_active) server.attachInputs(&pin_inputs);
        if (ui_can_active) server.attachCan(&ui_can_state, ui_loaded.can);
        server.attachUiConfig(&ui_loaded);
        server.started(&control, &program);
        session.started = true;
    }
    if (paced) try spool_thread.start();
    const reason = run.slices(.{ .cycles = max_cycles, .time_ps = max_time_ps, .stop_at = stop_at }) catch |err| {
        // Keeps what was traced up to the error.
        host_io.stop();
        run_out.flush() catch {};
        spool_thread.stop();
        run_state.stop(.fault);
        if (lockstep_active and err != error.LockstepProtocol) lockstep_session.finish(@backingInt(emu.probes.StopReason.fault), time.nowPs());
        if (board) |b| b.persist() catch |persist_err| try out.print("board: saving participant state failed ({t})\n", .{persist_err});
        try saveFlashImage(io, arena, out, &mem, options.flash_image);
        if (err == error.LockstepProtocol) {
            try out.print("lockstep: {s}\n", .{lockstep_session.failure.?.text()});
        } else {
            if (hook_table.failure) |hook_failure| try out.print("hook {s} failed: {t}\n", .{ hook_failure.hook, hook_failure.err });
            if (cpu.vector_fault) |fault| try out.print("{f}\n", .{fault});
            if (err == error.TiOtpRoutineNotModelled) {
                try out.print("fault: TI-OTP routine not modelled at 0x{x:0>6}\n", .{cpu.pc});
            } else if (err == error.UnmappedAddress) {
                try out.print("fault: {t} (access at 0x{x:0>6})\n", .{ err, mem.fault_address });
            } else try out.print("fault: {t}\n", .{err});
            try emu.debug_postmortem.write(out, &cpu, .{
                .history_count = if (options.history != 0) options.history else 16,
                .names = .{ .symbols = elf.symbols },
                .heading = "stopped",
            });
        }
        can_network.advanceAll(.{ .cycle = cpu.cycles, .ps = time.nowPs() });
        for (bus_logs.items) |log| log.finish() catch {};
        for (can_logs.items) |log| log.flush() catch {};
        can_network.finishLogs(io) catch {};
        for (backends) |backend| backend.finish(time.nowPs()) catch {};
        try out.flush();
        return err;
    };
    const wall_ns = wall_start.untilNow(io, .awake).toNanoseconds();
    host_io.stop();
    try run_out.flush();
    spool_thread.stop();
    run_state.stop(reason);
    if (lockstep_active) lockstep_session.finish(@backingInt(reason), time.nowPs());
    can_network.advanceAll(.{ .cycle = cpu.cycles, .ps = time.nowPs() });
    for (bus_logs.items) |log| try log.finish();
    for (can_logs.items) |log| try log.flush();
    can_network.finishLogs(io) catch |err| return failure.fail("can log: {t}", .{err});
    for (backends) |backend| try backend.finish(time.nowPs());
    try out.print("stopped at 0x{x:0>6} after {d} cycles, ", .{ cpu.pc, cpu.cycles });
    try emu.timebase.formatSeconds(time.nowPs(), out);
    try out.print(" ({t})\n", .{reason});
    switch (reason) {
        .null_execution => try emu.debug_postmortem.write(out, &cpu, .{
            .history_count = if (options.history != 0) options.history else 16,
            .names = .{ .symbols = elf.symbols },
            .heading = "execution reached zeroed memory",
        }),
        .watch_write => {
            const hit = mem.watch_hit.?;
            try out.print("0x{x:0>6} written by the instruction at 0x{x:0>6}", .{ hit.addr, mem.watch_pc });
            try (emu.debug_history.Names{ .symbols = elf.symbols }).write(out, mem.watch_pc);
            try out.print(", value 0x{x:0>4}\n", .{mem.peek16(hit.addr) catch 0});
            try emu.debug_postmortem.write(out, &cpu, .{
                .history_count = if (options.history != 0) options.history else 16,
                .names = .{ .symbols = elf.symbols },
                .heading = "stopped after the write",
            });
        },
        else => if (options.history != 0) if (cpu.history) |ring| {
            try out.print("last {d} of {d} control transfers (oldest first):\n", .{ @min(options.history, ring.len()), ring.pushed });
            try ring.write(out, options.history, .{ .symbols = elf.symbols });
        },
    }
    if (options.stats) {
        const wall_s = @as(f64, @floatFromInt(@max(wall_ns, 1))) / 1e9;
        const emulated_s = @as(f64, @floatFromInt(time.nowPs())) / 1e12;
        try out.print("{d} instructions in {d:.3} s: {d:.1} MIPS, {d:.2}x real time\n", .{
            cpu.instructions,
            wall_s,
            @as(f64, @floatFromInt(cpu.instructions)) / wall_s / 1e6,
            emulated_s / wall_s,
        });
        const bs = cpu.block_stats;
        try out.print("blocks: {d} built ({d} stale, {d} conflicts), {d} pool flushes, {d} code-page writes\n", .{
            bs.builds, bs.stale, bs.conflicts, bs.flushes, cpu.mem.stats.code_writes,
        });
        const rts = cpu.rts_matches;
        if (rts.native_runs + rts.interpreted_runs != 0) {
            try out.print("run-time support routines: {d} calls run natively, {d} interpreted\n", .{ rts.native_runs, rts.interpreted_runs });
        }
    }
    for (bridges.items) |bridge| {
        bridge.lag_log.finish();
        if (bridge.lag_log.err) |err| return err;
        try bridge.writeReport(out);
    }
    if (lockstep_active) {
        try out.print("lockstep: {d} grants\n", .{lockstep_session.grants});
        if (lockstep_session.sample_stops != 0) {
            try out.print("lockstep: {d} returns before a sample", .{lockstep_session.sample_stops});
            if (lockstep_session.late_sample_stops != 0) try out.print(" ({d} too late for the value to apply)", .{lockstep_session.late_sample_stops});
            try out.print("\n", .{});
        }
    }
    if (run.pacer) |p| {
        try out.print("real time ({t}, slices of ", .{real_time_mode});
        try emu.timebase.formatSeconds(run.paced_slice_ps, out);
        try out.print("): ", .{});
        try p.writeReport(time.nowPs(), out);
        try out.print("\n", .{});
        // Only `accurate` paces slices.
        if (real_time_mode == .accurate) {
            try out.print("{d} slices behind real time by more than ", .{p.late_slices});
            try emu.timebase.formatSeconds(p.tolerance_ps, out);
            try out.print(", max lag ", .{});
            try emu.timebase.formatSeconds(p.max_lag_ps, out);
            try out.print("\n", .{});
            if (read_barrier.timeouts != 0) try out.print("{d} slices started before the host was read up to their start\n", .{read_barrier.timeouts});
        }
    }
    if (periph.reset_controller.reset_count != 0) try out.print("{d} device resets (cpu.reset)\n", .{periph.reset_controller.reset_count});
    if (board) |b| b.persist() catch |err| try out.print("board: saving participant state failed ({t})\n", .{err});
    try saveFlashImage(io, arena, out, &mem, options.flash_image);
    if (flash_api) |api| switch (api) {
        .f28p65x_v3 => |model| if (model.fsm.ignored_commands != 0) try out.print("{d} flash commands ignored, flash semaphore not held by CPU1\n", .{model.fsm.ignored_commands}),
        .f28004x_f021 => |model| if (model.busy_commands != 0) try out.print("{d} flash commands issued while the flash state machine was busy, ignored\n", .{model.busy_commands}),
    };
    if (mem.ignored_writes != 0) try out.print("{d} CPU writes to flash/OTP/ROM ignored (memory.ignored_writes)\n", .{mem.ignored_writes});
    try out.flush();
    exit_code = 0;
}

/// `--dap`: serves one debugger session on the emulation thread's behalf.
/// Without a program on the command line, the debugger's `launch` request
/// names it (`launchConfig`); with one, the debugger attaches to the run of
/// the command line (on a TCP port: `serveAttachable`). The run's text
/// output goes to the debugger.
fn serveDebugger(io: Io, arena: std.mem.Allocator, out: *Io.Writer, environ: *const std.process.Environ.Map, spec_text: []const u8, cli: Config) !void {
    const dap = emu.dap;
    const spec = dap.transport.Spec.parse(spec_text) orelse {
        try out.print("invalid --dap {s}: expected stdio or a TCP port\n", .{spec_text});
        try out.flush();
        return;
    };
    if (spec == .tcp and cli.image_paths.len != 0) return serveAttachable(io, arena, out, environ, cli, null);
    var connection: dap.transport.Connection = undefined;
    switch (spec) {
        .stdio => connection.initStdio(io),
        .tcp => |port| {
            var listener = dap.transport.Listener.open(io, port) catch |err| {
                try out.print("--dap {d}: {t}\n", .{ port, err });
                try out.flush();
                return;
            };
            defer listener.close(io);
            try out.print("debugger: waiting on 127.0.0.1:{d}\n", .{listener.port()});
            try out.flush();
            connection.initTcp(io, try listener.accept(io));
            try out.writeAll("debugger: client connected\n");
            try out.flush();
        },
    }
    defer connection.close(io);
    const gpa = std.heap.smp_allocator;
    var server: dap.Server = .init(gpa, io, connection.reader(), connection.writer(), if (cli.image_paths.len != 0) .attach else .launch);
    defer server.deinit();
    const dap_thread = try std.Thread.spawn(.{}, dap.Server.serve, .{&server});
    defer dap_thread.join();

    var output_buffer: [4096]u8 = undefined;
    var output: dap.Server.OutputWriter = .init(&server, "stdout", &output_buffer);
    while (server.waitStart()) |start| {
        var failure: Failure = .{};
        const config = switch (server.mode) {
            .attach => cli,
            .launch => launchConfig(io, arena, start.request, &failure) catch |err| {
                server.startFailed(startError(err, &failure));
                continue;
            },
        };
        var session: Session = .{
            .out = &output.interface,
            .failure = &failure,
            .dap = &server,
            .stdout_taken = spec == .stdio,
        };
        runSession(io, arena, config, &session) catch |err| {
            // Errors of the run itself were reported as output.
            if (!session.started) server.startFailed(startError(err, &failure));
        };
    }
    // With stdio the terminal output is the protocol stream: no messages.
    if (spec == .tcp) {
        try out.writeAll("debugger: client disconnected\n");
        try out.flush();
    }
}

/// `--observable`: what the run is called, and where its lag warnings go.
const Observable = struct {
    /// Empty: the program's file name.
    name: []const u8,
    /// `--ui`: the run opens the UI on itself.
    ui: bool = false,
};

/// Runs the command line's program for debuggers that attach to it and
/// detach from it, one at a time, on a TCP port (`Clients`). With
/// `observable`, the run starts at once and is listed in the run registry
/// for the UI to find; without it (`--dap <port>`), it waits at its entry
/// point for the first debugger.
fn serveAttachable(io: Io, arena: std.mem.Allocator, out: *Io.Writer, environ: *const std.process.Environ.Map, cli: Config, observable: ?Observable) !void {
    const dap = emu.dap;
    const spec: dap.transport.Spec = if (cli.options.dap) |text| dap.transport.Spec.parse(text) orelse {
        try out.print("invalid --dap {s}: expected stdio or a TCP port\n", .{text});
        try out.flush();
        return;
    } else .{ .tcp = 0 };
    const port = switch (spec) {
        .tcp => |number| number,
        .stdio => {
            try out.print("--observable serves debuggers on a TCP port: --dap <port>, not stdio\n", .{});
            try out.flush();
            return;
        },
    };
    if (cli.image_paths.len == 0) {
        try out.print("missing program: --observable runs the program of the command line\n", .{});
        try out.flush();
        return;
    }
    var listener = dap.transport.Listener.open(io, port) catch |err| {
        try out.print("--dap {d}: {t}\n", .{ port, err });
        try out.flush();
        return;
    };
    defer listener.close(io);
    const gpa = std.heap.smp_allocator;
    var server: dap.Server = .initDetachable(gpa, io, observable != null);
    defer server.deinit();

    var registry_dir: ?[]u8 = null;
    const pid = emu.run_registry.currentPid();
    defer if (registry_dir) |dir| emu.run_registry.remove(io, dir, pid);
    if (observable) |run| {
        const name = if (run.name.len != 0) run.name else std.fs.path.basename(cli.image_paths[0]);
        try out.print("observable: {s}, debug port 127.0.0.1:{d}\n", .{ name, listener.port() });
        registry_dir = emu.run_registry.directory(arena, environ) catch null;
        if (registry_dir) |dir| emu.run_registry.write(arena, io, dir, .{
            .pid = pid,
            .dapPort = listener.port(),
            .image = cli.image_paths[0],
            .board = cli.options.board orelse "",
            .name = name,
            .startTime = Io.Clock.real.now(io).toSeconds(),
        }) catch |err| {
            try out.print("observable: not listed for c2kemu-ui --attach ({s}: {t})\n", .{ dir, err });
            registry_dir = null;
        };
        // The registry entry goes with a terminated run too.
        catchTermination();
    } else try out.print("debugger: waiting on 127.0.0.1:{d}\n", .{listener.port()});
    try out.flush();

    var clients: dap.Clients = .{ .io = io, .server = &server, .listener = &listener };
    try clients.start();
    defer clients.stop();
    if (observable) |run| if (run.ui) {
        // The pid names the run in the registry; the port, when it is not listed.
        var key_buffer: [24]u8 = undefined;
        const key = if (registry_dir != null) try std.fmt.bufPrint(&key_buffer, "{d}", .{pid}) else try std.fmt.bufPrint(&key_buffer, "{d}", .{listener.port()});
        openUi(io, arena, out, key) catch |err| try out.print("--ui: c2kemu-ui did not start ({t}); the run goes on, observable\n", .{err});
        try out.flush();
    };

    // Observable runs keep their terminal output; attached debuggers get it too.
    var output_buffer: [4096]u8 = undefined;
    var output: dap.Server.OutputWriter = .init(&server, "stdout", &output_buffer);
    if (observable != null) {
        output.mirror = out;
    }
    defer server.closeClients();
    while (true) {
        var failure: Failure = .{};
        if (observable == null) {
            _ = server.waitStart() orelse return;
            try out.writeAll("debugger: client connected\n");
            try out.flush();
        }
        var session: Session = .{
            .out = &output.interface,
            .failure = &failure,
            .dap = &server,
            .observable = observable != null,
        };
        runSession(io, arena, cli, &session) catch |err| {
            if (observable != null) {
                // Reported as output once the run started, else here.
                if (err == error.SetupFailed) {
                    try out.print("{s}\n", .{failure.message()});
                    try out.flush();
                    return;
                }
                return err;
            }
            if (!session.started) {
                server.startFailed(startError(err, &failure));
                continue;
            }
        };
        return;
    }
}

/// Message for a debugger whose run could not start.
fn startError(err: anyerror, failure: *const Failure) []const u8 {
    if (err != error.SetupFailed) return @errorName(err);
    return std.mem.trim(u8, failure.message(), "\n");
}

/// `launch` request arguments: the command line's options under their names
/// (`max_cycles`, `board`, `can`, ...), and these.
const LaunchArgs = struct {
    program: []const u8,
    /// Other images, as `--load`.
    load: []const []const u8 = &.{},
    /// As `--export`.
    @"export": []const []const u8 = &.{},
    /// Directory relative paths are resolved from.
    cwd: ?[]const u8 = null,
};

fn launchConfig(io: Io, arena: std.mem.Allocator, request: emu.dap.protocol.Request, failure: *Failure) !Config {
    const args = request.parseArguments(LaunchArgs, arena) catch |err|
        return failure.fail("invalid launch arguments ({t}), program expected", .{err});
    // Options: the same object without the arguments above, whose types
    // differ from the command line's.
    var object = try request.arguments.?.object.clone(arena);
    for ([_][]const u8{ "program", "load", "export", "cwd" }) |name| _ = object.swapRemove(name);
    var options = std.json.parseFromValueLeaky(Options, arena, .{ .object = object }, .{ .ignore_unknown_fields = true }) catch |err|
        return failure.fail("invalid launch arguments ({t})", .{err});
    options.dap = null;
    options.list_plugins = false;
    options.observable = false;
    options.ui = false;
    options.name = null;
    if (args.cwd) |path| {
        const dir = Io.Dir.cwd().openDir(io, path, .{}) catch |err| return failure.fail("cwd {s}: {t}", .{ path, err });
        std.process.setCurrentDir(io, dir) catch |err| return failure.fail("cwd {s}: {t}", .{ path, err });
    }
    const image_paths = try arena.alloc([]const u8, 1 + args.load.len);
    image_paths[0] = args.program;
    @memcpy(image_paths[1..], args.load);
    var specs: std.ArrayList(emu.data_backends.Spec) = .empty;
    for (args.@"export") |text| try specs.append(arena, emu.data_backends.Spec.parse(text) catch |err|
        return failure.fail("invalid export {s} ({t})", .{ text, err }));
    if (options.vcd) |path| try specs.append(arena, .{ .kind = .vcd, .target = .parse(path) });
    return .{ .options = options, .image_paths = image_paths, .export_specs = specs.items };
}

/// Flash API front-end of the device (`device.FlashApi`).
const FlashApiModel = union(emu.device.FlashApi) {
    f28p65x_v3: emu.flash_api.Model,
    f28004x_f021: emu.flash_api_f021.Model,
};

/// `Control.runner` of an observable run with markers (`--vcd_mark`) or a
/// stop address (`--stop_at`): the CPU runs as it would without a debugger.
const ProbeRunner = struct {
    markers: ?emu.probes.Markers,
    stop_at: ?emu.memory.Address,

    fn runner(self: *ProbeRunner) emu.debug_control.Runner {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, cpu: *emu.cpu.Cpu, max_cycles: u64) emu.cpu.Error!emu.cpu.Event {
        const self: *ProbeRunner = @ptrCast(@alignCast(ctx));
        if (self.markers) |markers| return markers.run(cpu, max_cycles, self.stop_at);
        if (self.stop_at) |target| return cpu.runUntil(target, max_cycles);
        return cpu.run(max_cycles);
    }
};

/// `Control.sampler` of a debugger run: takes the samples of the watches that
/// trigger at `pc`.
fn sampleTrigger(ctx: *anyopaque, pc: emu.memory.Address) void {
    const sampler: *emu.live_watch.Sampler = @ptrCast(@alignCast(ctx));
    sampler.sampleAt(pc);
}

/// Run loop: the CPU runs in slices, trace output is written between them.
const Run = struct {
    cpu: *emu.cpu.Cpu,
    time: *const emu.timebase.TimeBase,
    bus: *const emu.trace.Bus,
    /// Text output, for notices.
    out: *Io.Writer,
    /// Set when markers are requested: the CPU then runs through them.
    markers: ?emu.probes.Markers,
    pin_log: ?*emu.trace.LogSubscriber,
    /// Transaction logs of the buses selected by `--log_bus`.
    bus_logs: []const *emu.vbus.i2c_taps.LogTap,
    can_logs: []const *emu.vbus.can_taps.LogTap,
    backends: []const emu.data_backends.Backend,
    /// Spec of each backend, for notices.
    export_specs: []const emu.data_backends.Spec,
    /// External resets of the board file.
    resets: *emu.board.ResetSchedule,
    /// Levels applied to GPIO pins by the board file and its plugins.
    gpio_inputs: *emu.gpio_input.Inputs,
    /// Plugin taps on pins and analog outputs, told of the changes of a slice.
    taps: ?*emu.pin_tap.Dispatcher,
    /// Traced analog inputs: their changes are reported once the run reaches them.
    analog_signals: ?*emu.analog_trace.Registry,
    gpio: *emu.gpio.Gpio,
    reset_controller: *emu.reset.Controller,
    /// Told when host CAN frames are queued between slices.
    mem: *emu.memory.Memory,
    can_bridges: []const *CanBridge,
    /// Set when the run follows the wall clock (real-time mode not `fast`).
    pacer: ?*emu.pacing.Pacer,
    real_time_mode: emu.pacing.Mode,
    /// Slice length of runs following the wall clock, in emulated time.
    paced_slice_ps: u64,
    /// Set when a debugger is attached: the CPU stops and resumes at its
    /// request. Not combined with markers or a stop address.
    control: ?*emu.debug_control.Control = null,
    /// Set in lockstep mode: the master grants the time the CPU runs.
    lockstep: ?*emu.lockstep.Session = null,
    /// Sample stream of a debugger front end.
    watch: ?*emu.data_backends.watch.Hub = null,
    /// Variables sampled between slices for the sample stream.
    sampler: ?*emu.live_watch.Sampler = null,
    /// Pins the UI drives: its requests are applied between slices.
    pin_inputs: ?*emu.ui_inputs.Inputs = null,
    /// CAN frames the UI sends: moved onto the bus between slices.
    can_ui: ?*emu.ui_can.Ui = null,
    /// `--observable`: no hold at entry, and an ESTOP ends the run, as
    /// without a debugger, whether one is attached or not.
    observable: bool = false,

    /// When the run stops. Null limits are unlimited.
    const Limits = struct {
        cycles: ?u64,
        /// Emulated time, in picoseconds.
        time_ps: ?u64,
        stop_at: ?emu.memory.Address,
    };

    /// Runs until a limit is reached, the CPU stops on its own or the user
    /// interrupts the run. Limits are checked between instructions, Ctrl-C
    /// between slices.
    fn slices(self: Run, limits: Limits) !emu.probes.StopReason {
        const cpu = self.cpu;
        var fd_warned = false;
        // The master's first grant comes before anything runs: the debugger's
        // first resume executes an instruction.
        if (self.lockstep) |session| if (try self.lockstepGrant(session)) |stop_reason| return stop_reason;
        // A debugger first sets its breakpoints (none in an observable run:
        // debuggers attach to it later).
        if (self.control) |control| if (!self.observable) if (!try self.debugStop(control, .entry)) return .interrupted;
        const reason: emu.probes.StopReason = run: while (true) {
            if (limits.cycles) |max| if (cpu.cycles >= max) break .cycle_budget;
            if (limits.time_ps) |max| if (self.time.nowPs() >= max) break .time_limit;
            if (interrupt_requested.load(.monotonic)) break .interrupted;
            if (self.control) |control| if (control.betweenSlices()) |stop| {
                if (!try self.debugStop(control, stop)) break .interrupted;
            };
            if (self.lockstep) |session| if (try self.lockstepGrant(session)) |stop_reason| break :run stop_reason;
            // Applied by the CPU at the end of the next instruction.
            self.resets.apply(self.time.nowPs(), self.reset_controller);
            if (self.pin_inputs) |pins| if (pins.drain(self.time.nowPs())) self.gpio_inputs.refreshLive(.{ .cycle = cpu.cycles, .ps = self.time.nowPs() });
            if (self.can_ui) |can_ui| if (can_ui.drain(self.time.nowPs())) self.mem.requestSync();
            self.gpio_inputs.apply(.{ .cycle = cpu.cycles, .ps = self.time.nowPs() }, self.gpio);
            var slice_end = cpu.cycles +| slice_cycles;
            if (self.pacer != null) slice_end = @min(slice_end, self.time.cycleAt(self.time.nowPs() + self.paced_slice_ps));
            if (limits.cycles) |max| slice_end = @min(slice_end, max);
            // Exact unless SYSCLK changes within the slice: the time limit is
            // then checked again after it.
            if (limits.time_ps) |max| slice_end = @min(slice_end, self.time.cycleAt(max));
            if (self.resets.nextPs()) |reset_ps| slice_end = @min(slice_end, self.time.cycleAt(reset_ps));
            if (self.gpio_inputs.nextPs()) |edge_ps| slice_end = @min(slice_end, self.time.cycleAt(edge_ps));
            // Time only passes up to the grant (first cycle boundary at or after it).
            if (self.lockstep) |session| slice_end = @min(slice_end, self.time.cycleAt(session.grant_end_ps));
            if (self.pin_inputs) |pins| pins.setHorizon(self.time.nowPs(), self.time.psAt(slice_end));
            // Host frames due within the slice have arrived once the wall
            // clock reaches its end: they are read before it runs.
            if (self.pacer) |pacer| switch (self.real_time_mode) {
                .accurate => try pacer.pace(self.time.psAt(slice_end)),
                else => pacer.refresh(),
            };
            for (self.can_bridges) |bridge| {
                if (try bridge.node.poll(.{ .cycle = cpu.cycles, .ps = self.time.nowPs() }) != 0) self.mem.requestSync();
                if (bridge.node.failure()) |err| return err;
                if (bridge.node.stats.fd_dropped != 0 and !fd_warned) {
                    fd_warned = true;
                    try self.out.print("can {s}: FD frames are not forwarded to {s}\n", .{ bridge.bus.name, bridge.interface });
                }
            }
            const event: emu.cpu.Event = if (self.control) |control| blk: {
                if (try control.runSlice(slice_end)) |stop| {
                    // As without a debugger when nobody would see the stop.
                    if (stop == .software_breakpoint and (self.observable or !control.isAttended())) break :blk .software_breakpoint;
                    if (!try self.debugStop(control, stop)) break .interrupted;
                }
                break :blk .none;
            } else if (self.markers) |markers|
                try markers.run(cpu, slice_end, limits.stop_at)
            else if (limits.stop_at) |target|
                try cpu.runUntil(target, slice_end)
            else
                try cpu.run(slice_end);
            if (self.pin_log) |log| try log.flush();
            for (self.bus_logs) |log| try log.flush();
            for (self.can_logs) |log| try log.flush();
            if (self.taps) |taps| taps.flush();
            if (self.analog_signals) |registry| registry.flush(self.time.nowPs());
            if (self.sampler) |sampler| sampler.sampleBoundary();
            try self.flushBackends();
            if (event == .software_breakpoint) break .software_breakpoint;
            // A device asked for the master: handled at the top of the loop.
            if (event == .debug_halt and self.mem.debug_halt == .run_stop) {
                self.mem.debug_halt = .none;
                continue;
            }
            if (event == .debug_halt) break switch (self.mem.debug_halt) {
                .null_exec => .null_execution,
                .watchpoint => .watch_write,
                else => .interrupted,
            };
            if (limits.stop_at) |target| if (cpu.pc == target) break .stop_address;
        };
        if (self.bus.firstError()) |err| return err;
        return reason;
    }

    /// Waits for the master's next grant while the current one is used up, or
    /// a device asks for the master before a sample is taken
    /// (`Memory.run_stop`): reports to the master, gets the next grant.
    /// Returns the stop reason when the run ends there.
    fn lockstepGrant(self: Run, session: *emu.lockstep.Session) !?emu.probes.StopReason {
        const cpu = self.cpu;
        while (self.time.nowPs() >= session.grant_end_ps or self.mem.run_stop) {
            if (self.mem.run_stop) {
                self.mem.run_stop = false;
                session.sample_stops += 1;
                // Past the sampling instant, the master's value comes too late.
                if (self.mem.elapsed > self.mem.run_stop_deadline) session.late_sample_stops += 1;
            }
            session.exchange(self.time.nowPs()) catch |err| switch (err) {
                error.Disconnected => return .master_disconnect,
                error.GrantTimeout => return .grant_timeout,
                error.Protocol => return error.LockstepProtocol,
                error.OutOfMemory => return error.OutOfMemory,
            };
            self.gpio_inputs.refreshLive(.{ .cycle = cpu.cycles, .ps = self.time.nowPs() });
            // Frames of the master changed what the CAN modules wait for.
            if (session.wiring.can.len != 0) self.mem.requestSync();
            if (interrupt_requested.load(.monotonic)) return .interrupted;
        }
        return null;
    }

    /// Waits while the debugger keeps the CPU stopped. False when the
    /// debugger ends the run.
    fn debugStop(self: Run, control: *emu.debug_control.Control, stop: emu.debug_control.Stop) !bool {
        // Trace output up to the stop is visible while stopped.
        if (self.pin_log) |log| try log.flush();
        for (self.bus_logs) |log| try log.flush();
        for (self.can_logs) |log| try log.flush();
        if (self.taps) |taps| taps.flush();
        if (self.sampler) |sampler| sampler.sampleBoundary();
        try self.flushBackends();
        if (!try control.waitResume(stop)) return false;
        // The wall time spent stopped is not caught up.
        if (self.pacer) |pacer| pacer.reanchor(self.time.nowPs());
        if (self.watch) |hub| hub.reanchor();
        return true;
    }

    fn flushBackends(self: Run) !void {
        const now_ps = self.time.nowPs();
        if (self.watch) |hub| hub.flush(now_ps, self.cpu.cycles, self.time.hz);
        for (self.backends, self.export_specs) |backend, spec| backend.flush(now_ps) catch |err| switch (err) {
            error.ReaderGone => {
                const target = switch (spec.target) {
                    .file => |path| path,
                    .stdout => "-",
                };
                try self.out.print("export {t}:{s}: reader gone, export stopped\n", .{ spec.kind, target });
                try self.out.flush();
            },
            else => return err,
        };
    }
};

/// Reads the files a board file names (CAN scripts), relative to the working
/// directory.
const BoardFiles = struct {
    io: Io,

    fn files(self: *BoardFiles) emu.board.models.Files {
        return .{ .ctx = self, .read_fn = read };
    }

    fn read(ctx: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]const u8 {
        const self: *BoardFiles = @ptrCast(@alignCast(ctx));
        return Io.Dir.cwd().readFileAlloc(self.io, path, gpa, .limited(64 << 20));
    }
};

/// Idle work of the pacer: takes host frames in while the emulation waits.
const BridgeDrain = struct {
    bridges: []const *CanBridge,

    pub fn onIdle(self: *BridgeDrain) void {
        for (self.bridges) |bridge| bridge.node.drainRx() catch {};
    }
};

/// CAN module (MCAN or DCAN) bridged to a host SocketCAN interface: the module
/// and the bridge are nodes of the virtual CAN bus of the module.
const CanBridge = struct {
    bus: *emu.vbus.can.Bus,
    /// CAN module as the device spells it (`MCANA`), whatever the case of the `--can` argument.
    module: []const u8,
    interface: []const u8,
    host: emu.vbus.can_host.HostCan,
    node: emu.vbus.can_bridge.HostBridge,
    /// Warnings on frames handled late.
    lag_log: emu.pacing.LagLog,

    fn writeReport(self: *const CanBridge, out: *Io.Writer) !void {
        const stats = self.node.statsSnapshot();
        try out.print("can {s} <-> {s}: {d} frames to host, {d} from host", .{
            self.bus.name,
            self.interface,
            stats.to_host,
            stats.from_host,
        });
        if (stats.unacked != 0) try out.print(", {d} unacknowledged", .{stats.unacked});
        if (stats.fd_dropped != 0) try out.print(", {d} FD frames not forwarded", .{stats.fd_dropped});
        try out.print("\n", .{});
        try writeLateness(out, "host frames delivered late, emulation ahead of the wall clock", stats.run_ahead, stats.max_run_ahead_ps);
        try writeLateness(out, "host frames read past their due time", stats.late_rx, stats.max_late_rx_ps);
        try writeLateness(out, "frames sent to the host past their due time", stats.late_tx, stats.max_late_tx_ps);
        if (stats.rx_overflow != 0) try out.print("  {d} host frames lost, RX ring full\n", .{stats.rx_overflow});
        if (stats.tx_overflow != 0) try out.print("  {d} frames not sent to the host, TX ring full\n", .{stats.tx_overflow});
    }

    /// `<count> <what> (max <lateness>)`, nothing when `count` is 0.
    fn writeLateness(out: *Io.Writer, what: []const u8, count: u64, max_ps: u64) !void {
        if (count == 0) return;
        try out.print("  {d} {s} (max ", .{ count, what });
        try emu.timebase.formatSeconds(max_ps, out);
        try out.print(")\n", .{});
    }
};

/// Reason printed for a `--can` bridge that failed to open. Host backends
/// name their errors differently, so the match is on the error name.
fn canOpenErrorText(err: anyerror) []const u8 {
    const name = @errorName(err);
    if (std.mem.eql(u8, name, "InvalidSpec")) return if (builtin.os.tag == .linux) "expected <module>:<interface>, e.g. MCANA:vcan0" else "expected <module>:<interface>, e.g. MCANA:PCAN_USBBUS1";
    if (std.mem.eql(u8, name, "ModuleInUse")) return "module already bridged";
    if (std.mem.eql(u8, name, "InterfaceNotFound")) return "no such interface";
    if (std.mem.eql(u8, name, "UnsupportedBitRate")) return "unsupported bit rate (PCAN: 1000000, 800000, 500000, 250000, 125000, 100000, 95000, 83000, 50000, 47000, 33000, 20000, 10000, 5000)";
    if (std.mem.eql(u8, name, "LibraryLoadFailed")) return "PCANBasic.dll not found: install the PEAK PCAN driver (https://www.peak-system.com) or run without --can";
    if (std.mem.eql(u8, name, "SymbolNotFound")) return "PCANBasic.dll is missing expected functions: update the PEAK PCAN driver";
    if (std.mem.eql(u8, name, "InitializationFailed")) return "PCAN channel initialization failed (adapter unplugged, channel in use, or bit rate mismatch)";
    if (std.mem.eql(u8, name, "InterfaceDown")) return if (builtin.os.tag == .linux) "interface down (ip link set <interface> up)" else "interface down";
    return name;
}

/// Opens the bridge of `spec`, `<module>:<interface>`.
/// `timestamps`: host frames stamped with their receive time (kernel or driver).
/// `bit_rate`: host channel bit rate in bit/s, used by backends that set it (PCAN).
fn openCanBridge(io: Io, arena: std.mem.Allocator, periph: *emu.peripherals.Peripherals, network: *emu.can_network.Network, spec: []const u8, timestamps: bool, bit_rate: u32) !*CanBridge {
    const colon = std.mem.indexOfScalar(u8, spec, ':') orelse return error.InvalidSpec;
    const module = spec[0..colon];
    const interface = spec[colon + 1 ..];
    if (interface.len == 0) return error.InvalidSpec;
    const link = try network.link(periph, module, .{});
    if (link.bridged) return error.ModuleInUse;
    const bus_name = link.module.name;
    const bridge = try arena.create(CanBridge);
    bridge.* = .{
        .bus = &link.bus,
        .module = bus_name,
        .interface = interface,
        .host = try .open(interface, timestamps, bit_rate),
        .node = undefined,
        .lag_log = .{ .io = io, .name = try std.fmt.allocPrint(arena, "can {s}", .{bus_name}) },
    };
    bridge.node = .init(.of(emu.vbus.can_host.HostCan, &bridge.host));
    try bridge.node.attach(arena, bridge.bus);
    link.bridged = true;
    return bridge;
}

/// Set on Ctrl-C: the run stops after the current slice, exports are finalized.
var interrupt_requested: std.atomic.Value(bool) = .init(false);

fn handleInterrupt(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    interrupt_requested.store(true, .monotonic);
}

/// Routes the first Ctrl-C to `interrupt_requested`. The default action is
/// restored at once, so that a second Ctrl-C terminates the process.
fn catchInterrupt() void {
    if (builtin.os.tag == .windows) return;
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = handleInterrupt },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESETHAND,
    };
    std.posix.sigaction(.INT, &action, null);
}

/// Starts `c2kemu-ui` (next to this executable) attached to the run `key`
/// names. The UI lives on its own: in a process group of its own (a Ctrl-C
/// in the terminal stops the run, not the UI), neither waited for nor ended
/// with the run; it shows the run ended when it goes.
fn openUi(io: Io, arena: std.mem.Allocator, out: *Io.Writer, key: []const u8) !void {
    var directory_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory_len = try std.process.executableDirPath(io, &directory_buffer);
    const argv = try emu.run_registry.uiCommand(arena, directory_buffer[0..directory_len], key);
    const child = try arena.create(std.process.Child);
    child.* = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = if (builtin.os.tag == .windows) null else 0,
    });
    try out.print("--ui: c2kemu-ui started\n", .{});
    // Reaps the UI if it closes before the run ends.
    const reaper = std.Thread.spawn(.{}, reapUi, .{ child, io }) catch return;
    reaper.detach();
}

fn reapUi(child: *std.process.Child, io: Io) void {
    _ = child.wait(io) catch {};
}

/// Routes SIGTERM to `interrupt_requested`, as the first Ctrl-C: the run
/// ends as if interrupted (exports finalized, registry entry removed). A
/// second SIGTERM terminates the process.
fn catchTermination() void {
    if (builtin.os.tag == .windows) return;
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = handleInterrupt },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESETHAND,
    };
    std.posix.sigaction(.TERM, &action, null);
}

/// Prints the compiled-in plugins and their roles.
fn listPlugins(io: Io) !void {
    var buffer: [1024]u8 = undefined;
    var file_writer: Io.File.Writer = .init(.stdout(), io, &buffer);
    const out = &file_writer.interface;
    const descriptors = plugin_registry.descriptors;
    if (descriptors.len == 0) {
        try out.print("no plugins compiled in (zig build -Dplugin=<file>)\n", .{});
    } else {
        try out.print("compiled-in plugins:\n", .{});
        for (descriptors) |descriptor| {
            try out.print("  {s:<24} {f}\n", .{ descriptor.name, emu.board.plugins.RoleList{ .descriptor = descriptor } });
        }
    }
    try out.flush();
}

/// Arguments handed to the option parser.
const ArgList = struct {
    args: []const [:0]const u8,
    index: usize = 0,

    pub fn next(self: *ArgList) ?[:0]const u8 {
        if (self.index == self.args.len) return null;
        defer self.index += 1;
        return self.args[self.index];
    }
};

/// Environment variable making plain runs observable, as `--observable`: set
/// in a development shell, left out in CI, so that the command of a test
/// procedure stays the same in both.
const observable_variable = "C2KEMU_OBSERVABLE";

/// Whether `C2KEMU_OBSERVABLE` makes this run observable: set and neither empty
/// nor `0`, and the run is a plain one (a program, no `--dap`). Options an
/// observable run refuses keep the run plain, with a note.
fn observableFromEnvironment(out: *Io.Writer, environ: *const std.process.Environ.Map, params: Parser) !bool {
    const value = environ.get(observable_variable) orelse return false;
    if (value.len == 0 or std.mem.eql(u8, value, "0")) return false;
    if (params.args.program == null or params.options.dap != null) return false;
    if (params.options.stop_on_null_exec or params.options.watch_write != null) {
        try out.print("{s}: not observable with --stop_on_null_exec or --watch_write\n", .{observable_variable});
        return false;
    }
    return true;
}

/// `--dap stdio` on the command line (scanned before the option parser, which
/// writes to stdout otherwise).
fn dapOnStdio(argv: []const [:0]const u8) bool {
    for (argv[1..], 1..) |arg, i| {
        if (std.mem.eql(u8, arg, "--dap") and i + 1 < argv.len and std.mem.eql(u8, argv[i + 1], "stdio")) return true;
    }
    return false;
}

/// Image files of the command line: the program, then every `--load`, in
/// order (scanned from the raw arguments, as `exportSpecs`).
fn imagePaths(arena: std.mem.Allocator, program: []const u8, argv: []const [:0]const u8) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.append(arena, program);
    var i: usize = 1;
    while (i + 1 < argv.len) : (i += 1) {
        if (!std.mem.eql(u8, argv[i], "--load")) continue;
        try paths.append(arena, argv[i + 1]);
        i += 1;
    }
    return paths.items;
}

/// Entries kept by `--stop_on_null_exec` unless `--history` sets more.
const null_exec_history: u32 = 64;

/// `--watch_write` item: `<address | symbol>[+<words>]`.
fn parseWatch(spec: []const u8, elf: emu.elf.Elf) ?emu.debug_points.Watch {
    var parts = std.mem.splitScalar(u8, spec, '+');
    const place = parts.next() orelse return null;
    const start: u32 = std.fmt.parseInt(u32, place, 0) catch blk: {
        const symbol = elf.findSymbol(place) orelse return null;
        break :blk symbol.value;
    };
    const len: u23 = if (parts.next()) |text| std.fmt.parseInt(u23, text, 0) catch return null else 1;
    if (len == 0 or start > std.math.maxInt(emu.memory.Address)) return null;
    return .{ .start = @intCast(start), .len = len, .access = .write };
}

fn regionName(mem: *const emu.memory.Memory, addr: u32) []const u8 {
    if (addr >= emu.memory.address_space_words) return "<unmapped>";
    return if (mem.regionAt(@intCast(addr))) |region| region.name else "<unmapped>";
}

/// Saves the flash and OTP content to `path`, when given.
fn saveFlashImage(io: Io, arena: std.mem.Allocator, out: *Io.Writer, mem: *const emu.memory.Memory, path: ?[]const u8) !void {
    const file = path orelse return;
    const bytes = try emu.flash_image.encode(arena, mem);
    Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = bytes }) catch |err|
        try out.print("flash image {s}: saving failed ({t})\n", .{ file, err });
}

/// Every `--export` spec and `--vcd` shorthand of the command line, in order.
/// Scanned from the raw arguments since the option parser keeps only the last
/// occurrence of an option.
fn exportSpecs(arena: std.mem.Allocator, argv: []const [:0]const u8) ![]const emu.data_backends.Spec {
    var specs: std.ArrayList(emu.data_backends.Spec) = .empty;
    var i: usize = 1;
    while (i + 1 < argv.len) : (i += 1) {
        const value = argv[i + 1];
        if (std.mem.eql(u8, argv[i], "--export")) {
            try specs.append(arena, try .parse(value));
        } else if (std.mem.eql(u8, argv[i], "--vcd")) {
            try specs.append(arena, .{ .kind = .vcd, .target = .parse(value) });
        } else continue;
        i += 1;
    }
    return specs.items;
}

/// Current UTC date and time, `YYYY-MM-DD HH:MM:SS UTC`.
fn formatDate(io: Io, buffer: []u8) []const u8 {
    const epoch = std.time.epoch;
    const seconds: epoch.EpochSeconds = .{ .secs = @intCast(@max(0, Io.Clock.real.now(io).toSeconds())) };
    const year_day = seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = seconds.getDaySeconds();
    return std.fmt.bufPrint(buffer, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    }) catch unreachable;
}
