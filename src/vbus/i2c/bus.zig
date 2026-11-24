//! Virtual I2C bus: connects the on-chip I2C controllers to off-chip targets
//! (EEPROMs, sensors) and to taps observing the traffic.
//!
//! The bus works at transaction level: start (or repeated start) with the
//! address and direction, bytes with their acknowledge, stop. The I2C register
//! adapter calls it as firmware drives the controller; the bus routes each call
//! to the target at the addressed 7-bit address and hands the resulting event to
//! every tap. Calls are synchronous and carry the emulated time, which targets
//! use to evaluate their own timing lazily (e.g. an EEPROM refusing access until
//! its write cycle ends).
//!
//! Each target only sees the transactions addressed to it: a repeated start
//! towards another address ends the previous target's transaction as a stop
//! would.
//!
//! Faults are injected per target (`setFault`): absent, NACKing everything, or
//! holding the bus (clock stretched forever) as soon as it is addressed, which
//! leaves the bus busy until a bus reset.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const mmio = @import("../../mmio.zig");

pub const Address = u7;

pub const Direction = enum { write, read };

/// Emulated time of a bus call.
pub const Time = struct {
    /// CPU cycle count.
    cycle: u64,
    /// Emulated time at `cycle`, in picoseconds.
    ps: u64,
};

pub const Response = enum {
    ack,
    nack,
    /// A target holds the bus: the call never completes on the wire.
    stuck,
};

pub const Fault = enum {
    none,
    /// Not on the bus: its address is NACKed.
    absent,
    /// NACKs its address.
    nack,
    /// Holds the bus as soon as it is addressed.
    stuck_busy,
};

/// Type-erased I2C target.
pub const Target = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Start or repeated start at the target's address. Returns whether the
        /// target acknowledges.
        on_start: *const fn (ctx: *anyopaque, now: Time, direction: Direction) bool,
        /// Byte written by the controller. Returns whether the target
        /// acknowledges.
        on_write: *const fn (ctx: *anyopaque, now: Time, value: u8) bool,
        /// Byte read by the controller, which acknowledges it or not
        /// (`controller_ack`, false on the last byte of a read).
        on_read: *const fn (ctx: *anyopaque, now: Time, controller_ack: bool) u8,
        /// End of the target's transaction. Null when the target does not care.
        on_stop: ?*const fn (ctx: *anyopaque, now: Time) void,
        /// Device reset. Off-chip parts usually only react to a power-on reset.
        on_reset: ?*const fn (ctx: *anyopaque, kind: mmio.ResetKind) void,
        /// Saves persistent state (backing file), e.g. at the end of a run.
        on_persist: ?*const fn (ctx: *anyopaque) anyerror!void,
    };

    /// Wraps `ptr`, whose type provides `onStart`, `onWrite` and `onRead` with
    /// the `VTable` signatures (minus the context), optionally `onStop`, `reset`
    /// and `persist`, all public.
    pub fn of(comptime T: type, ptr: *T) Target {
        const gen = struct {
            fn cast(ctx: *anyopaque) *T {
                return @ptrCast(@alignCast(ctx));
            }

            fn onStartFn(ctx: *anyopaque, now: Time, direction: Direction) bool {
                return cast(ctx).onStart(now, direction);
            }

            fn onWriteFn(ctx: *anyopaque, now: Time, value: u8) bool {
                return cast(ctx).onWrite(now, value);
            }

            fn onReadFn(ctx: *anyopaque, now: Time, controller_ack: bool) u8 {
                return cast(ctx).onRead(now, controller_ack);
            }

            fn onStopFn(ctx: *anyopaque, now: Time) void {
                cast(ctx).onStop(now);
            }

            fn onResetFn(ctx: *anyopaque, kind: mmio.ResetKind) void {
                cast(ctx).reset(kind);
            }

            fn onPersistFn(ctx: *anyopaque) anyerror!void {
                return cast(ctx).persist();
            }

            const vtable: VTable = .{
                .on_start = onStartFn,
                .on_write = onWriteFn,
                .on_read = onReadFn,
                .on_stop = if (@hasDecl(T, "onStop")) onStopFn else null,
                .on_reset = if (@hasDecl(T, "reset")) onResetFn else null,
                .on_persist = if (@hasDecl(T, "persist")) onPersistFn else null,
            };
        };
        return .{ .ctx = ptr, .vtable = &gen.vtable };
    }
};

/// What taps see, one event per bus call.
pub const Event = union(enum) {
    start: struct {
        address: Address,
        direction: Direction,
        /// Following a start without a stop in between.
        repeated: bool,
        response: Response,
    },
    byte: struct {
        value: u8,
        direction: Direction,
        /// Acknowledge by the target (write) or the controller (read).
        acked: bool,
    },
    stop,
    /// Transaction dropped without a stop: the bus is free again, targets
    /// were not told (a 24xx does not commit a write cycle).
    abandoned: Abandon,
};

/// Why a transaction ended without a stop.
pub const Abandon = enum {
    /// Firmware cleared MDR.IRS (module reset, e.g. after a timeout).
    module_reset,
    /// Warm or power-on device reset.
    device_reset,
};

/// Observer receiving every bus event, with no influence on the bus.
pub const Tap = struct {
    ctx: *anyopaque,
    on_event: *const fn (ctx: *anyopaque, now: Time, event: *const Event) void,

    /// Wraps `ptr`, whose type provides a public
    /// `onEvent(*T, Time, *const Event) void`.
    pub fn of(comptime T: type, ptr: *T) Tap {
        const gen = struct {
            fn onEventFn(ctx: *anyopaque, now: Time, event: *const Event) void {
                const self: *T = @ptrCast(@alignCast(ctx));
                self.onEvent(now, event);
            }
        };
        return .{ .ctx = ptr, .on_event = gen.onEventFn };
    }
};

pub const Bus = struct {
    /// Bus name, as shown in logs (`I2CA`).
    name: []const u8,
    targets: [1 << 7]?Entry = @splat(null),
    taps: std.ArrayList(Tap) = .empty,
    state: State = .idle,

    const Entry = struct {
        target: Target,
        fault: Fault = .none,
    };

    const State = union(enum) {
        idle,
        /// Between a start and a stop.
        active: struct {
            /// Address of the target that acknowledged the start, null when
            /// none did.
            target: ?Address,
            direction: Direction,
        },
        /// Held by a target until a bus reset.
        stuck,
    };

    pub fn init(name: []const u8) Bus {
        return .{ .name = name };
    }

    pub fn deinit(self: *Bus, gpa: std.mem.Allocator) void {
        self.taps.deinit(gpa);
    }

    pub fn attach(self: *Bus, address: Address, target: Target) error{AddressInUse}!void {
        if (self.targets[address] != null) return error.AddressInUse;
        self.targets[address] = .{ .target = target };
    }

    pub fn attachTap(self: *Bus, gpa: std.mem.Allocator, tap: Tap) !void {
        try self.taps.append(gpa, tap);
    }

    /// Sets the fault of the target at `address`, which must be attached.
    pub fn setFault(self: *Bus, address: Address, fault: Fault) void {
        self.targets[address].?.fault = fault;
    }

    /// Between a start and a stop, or held by a target.
    pub fn isBusy(self: *const Bus) bool {
        return self.state != .idle;
    }

    /// Start, or repeated start when the bus is already active.
    pub fn start(self: *Bus, now: Time, address: Address, direction: Direction) Response {
        const repeated = switch (self.state) {
            .stuck => return .stuck,
            .idle => false,
            .active => |active| blk: {
                if (active.target) |previous| {
                    if (previous != address) self.stopTarget(now, previous);
                }
                break :blk true;
            },
        };
        const response: Response = if (self.targets[address]) |entry| switch (entry.fault) {
            .none => if (entry.target.vtable.on_start(entry.target.ctx, now, direction)) .ack else .nack,
            .absent, .nack => .nack,
            .stuck_busy => .stuck,
        } else .nack;
        self.state = switch (response) {
            .ack => .{ .active = .{ .target = address, .direction = direction } },
            .nack => .{ .active = .{ .target = null, .direction = direction } },
            .stuck => .stuck,
        };
        self.publish(now, &.{ .start = .{
            .address = address,
            .direction = direction,
            .repeated = repeated,
            .response = response,
        } });
        return response;
    }

    /// Byte written by the controller, after a start in the write direction.
    /// NACKed when no target acknowledged the start.
    pub fn writeByte(self: *Bus, now: Time, value: u8) Response {
        const active = switch (self.state) {
            .stuck => return .stuck,
            .idle => unreachable,
            .active => |active| active,
        };
        std.debug.assert(active.direction == .write);
        const acked = if (active.target) |address| blk: {
            const target = self.targets[address].?.target;
            break :blk target.vtable.on_write(target.ctx, now, value);
        } else false;
        self.publish(now, &.{ .byte = .{ .value = value, .direction = .write, .acked = acked } });
        return if (acked) .ack else .nack;
    }

    /// Byte read by the controller, after a start in the read direction: 0xFF
    /// (lines released) when no target acknowledged the start, null while the
    /// bus is stuck.
    pub fn readByte(self: *Bus, now: Time, controller_ack: bool) ?u8 {
        const active = switch (self.state) {
            .stuck => return null,
            .idle => unreachable,
            .active => |active| active,
        };
        std.debug.assert(active.direction == .read);
        const value = if (active.target) |address| blk: {
            const target = self.targets[address].?.target;
            break :blk target.vtable.on_read(target.ctx, now, controller_ack);
        } else 0xFF;
        self.publish(now, &.{ .byte = .{ .value = value, .direction = .read, .acked = controller_ack } });
        return value;
    }

    /// Stop. Also accepted on an idle bus (bus recovery sequences).
    pub fn stop(self: *Bus, now: Time) void {
        switch (self.state) {
            .stuck => return,
            .idle => {},
            .active => |active| if (active.target) |address| self.stopTarget(now, address),
        }
        self.state = .idle;
        self.publish(now, &.stop);
    }

    /// Drops the pending transaction, if any, without a stop condition.
    pub fn abandon(self: *Bus, now: Time, reason: Abandon) void {
        if (self.state == .idle) return;
        self.state = .idle;
        self.publish(now, &.{ .abandoned = reason });
    }

    /// Frees the bus (a pending transaction is abandoned) and resets the
    /// targets.
    pub fn reset(self: *Bus, now: Time, kind: mmio.ResetKind) void {
        self.abandon(now, .device_reset);
        for (&self.targets) |*slot| {
            const entry = slot.* orelse continue;
            if (entry.target.vtable.on_reset) |f| f(entry.target.ctx, kind);
        }
    }

    /// Saves the state of every target; returns the first error once all have
    /// been tried.
    pub fn persist(self: *const Bus) anyerror!void {
        var first_err: ?anyerror = null;
        for (self.targets) |slot| {
            const entry = slot orelse continue;
            const f = entry.target.vtable.on_persist orelse continue;
            f(entry.target.ctx) catch |err| {
                first_err = first_err orelse err;
            };
        }
        if (first_err) |err| return err;
    }

    fn stopTarget(self: *Bus, now: Time, address: Address) void {
        const target = self.targets[address].?.target;
        if (target.vtable.on_stop) |f| f(target.ctx, now);
    }

    fn publish(self: *const Bus, now: Time, event: *const Event) void {
        for (self.taps.items) |tap| tap.on_event(tap.ctx, now, event);
    }
};

const testing = std.testing;

/// 256-byte memory: the first byte written after a start sets the pointer, the
/// next ones are stored; reads return bytes from the pointer, incrementing it.
const TestMemory = struct {
    data: [256]u8 = @splat(0),
    pointer: u8 = 0,
    pointer_set: bool = false,
    stops: u32 = 0,
    persisted: u32 = 0,

    pub fn onStart(self: *TestMemory, _: Time, _: Direction) bool {
        self.pointer_set = false;
        return true;
    }

    pub fn onWrite(self: *TestMemory, _: Time, value: u8) bool {
        if (self.pointer_set) {
            self.data[self.pointer] = value;
            self.pointer +%= 1;
        } else {
            self.pointer = value;
            self.pointer_set = true;
        }
        return true;
    }

    pub fn onRead(self: *TestMemory, _: Time, _: bool) u8 {
        defer self.pointer +%= 1;
        return self.data[self.pointer];
    }

    pub fn onStop(self: *TestMemory, _: Time) void {
        self.stops += 1;
    }

    pub fn reset(self: *TestMemory, kind: mmio.ResetKind) void {
        if (kind == .power_on) self.* = .{ .persisted = self.persisted };
    }

    pub fn persist(self: *TestMemory) !void {
        self.persisted += 1;
    }
};

const TestTap = struct {
    events: [16]Event = undefined,
    count: usize = 0,

    pub fn onEvent(self: *TestTap, _: Time, event: *const Event) void {
        self.events[self.count] = event.*;
        self.count += 1;
    }
};

fn at(ps: u64) Time {
    return .{ .cycle = ps / 1000, .ps = ps };
}

test "write then read back with a repeated start, tap sees every event" {
    var bus: Bus = .init("I2CA");
    defer bus.deinit(testing.allocator);
    var memory: TestMemory = .{};
    var tap: TestTap = .{};
    try bus.attach(0x50, .of(TestMemory, &memory));
    try bus.attachTap(testing.allocator, .of(TestTap, &tap));
    try testing.expectError(error.AddressInUse, bus.attach(0x50, .of(TestMemory, &memory)));

    try testing.expectEqual(.ack, bus.start(at(0), 0x50, .write));
    try testing.expect(bus.isBusy());
    for ([_]u8{ 0x10, 0xAB, 0xCD }) |value| try testing.expectEqual(.ack, bus.writeByte(at(1), value));
    bus.stop(at(2));
    try testing.expect(!bus.isBusy());
    try testing.expectEqual(0xAB, memory.data[0x10]);

    try testing.expectEqual(.ack, bus.start(at(3), 0x50, .write));
    try testing.expectEqual(.ack, bus.writeByte(at(4), 0x10));
    try testing.expectEqual(.ack, bus.start(at(5), 0x50, .read));
    try testing.expectEqual(0xAB, bus.readByte(at(6), true));
    try testing.expectEqual(0xCD, bus.readByte(at(7), false));
    bus.stop(at(8));
    try testing.expectEqual(2, memory.stops);

    try testing.expectEqual(11, tap.count);
    try testing.expectEqual(Event{ .start = .{
        .address = 0x50,
        .direction = .read,
        .repeated = true,
        .response = .ack,
    } }, tap.events[7]);
    try testing.expectEqual(Event{ .byte = .{ .value = 0xCD, .direction = .read, .acked = false } }, tap.events[9]);
    try testing.expectEqual(Event.stop, tap.events[10]);
}

test "no target at the address" {
    var bus: Bus = .init("I2CA");
    defer bus.deinit(testing.allocator);
    var memory: TestMemory = .{};
    try bus.attach(0x50, .of(TestMemory, &memory));

    try testing.expectEqual(.nack, bus.start(at(0), 0x51, .write));
    try testing.expectEqual(.nack, bus.writeByte(at(1), 0x00));
    try testing.expectEqual(.nack, bus.start(at(2), 0x51, .read));
    try testing.expectEqual(0xFF, bus.readByte(at(3), false));
    bus.stop(at(4));
    try testing.expectEqual(0, memory.stops);

    // Bus recovery: start then stop, and a stop on an idle bus.
    _ = bus.start(at(5), 0x50, .write);
    bus.stop(at(6));
    bus.stop(at(7));
    try testing.expect(!bus.isBusy());
}

test "repeated start to another target ends the previous transaction" {
    var bus: Bus = .init("I2CA");
    defer bus.deinit(testing.allocator);
    var first: TestMemory = .{};
    var second: TestMemory = .{};
    try bus.attach(0x50, .of(TestMemory, &first));
    try bus.attach(0x51, .of(TestMemory, &second));

    _ = bus.start(at(0), 0x50, .write);
    try testing.expectEqual(.ack, bus.start(at(1), 0x51, .write));
    try testing.expectEqual(1, first.stops);
    bus.stop(at(2));
    try testing.expectEqual(1, first.stops);
    try testing.expectEqual(1, second.stops);
}

test "fault injection" {
    var bus: Bus = .init("I2CA");
    defer bus.deinit(testing.allocator);
    var memory: TestMemory = .{};
    var tap: TestTap = .{};
    try bus.attach(0x50, .of(TestMemory, &memory));
    try bus.attachTap(testing.allocator, .of(TestTap, &tap));

    bus.setFault(0x50, .absent);
    try testing.expectEqual(.nack, bus.start(at(0), 0x50, .write));
    bus.stop(at(1));
    bus.setFault(0x50, .nack);
    try testing.expectEqual(.nack, bus.start(at(2), 0x50, .write));
    bus.stop(at(3));

    bus.setFault(0x50, .stuck_busy);
    try testing.expectEqual(.stuck, bus.start(at(4), 0x50, .write));
    try testing.expectEqual(.stuck, bus.writeByte(at(5), 0x00));
    try testing.expectEqual(null, bus.readByte(at(6), false));
    bus.stop(at(7));
    try testing.expect(bus.isBusy());
    try testing.expectEqual(.stuck, bus.start(at(8), 0x51, .write));
    try testing.expectEqual(5, tap.count);

    bus.setFault(0x50, .none);
    bus.reset(at(0), .warm);
    try testing.expect(!bus.isBusy());
    try testing.expectEqual(.ack, bus.start(at(9), 0x50, .write));
}

test "target reset and persistence" {
    var bus: Bus = .init("I2CA");
    defer bus.deinit(testing.allocator);
    var memory: TestMemory = .{};
    try bus.attach(0x50, .of(TestMemory, &memory));
    memory.data[0] = 0x42;

    bus.reset(at(0), .warm);
    try testing.expectEqual(0x42, memory.data[0]);
    bus.reset(at(0), .power_on);
    try testing.expectEqual(0, memory.data[0]);
    try bus.persist();
    try testing.expectEqual(1, memory.persisted);
}
