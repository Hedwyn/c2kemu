//! Emulated address space of a C28x CPU.
//!
//! The C28x is word-addressable: every address designates a 16-bit word, and the
//! address bus is 22 bits wide. Backing storage is a flat array covering the whole
//! space; the device's memory map (region table, see `device`) only decides which
//! addresses exist (RAM, flash, ROM, OTP, peripheral frames) and is used to
//! reject accesses to unmapped space.
//!
//! Device models (see `mmio`) can be attached to address ranges: accesses there
//! are routed to the device, and the backing storage is left untouched. Mapped
//! addresses without a device, including unmodelled peripheral registers, behave
//! as plain storage.
//!
//! Flash, OTP and ROM are read-only for the CPU: its writes there are ignored,
//! counted, and reported on the trace bus (`memory.ignored_writes`, with the
//! address in `memory.ignored_write_addr`). The loader and flash programming
//! models write them through `program16`. Other protections (EALLOW, DCSM zones)
//! are not modelled.
//!
//! A device reset (`reset`) brings attached devices back to their reset state;
//! RAM is only cleared by a power-on reset.
//!
//! The CPU's decoded-instruction cache is kept valid by a write generation per
//! page (`codeGeneration`): pages holding decoded code leave the plain-write
//! fast path, so the first write to them bumps their generation.
//!
//! Devices are not advanced after every instruction: a device state only changes
//! on its own at the time the device announced, or on an access. CPU cycles are
//! accumulated until the earliest announced change, and passed on to every device
//! then, or before any device access.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("mmio.zig");
const trace = @import("trace.zig");
const points = @import("debugger/points.zig");

/// 22-bit word address.
pub const Address = u22;

pub const address_space_words: usize = 1 << 22;

pub const RegionKind = enum {
    ram,
    flash,
    rom,
    otp,
    peripheral,

    /// Whether CPU writes reach the region.
    pub fn cpuWritable(kind: RegionKind) bool {
        return switch (kind) {
            .ram, .peripheral => true,
            .flash, .rom, .otp => false,
        };
    }
};

pub const Region = struct {
    name: []const u8,
    start: Address,
    /// Length in 16-bit words.
    len: u23,
    kind: RegionKind,

    /// Exclusive end address.
    pub fn end(self: Region) u23 {
        return @as(u23, self.start) + self.len;
    }

    pub fn contains(self: Region, addr: Address) bool {
        return addr >= self.start and addr < self.end();
    }
};

/// Region table entry, for memory maps.
pub fn mapRegion(name: []const u8, start: Address, len: u23, kind: RegionKind) Region {
    return .{ .name = name, .start = start, .len = len, .kind = kind };
}

/// Granularity of the address-to-region lookup table. Every region boundary must
/// be a multiple of it.
pub const page_words: usize = 0x40;
pub const page_count = address_space_words / page_words;
const no_region: u8 = 0xFF;

/// Checks a memory map at compile time: sorted, non-overlapping regions on
/// `page_words` boundaries, fewer than 255 of them.
pub fn assertValidMap(comptime regions: []const Region) void {
    std.debug.assert(regions.len < no_region);
    for (regions, 0..) |entry, i| {
        std.debug.assert(entry.start % page_words == 0);
        std.debug.assert(entry.len % page_words == 0);
        std.debug.assert(entry.end() <= address_space_words);
        if (i > 0) std.debug.assert(regions[i - 1].end() <= entry.start);
    }
}

pub const Error = error{UnmappedAddress};

pub const AttachError = error{ UnmappedAddress, DeviceOverlap, TooManyDevices } ||
    std.mem.Allocator.Error;

/// Device bookkeeping counters of a `Memory` (all slow paths).
pub const Stats = struct {
    /// Advances of every device (`syncDevices`).
    syncs: u64 = 0,
    /// Reads that had to advance their device.
    reads: u64 = 0,
    /// Device register writes.
    writes: u64 = 0,
    /// Writes to a page holding decoded code (its blocks become stale).
    code_writes: u64 = 0,
};

/// Set of device indices.
const Links = std.StaticBitSet(multi_device);

/// Handle a device keeps on another device it pushes state into while it is
/// advanced (e.g. an ePWM triggering an ADC conversion). The receiving device
/// reports each push that changes its schedule, so that a sync advances and
/// reschedules it along with the sender only when a push actually happened.
pub const Sink = struct {
    mem: *Memory,
    index: u8,

    pub fn pushed(self: Sink) void {
        self.mem.notePush(self.index);
    }

    /// Asks the run to return to its host after the current instruction, which
    /// must happen by `deadline` (a cycle count of `elapsed`) to be useful.
    pub fn requestStop(self: Sink, deadline: u64) void {
        self.mem.run_stop = true;
        self.mem.run_stop_deadline = deadline;
    }

    /// CPU cycles accounted for so far: the time the device pushed into is
    /// being advanced to.
    pub fn elapsed(self: Sink) u64 {
        return self.mem.elapsed;
    }
};

/// Registers of a device whose accesses depend on the state of its sources
/// (`Memory.setSources`), as word offsets: reads at or after `read_from`,
/// writes before `write_below`.
pub const SourceRanges = struct {
    read_from: mmio.Offset = 0,
    write_below: mmio.Offset = 0,
};

/// Ticking devices advanced and rescheduled around a register write.
const WriteGroup = struct {
    /// Larger groups are not cached: found again at each write.
    const capacity = 15;

    state: enum { unknown, listed, all } = .unknown,
    len: u8 = 0,
    indices: [capacity]u8 = undefined,
};

/// Device attached to an address range.
pub const Mapping = struct {
    start: Address,
    /// Length in 16-bit words.
    len: u23,
    device: mmio.Device,
    /// `Memory.elapsed` when the device was last advanced.
    synced_at: u64 = 0,
    /// `Memory.elapsed` at the device's next state change that the CPU can
    /// observe or that reaches another device (`VTable.cycles_until_observable`),
    /// `maxInt(u64)` when none is expected: when the device must be advanced.
    due_at: u64 = std.math.maxInt(u64),
    /// `Memory.elapsed` at the device's next state change of any kind, never
    /// later than `due_at`. Changes between the two stay inside the device:
    /// it is left behind until `due_at`, or until an access needs it up to
    /// date.
    internal_due_at: u64 = std.math.maxInt(u64),
    /// Devices that push state into this one while they are advanced
    /// (`Memory.setSources`): accesses to this device first bring those that
    /// were left behind up to date.
    sources: Links = .empty,
    has_sources: bool = false,
    /// Reads go through the slow path: the device has an owner, sources, or
    /// defers its internal changes (`VTable.cycles_until_observable`), so
    /// that it may have been left behind with changes due.
    coupled: bool = false,
    /// Accesses that catch the sources up: reads at or after
    /// `sources_read_from`, writes before `sources_write_below` (word
    /// offsets in the device).
    sources_read_from: mmio.Offset = 0,
    sources_write_below: mmio.Offset = 0,
    /// Times the device was advanced (`tick` called).
    ticks: u64 = 0,
    /// Whether the device has time-dependent state (`tick`) of its own: false
    /// for a device whose state another mapping advances (`owner`).
    ticking: bool = false,
    /// Index of the mapping that advances this device's state, for register
    /// frames of a module bank advanced as a whole (`Memory.setOwner`).
    owner: ?u8 = null,
    /// Devices this one pushes state into or pulls state from while it is
    /// advanced or written (`Memory.setLinks`).
    links: Links = .empty,
    /// Undeclared links: the device may touch any other, so it is advanced
    /// along with all of them.
    links_all: bool = true,
    /// Set while a sync is going on (`Memory.syncDevices`).
    visited: bool = false,
    /// Devices a write to this one advances and reschedules
    /// (`Memory.writeGroup`), found once after the link declarations.
    write_group: WriteGroup = .{},

    pub fn contains(self: Mapping, addr: Address) bool {
        return addr >= self.start and addr - self.start < self.len;
    }
};

/// `page_access` bits.
/// Data reads skip the slow path.
const plain_read: u8 = 1;
const plain_write: u8 = 2;
/// The page holds decoded code: writes go through the slow path, which bumps
/// the page generation.
const code_page: u8 = 4;
/// Instruction fetches skip the slow path, and code decoded from the page can
/// be cached. Kept apart from `plain_read` so that watching data on a page
/// leaves its code fast.
const plain_fetch: u8 = 8;
/// A debugger watchpoint covers reads (`watch_read`) or writes (`watch_write`)
/// of the page: those accesses take the slow path, which checks the watches.
const watch_read: u8 = 16;
const watch_write: u8 = 32;

comptime {
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
}

const no_device: u8 = 0xFF;
/// Several devices share the page: lookups scan the whole device list.
const multi_device: u8 = 0xFE;

/// Stands in for a device covered by a watchpoint: CPU accesses are checked
/// against the watches, then forwarded to the device.
const WatchedDevice = struct {
    mem: *Memory,
    /// Index of the device's mapping.
    index: usize,
    inner: mmio.Device,

    fn of(ctx: *anyopaque) *WatchedDevice {
        return @ptrCast(@alignCast(ctx));
    }

    fn check(self: *WatchedDevice, offset: mmio.Offset, width: mmio.Width, access: points.Access) void {
        const start = self.mem.devices.items[self.index].start;
        self.mem.checkWatches(@intCast(start + offset), width.words(), access);
    }

    fn read(ctx: *anyopaque, offset: mmio.Offset, width: mmio.Width) u32 {
        const self = of(ctx);
        self.check(offset, width, .read);
        return self.inner.vtable.read(self.inner.ctx, offset, width);
    }

    fn write(ctx: *anyopaque, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        const self = of(ctx);
        self.check(offset, width, .write);
        self.inner.vtable.write(self.inner.ctx, offset, value, width);
    }

    fn readUnsynced(ctx: *anyopaque, offset: mmio.Offset, width: mmio.Width) ?u32 {
        const self = of(ctx);
        // When null, the read goes on through `read`, which checks.
        const value = self.inner.vtable.read_unsynced(self.inner.ctx, offset, width) orelse return null;
        self.check(offset, width, .read);
        return value;
    }

    fn peek(ctx: *anyopaque, offset: mmio.Offset, width: mmio.Width) u32 {
        const self = of(ctx);
        return self.inner.vtable.peek(self.inner.ctx, offset, width);
    }

    fn tick(ctx: *anyopaque, cycles: u64) void {
        const self = of(ctx);
        if (self.inner.vtable.tick) |f| f(self.inner.ctx, cycles);
    }

    fn cyclesUntilChange(ctx: *anyopaque) u64 {
        const self = of(ctx);
        const f = self.inner.vtable.cycles_until_change orelse return std.math.maxInt(u64);
        return f(self.inner.ctx);
    }

    fn cyclesUntilObservable(ctx: *anyopaque) u64 {
        const self = of(ctx);
        const f = self.inner.vtable.cycles_until_observable orelse return cyclesUntilChange(ctx);
        return f(self.inner.ctx);
    }

    fn reset(ctx: *anyopaque, kind: mmio.ResetKind) void {
        const self = of(ctx);
        if (self.inner.vtable.reset) |f| f(self.inner.ctx, kind);
    }

    const vtable: mmio.Device.VTable = .{
        .read = read,
        .write = write,
        .tick = tick,
        .cycles_until_change = cyclesUntilChange,
        .cycles_until_observable = cyclesUntilObservable,
        .read_unsynced = readUnsynced,
        .peek = peek,
        .reset = reset,
    };
};

pub const Memory = struct {
    regions: []const Region,
    words: []u16,
    /// Region index for each page, or `no_region`.
    page_region: *[page_count]u8,
    devices: std.ArrayList(Mapping),
    /// Device index for each page, `no_device` or `multi_device`.
    page_device: *[page_count]u8,
    /// Fast-path permissions of each page (`plain_read`, `plain_write`,
    /// `plain_fetch`, `code_page`, `watch_read`, `watch_write`): mapped, no
    /// device, not watched and, for writes, CPU-writable and not holding
    /// decoded code.
    page_access: *[page_count]u8,
    /// Bumped whenever the words of a page holding decoded code change.
    page_gen: *[page_count]u32,
    /// Set whenever a device ran or was written (see `takeDeviceActivity`).
    device_activity: bool = false,
    /// Device bookkeeping counters, for throughput diagnosis.
    stats: Stats = .{},
    /// Index of the device last accessed on a page shared by several devices.
    shared_page_device: u8 = 0,
    /// CPU cycles accounted for by `advance` since `init`.
    elapsed: u64 = 0,
    /// Earliest `Mapping.due_at`: when devices must next be advanced.
    next_change_at: u64 = 0,
    /// `elapsed` at the last device sync or write: where devices not advanced
    /// since stand, as far as devices they receive state from can tell.
    last_sync_at: u64 = 0,
    /// The next sync advances every device (`requestSync`).
    full_sync: bool = false,
    /// Set while `syncDevices` runs or a device is written: pushes into
    /// devices (`Sink`) mark them to be advanced and rescheduled.
    collecting_pushes: bool = false,
    /// Devices pushed into during the current sync or write, still to be
    /// advanced.
    dirty: Links = .empty,
    /// Indices of the ticking devices, in attach order.
    ticking: [multi_device]u8 = undefined,
    ticking_count: u8 = 0,
    /// Elapsed cycle count at which the CPU block being run must end: set by
    /// the CPU from `next_change_at` and its cycle budget, lowered to 0 as soon
    /// as a device is written or decoded code is overwritten (the instructions
    /// following in the block may then be stale, or see a changed device), and
    /// to the new `next_change_at` when a device read moves it earlier.
    exit_at: u64 = 0,
    /// CPU writes to flash, OTP or ROM, ignored.
    ignored_writes: u32 = 0,
    /// Address of the last access to unmapped memory.
    fault_address: Address = 0,
    /// Bus ignored writes are reported on, and their signals.
    trace: ?*trace.Bus = null,
    ignored_writes_signal: trace.SignalId = 0,
    ignored_addr_signal: trace.SignalId = 0,
    /// Debugger watchpoints, checked on accesses to the pages flagged by
    /// `applyWatches`. Accesses with the field null are not checked (debugger
    /// writes).
    watches: ?*const points.Watches = null,
    /// Set when the CPU must stop for the debugger after the current
    /// instruction (see `Cpu.finishSlow`); cleared by the debugger.
    debug_halt: points.Halt = .none,
    /// Set by a device that needs the run to return to its host after the
    /// current instruction (`Sink.requestStop`); cleared by the host.
    run_stop: bool = false,
    /// `elapsed` the stop must not be later than for the host to act in time
    /// (the sampling instant of an ADC conversion).
    run_stop_deadline: u64 = 0,
    /// The access that set `debug_halt` to `.watchpoint`.
    watch_hit: ?points.Hit = null,
    /// Where the PC of the executing instruction is kept (`Cpu.trackWriter`),
    /// so that a watch hit can name the instruction that caused it.
    executing_pc: ?*const Address = null,
    /// PC of the instruction that caused `watch_hit`, when `executing_pc` is set.
    watch_pc: Address = 0,
    /// Exceptions the CPU stops on for the debugger (`Cpu.finishSlow`).
    catch_exceptions: points.Exceptions = .empty,
    /// The exception that set `debug_halt` to `.exception`.
    caught: ?points.Exception = null,
    /// Stand-ins of watched devices, by device index (see `WatchedDevice`).
    watched_devices: []WatchedDevice = &.{},

    /// Flash and OTP start erased (0xFFFF, as on a fresh device), the rest of
    /// mapped memory zeroed, with no device attached.
    pub fn init(gpa: std.mem.Allocator, regions: []const Region) std.mem.Allocator.Error!Memory {
        const words = try gpa.alloc(u16, address_space_words);
        errdefer gpa.free(words);
        @memset(words, 0);
        for (regions) |region| switch (region.kind) {
            .flash, .otp => @memset(words[region.start..region.end()], 0xFFFF),
            else => {},
        };

        const page_region = try gpa.create([page_count]u8);
        errdefer gpa.destroy(page_region);
        @memset(page_region, no_region);
        for (regions, 0..) |region, i| {
            const first = region.start / page_words;
            const last = region.end() / page_words;
            @memset(page_region[first..last], @intCast(i));
        }

        const page_device = try gpa.create([page_count]u8);
        errdefer gpa.destroy(page_device);
        @memset(page_device, no_device);

        const page_access = try gpa.create([page_count]u8);
        errdefer gpa.destroy(page_access);
        @memset(page_access, 0);
        const page_gen = try gpa.create([page_count]u32);
        @memset(page_gen, 0);

        var memory: Memory = .{
            .regions = regions,
            .words = words,
            .page_region = page_region,
            .devices = .empty,
            .page_device = page_device,
            .page_access = page_access,
            .page_gen = page_gen,
        };
        for (0..page_count) |page| memory.refreshAccess(page);
        return memory;
    }

    fn refreshAccess(self: *Memory, page: usize) void {
        const index = self.page_region[page];
        var flags: u8 = self.page_access[page] & (code_page | watch_read | watch_write);
        if (index != no_region and self.page_device[page] == no_device) {
            flags |= plain_fetch;
            if (flags & watch_read == 0) flags |= plain_read;
            if (self.regions[index].kind.cpuWritable() and flags & (code_page | watch_write) == 0) flags |= plain_write;
        }
        self.page_access[page] = flags;
    }

    /// Flags the pages covered by `watches` (null: none) so that the accesses
    /// they watch take the slow path, where `watches` is checked.
    ///
    /// Devices covered by a watch are replaced by a `WatchedDevice` checking
    /// accesses before forwarding them, so that device accesses pay nothing
    /// for watchpoints elsewhere. Devices attached later are only watched
    /// after the next call. Only allocates with `watches` set.
    pub fn applyWatches(self: *Memory, gpa: std.mem.Allocator, watches: ?*const points.Watches) std.mem.Allocator.Error!void {
        self.watches = watches;
        for (self.page_access) |*flags| flags.* &= ~(watch_read | watch_write);
        if (watches) |set| for (set.items.items) |watch| {
            var flags: u8 = 0;
            if (watch.access.covers(.read)) flags |= watch_read;
            if (watch.access.covers(.write)) flags |= watch_write;
            for (watch.start / page_words..(@as(usize, watch.end()) - 1) / page_words + 1) |page| self.page_access[page] |= flags;
        };
        for (0..page_count) |page| self.refreshAccess(page);

        for (self.devices.items, 0..) |*mapping, i| {
            if (i < self.watched_devices.len and mapping.device.ctx == @as(*anyopaque, &self.watched_devices[i]))
                mapping.device = self.watched_devices[i].inner;
        }
        const set = watches orelse return;
        if (self.watched_devices.len < self.devices.items.len) {
            gpa.free(self.watched_devices);
            self.watched_devices = &.{};
            self.watched_devices = try gpa.alloc(WatchedDevice, self.devices.items.len);
        }
        for (self.devices.items, 0..) |*mapping, i| {
            for (set.items.items) |watch| {
                if (!watch.overlaps(mapping.start, mapping.len)) continue;
                self.watched_devices[i] = .{ .mem = self, .index = i, .inner = mapping.device };
                mapping.device = .{ .ctx = &self.watched_devices[i], .vtable = &WatchedDevice.vtable };
                break;
            }
        }
    }

    /// Checks a CPU access to the `len` words at `addr` against the watches,
    /// and stops the CPU after the current instruction on a hit.
    fn checkWatches(self: *Memory, addr: Address, len: u23, access: points.Access) void {
        @branchHint(.cold);
        const watches = self.watches orelse return;
        const index = watches.find(addr, len, access) orelse return;
        if (self.debug_halt != .none) return;
        self.debug_halt = .watchpoint;
        self.watch_hit = .{ .index = index, .addr = addr, .access = access };
        if (self.executing_pc) |pc| self.watch_pc = pc.*;
        // The running block ends after this instruction, and `Cpu.finishSlow`
        // runs.
        self.exit_at = 0;
        self.device_activity = true;
    }

    /// The word at `addr` as the CPU would read it, without side effects on
    /// devices (debugger reads). The device is advanced to the current time
    /// first, as a CPU read would: devices are advanced lazily, and advancing
    /// one earlier than needed does not change its behaviour.
    pub fn peek16(self: *Memory, addr: Address) Error!u16 {
        if (self.accessedDevice(addr)) |m| return @truncate(self.devicePeek(m, addr - m.start, .w16));
        try self.check(addr);
        return self.words[addr];
    }

    /// `peek16` for a 32-bit read (even-aligned, as `read32`).
    pub fn peek32(self: *Memory, addr: Address) Error!u32 {
        const lo_addr = addr & ~@as(Address, 1);
        if (self.accessedDevice(lo_addr)) |m| return self.devicePeek(m, lo_addr - m.start, .w32);
        try self.check(lo_addr);
        return @as(u32, self.words[lo_addr + 1]) << 16 | self.words[lo_addr];
    }

    fn devicePeek(self: *Memory, m: *Mapping, offset: mmio.Offset, width: mmio.Width) u32 {
        const clock = self.clockOf(m);
        if (m.has_sources and offset >= m.sources_read_from) self.catchUpSources(m);
        self.syncDevice(clock);
        const value = m.device.vtable.peek(m.device.ctx, offset, width);
        self.rescheduleDevice(clock);
        return value;
    }

    /// The mapping advancing the state of `m`: its owner, or itself.
    fn clockOf(self: *Memory, m: *Mapping) *Mapping {
        return if (m.owner) |owner| &self.devices.items[owner] else m;
    }

    /// Writes `value` at `addr` for the debugger: as a CPU write (device side
    /// effects, decoded code invalidated) without watchpoint checks, except
    /// that flash, OTP and ROM are programmed instead of ignoring the write.
    pub fn poke16(self: *Memory, addr: Address, value: u16) Error!void {
        const index = self.page_region[addr / page_words];
        if (index == no_region) return error.UnmappedAddress;
        if (!self.regions[index].kind.cpuWritable()) return self.program16(addr, value);
        const watches = self.watches;
        self.watches = null;
        defer self.watches = watches;
        return self.write16(addr, value);
    }

    /// Code decoded from the page holding `addr` is stale: decoded again on
    /// its next execution (breakpoints changed).
    pub fn invalidateCode(self: *Memory, addr: Address) void {
        self.page_gen[addr / page_words] +%= 1;
    }

    pub fn deinit(self: *Memory, gpa: std.mem.Allocator) void {
        gpa.free(self.watched_devices);
        gpa.free(self.words);
        gpa.destroy(self.page_region);
        self.devices.deinit(gpa);
        gpa.destroy(self.page_device);
        gpa.destroy(self.page_access);
        gpa.destroy(self.page_gen);
        self.* = undefined;
    }

    /// Routes accesses to `[start, start + len)` to `device`. The range must be
    /// even-aligned, so that 32-bit accesses never straddle a device boundary, and
    /// lie within one mapped region.
    pub fn attach(self: *Memory, gpa: std.mem.Allocator, start: Address, len: u23, device: mmio.Device) AttachError!void {
        std.debug.assert(start % 2 == 0 and len % 2 == 0 and len > 0);
        const region = self.regionAt(start) orelse return error.UnmappedAddress;
        if (@as(u23, start) + len > region.end()) return error.UnmappedAddress;
        const mapping: Mapping = .{ .start = start, .len = len, .device = device, .synced_at = self.elapsed, .ticking = device.vtable.tick != null };
        for (self.devices.items) |other| {
            if (start < @as(u23, other.start) + other.len and other.start < @as(u23, start) + len)
                return error.DeviceOverlap;
        }
        if (self.devices.items.len >= multi_device) return error.TooManyDevices;

        const index: u8 = @intCast(self.devices.items.len);
        try self.devices.append(gpa, mapping);
        self.refreshTicking();
        self.refreshCoupling();
        self.forgetWriteGroups();
        const first = start / page_words;
        const last = (@as(u23, start) + len - 1) / page_words;
        for (self.page_device[first .. last + 1]) |*slot| {
            slot.* = if (slot.* == no_device) index else multi_device;
        }
        for (first..last + 1) |page| self.refreshAccess(page);
    }

    /// Accounts for `cycles` CPU cycles, spent by the last instruction. Devices
    /// are advanced once a device state change is due.
    pub fn advance(self: *Memory, cycles: u64) void {
        self.elapsed += cycles;
        if (self.elapsed >= self.next_change_at) self.syncDevices();
    }

    /// Devices are advanced, and their next state change found again, at the
    /// next `advance`: for device inputs coming from outside the emulation
    /// (e.g. frames received from a host CAN interface between two runs).
    pub fn requestSync(self: *Memory) void {
        self.next_change_at = self.elapsed;
        self.full_sync = true;
    }

    /// Declares the devices the one at `from` touches while it is advanced or
    /// written: those it pushes state into (e.g. an ePWM pulsing an ADC) and
    /// those whose state it reads. A sync or a write advances first those
    /// attached before it (it sees them at the time it reaches), and those
    /// attached after it only when they report a push (`Sink`): devices pushed
    /// into from a device attached before them must report every push. Links
    /// of devices without time-dependent state (register frames forwarding to
    /// other devices) are all advanced around a write to them. Devices without
    /// a declaration are taken to touch every other device, all advanced
    /// along with them.
    pub fn setLinks(self: *Memory, from: Address, to: []const Address) void {
        const mapping = &self.devices.items[self.deviceIndex(from)];
        mapping.links_all = false;
        mapping.links = .empty;
        for (to) |address| mapping.links.set(self.deviceIndex(address));
        self.forgetWriteGroups();
    }

    /// Declares the devices pushing state into the one at `to` (e.g. the ePWM
    /// outputs a GPIO pin shows): its accesses first catch up those left
    /// behind with changes that stay inside them (`Mapping.internal_due_at`),
    /// for the registers `ranges` tells.
    pub fn setSources(self: *Memory, to: Address, from: []const Address, ranges: SourceRanges) void {
        const mapping = &self.devices.items[self.deviceIndex(to)];
        mapping.sources_read_from = ranges.read_from;
        mapping.sources_write_below = ranges.write_below;
        mapping.sources = .empty;
        for (from) |address| {
            const index = self.deviceIndex(address);
            mapping.sources.set(self.devices.items[index].owner orelse index);
        }
        mapping.has_sources = mapping.sources.count() != 0;
        self.refreshCoupling();
    }

    /// The device at `from` is a register frame of a bank whose state the
    /// device at `owner` advances: it is never advanced or scheduled itself,
    /// accesses to it bring the owner up to date instead. One ticking mapping
    /// per bank keeps the per-sync bookkeeping independent of the number of
    /// frames.
    pub fn setOwner(self: *Memory, from: Address, owner: Address) void {
        const index = self.deviceIndex(owner);
        const mapping = &self.devices.items[self.deviceIndex(from)];
        mapping.owner = @intCast(index);
        mapping.ticking = false;
        mapping.due_at = std.math.maxInt(u64);
        mapping.internal_due_at = std.math.maxInt(u64);
        mapping.links_all = false;
        mapping.links = .empty;
        mapping.links.set(index);
        self.refreshTicking();
        self.refreshCoupling();
        self.forgetWriteGroups();
        self.updateNextChange();
    }

    /// Finds out again which mappings are `coupled`.
    fn refreshCoupling(self: *Memory) void {
        for (self.devices.items) |*mapping| {
            const clock = self.clockOf(mapping);
            mapping.coupled = mapping.has_sources or mapping.owner != null or clock.device.vtable.cycles_until_observable != null;
        }
    }

    fn forgetWriteGroups(self: *Memory) void {
        for (self.devices.items) |*mapping| mapping.write_group = .{};
    }

    fn refreshTicking(self: *Memory) void {
        self.ticking_count = 0;
        for (self.devices.items, 0..) |mapping, i| {
            if (!mapping.ticking) continue;
            self.ticking[self.ticking_count] = @intCast(i);
            self.ticking_count += 1;
        }
    }

    fn tickingIndices(self: *const Memory) []const u8 {
        return self.ticking[0..self.ticking_count];
    }

    /// Handle for devices pushing state into the device at `start`.
    pub fn sink(self: *Memory, start: Address) Sink {
        const index = self.deviceIndex(start);
        return .{ .mem = self, .index = self.devices.items[index].owner orelse @intCast(index) };
    }

    /// Device `index` received state from a device being advanced or
    /// written: it is advanced and rescheduled by the same sync or write.
    fn notePush(self: *Memory, index: u8) void {
        if (!self.collecting_pushes) return;
        if (!self.devices.items[index].visited) self.dirty.set(index);
    }

    fn deviceIndex(self: *const Memory, start: Address) usize {
        for (self.devices.items, 0..) |mapping, i| if (mapping.start == start) return i;
        unreachable;
    }

    /// Advances the devices due, those they touch, and those pushed into by
    /// them up to `elapsed`, then finds out when the next device state change
    /// is due. Devices not involved have no state change before then, so
    /// they are left behind: their `synced_at` keeps the lag.
    fn syncDevices(self: *Memory) void {
        @branchHint(.cold);
        self.device_activity = true;
        self.stats.syncs += 1;
        const previous = self.last_sync_at;
        self.last_sync_at = self.elapsed;
        const full = self.full_sync;
        self.full_sync = false;
        self.collecting_pushes = true;
        var touched: Touched = .{};
        for (self.tickingIndices()) |i| {
            if (full or self.devices.items[i].due_at <= self.elapsed) self.visit(i, previous, &touched);
        }
        // Devices pushed into by one advanced after them still have to catch
        // up, in attach order, pass after pass.
        var progressed = true;
        while (progressed) {
            progressed = false;
            var from: usize = 0;
            while (self.nextDirty(from)) |i| {
                from = i + 1;
                if (self.devices.items[i].visited) continue;
                self.visit(i, previous, &touched);
                progressed = true;
            }
        }
        self.collecting_pushes = false;
        self.dirty = .empty;
        for (touched.slice()) |i| {
            const mapping = &self.devices.items[i];
            mapping.visited = false;
            scheduleDevice(mapping, self.elapsed);
        }
        self.updateNextChange();
    }

    /// First device index at or after `from` in `dirty`.
    fn nextDirty(self: *const Memory, from: usize) ?usize {
        const bits = @bitSizeOf(usize);
        var word = from / bits;
        if (word >= self.dirty.masks.len) return null;
        var mask = self.dirty.masks[word] & (~@as(usize, 0) << @intCast(from % bits));
        while (true) {
            if (mask != 0) return word * bits + @ctz(mask);
            word += 1;
            if (word == self.dirty.masks.len) return null;
            mask = self.dirty.masks[word];
        }
    }

    const Touched = struct {
        indices: [multi_device]u8 = undefined,
        len: usize = 0,

        fn add(self: *Touched, index: usize) void {
            self.indices[self.len] = @intCast(index);
            self.len += 1;
        }

        fn slice(self: *const Touched) []const u8 {
            return self.indices[0..self.len];
        }
    };

    /// Advances one device to `elapsed`, after the devices it touches that
    /// come before it in attach order (advanced to `elapsed` too, as they were
    /// when it ran). Devices that come after it are advanced later in the
    /// sync when it pushed state into them (`Sink`), or, for a device without
    /// link declaration, all of them, brought to `previous` (where they stood
    /// when it ran) first.
    fn visit(self: *Memory, index: usize, previous: u64, touched: *Touched) void {
        const mapping = &self.devices.items[index];
        if (mapping.visited) return;
        mapping.visited = true;
        touched.add(index);
        if (mapping.links_all) {
            for (self.tickingIndices()) |j| {
                if (j < index) {
                    self.visit(j, previous, touched);
                } else if (j > index) {
                    const other = &self.devices.items[j];
                    if (other.visited) continue;
                    self.dirty.set(j);
                    if (other.synced_at < previous) self.syncDeviceTo(other, previous);
                }
            }
        } else {
            var links = mapping.links.iterator(.{});
            while (links.next()) |j| {
                if (j >= index) break;
                if (self.devices.items[j].ticking) self.visit(j, previous, touched);
            }
        }
        self.syncDevice(mapping);
    }

    /// Advances one device up to `elapsed`. Devices are advanced separately:
    /// those not due yet do not change state, so they can be left behind.
    fn syncDevice(self: *Memory, mapping: *Mapping) void {
        self.syncDeviceTo(mapping, self.elapsed);
    }

    fn syncDeviceTo(self: *Memory, mapping: *Mapping, time: u64) void {
        _ = self;
        const cycles = time - mapping.synced_at;
        mapping.synced_at = time;
        if (cycles == 0 or !mapping.ticking) return;
        if (mapping.device.vtable.tick) |tick| {
            mapping.ticks += 1;
            tick(mapping.device.ctx, cycles);
        }
    }

    fn scheduleDevice(mapping: *Mapping, now: u64) void {
        if (!mapping.ticking) return;
        const until = mapping.device.vtable.cycles_until_change orelse return;
        mapping.internal_due_at = now +| until(mapping.device.ctx);
        mapping.due_at = if (mapping.device.vtable.cycles_until_observable) |observable|
            @max(mapping.internal_due_at, now +| observable(mapping.device.ctx))
        else
            mapping.internal_due_at;
    }

    fn updateNextChange(self: *Memory) void {
        var next: u64 = std.math.maxInt(u64);
        for (self.tickingIndices()) |i| next = @min(next, self.devices.items[i].due_at);
        self.next_change_at = next;
    }

    /// Device reset: every attached device back to its reset state, storage of
    /// peripheral frames without a device back to 0 as after `init`. A power-on
    /// reset also zeroes RAM; flash, OTP and ROM keep their contents.
    /// Cycles not yet passed on to devices are dropped.
    pub fn reset(self: *Memory, kind: mmio.ResetKind) void {
        for (self.regions) |region| {
            const cleared = switch (region.kind) {
                .peripheral => true,
                .ram => kind == .power_on,
                .flash, .rom, .otp => false,
            };
            if (cleared) {
                @memset(self.words[region.start..region.end()], 0);
                self.bumpGenerations(region.start, region.len);
            }
        }
        self.device_activity = true;
        self.last_sync_at = self.elapsed;
        // Changes devices were left behind with happen before the reset.
        for (self.tickingIndices()) |i| {
            const mapping = &self.devices.items[i];
            if (mapping.internal_due_at <= self.elapsed) self.syncDevice(mapping);
        }
        for (self.devices.items) |*mapping| {
            mapping.synced_at = self.elapsed;
            if (mapping.device.vtable.reset) |reset_fn| reset_fn(mapping.device.ctx, kind);
        }
        for (self.devices.items) |*mapping| scheduleDevice(mapping, self.elapsed);
        self.updateNextChange();
    }

    /// Reads see the device up to date, unless the device reports the register
    /// read does not need it.
    /// They only affect the device read, which is rescheduled alone: the hot
    /// path of firmware polling a status register.
    ///
    /// The running CPU block goes on after a read: devices are only advanced
    /// before their next state change is due (`elapsed < next_change_at`), so
    /// a read cannot make a pending state change happen (e.g. a reset request).
    /// It can only move the device's next change, which `exit_at` follows.
    fn deviceRead(self: *Memory, m: *Mapping, offset: mmio.Offset, width: mmio.Width) u32 {
        @branchHint(.cold);
        if (!m.coupled) {
            if (m.device.vtable.read_unsynced(m.device.ctx, offset, width)) |value| return value;
            self.stats.reads += 1;
            self.syncDevice(m);
            const value = m.device.read(offset, width);
            self.rescheduleDevice(m);
            return value;
        }
        const clock = self.clockOf(m);
        if (m.has_sources and offset >= m.sources_read_from) self.catchUpSources(m);
        // Registers only changing at the device's events are read as they
        // stand unless it was left behind with events due.
        if (clock.internal_due_at > self.elapsed) {
            if (m.device.vtable.read_unsynced(m.device.ctx, offset, width)) |value| return value;
        }
        self.stats.reads += 1;
        self.syncDevice(clock);
        const value = m.device.read(offset, width);
        self.rescheduleDevice(clock);
        return value;
    }

    /// Advances the sources of `m` that were left behind with changes of their
    /// own due. Such changes stay inside the source (they reach no other
    /// device, nor the CPU), so no push is lost though none is collected.
    fn catchUpSources(self: *Memory, m: *const Mapping) void {
        var sources = m.sources.iterator(.{});
        while (sources.next()) |j| {
            const source = &self.devices.items[j];
            if (source.internal_due_at > self.elapsed) continue;
            self.syncDevice(source);
            self.rescheduleDevice(source);
        }
    }

    /// Finds out again when the device of `m` next changes state, after an
    /// access that only involved that device.
    fn rescheduleDevice(self: *Memory, m: *Mapping) void {
        const old_due_at = m.due_at;
        scheduleDevice(m, self.elapsed);
        if (m.due_at < self.next_change_at) {
            self.next_change_at = m.due_at;
            self.exit_at = @min(self.exit_at, m.due_at);
        } else if (old_due_at == self.next_change_at and m.due_at != old_due_at) {
            self.updateNextChange();
        }
    }

    /// Writes see the device and the devices it touches up to date: a write
    /// may reconfigure them (e.g. clock settings, registers forwarded to
    /// another device), so they are rescheduled. Devices that may touch any
    /// other are written after every device is advanced.
    fn deviceWrite(self: *Memory, m: *const Mapping, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        @branchHint(.cold);
        self.exit_at = 0;
        self.stats.writes += 1;
        self.device_activity = true;
        if (self.next_change_at <= self.elapsed) self.syncDevices();
        if (m.has_sources and offset < m.sources_write_below) self.catchUpSources(m);
        self.last_sync_at = self.elapsed;
        var scratch: Touched = .{};
        const group = self.writeGroup(m, &scratch) orelse {
            self.syncAll();
            m.device.write(offset, value, width);
            for (self.devices.items) |*mapping| scheduleDevice(mapping, self.elapsed);
            self.updateNextChange();
            return;
        };
        for (group) |i| self.syncDevice(&self.devices.items[i]);
        self.collecting_pushes = true;
        m.device.write(offset, value, width);
        self.collecting_pushes = false;
        for (group) |i| scheduleDevice(&self.devices.items[i], self.elapsed);
        // Devices pushed into by the write, left behind until then.
        var from: usize = 0;
        while (self.nextDirty(from)) |i| {
            from = i + 1;
            const mapping = &self.devices.items[i];
            self.syncDevice(mapping);
            scheduleDevice(mapping, self.elapsed);
        }
        self.dirty = .empty;
        self.updateNextChange();
    }

    /// The ticking devices a write to `m` advances (`collectLinked`), cached
    /// in the mapping when small enough, otherwise collected into `scratch`.
    /// Null when the write must advance every device.
    fn writeGroup(self: *Memory, m: *const Mapping, scratch: *Touched) ?[]const u8 {
        const index = (@intFromPtr(m) - @intFromPtr(self.devices.items.ptr)) / @sizeOf(Mapping);
        const cached = &self.devices.items[index].write_group;
        switch (cached.state) {
            .listed => return cached.indices[0..cached.len],
            .all => return null,
            .unknown => {},
        }
        if (!self.collectLinked(m, scratch)) {
            cached.state = .all;
            return null;
        }
        const group = scratch.slice();
        if (group.len > WriteGroup.capacity) return group;
        @memcpy(cached.indices[0..group.len], group);
        cached.len = @intCast(group.len);
        cached.state = .listed;
        return cached.indices[0..cached.len];
    }

    fn syncAll(self: *Memory) void {
        for (self.devices.items) |*mapping| self.syncDevice(mapping);
    }

    /// Collects the ticking devices a write to `m` must advance first: `m`
    /// itself, the devices it touches, and, transitively, those the ticking
    /// ones among them touch that were attached before them (see `setLinks`).
    /// False when one of them touches every device.
    fn collectLinked(self: *Memory, m: *const Mapping, group: *Touched) bool {
        var seen: Links = .empty;
        var pending: Touched = .{};
        const first = (@intFromPtr(m) - @intFromPtr(self.devices.items.ptr)) / @sizeOf(Mapping);
        seen.set(first);
        pending.add(first);
        var next: usize = 0;
        while (next < pending.len) : (next += 1) {
            const index = pending.indices[next];
            const mapping = &self.devices.items[index];
            if (mapping.links_all and (mapping.ticking or index == first)) return false;
            if (mapping.ticking) group.add(index);
            var links = mapping.links.iterator(.{});
            while (links.next()) |j| {
                if (mapping.ticking and j >= index) break;
                if (seen.isSet(j)) continue;
                seen.set(j);
                pending.add(j);
            }
        }
        return true;
    }

    /// Whether a device ran or was accessed since the last call: what may have
    /// changed device outputs the CPU polls (e.g. reset requests).
    pub inline fn takeDeviceActivity(self: *Memory) bool {
        const activity = self.device_activity;
        self.device_activity = false;
        return activity;
    }

    /// Generation of the page holding `addr`, for code decoded from it, or null
    /// when the page is not plain memory (code there is never cached). Marks
    /// the page as holding decoded code: until a write changes it, the
    /// returned generation stays current.
    pub fn codeGeneration(self: *Memory, addr: Address) ?u32 {
        const page = addr / page_words;
        const flags = self.page_access[page];
        if (flags & plain_fetch == 0) return null;
        self.page_access[page] = (flags | code_page) & ~plain_write;
        return self.page_gen[page];
    }

    /// The words of the page changed: code decoded from it is stale.
    fn codeWritten(self: *Memory, page: usize) void {
        @branchHint(.cold);
        self.exit_at = 0;
        self.stats.code_writes += 1;
        self.page_gen[page] +%= 1;
        self.page_access[page] &= ~code_page;
        self.refreshAccess(page);
    }

    fn bumpGenerations(self: *Memory, start: usize, len: usize) void {
        for (start / page_words..(start + len + page_words - 1) / page_words) |page| self.page_gen[page] +%= 1;
    }

    /// Registers `memory.ignored_write_addr` and `memory.ignored_writes` on `bus`
    /// and reports ignored writes there.
    pub fn connect(self: *Memory, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        self.ignored_addr_signal = try bus.register(gpa, .{ .scope = "memory", .name = "ignored_write_addr", .width = @bitSizeOf(Address) });
        self.ignored_writes_signal = try bus.register(gpa, .{ .scope = "memory", .name = "ignored_writes", .width = 32 });
        self.trace = bus;
    }

    pub fn regionAt(self: *const Memory, addr: Address) ?*const Region {
        const index = self.page_region[addr / page_words];
        if (index == no_region) return null;
        return &self.regions[index];
    }

    pub fn deviceAt(self: *const Memory, addr: Address) ?*Mapping {
        const index = self.page_device[addr / page_words];
        if (index == no_device) return null;
        if (index != multi_device) {
            const mapping = &self.devices.items[index];
            return if (mapping.contains(addr)) mapping else null;
        }
        for (self.devices.items) |*mapping| {
            if (mapping.contains(addr)) return mapping;
        }
        return null;
    }

    /// `deviceAt` for CPU accesses: on pages shared by several devices, the
    /// device last found there is tried first (firmware polling one register).
    inline fn accessedDevice(self: *Memory, addr: Address) ?*Mapping {
        const index = self.page_device[addr / page_words];
        if (index == no_device) return null;
        if (index != multi_device) {
            const mapping = &self.devices.items[index];
            return if (mapping.contains(addr)) mapping else null;
        }
        const last = &self.devices.items[self.shared_page_device];
        if (last.contains(addr)) return last;
        for (self.devices.items, 0..) |*mapping, i| {
            if (mapping.contains(addr)) {
                self.shared_page_device = @intCast(i);
                return mapping;
            }
        }
        return null;
    }

    fn check(self: *Memory, addr: Address) Error!void {
        if (self.page_region[addr / page_words] == no_region) return self.unmapped(addr);
    }

    /// Records the address of the access that failed, for the fault report.
    fn unmapped(self: *Memory, addr: Address) error{UnmappedAddress} {
        @branchHint(.cold);
        self.fault_address = addr;
        return error.UnmappedAddress;
    }

    /// Like `check`, for CPU writes: false when the write must be ignored.
    fn checkWrite(self: *Memory, addr: Address) Error!bool {
        const index = self.page_region[addr / page_words];
        if (index == no_region) return self.unmapped(addr);
        if (self.regions[index].kind.cpuWritable()) return true;
        self.ignored_writes +%= 1;
        if (self.trace) |bus| {
            bus.publish(self.ignored_addr_signal, addr);
            bus.publish(self.ignored_writes_signal, self.ignored_writes);
        }
        return false;
    }

    /// Writes backing storage whatever the region kind, bypassing devices: how
    /// the loader and flash programming put data into flash, OTP or ROM.
    pub fn program16(self: *Memory, addr: Address, value: u16) Error!void {
        try self.check(addr);
        self.page_gen[addr / page_words] +%= 1;
        self.words[addr] = value;
    }

    /// Backing words of the `len` words at `addr` when they all lie in mapped
    /// memory with no device and, for `.write`, CPU-writable: block copies may
    /// then bypass the per-word accessors. Null otherwise.
    pub fn plainWords(self: *Memory, addr: Address, len: usize, comptime access: enum { read, write }) ?[]u16 {
        if (@as(usize, addr) + len > address_space_words) return null;
        var page = addr / page_words;
        const last = (@as(usize, addr) + len - 1) / page_words;
        while (page <= last) : (page += 1) {
            const index = self.page_region[page];
            if (self.page_device[page] != no_device or index == no_region) return null;
            if (access == .write and !self.regions[index].kind.cpuWritable()) return null;
            // Watched accesses go through the accessors.
            if (self.page_access[page] & (if (access == .write) watch_write else watch_read) != 0) return null;
        }
        if (access == .write) {
            page = addr / page_words;
            while (page <= last) : (page += 1) {
                if (self.page_access[page] & code_page != 0) self.codeWritten(page);
            }
        }
        return self.words[addr..][0..len];
    }

    /// Instruction fetch: the word at `addr` in the low half and the next one in
    /// the high half, read as by `read16`, the next one 0 when unmapped
    /// (one-word instructions may end a region). Code in plain memory skips the
    /// device lookup.
    pub fn fetch(self: *Memory, addr: Address) Error!u32 {
        const page = addr / page_words;
        if (self.page_access[page] & plain_fetch != 0 and addr % page_words != page_words - 1) {
            const pair: *align(2) const u32 = @ptrCast(&self.words[addr]);
            return pair.*;
        }
        const lo: u32 = try self.fetch16(addr);
        const hi: u32 = self.fetch16(addr +% 1) catch 0;
        return hi << 16 | lo;
    }

    /// `read16` for instruction fetches: not checked against watchpoints
    /// (pages without `plain_fetch` are not plain memory, which is the only
    /// kind `read16Slow` checks).
    fn fetch16(self: *Memory, addr: Address) Error!u16 {
        if (self.page_access[addr / page_words] & plain_fetch != 0) return self.words[addr];
        return self.read16Slow(addr);
    }

    pub inline fn read16(self: *Memory, addr: Address) Error!u16 {
        const page = addr / page_words;
        if (self.page_access[page] & plain_read != 0) return self.words[addr];
        return self.read16Slow(addr);
    }

    // Slow paths: watchpoints are checked after the device dispatch, on
    // plain memory only (watched devices check them themselves, see
    // `WatchedDevice`). A check ahead of the dispatch slowed MMIO polling
    // down by 20 %.

    fn read16Slow(self: *Memory, addr: Address) Error!u16 {
        @branchHint(.cold);
        if (self.accessedDevice(addr)) |m| return @truncate(self.deviceRead(m, addr - m.start, .w16));
        try self.check(addr);
        if (self.page_access[addr / page_words] & watch_read != 0) self.checkWatches(addr, 1, .read);
        return self.words[addr];
    }

    pub inline fn write16(self: *Memory, addr: Address, value: u16) Error!void {
        if (self.page_access[addr / page_words] & plain_write != 0) {
            self.words[addr] = value;
            return;
        }
        return self.write16Slow(addr, value);
    }

    /// A CPU write to plain memory at `addr` is about to land: code decoded
    /// from its page becomes stale.
    inline fn noteWrite(self: *Memory, addr: Address) void {
        const page = addr / page_words;
        if (self.page_access[page] & code_page != 0) self.codeWritten(page);
    }

    fn write16Slow(self: *Memory, addr: Address, value: u16) Error!void {
        @branchHint(.cold);
        if (!try self.checkWrite(addr)) return;
        if (self.accessedDevice(addr)) |m| return self.deviceWrite(m, addr - m.start, value, .w16);
        if (self.page_access[addr / page_words] & watch_write != 0) self.checkWatches(addr, 1, .write);
        self.noteWrite(addr);
        self.words[addr] = value;
    }

    /// 32-bit accesses are aligned by the C28x: the address LSB is ignored, the low
    /// half lives at the even address.
    pub inline fn read32(self: *Memory, addr: Address) Error!u32 {
        const lo_addr = addr & ~@as(Address, 1);
        if (self.page_access[lo_addr / page_words] & plain_read != 0)
            return @as(u32, self.words[lo_addr + 1]) << 16 | self.words[lo_addr];
        return self.read32Slow(lo_addr);
    }

    fn read32Slow(self: *Memory, lo_addr: Address) Error!u32 {
        @branchHint(.cold);
        if (self.accessedDevice(lo_addr)) |m| return self.deviceRead(m, lo_addr - m.start, .w32);
        try self.check(lo_addr);
        if (self.page_access[lo_addr / page_words] & watch_read != 0) self.checkWatches(lo_addr, 2, .read);
        return @as(u32, self.words[lo_addr + 1]) << 16 | self.words[lo_addr];
    }

    pub inline fn write32(self: *Memory, addr: Address, value: u32) Error!void {
        const lo_addr = addr & ~@as(Address, 1);
        if (self.page_access[lo_addr / page_words] & plain_write != 0) {
            self.words[lo_addr] = @truncate(value);
            self.words[lo_addr + 1] = @truncate(value >> 16);
            return;
        }
        return self.write32Slow(lo_addr, value);
    }

    fn write32Slow(self: *Memory, lo_addr: Address, value: u32) Error!void {
        @branchHint(.cold);
        if (!try self.checkWrite(lo_addr)) return;
        if (self.accessedDevice(lo_addr)) |m| return self.deviceWrite(m, lo_addr - m.start, value, .w32);
        if (self.page_access[lo_addr / page_words] & watch_write != 0) self.checkWatches(lo_addr, 2, .write);
        self.noteWrite(lo_addr);
        self.words[lo_addr] = @truncate(value);
        self.words[lo_addr + 1] = @truncate(value >> 16);
    }
};

const test_device = @import("device/root.zig").f28p65x;

test "region lookup" {
    var mem = try Memory.init(std.testing.allocator, test_device.regions);
    defer mem.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("RAMM0", mem.regionAt(0x0000).?.name);
    try std.testing.expectEqualStrings("RAMM1", mem.regionAt(0x07FF).?.name);
    try std.testing.expectEqualStrings("PERIPH_2000", mem.regionAt(0x7F80).?.name);
    try std.testing.expectEqualStrings("FLASH_BANK4", mem.regionAt(0x11FFFF).?.name);
    try std.testing.expectEqual(RegionKind.rom, mem.regionAt(0x3FFFC0).?.kind);
    try std.testing.expectEqual(null, mem.regionAt(0x1580));
    try std.testing.expectEqual(null, mem.regionAt(0x026000));
    try std.testing.expectError(error.UnmappedAddress, mem.read16(0x026000));
    try std.testing.expectError(error.UnmappedAddress, mem.write16(0x026000, 1));
}

test "32-bit accesses are even-aligned, low word first" {
    var mem = try Memory.init(std.testing.allocator, test_device.regions);
    defer mem.deinit(std.testing.allocator);

    try mem.write32(0x8001, 0xDEADBEEF);
    try std.testing.expectEqual(0xBEEF, try mem.read16(0x8000));
    try std.testing.expectEqual(0xDEAD, try mem.read16(0x8001));
    try std.testing.expectEqual(0xDEADBEEF, try mem.read32(0x8000));
    try std.testing.expectEqual(0xDEADBEEF, try mem.read32(0x8001));
}

test "CPU writes to flash, OTP and ROM are ignored and counted; programming writes" {
    var mem = try Memory.init(std.testing.allocator, test_device.regions);
    defer mem.deinit(std.testing.allocator);

    try mem.program16(0x080000, 0x1234);
    try mem.write16(0x080000, 0xFFFF);
    try mem.write32(0x078000, 0);
    try mem.write16(0x3FFFC0, 0xFFFF);
    try std.testing.expectEqual(0x1234, try mem.read16(0x080000));
    // OTP starts erased.
    try std.testing.expectEqual(0xFFFF_FFFF, try mem.read32(0x078000));
    try std.testing.expectEqual(0, try mem.read16(0x3FFFC0));
    try std.testing.expectEqual(3, mem.ignored_writes);
    try mem.write16(0x8000, 1);
    try std.testing.expectEqual(3, mem.ignored_writes);
}

test "reset: warm keeps RAM, power-on clears it, flash kept, peripheral storage cleared" {
    var mem = try Memory.init(std.testing.allocator, test_device.regions);
    defer mem.deinit(std.testing.allocator);

    try mem.write16(0xB000, 0x1234);
    try mem.program16(0x080000, 0x5678);
    try mem.write16(0x05D300, 0x9ABC);
    mem.reset(.warm);
    try std.testing.expectEqual(0x1234, try mem.read16(0xB000));
    try std.testing.expectEqual(0x5678, try mem.read16(0x080000));
    try std.testing.expectEqual(0, try mem.read16(0x05D300));
    mem.reset(.power_on);
    try std.testing.expectEqual(0, try mem.read16(0xB000));
    try std.testing.expectEqual(0x5678, try mem.read16(0x080000));
}

/// Test device with an event every `period` cycles, pushing into `receiver`
/// at each one.
const PeriodicDevice = struct {
    now: u64 = 0,
    period: u64 = 10,
    receiver: ?*ReceivingDevice = null,
    receiver_sink: ?Sink = null,

    pub fn read(self: *PeriodicDevice, offset: mmio.Offset, width: mmio.Width) u32 {
        _ = .{ offset, width };
        return @intCast(self.now);
    }

    pub fn write(self: *PeriodicDevice, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        _ = .{ self, offset, value, width };
    }

    pub fn tick(self: *PeriodicDevice, cycles: u64) void {
        const events = (self.now + cycles) / self.period - self.now / self.period;
        self.now += cycles;
        if (events == 0) return;
        const receiver = self.receiver orelse return;
        receiver.pending = true;
        self.receiver_sink.?.pushed();
    }

    pub fn cyclesUntilChange(self: *const PeriodicDevice) u64 {
        return self.period - self.now % self.period;
    }
};

/// Test device handling the pushes of a `PeriodicDevice` at its next advance.
const ReceivingDevice = struct {
    pending: bool = false,
    handled: u32 = 0,

    pub fn read(self: *ReceivingDevice, offset: mmio.Offset, width: mmio.Width) u32 {
        _ = .{ offset, width };
        return self.handled;
    }

    pub fn write(self: *ReceivingDevice, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        _ = .{ self, offset, value, width };
    }

    pub fn tick(self: *ReceivingDevice, cycles: u64) void {
        _ = cycles;
        if (!self.pending) return;
        self.pending = false;
        self.handled += 1;
    }

    pub fn cyclesUntilChange(self: *const ReceivingDevice) u64 {
        return if (self.pending) 1 else std.math.maxInt(u64);
    }
};

/// Test register frame of a bank advanced through another frame.
const OwnedFrame = struct {
    owner: *const PeriodicDevice,
    ticks: u32 = 0,

    pub fn read(self: *OwnedFrame, offset: mmio.Offset, width: mmio.Width) u32 {
        _ = .{ offset, width };
        return @intCast(self.owner.now);
    }

    pub fn write(self: *OwnedFrame, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        _ = .{ self, offset, value, width };
    }

    pub fn tick(self: *OwnedFrame, cycles: u64) void {
        _ = cycles;
        self.ticks += 1;
    }

    pub fn cyclesUntilChange(self: *const OwnedFrame) u64 {
        _ = self;
        return 1;
    }
};

test "sync: a linked device attached after the sender is advanced only when pushed into" {
    var mem = try Memory.init(std.testing.allocator, test_device.regions);
    defer mem.deinit(std.testing.allocator);
    var receiver: ReceivingDevice = .{};
    var idle: ReceivingDevice = .{};
    var sender: PeriodicDevice = .{ .receiver = &receiver };
    try mem.attach(std.testing.allocator, 0x05D300, 2, mmio.Device.of(PeriodicDevice, &sender));
    try mem.attach(std.testing.allocator, 0x05D302, 2, mmio.Device.of(ReceivingDevice, &receiver));
    try mem.attach(std.testing.allocator, 0x05D304, 2, mmio.Device.of(ReceivingDevice, &idle));
    mem.setLinks(0x05D300, &.{ 0x05D302, 0x05D304 });
    mem.setLinks(0x05D302, &.{});
    mem.setLinks(0x05D304, &.{});
    sender.receiver_sink = mem.sink(0x05D302);
    mem.reset(.warm);

    for (0..100) |_| mem.advance(1);
    // One push per event, handled in the sync of the event.
    try std.testing.expectEqual(10, receiver.handled);
    try std.testing.expectEqual(10, mem.devices.items[1].ticks);
    try std.testing.expectEqual(0, mem.devices.items[2].ticks);
}

test "sync: reading a frame owned by another device advances the owner" {
    var mem = try Memory.init(std.testing.allocator, test_device.regions);
    defer mem.deinit(std.testing.allocator);
    var lead: PeriodicDevice = .{};
    var frame: OwnedFrame = .{ .owner = &lead };
    try mem.attach(std.testing.allocator, 0x05D300, 2, mmio.Device.of(PeriodicDevice, &lead));
    try mem.attach(std.testing.allocator, 0x05D302, 2, mmio.Device.of(OwnedFrame, &frame));
    mem.setOwner(0x05D302, 0x05D300);
    mem.reset(.warm);

    for (0..25) |_| mem.advance(1);
    try std.testing.expectEqual(25, try mem.read16(0x05D302));
    try std.testing.expectEqual(0, frame.ticks);
    try std.testing.expectEqual(30, mem.next_change_at);
}

/// Test device with internal events every 10 cycles, of which every fourth
/// one (40 cycles) is observable. `read` returns the events handled so far.
const DeferringDevice = struct {
    now: u64 = 0,
    handled: u64 = 0,
    ticks: u32 = 0,

    pub fn read(self: *DeferringDevice, offset: mmio.Offset, width: mmio.Width) u32 {
        _ = .{ offset, width };
        return @intCast(self.handled);
    }

    pub fn write(self: *DeferringDevice, offset: mmio.Offset, value: u32, width: mmio.Width) void {
        _ = .{ self, offset, value, width };
    }

    /// Flags only change at events: reads see them as they stand unless the
    /// device was left behind.
    pub fn readNeedsSync(offset: mmio.Offset) bool {
        _ = offset;
        return false;
    }

    pub fn tick(self: *DeferringDevice, cycles: u64) void {
        self.ticks += 1;
        self.handled += (self.now + cycles) / 10 - self.now / 10;
        self.now += cycles;
    }

    pub fn cyclesUntilChange(self: *const DeferringDevice) u64 {
        return 10 - self.now % 10;
    }

    pub fn cyclesUntilObservable(self: *const DeferringDevice) u64 {
        return 40 - self.now % 40;
    }
};

test "sync: internal events are left behind until the device is read or observable" {
    var mem = try Memory.init(std.testing.allocator, test_device.regions);
    defer mem.deinit(std.testing.allocator);
    var device: DeferringDevice = .{};
    try mem.attach(std.testing.allocator, 0x05D300, 2, mmio.Device.of(DeferringDevice, &device));
    mem.reset(.warm);
    try std.testing.expectEqual(40, mem.next_change_at);

    for (0..35) |_| mem.advance(1);
    try std.testing.expectEqual(0, device.ticks);
    // A read sees the events of the first 35 cycles, though none was observable.
    try std.testing.expectEqual(3, try mem.read16(0x05D300));
    try std.testing.expectEqual(1, device.ticks);
    try std.testing.expectEqual(40, mem.next_change_at);

    for (0..5) |_| mem.advance(1);
    try std.testing.expectEqual(2, device.ticks);
    try std.testing.expectEqual(4, device.handled);
    try std.testing.expectEqual(80, mem.next_change_at);

    // Read after read with nothing due in between: no extra advance.
    try std.testing.expectEqual(4, try mem.read16(0x05D300));
    try std.testing.expectEqual(4, try mem.read16(0x05D300));
    try std.testing.expectEqual(2, device.ticks);
}

test "sync: reading a device catches up its sources" {
    var mem = try Memory.init(std.testing.allocator, test_device.regions);
    defer mem.deinit(std.testing.allocator);
    var source: DeferringDevice = .{};
    var reader: ReceivingDevice = .{};
    try mem.attach(std.testing.allocator, 0x05D300, 2, mmio.Device.of(DeferringDevice, &source));
    try mem.attach(std.testing.allocator, 0x05D302, 4, mmio.Device.of(ReceivingDevice, &reader));
    mem.setSources(0x05D302, &.{0x05D300}, .{ .read_from = 2 });
    mem.reset(.warm);

    for (0..25) |_| mem.advance(1);
    // Offsets before the range leave the source alone.
    _ = try mem.read16(0x05D302);
    try std.testing.expectEqual(0, source.ticks);
    _ = try mem.read16(0x05D304);
    try std.testing.expectEqual(1, source.ticks);
    try std.testing.expectEqual(2, source.handled);
    try std.testing.expectEqual(40, mem.next_change_at);
}
