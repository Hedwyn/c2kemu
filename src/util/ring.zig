//! Bounded ring buffer between one producer and one consumer, on a buffer
//! provided by the caller. Two sets of primitives, for two uses of the same
//! ring (never mixed on one ring):
//!
//! * single thread (`push`, `readable`, `release`, `pop`): the producer and the
//!   consumer run on the same thread, e.g. the trace bus filling a subscriber's
//!   ring that the subscriber reads between slices of emulation. Plain
//!   loads and stores.
//! * two threads (`pushShared`, `readableShared`, `releaseShared`,
//!   `popShared`): one thread produces, another consumes, without locks. Each
//!   side owns its index, publishes it with a release store and keeps a copy of
//!   the other side's index, read again only when the ring looks full (producer)
//!   or empty (consumer): in steady state, an item costs no cache line transfer
//!   between the cores, beyond the data itself. Consumers taking items in
//!   batches (`readableShared` / `releaseShared`) publish once per batch.
//!
//! A full ring never blocks the producer: the item is refused and counted in
//! `dropped`. Where the consumer can be asked to make room (single thread),
//! `pushDraining` calls a `Drain` first.
//!
//! The ring holds up to `buffer.len - 1` items: `write_index == read_index`
//! means empty, one slot stays free to tell a full ring apart.
//!
//! @date: 09.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

const cache_line = std.atomic.cache_line;

pub fn Ring(comptime T: type) type {
    return struct {
        const Self = @This();

        buffer: []T,
        // Producer side, on its own cache line.
        /// Next slot to write.
        write_index: usize align(cache_line) = 0,
        /// Two threads: last `read_index` the producer saw.
        cached_read_index: usize = 0,
        /// Items refused because the ring was full.
        dropped: u64 = 0,
        // Consumer side.
        /// Next slot to read.
        read_index: usize align(cache_line) = 0,
        /// Two threads: last `write_index` the consumer saw.
        cached_write_index: usize = 0,

        /// Called when a full ring is pushed to, to make room: the consumer
        /// reads (`readable`, `release`) what the ring holds.
        pub const Drain = struct {
            ctx: *anyopaque,
            func: *const fn (ctx: *anyopaque, ring: *Self) anyerror!void,
        };

        /// Ring without capacity: always full and empty.
        pub const empty: Self = .{ .buffer = &.{} };

        pub fn init(buffer: []T) Self {
            std.debug.assert(buffer.len >= 2);
            return .{ .buffer = buffer };
        }

        inline fn advance(self: *const Self, index: usize) usize {
            return if (index + 1 >= self.buffer.len) 0 else index + 1;
        }

        // Single thread.

        pub fn isEmpty(self: *const Self) bool {
            return self.read_index == self.write_index;
        }

        pub inline fn isFull(self: *const Self) bool {
            return self.advance(self.write_index) == self.read_index;
        }

        /// False when the ring is full, `value` is not pushed.
        pub inline fn tryPush(self: *Self, value: T) bool {
            const write_index = self.write_index;
            const next = self.advance(write_index);
            if (next == self.read_index) return false;
            self.buffer[write_index] = value;
            self.write_index = next;
            return true;
        }

        /// `tryPush`, counting the items refused in `dropped`.
        pub inline fn push(self: *Self, value: T) bool {
            if (self.tryPush(value)) return true;
            self.dropped += 1;
            return false;
        }

        /// `push`, making room first when the ring is full: `drain` is called
        /// (unless null or `failure` is set), a failure of it is stored in
        /// `failure` and the drain is no longer called afterwards.
        pub inline fn pushDraining(self: *Self, value: T, drain: *const ?Drain, failure: *?anyerror) bool {
            if (self.tryPush(value)) return true;
            return self.pushFull(value, drain, failure);
        }

        fn pushFull(self: *Self, value: T, drain: *const ?Drain, failure: *?anyerror) bool {
            const handler = drain.* orelse return self.drop();
            if (failure.* != null) return self.drop();
            handler.func(handler.ctx, self) catch |err| {
                failure.* = err;
                return self.drop();
            };
            if (self.tryPush(value)) return true;
            return self.drop();
        }

        fn drop(self: *Self) bool {
            self.dropped += 1;
            return false;
        }

        /// Oldest unread items that are contiguous in memory; empty when the
        /// ring is. Items wrapping around show up on the next call, after
        /// `release`.
        pub fn readable(self: *const Self) []const T {
            const end = if (self.write_index >= self.read_index) self.write_index else self.buffer.len;
            return self.buffer[self.read_index..end];
        }

        /// Marks the first `count` items of `readable` as read.
        pub fn release(self: *Self, count: usize) void {
            std.debug.assert(count <= self.readable().len);
            self.read_index += count;
            if (self.read_index == self.buffer.len) self.read_index = 0;
        }

        pub fn pop(self: *Self) ?T {
            const items = self.readable();
            if (items.len == 0) return null;
            const item = items[0];
            self.release(1);
            return item;
        }

        // Two threads: `push*` on the producer thread, the others on the
        // consumer thread.

        /// Producer. False when the ring is full: `value` is dropped and
        /// counted.
        pub fn pushShared(self: *Self, value: T) bool {
            const write_index = self.write_index;
            const next = self.advance(write_index);
            if (next == self.cached_read_index) {
                self.cached_read_index = @atomicLoad(usize, &self.read_index, .acquire);
                if (next == self.cached_read_index) {
                    _ = @atomicRmw(u64, &self.dropped, .Add, 1, .monotonic);
                    return false;
                }
            }
            self.buffer[write_index] = value;
            @atomicStore(usize, &self.write_index, next, .release);
            return true;
        }

        /// Producer: pushes as many of `values` as fit, published at once.
        /// Returns the number pushed; the others are not counted in `dropped`.
        pub fn pushManyShared(self: *Self, values: []const T) usize {
            var write_index = self.write_index;
            var pushed: usize = 0;
            while (pushed < values.len) {
                const read_index = self.cached_read_index;
                // End of the free slots that follow `write_index` in memory.
                const free_end = if (read_index > write_index)
                    read_index - 1
                else if (read_index == 0) self.buffer.len - 1 else self.buffer.len;
                if (free_end == write_index) {
                    const fresh = @atomicLoad(usize, &self.read_index, .acquire);
                    if (fresh == read_index) break;
                    self.cached_read_index = fresh;
                    continue;
                }
                const count = @min(free_end - write_index, values.len - pushed);
                @memcpy(self.buffer[write_index..][0..count], values[pushed..][0..count]);
                pushed += count;
                write_index += count;
                if (write_index == self.buffer.len) write_index = 0;
            }
            if (pushed != 0) @atomicStore(usize, &self.write_index, write_index, .release);
            return pushed;
        }

        /// Consumer: `readable` for items pushed by another thread.
        pub fn readableShared(self: *Self) []const T {
            const read_index = self.read_index;
            if (read_index == self.cached_write_index) self.cached_write_index = @atomicLoad(usize, &self.write_index, .acquire);
            const write_index = self.cached_write_index;
            const end = if (write_index >= read_index) write_index else self.buffer.len;
            return self.buffer[read_index..end];
        }

        /// Consumer: `release` for items taken with `readableShared`.
        pub fn releaseShared(self: *Self, count: usize) void {
            var read_index = self.read_index + count;
            if (read_index == self.buffer.len) read_index = 0;
            self.read_index = read_index;
            @atomicStore(usize, &self.read_index, read_index, .release);
        }

        /// Consumer: oldest item, left in the ring until `discardShared`.
        pub fn frontShared(self: *Self) ?*const T {
            const items = self.readableShared();
            return if (items.len == 0) null else &items[0];
        }

        /// Consumer: drops the item `frontShared` returned.
        pub fn discardShared(self: *Self) void {
            self.releaseShared(1);
        }

        pub fn popShared(self: *Self) ?T {
            const item = (self.frontShared() orelse return null).*;
            self.discardShared();
            return item;
        }

        /// Items refused so far; readable from any thread.
        pub fn overflows(self: *const Self) u64 {
            return @atomicLoad(u64, &self.dropped, .monotonic);
        }
    };
}

const testing = std.testing;

test "single thread: items come out in order across the wrap, a full ring refuses and counts" {
    var buffer: [5]u32 = undefined;
    var ring: Ring(u32) = .init(&buffer);
    try testing.expect(ring.isEmpty());
    try testing.expectEqual(null, ring.pop());
    for (0..4) |i| try testing.expect(ring.push(@intCast(i)));
    try testing.expect(ring.isFull());
    try testing.expect(!ring.push(99));
    try testing.expectEqual(1, ring.dropped);
    try testing.expectEqual(0, ring.pop());
    try testing.expectEqual(1, ring.pop());
    try testing.expect(ring.push(4));
    try testing.expect(ring.push(5));
    // Wrapped: contiguous parts one after the other.
    try testing.expectEqualSlices(u32, &.{ 2, 3, 4 }, ring.readable());
    ring.release(3);
    try testing.expectEqualSlices(u32, &.{5}, ring.readable());
    ring.release(1);
    try testing.expect(ring.isEmpty());
}

test "draining makes room, a failing drain is not called again" {
    const Reader = struct {
        calls: u32 = 0,
        sum: u32 = 0,
        fail: bool = false,

        fn drainFn(ctx: *anyopaque, ring: *Ring(u32)) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.fail) return error.ReaderGone;
            for (ring.readable()) |item| self.sum += item;
            ring.release(ring.readable().len);
        }
    };
    var buffer: [3]u32 = undefined;
    var ring: Ring(u32) = .init(&buffer);
    var reader: Reader = .{};
    const drain: ?Ring(u32).Drain = .{ .ctx = &reader, .func = Reader.drainFn };
    var failure: ?anyerror = null;
    for (1..6) |i| try testing.expect(ring.pushDraining(@intCast(i), &drain, &failure));
    try testing.expectEqual(2, reader.calls);
    // The second drain only sees the part of the ring before the wrap (3).
    try testing.expectEqual(1 + 2 + 3, reader.sum);
    try testing.expectEqual(0, ring.dropped);
    reader.fail = true;
    try testing.expect(!ring.pushDraining(6, &drain, &failure));
    try testing.expectEqual(error.ReaderGone, failure.?);
    try testing.expect(!ring.pushDraining(7, &drain, &failure));
    try testing.expectEqual(3, reader.calls);
    try testing.expectEqual(2, ring.dropped);
    // No drain: dropped.
    try testing.expect(!ring.pushDraining(8, &@as(?Ring(u32).Drain, null), &failure));
    try testing.expectEqual(3, ring.dropped);
}

test "empty ring is full and empty" {
    var ring: Ring(u32) = .empty;
    try testing.expect(ring.isFull());
    try testing.expect(ring.isEmpty());
    try testing.expect(!ring.pushShared(1));
    try testing.expectEqual(1, ring.overflows());
    try testing.expectEqual(null, ring.popShared());
}

test "two threads: single items and batches, a full ring refuses and counts" {
    var buffer: [4]u32 = undefined;
    var ring: Ring(u32) = .init(&buffer);
    for (0..3) |i| try testing.expect(ring.pushShared(@intCast(i)));
    try testing.expect(!ring.pushShared(99));
    try testing.expectEqual(1, ring.overflows());
    try testing.expectEqual(0, ring.popShared());
    try testing.expectEqual(1, ring.frontShared().?.*);
    ring.discardShared();
    try testing.expect(ring.pushShared(3));
    try testing.expect(ring.pushShared(4));
    // The consumer only knows about the items up to what it saw last (2), then
    // sees the rest.
    try testing.expectEqualSlices(u32, &.{2}, ring.readableShared());
    ring.releaseShared(1);
    try testing.expectEqualSlices(u32, &.{3}, ring.readableShared());
    ring.releaseShared(1);
    try testing.expectEqualSlices(u32, &.{4}, ring.readableShared());
    ring.releaseShared(1);
    try testing.expectEqual(null, ring.popShared());
}

test "two threads: producer and consumer, in order" {
    var buffer: [65]u32 = undefined;
    var ring: Ring(u32) = .init(&buffer);
    const total = 200_000;
    const producer = try std.Thread.spawn(.{}, struct {
        fn run(r: *Ring(u32)) void {
            var i: u32 = 0;
            while (i < total) {
                if (r.pushShared(i)) i += 1 else std.atomic.spinLoopHint();
            }
        }
    }.run, .{&ring});
    var expected: u32 = 0;
    while (expected < total) {
        const items = ring.readableShared();
        for (items) |value| {
            try testing.expectEqual(expected, value);
            expected += 1;
        }
        if (items.len == 0) std.atomic.spinLoopHint() else ring.releaseShared(items.len);
    }
    producer.join();
}

test "two threads: bulk pushes fill the free slots across the wrap" {
    var buffer: [5]u8 = undefined;
    var ring: Ring(u8) = .init(&buffer);
    try testing.expectEqual(3, ring.pushManyShared("abc"));
    try testing.expectEqualSlices(u8, "ab", ring.readableShared()[0..2]);
    ring.releaseShared(2);
    // Two slots before the end, one after the wrap; one stays free.
    try testing.expectEqual(3, ring.pushManyShared("defg"));
    try testing.expectEqual(0, ring.pushManyShared("x"));
    try testing.expectEqual(0, ring.overflows());
    // Consumer side: what it saw last first ("c"), then up to the wrap.
    try testing.expectEqualSlices(u8, "c", ring.readableShared());
    ring.releaseShared(1);
    try testing.expectEqualSlices(u8, "de", ring.readableShared());
    ring.releaseShared(2);
    try testing.expectEqualSlices(u8, "f", ring.readableShared());
}
