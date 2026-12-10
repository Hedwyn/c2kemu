//! Firmware variables sampled while the run goes on, published on the trace
//! bus like device signals so that a front end plots them with the same
//! stream, ids and time axis.
//!
//! The bus signal list is fixed before the run starts, while a front end adds
//! watches at any time: the sampler registers a pool of `watch.<n>` signals
//! up front and a watch takes a free one. A watch is a fixed address and a
//! length in words, resolved by the debugger; the value published is the raw
//! words (word 0 in the low bits), decoded by the front end from the type it
//! got when it added the watch. Two modes:
//! * `boundary`: read between run slices, once per slice. No CPU cost; the
//!   period is the slice length.
//! * `trigger`: read each time execution reaches an address (the end of a
//!   control ISR). Costs a breakpoint stop at that address only (see
//!   `debugger/control.zig`), nothing per instruction elsewhere.
//!
//! Every reading is published, changed or not: a sample is a reading, not a
//! change.
//!
//! @date: 30.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const trace = @import("trace.zig");
const memory = @import("memory.zig");

const Address = memory.Address;

/// Watches that can be active at once.
pub const slot_count = 32;

/// Longest watch, in words (raw value is a `u64`).
pub const max_words = 4;

const slot_names = blk: {
    @setEvalBranchQuota(10_000);
    var names: [slot_count][]const u8 = undefined;
    for (&names, 0..) |*name, i| name.* = std.fmt.comptimePrint("{d}", .{i});
    break :blk names;
};

pub const Mode = enum { boundary, trigger };

pub const Watch = struct {
    /// Word address of the variable.
    address: u32,
    /// 1 to `max_words`.
    words: u8,
    mode: Mode,
    /// `trigger` mode: where execution takes the sample.
    trigger_pc: Address = 0,
};

pub const Sampler = struct {
    bus: *trace.Bus,
    mem: *memory.Memory,
    first_signal: trace.SignalId,
    slots: [slot_count]?Watch = @splat(null),
    /// Active `boundary` watches: the slice sampler does nothing without.
    boundary_count: u32 = 0,

    /// Registers the `watch.<n>` signals on `bus`, before it begins.
    pub fn connect(gpa: std.mem.Allocator, bus: *trace.Bus, mem: *memory.Memory) !Sampler {
        var first_signal: trace.SignalId = 0;
        for (slot_names, 0..) |name, i| {
            const id = try bus.register(gpa, .{ .scope = "watch", .name = name, .width = 64, .held = false });
            if (i == 0) first_signal = id;
        }
        return .{ .bus = bus, .mem = mem, .first_signal = first_signal };
    }

    pub fn signalOf(self: Sampler, slot: usize) trace.SignalId {
        return self.first_signal + @as(trace.SignalId, @intCast(slot));
    }

    /// Slot taken by `watch`, null when none is free.
    pub fn add(self: *Sampler, watch: Watch) ?usize {
        std.debug.assert(watch.words >= 1 and watch.words <= max_words);
        for (&self.slots, 0..) |*slot, i| {
            if (slot.* != null) continue;
            slot.* = watch;
            if (watch.mode == .boundary) self.boundary_count += 1;
            return i;
        }
        return null;
    }

    /// Frees `slot`; returns its watch.
    pub fn remove(self: *Sampler, slot: usize) ?Watch {
        const watch = self.slots[slot] orelse return null;
        self.slots[slot] = null;
        if (watch.mode == .boundary) self.boundary_count -= 1;
        return watch;
    }

    /// Whether a `trigger` watch still fires at `pc`.
    pub fn triggersAt(self: Sampler, pc: Address) bool {
        for (self.slots) |slot| {
            const watch = slot orelse continue;
            if (watch.mode == .trigger and watch.trigger_pc == pc) return true;
        }
        return false;
    }

    /// Samples the `boundary` watches, between run slices.
    pub fn sampleBoundary(self: *Sampler) void {
        if (self.boundary_count == 0) return;
        for (self.slots, 0..) |slot, i| {
            const watch = slot orelse continue;
            if (watch.mode == .boundary) self.sample(i, watch);
        }
    }

    /// Samples the `trigger` watches of `pc`, as execution reaches it.
    pub fn sampleAt(self: *Sampler, pc: Address) void {
        for (self.slots, 0..) |slot, i| {
            const watch = slot orelse continue;
            if (watch.mode == .trigger and watch.trigger_pc == pc) self.sample(i, watch);
        }
    }

    fn sample(self: *Sampler, slot: usize, watch: Watch) void {
        var raw: u64 = 0;
        for (0..watch.words) |i| {
            const address = watch.address + @as(u32, @intCast(i));
            if (address >= memory.address_space_words) return;
            const word = self.mem.peek16(@intCast(address)) catch return;
            raw |= @as(u64, word) << @intCast(16 * i);
        }
        self.bus.publish(self.signalOf(slot), raw);
    }
};

// Tests.

const testing = std.testing;

test "boundary and trigger samples carry the raw words" {
    var rig: @import("test_rig.zig").Rig = undefined;
    try rig.init(testing.allocator, @embedFile("led_blink_elf"), .{ .entry = .image });
    defer rig.deinit();
    rig.startTime();
    var sampler: Sampler = try .connect(testing.allocator, &rig.bus, &rig.mem);
    var buffer: [16]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try rig.bus.subscribe(testing.allocator, .{ .ring = &ring, .patterns = &.{"watch.*"} });
    try rig.bus.begin(testing.allocator);

    try rig.mem.poke16(0x9000, 0x1234);
    try rig.mem.poke16(0x9001, 0xABCD);
    const boundary = sampler.add(.{ .address = 0x9000, .words = 2, .mode = .boundary }).?;
    const trigger = sampler.add(.{ .address = 0x9001, .words = 1, .mode = .trigger, .trigger_pc = 0x8000 }).?;
    try testing.expect(sampler.triggersAt(0x8000));

    sampler.sampleBoundary();
    sampler.sampleBoundary();
    sampler.sampleAt(0x8001);
    sampler.sampleAt(0x8000);
    const events = ring.readable();
    try testing.expectEqual(3, events.len);
    try testing.expectEqual(sampler.signalOf(boundary), events[0].signal);
    try testing.expectEqual(0xABCD_1234, events[0].value);
    try testing.expectEqual(events[0].value, events[1].value);
    try testing.expectEqual(sampler.signalOf(trigger), events[2].signal);
    try testing.expectEqual(0xABCD, events[2].value);

    try testing.expect(sampler.remove(trigger) != null);
    try testing.expect(!sampler.triggersAt(0x8000));
    try testing.expect(sampler.remove(boundary) != null);
    try testing.expectEqual(0, sampler.boundary_count);
}
