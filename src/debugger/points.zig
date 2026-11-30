//! Breakpoint and watchpoint sets of the debugger, as the CPU and the memory
//! consult them while code runs.
//!
//! Both sets are only looked at on paths that are already slow: the CPU checks
//! breakpoints when it decodes an instruction (decoded instructions are cached),
//! the memory checks watchpoints on accesses to pages that hold one (such pages
//! leave the fast access path). A run without a debugger, or with empty sets,
//! runs the same code as before. The sets are changed by the debugger's control
//! layer (`control.zig`), which then has the caches and page flags refreshed.
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

const Address = u22;

/// Why the debugger stopped the CPU, as left by the CPU or the memory for the
/// run loop.
pub const Halt = enum(u8) {
    none,
    /// The CPU reached a breakpoint: PC points to it, the instruction there is
    /// not executed yet.
    breakpoint,
    /// The last instruction accessed a watched range: it completed, PC points
    /// to the next one.
    watchpoint,
    /// A caught exception (`Cpu.caught`).
    exception,
    /// The CPU is about to execute a zero word (`Cpu.null_exec`): PC points
    /// to it.
    null_exec,
    /// A device asked the run to stop (`Memory.run_stop`): not a debugger
    /// stop, the run loop of the host handles it.
    run_stop,
};

/// Device events the debugger may stop on instead of letting the program
/// handle them.
pub const Exception = enum {
    /// Illegal-instruction trap: stops in its handler, entered.
    illegal_instruction,
    /// Non-maskable interrupt: stops in its handler, entered.
    nmi,
    /// Watchdog or NMI watchdog reset: stops before the reset, which happens
    /// when execution resumes.
    watchdog_reset,
};

pub const Exceptions = std.EnumSet(Exception);

/// Breakpoint addresses. A user breakpoint and a temporary one (set by step
/// over / step out) may share an address.
pub const Breakpoints = struct {
    entries: std.AutoArrayHashMapUnmanaged(Address, Owners) = .empty,

    pub const Owners = packed struct(u3) {
        user: bool = false,
        temporary: bool = false,
        /// A live watch samples variables when execution reaches the address
        /// (`Control.sampler`); never stops the CPU.
        sample: bool = false,
    };

    pub fn deinit(self: *Breakpoints, gpa: std.mem.Allocator) void {
        self.entries.deinit(gpa);
    }

    pub fn contains(self: *const Breakpoints, pc: Address) bool {
        return self.entries.contains(pc);
    }

    /// Adds `owner` at `pc`. True when `pc` had no
    /// breakpoint before.
    pub fn add(self: *Breakpoints, gpa: std.mem.Allocator, pc: Address, owner: Owner) !bool {
        const slot = try self.entries.getOrPut(gpa, pc);
        if (!slot.found_existing) slot.value_ptr.* = .{};
        switch (owner) {
            .user => slot.value_ptr.user = true,
            .temporary => slot.value_ptr.temporary = true,
            .sample => slot.value_ptr.sample = true,
        }
        return !slot.found_existing;
    }

    /// Removes `owner` at `pc`. True when `pc` has no breakpoint left.
    pub fn remove(self: *Breakpoints, pc: Address, owner: Owner) bool {
        const owners = self.entries.getPtr(pc) orelse return false;
        switch (owner) {
            .user => owners.user = false,
            .temporary => owners.temporary = false,
            .sample => owners.sample = false,
        }
        if (owners.user or owners.temporary or owners.sample) return false;
        _ = self.entries.swapRemove(pc);
        return true;
    }

    pub const Owner = enum { user, temporary, sample };
};

/// Kind of a data access.
pub const Access = enum(u2) {
    read = 1,
    write = 2,
    /// Watch kind only: reads and writes.
    any = 3,

    pub fn covers(self: Access, access: Access) bool {
        return @intFromEnum(self) & @intFromEnum(access) != 0;
    }
};

/// A watched word range.
pub const Watch = struct {
    start: Address,
    /// In words, at least 1.
    len: u23,
    access: Access,

    pub fn end(self: Watch) u23 {
        return @as(u23, self.start) + self.len;
    }

    /// Whether the `len` words at `addr` overlap the range.
    pub fn overlaps(self: Watch, addr: Address, len: u23) bool {
        return addr < self.end() and self.start < @as(u23, addr) + len;
    }
};

/// The access that stopped the CPU on a watchpoint.
pub const Hit = struct {
    /// Index of the watch in `Watches.items`.
    index: usize,
    /// First word accessed (the even one of a 32-bit access).
    addr: Address,
    access: Access,
};

pub const Watches = struct {
    items: std.ArrayList(Watch) = .empty,

    pub fn deinit(self: *Watches, gpa: std.mem.Allocator) void {
        self.items.deinit(gpa);
    }

    /// The first watch covering a `kind` access to the `len` words at `addr`.
    pub fn find(self: *const Watches, addr: Address, len: u23, kind: Access) ?usize {
        for (self.items.items, 0..) |watch, i| {
            if (watch.access.covers(kind) and watch.overlaps(addr, len)) return i;
        }
        return null;
    }
};

const testing = std.testing;

test "breakpoints: user and temporary owners share an address" {
    var set: Breakpoints = .{};
    defer set.deinit(testing.allocator);
    try testing.expect(try set.add(testing.allocator, 0x100, .user));
    try testing.expect(!try set.add(testing.allocator, 0x100, .temporary));
    try testing.expect(!set.remove(0x100, .temporary));
    try testing.expect(set.contains(0x100));
    try testing.expect(set.remove(0x100, .user));
    try testing.expect(!set.contains(0x100));
}

test "watches: overlap and access kind" {
    var set: Watches = .{};
    defer set.deinit(testing.allocator);
    try set.items.append(testing.allocator, .{ .start = 0x101, .len = 2, .access = .write });
    try testing.expectEqual(null, set.find(0x100, 1, .write));
    try testing.expectEqual(0, set.find(0x100, 2, .write));
    try testing.expectEqual(0, set.find(0x102, 1, .write));
    try testing.expectEqual(null, set.find(0x103, 1, .write));
    try testing.expectEqual(null, set.find(0x101, 1, .read));
}
