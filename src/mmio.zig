//! Memory-mapped peripheral registers.
//!
//! Peripherals are emulated as devices attached to an address range of `Memory`:
//! CPU accesses falling in that range are handed to the device instead of plain
//! storage, and devices are advanced with CPU cycles so that hardware-driven state
//! (status flags, counters) can change over time. Devices report when their state
//! next changes on its own, so that they are only advanced then, or before an
//! access, rather than after every instruction.
//!
//! `RegisterFile` implements the register semantics shared by most C2000
//! peripherals (read-only, write-1-to-clear, write-only and key-protected bits)
//! from a static register table, so device models only add the behaviour that is
//! specific to their peripheral.
//!
//! A device reset brings devices back to their reset state: register files to
//! their reset values, internal state (counters, running measurements) cleared.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

/// Word offset from the base address of a device.
pub const Offset = u22;

/// Device reset kinds. Both bring devices back to their reset state; they differ
/// in what happens to RAM, which only a power-on reset clears.
pub const ResetKind = enum { power_on, warm };

pub const Width = enum {
    w16,
    w32,

    pub fn words(self: Width) u2 {
        return switch (self) {
            .w16 => 1,
            .w32 => 2,
        };
    }

    pub fn mask(self: Width) u32 {
        return switch (self) {
            .w16 => 0xFFFF,
            .w32 => 0xFFFF_FFFF,
        };
    }
};

/// Type-erased device attached to `Memory`.
///
/// 32-bit accesses are even-aligned (the CPU ignores the address LSB), with the
/// low half at the even offset. Reads may have side effects.
pub const Device = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        read: *const fn (ctx: *anyopaque, offset: Offset, width: Width) u32,
        write: *const fn (ctx: *anyopaque, offset: Offset, value: u32, width: Width) void,
        /// Advances device time by `cycles` CPU cycles. Null for devices with no
        /// time-dependent state.
        tick: ?*const fn (ctx: *anyopaque, cycles: u64) void,
        /// CPU cycles until the device state next changes on its own,
        /// `maxInt(u64)` when it never does. Set along with `tick`.
        cycles_until_change: ?*const fn (ctx: *anyopaque) u64,
        /// CPU cycles until the next change the CPU can observe or that
        /// reaches another device: interrupt requests, reset or NMI requests,
        /// pushes into other devices (`memory.Sink`) and trace edges stamped
        /// at the time they are reported. Changes before then stay inside the
        /// device and are caught up when it is next accessed or advanced.
        /// Null stands for `cycles_until_change`; never later than it.
        cycles_until_observable: ?*const fn (ctx: *anyopaque) u64 = null,
        /// Reads at `offset` without advancing the device first, or returns
        /// null when the read must see the device advanced (then made through
        /// `read`). Registers only changing at the times reported by
        /// `cycles_until_change` (e.g. flags), as opposed to values computed
        /// from elapsed time (e.g. counters), can be read without advancing the
        /// device, which keeps status polling cheap. Reads skipping the advance
        /// may change registers (e.g. clear-on-read flags) but not when the
        /// device next changes state.
        read_unsynced: *const fn (ctx: *anyopaque, offset: Offset, width: Width) ?u32,
        /// Reads at `offset` without any effect on the device (clear-on-read
        /// flags, FIFO pops...): how a debugger displays registers.
        peek: *const fn (ctx: *anyopaque, offset: Offset, width: Width) u32,
        /// Brings the device back to its reset state. Null for devices without
        /// state (plain storage behaviour).
        reset: ?*const fn (ctx: *anyopaque, kind: ResetKind) void,
    };

    /// Wraps `ptr`, whose type provides `read` and `write` with the `VTable`
    /// signatures (minus the context), optionally `tick` along with
    /// `cyclesUntilChange`, `cyclesUntilObservable` and `readNeedsSync` (`fn (Offset) bool`), `reset`, and
    /// `peek` (`read`'s signature, on `*const T`), all public. Without
    /// `readNeedsSync`, every read of a device with `tick` sees it advanced;
    /// devices without `tick` never need it. Devices whose reads have side
    /// effects must provide `peek`: without it, `read` stands for it.
    pub fn of(comptime T: type, ptr: *T) Device {
        const gen = struct {
            fn readFn(ctx: *anyopaque, offset: Offset, width: Width) u32 {
                const self: *T = @ptrCast(@alignCast(ctx));
                return self.read(offset, width);
            }

            fn writeFn(ctx: *anyopaque, offset: Offset, value: u32, width: Width) void {
                const self: *T = @ptrCast(@alignCast(ctx));
                self.write(offset, value, width);
            }

            fn readUnsyncedFn(ctx: *anyopaque, offset: Offset, width: Width) ?u32 {
                if (@hasDecl(T, "tick")) {
                    if (!@hasDecl(T, "readNeedsSync") or T.readNeedsSync(offset)) return null;
                }
                const self: *T = @ptrCast(@alignCast(ctx));
                return self.read(offset, width);
            }

            fn peekFn(ctx: *anyopaque, offset: Offset, width: Width) u32 {
                const self: *T = @ptrCast(@alignCast(ctx));
                return if (@hasDecl(T, "peek")) self.peek(offset, width) else self.read(offset, width);
            }

            fn tickFn(ctx: *anyopaque, cycles: u64) void {
                const self: *T = @ptrCast(@alignCast(ctx));
                self.tick(cycles);
            }

            fn cyclesUntilChangeFn(ctx: *anyopaque) u64 {
                const self: *T = @ptrCast(@alignCast(ctx));
                return self.cyclesUntilChange();
            }

            fn cyclesUntilObservableFn(ctx: *anyopaque) u64 {
                const self: *T = @ptrCast(@alignCast(ctx));
                return self.cyclesUntilObservable();
            }

            fn resetFn(ctx: *anyopaque, kind: ResetKind) void {
                const self: *T = @ptrCast(@alignCast(ctx));
                self.reset(kind);
            }

            const vtable: VTable = .{
                .read = readFn,
                .write = writeFn,
                .tick = if (@hasDecl(T, "tick")) tickFn else null,
                .cycles_until_change = if (@hasDecl(T, "tick")) cyclesUntilChangeFn else null,
                .cycles_until_observable = if (@hasDecl(T, "cyclesUntilObservable")) cyclesUntilObservableFn else null,
                .read_unsynced = readUnsyncedFn,
                .peek = peekFn,
                .reset = if (@hasDecl(T, "reset")) resetFn else null,
            };
        };
        return .{ .ctx = ptr, .vtable = &gen.vtable };
    }

    pub fn read(self: Device, offset: Offset, width: Width) u32 {
        return self.vtable.read(self.ctx, offset, width);
    }

    pub fn write(self: Device, offset: Offset, value: u32, width: Width) void {
        self.vtable.write(self.ctx, offset, value, width);
    }
};

/// Key field of a key-protected register.
pub const Key = struct {
    mask: u32,
    value: u32,
};

/// Static description of one register. Bits not covered by any mask are plain
/// read/write.
pub const Register = struct {
    name: []const u8,
    /// Word offset from the device base. 32-bit registers are even-aligned.
    offset: Offset,
    width: Width = .w16,
    reset: u32 = 0,
    /// Bits ignoring CPU writes. Device logic still updates them through `set`.
    read_only: u32 = 0,
    /// Bits cleared by writing 1, left unchanged by writing 0.
    w1c: u32 = 0,
    /// Bits reading as 0. CPU writes still store them, for device logic to use.
    write_only: u32 = 0,
    /// CPU writes are ignored unless they carry the key. Key bits are never
    /// stored and read as 0.
    key: ?Key = null,
};

/// Register storage and CPU access semantics for the register table `table`.
///
/// Offsets inside the frame that hold no register read as 0 and ignore writes.
/// A 16-bit access to a 32-bit register only affects the addressed half: a key
/// lying (even partly) in the other half is then missing and the write is ignored.
/// A 32-bit access over two 16-bit registers is split into two 16-bit accesses.
pub fn RegisterFile(comptime table: []const Register) type {
    const frame = Frame(table, &identity(table.len));

    return struct {
        values: [table.len]u32,

        const Self = @This();

        pub const registers: [table.len]Register = table[0..table.len].*;
        /// Number of words spanned by the register table.
        pub const len = frame.words;

        pub const init: Self = blk: {
            var values: [table.len]u32 = undefined;
            for (table, 0..) |reg, i| values[i] = reg.reset;
            break :blk .{ .values = values };
        };

        pub fn index(comptime name: []const u8) usize {
            return comptime tableIndex(table, name) orelse @compileError("no register named " ++ name);
        }

        pub fn offsetOf(comptime name: []const u8) Offset {
            return table[index(name)].offset;
        }

        /// Raw stored value, as seen by device logic.
        pub fn get(self: *const Self, comptime name: []const u8) u32 {
            return self.values[index(name)];
        }

        /// Sets the raw stored value, bypassing CPU access semantics.
        pub fn set(self: *Self, comptime name: []const u8, value: u32) void {
            self.values[index(name)] = value;
        }

        pub fn read(self: *const Self, offset: Offset, width: Width) u32 {
            return frame.read(&self.values, offset, width);
        }

        pub fn write(self: *Self, offset: Offset, value: u32, width: Width) void {
            frame.write(&self.values, offset, value, width);
        }
    };
}

/// Register file of a peripheral whose register table differs from one device
/// to another: one table per `Layout` value, the layout chosen when the file
/// is created. CPU accesses follow `RegisterFile` semantics on the table of
/// the layout.
///
/// Device logic names registers across all tables: a register missing from the
/// layout reads 0 through `get` and ignores `set`, and `find` returns null.
pub fn LayoutRegisterFile(comptime Layout: type, comptime tables: std.enums.EnumFieldStruct(Layout, []const Register, null)) type {
    const layouts = std.enums.values(Layout);

    // Register names of every table, each stored once.
    const names: []const []const u8 = blk: {
        var list: []const []const u8 = &.{};
        for (layouts) |layout| {
            for (@field(tables, @tagName(layout))) |reg| {
                for (list) |name| {
                    if (std.mem.eql(u8, name, reg.name)) break;
                } else list = list ++ .{reg.name};
            }
        }
        break :blk list;
    };

    const Layouts = struct {
        fn table(comptime layout: Layout) []const Register {
            return @field(tables, @tagName(layout));
        }

        /// Storage slot of each register of the layout's table.
        fn store(comptime layout: Layout) [table(layout).len]usize {
            var s: [table(layout).len]usize = undefined;
            for (table(layout), 0..) |reg, i| s[i] = nameIndex(names, reg.name).?;
            return s;
        }

        fn frame(comptime layout: Layout) type {
            return Frame(table(layout), &store(layout));
        }
    };

    return struct {
        layout: Layout,
        values: [names.len]u32,

        const Self = @This();

        /// Registers at their reset values in `layout`.
        pub fn init(layout: Layout) Self {
            return switch (layout) {
                inline else => |l| comptime blk: {
                    var values: [names.len]u32 = @splat(0);
                    for (Layouts.table(l)) |reg| values[nameIndex(names, reg.name).?] = reg.reset;
                    break :blk .{ .layout = l, .values = values };
                },
            };
        }

        /// Words spanned by the register table of `layout`.
        pub fn frameWords(layout: Layout) Offset {
            return switch (layout) {
                inline else => |l| Layouts.frame(l).words,
            };
        }

        /// Offset of register `name` in `layout`, compile error if missing.
        pub fn offsetIn(comptime layout: Layout, comptime name: []const u8) Offset {
            return comptime blk: {
                const table = Layouts.table(layout);
                const i = tableIndex(table, name) orelse @compileError("no register named " ++ name ++ " in " ++ @tagName(layout));
                break :blk table[i].offset;
            };
        }

        /// Offset of register `name`, compile error unless every layout has it
        /// at that offset.
        pub fn offsetOf(comptime name: []const u8) Offset {
            return comptime blk: {
                const offset = offsetIn(layouts[0], name);
                for (layouts[1..]) |layout| {
                    if (offsetIn(layout, name) != offset) @compileError("register " ++ name ++ " moves between layouts");
                }
                break :blk offset;
            };
        }

        /// Offset of register `name` in the current layout, null if missing.
        pub fn find(self: *const Self, comptime name: []const u8) ?Offset {
            comptime std.debug.assert(nameIndex(names, name) != null);
            return switch (self.layout) {
                inline else => |l| comptime blk: {
                    const table = Layouts.table(l);
                    break :blk if (tableIndex(table, name)) |i| table[i].offset else null;
                },
            };
        }

        /// Whether the CPU access at `offset` hits register `name`.
        pub fn isAt(self: *const Self, comptime name: []const u8, offset: Offset) bool {
            return if (self.find(name)) |at| at == offset else false;
        }

        pub fn has(self: *const Self, comptime name: []const u8) bool {
            return self.find(name) != null;
        }

        /// Raw stored value, as seen by device logic.
        pub fn get(self: *const Self, comptime name: []const u8) u32 {
            return self.values[comptime index(name)];
        }

        /// Sets the raw stored value, bypassing CPU access semantics. Ignored
        /// for a register missing from the layout.
        pub fn set(self: *Self, comptime name: []const u8, value: u32) void {
            if (self.has(name)) self.values[comptime index(name)] = value;
        }

        pub fn read(self: *const Self, offset: Offset, width: Width) u32 {
            return switch (self.layout) {
                inline else => |l| Layouts.frame(l).read(&self.values, offset, width),
            };
        }

        pub fn write(self: *Self, offset: Offset, value: u32, width: Width) void {
            switch (self.layout) {
                inline else => |l| Layouts.frame(l).write(&self.values, offset, value, width),
            }
        }

        fn index(comptime name: []const u8) usize {
            return nameIndex(names, name) orelse @compileError("no register named " ++ name);
        }
    };
}

fn identity(comptime n: usize) [n]usize {
    var s: [n]usize = undefined;
    for (&s, 0..) |*slot, i| slot.* = i;
    return s;
}

fn nameIndex(comptime names: []const []const u8, comptime name: []const u8) ?usize {
    for (names, 0..) |entry, i| {
        if (std.mem.eql(u8, entry, name)) return i;
    }
    return null;
}

fn tableIndex(comptime table: []const Register, comptime name: []const u8) ?usize {
    for (table, 0..) |reg, i| {
        if (std.mem.eql(u8, reg.name, name)) return i;
    }
    return null;
}

/// CPU access semantics over the registers of `table`, register i stored in
/// `values[store[i]]`.
fn Frame(comptime table: []const Register, comptime store: []const usize) type {
    const Slot = struct { reg: u8, high: bool };

    const frame_words: usize = blk: {
        var len: usize = 0;
        for (table) |reg| len = @max(len, reg.offset + reg.width.words());
        break :blk len;
    };

    const slots: [frame_words]?Slot = blk: {
        @setEvalBranchQuota(10 * frame_words + 10 * table.len * table.len);
        std.debug.assert(table.len <= std.math.maxInt(u8));
        var s: [frame_words]?Slot = @splat(null);
        for (table, 0..) |reg, i| {
            const width_mask = reg.width.mask();
            const key_mask = if (reg.key) |key| key.mask else 0;
            if (reg.width == .w32 and reg.offset % 2 != 0)
                @compileError("misaligned 32-bit register " ++ reg.name);
            if ((reg.reset | reg.read_only | reg.w1c | reg.write_only | key_mask) & ~width_mask != 0)
                @compileError("mask wider than register " ++ reg.name);
            if (reg.reset & key_mask != 0)
                @compileError("reset value overlaps key field of " ++ reg.name);
            for (table[0..i]) |other| {
                if (std.mem.eql(u8, other.name, reg.name)) @compileError("duplicate register " ++ reg.name);
            }
            for (0..reg.width.words()) |w| {
                if (s[reg.offset + w] != null) @compileError("overlapping register " ++ reg.name);
                s[reg.offset + w] = .{ .reg = i, .high = w == 1 };
            }
        }
        break :blk s;
    };

    return struct {
        const words = frame_words;

        fn read(values: []const u32, offset: Offset, width: Width) u32 {
            switch (width) {
                .w16 => {
                    const slot = slotAt(offset) orelse return 0;
                    const v = visible(values, slot.reg);
                    return if (slot.high) v >> 16 else v & 0xFFFF;
                },
                .w32 => {
                    if (slotAt(offset)) |slot| {
                        if (table[slot.reg].width == .w32) return visible(values, slot.reg);
                    }
                    return read(values, offset, .w16) | read(values, offset + 1, .w16) << 16;
                },
            }
        }

        fn write(values: []u32, offset: Offset, value: u32, width: Width) void {
            switch (width) {
                .w16 => {
                    const slot = slotAt(offset) orelse return;
                    const v: u32 = value & 0xFFFF;
                    if (slot.high) {
                        writeLanes(values, slot.reg, v << 16, 0xFFFF_0000);
                    } else {
                        writeLanes(values, slot.reg, v, 0x0000_FFFF);
                    }
                },
                .w32 => {
                    if (slotAt(offset)) |slot| {
                        if (table[slot.reg].width == .w32) {
                            return writeLanes(values, slot.reg, value, 0xFFFF_FFFF);
                        }
                    }
                    write(values, offset, value & 0xFFFF, .w16);
                    write(values, offset + 1, value >> 16, .w16);
                },
            }
        }

        fn slotAt(offset: Offset) ?Slot {
            return if (offset < frame_words) slots[offset] else null;
        }

        fn visible(values: []const u32, i: usize) u32 {
            return values[store[i]] & ~table[i].write_only;
        }

        /// Applies a CPU write of `value` to the bits selected by `lanes`.
        fn writeLanes(values: []u32, i: usize, value: u32, lanes_in: u32) void {
            const reg = table[i];
            const lanes = lanes_in & reg.width.mask();
            var key_mask: u32 = 0;
            if (reg.key) |key| {
                if (lanes & key.mask != key.mask or value & key.mask != key.value) return;
                key_mask = key.mask;
            }
            const stored = lanes & ~(reg.read_only | reg.w1c | key_mask);
            var v = (values[store[i]] & ~stored) | (value & stored);
            v &= ~(value & lanes & reg.w1c);
            values[store[i]] = v;
        }
    };
}

// Tests: a device exercising every register semantic, through `Memory` dispatch.

const memory = @import("memory.zig");
const testing = std.testing;

const TestDevice = struct {
    regs: Regs = .init,
    /// Cycles left before STATUS.DONE sets, once started.
    countdown: ?u64 = null,

    const Regs = RegisterFile(&.{
        .{ .name = "CTRL", .offset = 0x0, .reset = 0x00F0 },
        // Bits 0-1: W1C flags. Bits 4-7: read-only.
        .{ .name = "STATUS", .offset = 0x1, .reset = 0x0050, .read_only = 0x00F0, .w1c = 0x0003 },
        .{ .name = "CMD", .offset = 0x2, .write_only = 0xFFFF },
        .{ .name = "LOCK", .offset = 0x4, .width = .w32, .key = .{ .mask = 0xFFFF_0000, .value = 0xA5A5_0000 } },
        .{ .name = "DATA", .offset = 0x6, .width = .w32 },
    });

    const cmd_start = 0x1;
    const status_done = 0x2;
    const delay = 100;

    pub fn read(self: *TestDevice, offset: Offset, width: Width) u32 {
        return self.regs.read(offset, width);
    }

    pub fn write(self: *TestDevice, offset: Offset, value: u32, width: Width) void {
        self.regs.write(offset, value, width);
        if (offset == Regs.offsetOf("CMD") and self.regs.get("CMD") == cmd_start) {
            self.regs.set("CMD", 0);
            self.countdown = delay;
        }
    }

    pub fn tick(self: *TestDevice, cycles: u64) void {
        const left = self.countdown orelse return;
        if (cycles < left) {
            self.countdown = left - cycles;
            return;
        }
        self.countdown = null;
        self.regs.set("STATUS", self.regs.get("STATUS") | status_done);
    }

    pub fn cyclesUntilChange(self: *const TestDevice) u64 {
        return self.countdown orelse std.math.maxInt(u64);
    }
};

const test_base: memory.Address = 0x7000;

const test_device = &@import("device/root.zig").f28p65x;

const TestBench = struct {
    mem: memory.Memory,
    dev: TestDevice = .{},

    fn init(b: *TestBench) !void {
        b.* = .{ .mem = try memory.Memory.init(testing.allocator, test_device.regions) };
        try b.mem.attach(testing.allocator, test_base, 8, Device.of(TestDevice, &b.dev));
    }

    fn deinit(b: *TestBench) void {
        b.mem.deinit(testing.allocator);
    }
};

test "read-only bits ignore CPU writes" {
    var b: TestBench = undefined;
    try b.init();
    defer b.deinit();

    try testing.expectEqual(0x0050, try b.mem.read16(test_base + 1));
    try b.mem.write16(test_base + 1, 0x00A0);
    try testing.expectEqual(0x0050, try b.mem.read16(test_base + 1));
    // Device logic still updates them.
    b.dev.regs.set("STATUS", 0x00A0);
    try testing.expectEqual(0x00A0, try b.mem.read16(test_base + 1));
}

test "write-1-to-clear flags" {
    var b: TestBench = undefined;
    try b.init();
    defer b.deinit();

    b.dev.regs.set("STATUS", 0x0053);
    try b.mem.write16(test_base + 1, 0x0000);
    try testing.expectEqual(0x0053, try b.mem.read16(test_base + 1));
    try b.mem.write16(test_base + 1, 0x0001);
    try testing.expectEqual(0x0052, try b.mem.read16(test_base + 1));
    // Read-modify-write clearing one flag clears every flag read as set.
    b.dev.regs.set("STATUS", 0x0053);
    try b.mem.write16(test_base + 1, try b.mem.read16(test_base + 1) | 0x0002);
    try testing.expectEqual(0x0050, try b.mem.read16(test_base + 1));
}

test "write-only bits read as 0" {
    var b: TestBench = undefined;
    try b.init();
    defer b.deinit();

    try b.mem.write16(test_base + 2, 0x1234);
    try testing.expectEqual(0, try b.mem.read16(test_base + 2));
    try testing.expectEqual(0x1234, b.dev.regs.get("CMD"));
}

test "key-protected writes" {
    var b: TestBench = undefined;
    try b.init();
    defer b.deinit();

    try b.mem.write32(test_base + 4, 0x0000_BEEF);
    try testing.expectEqual(0, try b.mem.read32(test_base + 4));
    try b.mem.write32(test_base + 4, 0x5A5A_BEEF);
    try testing.expectEqual(0, try b.mem.read32(test_base + 4));
    // 16-bit write to the low half cannot carry the key.
    try b.mem.write16(test_base + 4, 0xBEEF);
    try testing.expectEqual(0, try b.mem.read32(test_base + 4));
    // Key bits are not stored.
    try b.mem.write32(test_base + 4, 0xA5A5_BEEF);
    try testing.expectEqual(0x0000_BEEF, try b.mem.read32(test_base + 4));
}

test "16- and 32-bit accesses reach the device" {
    var b: TestBench = undefined;
    try b.init();
    defer b.deinit();

    // 32-bit register, odd address aligned down.
    try b.mem.write32(test_base + 7, 0xDEAD_BEEF);
    try testing.expectEqual(0xDEAD_BEEF, b.dev.regs.get("DATA"));
    try testing.expectEqual(0xBEEF, try b.mem.read16(test_base + 6));
    try testing.expectEqual(0xDEAD, try b.mem.read16(test_base + 7));
    try b.mem.write16(test_base + 7, 0x1234);
    try testing.expectEqual(0x1234_BEEF, try b.mem.read32(test_base + 6));
    // 32-bit access split over two 16-bit registers.
    b.dev.regs.set("STATUS", 0x0003);
    try b.mem.write32(test_base, 0x0001_0F0F);
    try testing.expectEqual(0x0F0F, b.dev.regs.get("CTRL"));
    try testing.expectEqual(0x0002, b.dev.regs.get("STATUS"));
    try testing.expectEqual(0x0002_0F0F, try b.mem.read32(test_base));
    // Reserved offset.
    try b.mem.write16(test_base + 3, 0xFFFF);
    try testing.expectEqual(0, try b.mem.read16(test_base + 3));
    // Storage outside the device stays plain memory.
    try b.mem.write16(test_base + 8, 0xCAFE);
    try testing.expectEqual(0xCAFE, try b.mem.read16(test_base + 8));
    try testing.expectEqual(0, b.mem.words[test_base + 6]);
}

test "devices advance with CPU cycles" {
    var b: TestBench = undefined;
    try b.init();
    defer b.deinit();

    try b.mem.write16(test_base + 2, TestDevice.cmd_start);
    b.mem.advance(TestDevice.delay - 1);
    try testing.expectEqual(0, try b.mem.read16(test_base + 1) & TestDevice.status_done);
    b.mem.advance(1);
    try testing.expectEqual(TestDevice.status_done, try b.mem.read16(test_base + 1) & TestDevice.status_done);
}

/// Elapsed-cycle counter (offset 0, computed on advance) and a flag (offset 1)
/// set after `flag_at` cycles: only the counter needs the device advanced.
const LazyDevice = struct {
    count: u32 = 0,
    flag: bool = false,
    tick_count: u32 = 0,

    const flag_at = 50;

    pub fn read(self: *LazyDevice, offset: Offset, width: Width) u32 {
        _ = width;
        return if (offset == 0) self.count else @intFromBool(self.flag);
    }

    pub fn write(self: *LazyDevice, offset: Offset, value: u32, width: Width) void {
        _ = .{ self, offset, value, width };
    }

    pub fn tick(self: *LazyDevice, cycles: u64) void {
        self.tick_count += 1;
        self.count += @intCast(cycles);
        if (self.count >= flag_at) self.flag = true;
    }

    pub fn cyclesUntilChange(self: *const LazyDevice) u64 {
        return if (self.flag) std.math.maxInt(u64) else flag_at - self.count;
    }

    pub fn readNeedsSync(offset: Offset) bool {
        return offset == 0;
    }
};

test "reads advance the device only when it needs it, flags still set on time" {
    var b: TestBench = undefined;
    try b.init();
    defer b.deinit();
    var lazy: LazyDevice = .{};
    try b.mem.attach(testing.allocator, test_base + 8, 2, Device.of(LazyDevice, &lazy));
    try b.mem.write16(test_base + 2, TestDevice.cmd_start);
    const ticks = lazy.tick_count;

    b.mem.advance(10);
    try testing.expectEqual(0, try b.mem.read16(test_base + 9));
    try testing.expectEqual(ticks, lazy.tick_count);
    try testing.expectEqual(10, try b.mem.read16(test_base + 8));
    try testing.expectEqual(ticks + 1, lazy.tick_count);
    // Advancing one device leaves the other one's schedule as it was.
    b.mem.advance(TestDevice.delay - 10 - 1);
    try testing.expectEqual(0, try b.mem.read16(test_base + 1) & TestDevice.status_done);
    try testing.expectEqual(1, try b.mem.read16(test_base + 9));
    try testing.expectEqual(TestDevice.delay - 1, try b.mem.read16(test_base + 8));
    b.mem.advance(1);
    try testing.expectEqual(TestDevice.status_done, try b.mem.read16(test_base + 1) & TestDevice.status_done);
}

/// Reading offset 0 (a FIFO pop) starts a `delay`-cycle refill: that read moves
/// the device's next state change earlier.
const RefillDevice = struct {
    countdown: ?u64 = null,

    const delay = 30;

    pub fn read(self: *RefillDevice, offset: Offset, width: Width) u32 {
        _ = width;
        if (offset == 0 and self.countdown == null) self.countdown = delay;
        return 0;
    }

    pub fn peek(self: *const RefillDevice, offset: Offset, width: Width) u32 {
        _ = .{ self, offset, width };
        return 0;
    }

    pub fn write(self: *RefillDevice, offset: Offset, value: u32, width: Width) void {
        _ = .{ self, offset, value, width };
    }

    pub fn tick(self: *RefillDevice, cycles: u64) void {
        const left = self.countdown orelse return;
        self.countdown = if (cycles < left) left - cycles else null;
    }

    pub fn cyclesUntilChange(self: *const RefillDevice) u64 {
        return self.countdown orelse std.math.maxInt(u64);
    }

    pub fn readNeedsSync(offset: Offset) bool {
        return offset == 0;
    }
};

test "device reads end the CPU block only when they move the next device change earlier" {
    var b: TestBench = undefined;
    try b.init();
    defer b.deinit();
    var refill: RefillDevice = .{};
    try b.mem.attach(testing.allocator, test_base + 8, 2, Device.of(RefillDevice, &refill));
    b.mem.advance(5);
    _ = b.mem.takeDeviceActivity();
    b.mem.exit_at = 1000;

    _ = try b.mem.read16(test_base + 9);
    _ = try b.mem.read16(test_base + 1);
    try testing.expectEqual(1000, b.mem.exit_at);
    try testing.expect(!b.mem.takeDeviceActivity());
    _ = try b.mem.read16(test_base + 8);
    try testing.expectEqual(5 + RefillDevice.delay, b.mem.next_change_at);
    try testing.expectEqual(5 + RefillDevice.delay, b.mem.exit_at);
}

test "peek: no device side effect, schedule unchanged" {
    var b: TestBench = undefined;
    try b.init();
    defer b.deinit();
    var refill: RefillDevice = .{};
    try b.mem.attach(testing.allocator, test_base + 8, 2, Device.of(RefillDevice, &refill));
    b.mem.advance(5);
    const next_change_at = b.mem.next_change_at;
    try testing.expectEqual(0, try b.mem.peek16(test_base + 8));
    try testing.expectEqual(null, refill.countdown);
    try testing.expectEqual(next_change_at, b.mem.next_change_at);
    try testing.expectEqual(try b.mem.read16(test_base + 1), try b.mem.peek16(test_base + 1));
}

test "attach rejects overlapping and unmapped ranges" {
    var b: TestBench = undefined;
    try b.init();
    defer b.deinit();

    var other: TestDevice = .{};
    const dev = Device.of(TestDevice, &other);
    try testing.expectError(error.DeviceOverlap, b.mem.attach(testing.allocator, test_base + 6, 4, dev));
    try testing.expectError(error.UnmappedAddress, b.mem.attach(testing.allocator, 0x1580, 8, dev));
    // Same page, disjoint ranges.
    try b.mem.attach(testing.allocator, test_base + 8, 8, dev);
    try b.mem.write16(test_base + 8, 0x1234);
    try testing.expectEqual(0x1234, other.regs.get("CTRL"));
    try testing.expectEqual(0x00F0, b.dev.regs.get("CTRL"));
}

test "layout register file: per-layout table, registers missing from a layout" {
    const Layout = enum { a, b };
    const Regs = LayoutRegisterFile(Layout, .{
        .a = &.{
            .{ .name = "CTRL", .offset = 0x0, .reset = 0x1 },
            .{ .name = "EXTRA", .offset = 0x1 },
            .{ .name = "STATUS", .offset = 0x2, .width = .w32, .read_only = 0xFF },
        },
        .b = &.{
            .{ .name = "CTRL", .offset = 0x0, .reset = 0x2 },
            .{ .name = "STATUS", .offset = 0x4, .width = .w32, .read_only = 0xFF },
        },
    });
    try testing.expectEqual(0, Regs.offsetOf("CTRL"));
    try testing.expectEqual(4, Regs.offsetIn(.b, "STATUS"));
    try testing.expectEqual(4, Regs.frameWords(.a));
    try testing.expectEqual(6, Regs.frameWords(.b));

    var a: Regs = .init(.a);
    var b: Regs = .init(.b);
    try testing.expectEqual(0x1, a.read(0, .w16));
    try testing.expectEqual(0x2, b.read(0, .w16));
    try testing.expectEqual(2, a.find("STATUS").?);
    try testing.expectEqual(null, b.find("EXTRA"));
    try testing.expect(b.isAt("STATUS", 4) and !b.isAt("STATUS", 2));

    // Same register, its layout's offset and masks.
    a.write(2, 0x1234, .w32);
    b.write(4, 0x1234, .w32);
    b.write(2, 0xFFFF, .w32);
    try testing.expectEqual(0x1200, a.get("STATUS"));
    try testing.expectEqual(0x1200, b.read(4, .w32));
    // Missing register: set ignored, reads 0, its offset is a hole.
    b.set("EXTRA", 5);
    try testing.expectEqual(0, b.get("EXTRA"));
    b.write(1, 5, .w16);
    try testing.expectEqual(0, b.read(1, .w16));
    a.set("EXTRA", 5);
    try testing.expectEqual(5, a.read(1, .w16));
}
