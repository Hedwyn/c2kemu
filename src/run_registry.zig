//! Registry of observable runs: how a UI finds the headless runs it may
//! attach to (`c2kemu --observable`), without being told their ports.
//!
//! Each observable run writes one file, named after its process id, in a
//! per-user directory (`directory`): its debug port, program image, board
//! file, name and start time. The run removes the file when it ends; a run
//! killed without a chance to do so leaves it behind, and `list` skips and
//! deletes the entries whose process is gone.
//!
//! @date: 02.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

/// One observable run.
pub const Entry = struct {
    pid: i64,
    /// TCP port of its debug adapter (DAP), on the loopback interface.
    dapPort: u16,
    /// Program image, as given on its command line.
    image: []const u8,
    /// Board file, empty without one.
    board: []const u8 = "",
    /// `--name` of `--observable` / `--ui`, the image's file name by default.
    name: []const u8,
    /// Seconds since the Unix epoch.
    startTime: i64,
};

/// Directory of the registry, allocated with `gpa`: `$XDG_RUNTIME_DIR/c2kemu`
/// (`/tmp/c2kemu-<uid>` without it) on Linux, `%LOCALAPPDATA%\c2kemu\run` on
/// Windows. Null when the environment names no place for it.
pub fn directory(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map) !?[]u8 {
    switch (builtin.os.tag) {
        .windows => {
            const base = environ.get("LOCALAPPDATA") orelse return null;
            return try std.fs.path.join(gpa, &.{ base, "c2kemu", "run" });
        },
        else => {
            if (environ.get("XDG_RUNTIME_DIR")) |base| if (base.len != 0) return try std.fs.path.join(gpa, &.{ base, "c2kemu" });
            const uid: u32 = if (builtin.os.tag == .linux) std.os.linux.getuid() else 0;
            return try std.fmt.allocPrint(gpa, "/tmp/c2kemu-{d}", .{uid});
        },
    }
}

/// Process id of this process.
pub fn currentPid() i64 {
    return switch (builtin.os.tag) {
        .linux => std.os.linux.getpid(),
        .windows => std.os.windows.GetCurrentProcessId(),
        else => 0,
    };
}

/// Whether process `pid` still exists. True when it cannot be told.
pub fn isAlive(pid: i64) bool {
    switch (builtin.os.tag) {
        .linux => {
            const id = std.math.cast(std.os.linux.pid_t, pid) orelse return false;
            if (id <= 0) return false;
            // Signal 0: existence and permission checks only.
            return switch (std.os.linux.errno(std.os.linux.kill(id, @enumFromInt(0)))) {
                .SRCH => false,
                else => true,
            };
        },
        .windows => {
            const id = std.math.cast(u32, pid) orelse return false;
            const handle = win.OpenProcess(win.process_query_limited_information, 0, id) orelse return false;
            defer _ = win.CloseHandle(handle);
            var code: u32 = 0;
            if (win.GetExitCodeProcess(handle, &code) == 0) return true;
            return code == win.still_active;
        },
        else => return true,
    }
}

const win = struct {
    const windows = std.os.windows;
    extern "kernel32" fn OpenProcess(access: u32, inherit: i32, pid: u32) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn GetExitCodeProcess(process: windows.HANDLE, code: *u32) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(handle: windows.HANDLE) callconv(.winapi) i32;
    const process_query_limited_information = 0x1000;
    const still_active = 259;
};

fn fileName(buffer: []u8, pid: i64) []const u8 {
    return std.fmt.bufPrint(buffer, "{d}.json", .{pid}) catch unreachable;
}

/// Writes `entry` to the registry in `dir_path` (created when missing).
/// Written to a temporary file first: a lister never reads half an entry.
pub fn write(gpa: std.mem.Allocator, io: Io, dir_path: []const u8, entry: Entry) !void {
    try Io.Dir.cwd().createDirPath(io, dir_path);
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    const text = try std.json.Stringify.valueAlloc(gpa, entry, .{});
    defer gpa.free(text);
    var name_buffer: [32]u8 = undefined;
    var temporary_buffer: [40]u8 = undefined;
    const name = fileName(&name_buffer, entry.pid);
    const temporary = std.fmt.bufPrint(&temporary_buffer, "{s}.tmp", .{name}) catch unreachable;
    try dir.writeFile(io, .{ .sub_path = temporary, .data = text });
    try Io.Dir.rename(dir, temporary, dir, name, io);
}

/// Removes the entry of `pid`, if any.
pub fn remove(io: Io, dir_path: []const u8, pid: i64) void {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{}) catch return;
    defer dir.close(io);
    var name_buffer: [32]u8 = undefined;
    dir.deleteFile(io, fileName(&name_buffer, pid)) catch {};
}

/// The entries of live runs, oldest first, allocated with `arena`. Entries of
/// processes that are gone, and unreadable ones, are deleted. An absent
/// directory lists nothing.
pub fn list(arena: std.mem.Allocator, io: Io, dir_path: []const u8) ![]Entry {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);
    var entries: std.ArrayList(Entry) = .empty;
    var stale: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |item| {
        if (item.kind != .file or !std.mem.endsWith(u8, item.name, ".json")) continue;
        const name = try arena.dupe(u8, item.name);
        const text = dir.readFileAlloc(io, name, arena, .limited(64 << 10)) catch continue;
        const entry = std.json.parseFromSliceLeaky(Entry, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
            try stale.append(arena, name);
            continue;
        };
        if (!isAlive(entry.pid)) {
            try stale.append(arena, name);
            continue;
        }
        try entries.append(arena, entry);
    }
    // Deleted once the iteration is over: the directory is not changed under it.
    for (stale.items) |name| dir.deleteFile(io, name) catch {};
    std.mem.sort(Entry, entries.items, {}, olderFirst);
    return entries.items;
}

fn olderFirst(_: void, a: Entry, b: Entry) bool {
    return if (a.startTime != b.startTime) a.startTime < b.startTime else a.pid < b.pid;
}

/// The entry `key` names: a process id, then a run name, then a debug port.
pub fn find(entries: []const Entry, key: []const u8) ?Entry {
    const number = std.fmt.parseInt(i64, key, 10) catch null;
    if (number) |pid| for (entries) |entry| {
        if (entry.pid == pid) return entry;
    };
    for (entries) |entry| if (std.mem.eql(u8, entry.name, key)) return entry;
    if (number) |port| for (entries) |entry| {
        if (entry.dapPort == port) return entry;
    };
    return null;
}

/// Command line that opens the UI (`c2kemu-ui`, in `exe_directory`: next to the
/// emulator) on the run `key` names (`find`), for `c2kemu --ui`.
pub fn uiCommand(gpa: std.mem.Allocator, exe_directory: []const u8, key: []const u8) ![]const []const u8 {
    const argv = try gpa.alloc([]const u8, 3);
    argv[0] = try std.fs.path.join(gpa, &.{ exe_directory, "c2kemu-ui" });
    argv[1] = "--attach";
    argv[2] = key;
    return argv;
}

test "the UI is started next to the emulator, on the run's key" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const argv = try uiCommand(arena_state.allocator(), "/opt/c2kemu/bin", "4242");
    try std.testing.expectEqual(3, argv.len);
    const expected = try std.fs.path.join(arena_state.allocator(), &.{ "/opt/c2kemu/bin", "c2kemu-ui" });
    try std.testing.expectEqualStrings(expected, argv[0]);
    try std.testing.expectEqualStrings("--attach", argv[1]);
    try std.testing.expectEqualStrings("4242", argv[2]);
}

test "entries are written, listed, found and removed; stale ones are deleted" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir_path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/registry", .{tmp.sub_path});

    // Nothing yet: no directory.
    try t.expectEqual(0, (try list(arena, t.io, dir_path)).len);

    const own = currentPid();
    try write(t.allocator, t.io, dir_path, .{ .pid = own, .dapPort = 4711, .image = "fw.out", .board = "board.toml", .name = "bench", .startTime = 20 });
    // A process that cannot exist (above any pid_max), and a file that is not an entry.
    const gone: i64 = 1 << 40;
    try write(t.allocator, t.io, dir_path, .{ .pid = gone, .dapPort = 4712, .image = "old.out", .name = "old", .startTime = 10 });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "registry/7.json", .data = "not json" });

    const entries = try list(arena, t.io, dir_path);
    try t.expectEqual(1, entries.len);
    try t.expectEqual(own, entries[0].pid);
    try t.expectEqual(4711, entries[0].dapPort);
    try t.expectEqualStrings("fw.out", entries[0].image);
    try t.expectEqualStrings("board.toml", entries[0].board);
    try t.expectEqualStrings("bench", entries[0].name);
    // The stale and broken entries were deleted.
    var name_buffer: [32]u8 = undefined;
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, try std.fmt.bufPrint(&name_buffer, "registry/{d}.json", .{gone}), .{}));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "registry/7.json", .{}));

    var pid_text: [24]u8 = undefined;
    try t.expectEqual(own, find(entries, try std.fmt.bufPrint(&pid_text, "{d}", .{own})).?.pid);
    try t.expectEqual(own, find(entries, "bench").?.pid);
    try t.expectEqual(own, find(entries, "4711").?.pid);
    try t.expectEqual(null, find(entries, "other"));

    remove(t.io, dir_path, own);
    try t.expectEqual(0, (try list(arena, t.io, dir_path)).len);
}
