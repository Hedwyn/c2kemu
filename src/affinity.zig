//! Thread placement of runs paced to real time (Linux).
//!
//! A paced run is late whenever the emulation thread runs slower than real
//! time, and the scheduler moving that thread between cores makes it run up
//! to 2.4x slower for hundreds of milliseconds (measured on a desktop, core
//! frequency unchanged): slices fell behind by up to 250 ms.
//! Pinned to one core, the thread showed no such episode. The host I/O thread
//! then runs on the other cores, away from the SMT sibling of the emulation
//! core, which it would slow down while busy-waiting.
//!
//! @date: 09.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const CpuSet = linux.cpu_set_t;

/// Where the threads of a paced run go.
pub const Placement = struct {
    /// CPU of the emulation thread.
    emulation_cpu: usize,
    /// CPUs of the host I/O thread.
    io_cpus: CpuSet,
};

/// CPU the calling thread runs on.
pub fn currentCpu() usize {
    if (builtin.os.tag != .linux) return 0;
    var cpu: usize = 0;
    _ = linux.getcpu(&cpu, null);
    return cpu;
}

/// Placement with the emulation thread on `emulation_cpu`. The I/O thread
/// gets the CPUs the process may run on, without `emulation_cpu` and its SMT
/// siblings; without its siblings only, or every allowed CPU, when nothing
/// would be left. `error.CpuNotAllowed` when `emulation_cpu` is not allowed.
pub fn plan(emulation_cpu: usize) !Placement {
    if (builtin.os.tag != .linux) return error.AffinityUnavailable;
    var allowed: CpuSet = undefined;
    if (linux.errno(linux.sched_getaffinity(0, @sizeOf(CpuSet), &allowed)) != .SUCCESS) return error.AffinityUnavailable;
    if (emulation_cpu >= linux.CPU_SETSIZE * 8 or !isSet(allowed, emulation_cpu)) return error.CpuNotAllowed;
    var core = single(emulation_cpu);
    readSiblings(emulation_cpu, &core);
    var io_cpus = without(allowed, core);
    if (isEmpty(io_cpus)) io_cpus = without(allowed, single(emulation_cpu));
    if (isEmpty(io_cpus)) io_cpus = allowed;
    return .{ .emulation_cpu = emulation_cpu, .io_cpus = io_cpus };
}

/// Restricts the calling thread to `set`.
pub fn pinCurrentThread(set: *const CpuSet) !void {
    if (builtin.os.tag != .linux) return error.Unsupported;
    try linux.sched_setaffinity(0, set);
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

/// Adds the SMT siblings of `cpu` to `set`; nothing when sysfs does not list
/// them.
fn readSiblings(cpu: usize, set: *CpuSet) void {
    if (builtin.os.tag != .linux) return;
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
        while (cpu <= last and cpu < linux.CPU_SETSIZE * 8) : (cpu += 1) {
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

test "the I/O thread avoids the emulation CPU when another one is allowed" {
    const placement = try plan(currentCpu());
    // Only CPU allowed: shared.
    if (std.mem.eql(usize, &placement.io_cpus, &single(placement.emulation_cpu))) return;
    try std.testing.expect(!isSet(placement.io_cpus, placement.emulation_cpu));
}
