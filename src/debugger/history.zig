//! Control-flow history: the last taken branches, calls, returns and interrupt
//! entries of the CPU. Finding why a program stopped (a return to address 0, a
//! call through a null pointer) needs to know where the execution came from,
//! which the PC alone does not tell.
//!
//! The ring only records when enabled at startup (`Cpu.enableHistory`): the CPU
//! then runs block handlers that push an entry at each taken control transfer,
//! and the others run unchanged.
//!
//! @date: 24.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

const memory = @import("../memory.zig");

const Address = memory.Address;

pub const Kind = enum(u3) {
    /// Taken jump or conditional branch.
    branch,
    call,
    /// Return from a function.
    ret,
    /// Interrupt, trap or illegal-instruction entry: `source` is the address
    /// execution resumes at after the handler.
    interrupt,
    /// Return from an interrupt handler.
    interrupt_return,

    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .branch => "branch",
            .call => "call",
            .ret => "return",
            .interrupt => "interrupt",
            .interrupt_return => "iret",
        };
    }
};

pub const Entry = struct {
    /// CPU cycle count at the start of the instruction.
    cycle: u64,
    /// Address of the transferring instruction.
    source: Address,
    target: Address,
    kind: Kind,
};

/// Fixed-size ring keeping the most recent entries.
pub const History = struct {
    entries: []Entry,
    /// Entries pushed so far, the ones overwritten included.
    pushed: u64 = 0,

    /// `len` entries, rounded up to a power of two.
    pub fn init(gpa: std.mem.Allocator, capacity: usize) std.mem.Allocator.Error!History {
        const entries = try gpa.alloc(Entry, std.math.ceilPowerOfTwoAssert(usize, @max(capacity, 2)));
        return .{ .entries = entries };
    }

    pub fn deinit(self: *History, gpa: std.mem.Allocator) void {
        gpa.free(self.entries);
        self.* = undefined;
    }

    pub inline fn push(self: *History, entry: Entry) void {
        self.entries[self.pushed & (self.entries.len - 1)] = entry;
        self.pushed += 1;
    }

    /// Entries held, at most the capacity.
    pub fn len(self: *const History) usize {
        return @intCast(@min(self.pushed, self.entries.len));
    }

    /// The `index`-th entry from the oldest one held.
    pub fn at(self: *const History, index: usize) Entry {
        std.debug.assert(index < self.len());
        return self.entries[(self.pushed - self.len() + index) & (self.entries.len - 1)];
    }

    /// Writes the newest `count` entries, oldest first. `names` resolves
    /// addresses to symbols.
    pub fn write(self: *const History, w: *std.Io.Writer, count: usize, names: ?Names) std.Io.Writer.Error!void {
        const shown = @min(count, self.len());
        const skipped = self.len() - shown;
        for (skipped..self.len()) |index| {
            const entry = self.at(index);
            try w.print("  {d:>12}  {s:<9} 0x{x:0>6}", .{ entry.cycle, entry.kind.label(), entry.source });
            if (names) |n| try n.write(w, entry.source);
            try w.print(" -> 0x{x:0>6}", .{entry.target});
            if (names) |n| try n.write(w, entry.target);
            try w.writeAll("\n");
        }
    }
};

/// Names code addresses in reports: ` <main+0x12>` or nothing.
pub const Names = struct {
    symbols: []const @import("../elf.zig").Symbol,

    /// Writes the function symbol covering `addr`, if any.
    pub fn write(self: Names, w: *std.Io.Writer, addr: Address) std.Io.Writer.Error!void {
        var best: ?@import("../elf.zig").Symbol = null;
        for (self.symbols) |symbol| {
            if (symbol.kind != .func or symbol.isUndefined() or symbol.isAbsolute() or symbol.value > addr) continue;
            if (best == null or symbol.value > best.?.value) best = symbol;
        }
        const symbol = best orelse return;
        try w.print(" <{s}", .{symbol.name});
        if (addr != symbol.value) try w.print("+0x{x}", .{addr - symbol.value});
        try w.writeAll(">");
    }
};

test "ring keeps the newest entries in order" {
    var history = try History.init(std.testing.allocator, 4);
    defer history.deinit(std.testing.allocator);
    for (0..6) |k| history.push(.{ .cycle = k, .source = @intCast(k), .target = 0, .kind = .call });
    try std.testing.expectEqual(@as(usize, 4), history.len());
    try std.testing.expectEqual(@as(u64, 2), history.at(0).cycle);
    try std.testing.expectEqual(@as(u64, 5), history.at(3).cycle);
}
