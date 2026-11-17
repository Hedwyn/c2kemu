//! Thread placement of runs paced to real time (Linux, Windows).
//!
//! A paced run is late whenever the emulation thread runs slower than real
//! time, and the scheduler moving that thread between cores makes it run up
//! to 2.4x slower for hundreds of milliseconds (measured on a desktop, core
//! frequency unchanged): slices fell behind by up to 250 ms.
//! Pinned to one core, the thread showed no such episode. The host I/O thread
//! then runs on the other cores, away from the SMT sibling of the emulation
//! core, which it would slow down while busy-waiting.
//!
//! Windows: only the processor group the process runs in is handled (the
//! first 64 logical CPUs of a group); SMT siblings come from
//! `GetLogicalProcessorInformationEx`, sysfs on Linux.
//!
//! @date: 09.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const CpuSet = if (builtin.os.tag == .linux) linux.cpu_set_t else [1024 / @bitSizeOf(usize)]usize;

const max_cpus = @bitSizeOf(CpuSet);

const win = struct {
    const windows = std.os.windows;
    extern "kernel32" fn GetCurrentProcessorNumber() callconv(.winapi) u32;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) windows.HANDLE;
    extern "kernel32" fn GetCurrentThread() callconv(.winapi) windows.HANDLE;
    extern "kernel32" fn GetProcessAffinityMask(process: windows.HANDLE, process_mask: *usize, system_mask: *usize) callconv(.winapi) i32;
    extern "kernel32" fn SetThreadAffinityMask(thread: windows.HANDLE, mask: usize) callconv(.winapi) usize;
    extern "kernel32" fn GetLogicalProcessorInformationEx(relationship: u32, buffer: ?[*]u8, length: *u32) callconv(.winapi) i32;
    const relation_processor_core = 0;
};

/// Where the threads of a paced run go.
pub const Placement = struct {
    /// CPU of the emulation thread.
    emulation_cpu: usize,
    /// CPUs of the host I/O thread.
    io_cpus: CpuSet,
};

/// CPU the calling thread runs on.
pub fn currentCpu() usize {
    switch (builtin.os.tag) {
        .linux => {
            var cpu: usize = 0;
            _ = linux.getcpu(&cpu, null);
            return cpu;
        },
        .windows => return win.GetCurrentProcessorNumber(),
        else => return 0,
    }
}

/// Placement with the emulation thread on `emulation_cpu`. The I/O thread
/// gets the CPUs the process may run on, without `emulation_cpu` and its SMT
/// siblings; without its siblings only, or every allowed CPU, when nothing
/// would be left. `error.CpuNotAllowed` when `emulation_cpu` is not allowed.
pub fn plan(emulation_cpu: usize) !Placement {
    var allowed: CpuSet = std.mem.zeroes(CpuSet);
    switch (builtin.os.tag) {
        .linux => if (linux.errno(linux.sched_getaffinity(0, @sizeOf(CpuSet), &allowed)) != .SUCCESS) return error.AffinityUnavailable,
        .windows => {
            var process_mask: usize = 0;
            var system_mask: usize = 0;
            if (win.GetProcessAffinityMask(win.GetCurrentProcess(), &process_mask, &system_mask) == 0) return error.AffinityUnavailable;
            allowed[0] = process_mask;
        },
        else => return error.AffinityUnavailable,
    }
    if (emulation_cpu >= max_cpus or !isSet(allowed, emulation_cpu)) return error.CpuNotAllowed;
    var core = single(emulation_cpu);
    readSiblings(emulation_cpu, &core);
    var io_cpus = without(allowed, core);
    if (isEmpty(io_cpus)) io_cpus = without(allowed, single(emulation_cpu));
    if (isEmpty(io_cpus)) io_cpus = allowed;
    return .{ .emulation_cpu = emulation_cpu, .io_cpus = io_cpus };
}

/// Restricts the calling thread to `set`.
pub fn pinCurrentThread(set: *const CpuSet) !void {
    switch (builtin.os.tag) {
        .linux => try linux.sched_setaffinity(0, set),
        .windows => {
            if (set[0] == 0) return error.CpuNotAllowed;
            if (win.SetThreadAffinityMask(win.GetCurrentThread(), set[0]) == 0) return error.AffinityUnavailable;
        },
        else => return error.Unsupported,
    }
}

pub fn single(cpu: usize) CpuSet {
    var set = std.mem.zeroes(CpuSet);
    set[cpu / @bitSizeOf(usize)] |= @as(usize, 1) << @intCast(cpu % @bitSizeOf(usize));
    return set;
}

fn isSet(set: CpuSet, cpu: usize) bool {
    return set[cpu / @bitSizeOf(usize)] & (@as(usize, 1) << @intCast(cpu % @bitSizeOf(usize))) != 0;
}

fn isEmpty(set: CpuSet) bool {
    for (set) |word| if (word != 0) return false;
    return true;
}

fn without(set: CpuSet, removed: CpuSet) CpuSet {
    var result = set;
    for (&result, removed) |*word, r| word.* &= ~r;
    return result;
}

/// Adds the SMT siblings of `cpu` to `set`; nothing when the OS does not list
/// them.
fn readSiblings(cpu: usize, set: *CpuSet) void {
    switch (builtin.os.tag) {
        .linux => readSiblingsSysfs(cpu, set),
        .windows => readSiblingsWindows(cpu, set),
        else => {},
    }
}

fn readSiblingsWindows(cpu: usize, set: *CpuSet) void {
    var length: u32 = 0;
    _ = win.GetLogicalProcessorInformationEx(win.relation_processor_core, null, &length);
    if (length == 0 or length > 1 << 20) return;
    var storage: [4096]u8 align(8) = undefined;
    var heap_buffer: ?[]align(8) u8 = null;
    defer if (heap_buffer) |b| std.heap.page_allocator.free(b);
    const buffer: []u8 = if (length <= storage.len) storage[0..length] else blk: {
        heap_buffer = std.heap.page_allocator.alignedAlloc(u8, .@"8", length) catch return;
        break :blk heap_buffer.?;
    };
    if (win.GetLogicalProcessorInformationEx(win.relation_processor_core, buffer.ptr, &length) == 0) return;
    addCoreSiblings(buffer[0..length], cpu, set);
}

/// Adds to `set` the CPUs of the core holding `cpu`, from the records of
/// `GetLogicalProcessorInformationEx(RelationProcessorCore)` (group 0 only).
fn addCoreSiblings(records: []const u8, cpu: usize, set: *CpuSet) void {
    const word = @sizeOf(usize);
    const mask_offset = 32; // header (8), flags (2), reserved (20), group count (2)
    var offset: usize = 0;
    while (offset + mask_offset + word + 2 <= records.len) {
        const size = std.mem.readInt(u32, records[offset + 4 ..][0..4], .little);
        if (size < mask_offset + word + 8 or offset + size > records.len) return;
        const relationship = std.mem.readInt(u32, records[offset..][0..4], .little);
        const groups = std.mem.readInt(u16, records[offset + 30 ..][0..2], .little);
        const group_size = word + 8; // mask, group (2), reserved (6)
        if (relationship == win.relation_processor_core) {
            for (0..groups) |g| {
                const at = offset + mask_offset + g * group_size;
                if (at + group_size > offset + size) break;
                const mask = std.mem.readInt(usize, records[at..][0..word], .little);
                const group = std.mem.readInt(u16, records[at + word ..][0..2], .little);
                if (group == 0 and cpu < @bitSizeOf(usize) and mask & (@as(usize, 1) << @intCast(cpu)) != 0) set[0] |= mask;
            }
        }
        offset += size;
    }
}

fn readSiblingsSysfs(cpu: usize, set: *CpuSet) void {
    var path_buffer: [96]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/sys/devices/system/cpu/cpu{d}/topology/thread_siblings_list", .{cpu}, 0) catch return;
    const fd_result = linux.open(path, .{ .CLOEXEC = true }, 0);
    if (linux.errno(fd_result) != .SUCCESS) return;
    const fd: linux.fd_t = @intCast(fd_result);
    defer _ = linux.close(fd);
    var buffer: [128]u8 = undefined;
    const len_result = linux.read(fd, &buffer, buffer.len);
    if (linux.errno(len_result) != .SUCCESS) return;
    addList(std.mem.trim(u8, buffer[0..len_result], " \n"), set);
}

/// Adds the CPUs of a sysfs CPU list (`0-1,8`) to `set`. Stops at the first
/// malformed entry.
fn addList(list: []const u8, set: *CpuSet) void {
    var entries = std.mem.splitScalar(u8, list, ',');
    while (entries.next()) |entry| {
        const dash = std.mem.indexOfScalar(u8, entry, '-');
        const first = std.fmt.parseInt(usize, entry[0 .. dash orelse entry.len], 10) catch return;
        const last = if (dash) |d| std.fmt.parseInt(usize, entry[d + 1 ..], 10) catch return else first;
        var cpu = first;
        while (cpu <= last and cpu < max_cpus) : (cpu += 1) {
            set[cpu / @bitSizeOf(usize)] |= @as(usize, 1) << @intCast(cpu % @bitSizeOf(usize));
        }
    }
}

test "CPU lists" {
    var set = std.mem.zeroes(CpuSet);
    addList("0-1,8", &set);
    try std.testing.expect(isSet(set, 0) and isSet(set, 1) and isSet(set, 8));
    try std.testing.expect(!isSet(set, 2) and !isSet(set, 7));
}

test "core records give the SMT siblings" {
    // Two records (CPUs 0-1 and 2-3), 1 group each.
    const word = @sizeOf(usize);
    const size = 32 + word + 8;
    var buffer = std.mem.zeroes([2 * size]u8);
    for ([_]usize{ 0b0011, 0b1100 }, 0..) |mask, i| {
        const base = i * size;
        std.mem.writeInt(u32, buffer[base..][0..4], 0, .little);
        std.mem.writeInt(u32, buffer[base + 4 ..][0..4], size, .little);
        std.mem.writeInt(u16, buffer[base + 30 ..][0..2], 1, .little);
        std.mem.writeInt(usize, buffer[base + 32 ..][0..word], mask, .little);
    }
    var set = single(2);
    addCoreSiblings(&buffer, 2, &set);
    try std.testing.expect(isSet(set, 2) and isSet(set, 3));
    try std.testing.expect(!isSet(set, 0) and !isSet(set, 1));
}

test "the I/O thread avoids the emulation CPU when another one is allowed" {
    const placement = try plan(currentCpu());
    // Only CPU allowed: shared.
    if (std.mem.eql(usize, &placement.io_cpus, &single(placement.emulation_cpu))) return;
    try std.testing.expect(!isSet(placement.io_cpus, placement.emulation_cpu));
}
