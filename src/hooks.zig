//! Function call interception: firmware functions replaced by Zig handlers.
//!
//! Closed-source TI libraries (e.g. the Flash API) drive hardware whose
//! registers are undocumented, so the hardware cannot be modelled at register
//! level. Instead, the library functions themselves are hooked: when execution
//! reaches a hooked entry point, the CPU runs the handler in place of the
//! function body, then returns to the caller as `LRETR` would. Hooked functions
//! must be called with `LCR` (C28x EABI); their code is never decoded, so it may
//! use instructions the emulator does not support.
//!
//! Handlers read their arguments and set their return value through `Call`,
//! which follows the C28x EABI calling convention. Each call costs the hook's
//! cycle count, on top of the `LCR` executed by the caller.
//!
//! Every hook publishes `hook.<name>` on the trace bus: its call count, updated
//! at the cycle of each call.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const memory = @import("memory.zig");
const trace = @import("trace.zig");
const cpu_mod = @import("cpu.zig");
const elf_mod = @import("elf.zig");

const Address = memory.Address;
const Cpu = cpu_mod.Cpu;

/// Default cost of a hooked call, in cycles: the `LRETR` that returns from it.
pub const default_cycles: u64 = 4;

/// C type class of an argument or return value. Enums and `char` are 16-bit,
/// `long` 32-bit, `long long` 64-bit, pointers 32-bit (22-bit addresses).
pub const Kind = enum { u16, i16, u32, i32, u64, i64, ptr, f32 };

/// Zig type of a value of `kind`.
pub fn Value(comptime kind: Kind) type {
    return switch (kind) {
        .u16 => u16,
        .i16 => i16,
        .u32 => u32,
        .i32 => i32,
        .u64 => u64,
        .i64 => i64,
        .ptr => Address,
        .f32 => f32,
    };
}

/// Tuple of the Zig types of `kinds`.
pub fn Args(comptime kinds: []const Kind) type {
    var types: [kinds.len]type = undefined;
    for (kinds, &types) |kind, *T| T.* = Value(kind);
    return @Tuple(&types);
}

/// Where the caller placed an argument.
pub const Location = union(enum) {
    al,
    ah,
    acc,
    /// 64-bit value: high half in ACC, low half in P.
    acc_p,
    /// XAR4 or XAR5 (AR4/AR5 for 16-bit values).
    xar: u3,
    /// R0H..R3H.
    rh: u3,
    /// Lowest word of the argument.
    stack: Address,
};

/// Locations of arguments of types `kinds` (in declaration order) at the entry
/// of a function called with `LCR`, `sp` being the stack pointer there.
///
/// Registers are assigned per class, in this order:
/// * the first four `float` to R0H..R3H;
/// * the first 64-bit integer to ACC:P;
/// * the first 32-bit integer to ACC, if free;
/// * the first two pointers to XAR4, XAR5;
/// * 16-bit integers to AL, AH (if ACC is free), then XAR4, XAR5 (if no pointer
///   took them).
///
/// The others are on the stack, below the return address pushed by `LCR`
/// (2 words): the leftmost one closest to it, 32/64-bit values at even
/// addresses.
pub fn locate(comptime kinds: []const Kind, sp: Address) [kinds.len]Location {
    var locations: [kinds.len]?Location = @splat(null);
    var float_count: u3 = 0;
    var acc_used = false;
    var p_used = false;
    var xar_used = [2]bool{ false, false };
    inline for (kinds, &locations) |kind, *loc| switch (kind) {
        .f32 => if (float_count < 4) {
            loc.* = .{ .rh = float_count };
            float_count += 1;
        },
        else => {},
    };
    inline for (kinds, &locations) |kind, *loc| switch (kind) {
        .u64, .i64 => if (!acc_used and !p_used) {
            loc.* = .acc_p;
            acc_used = true;
            p_used = true;
        },
        else => {},
    };
    inline for (kinds, &locations) |kind, *loc| switch (kind) {
        .u32, .i32 => if (!acc_used) {
            loc.* = .acc;
            acc_used = true;
        },
        else => {},
    };
    inline for (kinds, &locations) |kind, *loc| switch (kind) {
        .ptr => for (&xar_used, 0..) |*used, n| {
            if (used.*) continue;
            used.* = true;
            loc.* = .{ .xar = @intCast(4 + n) };
            break;
        },
        else => {},
    };
    var ax_next: u2 = if (acc_used) 2 else 0;
    inline for (kinds, &locations) |kind, *loc| switch (kind) {
        .u16, .i16 => {
            if (ax_next < 2) {
                loc.* = if (ax_next == 0) .al else .ah;
                ax_next += 1;
            } else for (&xar_used, 0..) |*used, n| {
                if (used.*) continue;
                used.* = true;
                loc.* = .{ .xar = @intCast(4 + n) };
                break;
            }
        },
        else => {},
    };

    var result: [kinds.len]Location = undefined;
    // Lowest word of the stack argument placed last.
    var top: Address = sp -% 2;
    inline for (kinds, locations, &result) |kind, loc, *out| {
        out.* = loc orelse blk: {
            const words: Address = switch (kind) {
                .u16, .i16 => 1,
                .u32, .i32, .ptr, .f32 => 2,
                .u64, .i64 => 4,
            };
            top -%= words;
            if (words > 1) top &= ~@as(Address, 1);
            break :blk .{ .stack = top };
        };
    }
    return result;
}

/// A call to a hooked function, as seen by its handler.
pub const Call = struct {
    cpu: *Cpu,
    hook: *const Hook,
    /// Cycles charged for the call, the hook's cost unless the handler changes it.
    cycles: u64,

    /// Arguments of types `kinds`, the function's parameter list.
    pub fn args(self: *const Call, comptime kinds: []const Kind) memory.Error!Args(kinds) {
        const cpu = self.cpu;
        const locations = locate(kinds, cpu.sp);
        var values: Args(kinds) = undefined;
        inline for (kinds, locations, 0..) |kind, loc, i| {
            const raw: u64 = switch (loc) {
                .al => cpu.al(),
                .ah => cpu.ah(),
                .acc => cpu.acc,
                .acc_p => @as(u64, cpu.acc) << 32 | cpu.p,
                .xar => |n| cpu.xar[n],
                .rh => |n| cpu.rh[n],
                .stack => |addr| switch (kind) {
                    .u16, .i16 => try cpu.mem.read16(addr),
                    .u32, .i32, .ptr, .f32 => try cpu.mem.read32(addr),
                    .u64, .i64 => @as(u64, try cpu.mem.read32(addr +% 2)) << 32 | try cpu.mem.read32(addr),
                },
            };
            values[i] = fromRaw(kind, raw);
        }
        return values;
    }

    /// Sets the function's return value: AL (16-bit), ACC (32-bit), ACC:P
    /// (64-bit, high half in ACC), XAR4 (pointer) or R0H (`float`).
    pub fn setReturn(self: *Call, comptime kind: Kind, value: Value(kind)) void {
        const cpu = self.cpu;
        switch (kind) {
            .u16, .i16 => cpu.setAl(@bitCast(value)),
            .u32, .i32 => cpu.acc = @bitCast(value),
            .u64, .i64 => {
                const bits: u64 = @bitCast(value);
                cpu.acc = @truncate(bits >> 32);
                cpu.p = @truncate(bits);
            },
            .ptr => cpu.xar[4] = value,
            .f32 => cpu.rh[0] = @bitCast(value),
        }
    }
};

fn fromRaw(comptime kind: Kind, raw: u64) Value(kind) {
    return switch (kind) {
        .u16, .i16 => @bitCast(@as(u16, @truncate(raw))),
        .u32, .i32, .f32 => @bitCast(@as(u32, @truncate(raw))),
        .u64, .i64 => @bitCast(raw),
        .ptr => @truncate(raw),
    };
}

pub const Handler = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, call: *Call) anyerror!void,

    /// Handler calling `func` with `ctx`, a pointer to the model the hooked
    /// function belongs to.
    pub fn bind(ctx: anytype, comptime func: fn (@TypeOf(ctx), *Call) anyerror!void) Handler {
        const Ptr = @TypeOf(ctx);
        const gen = struct {
            fn invoke(raw: *anyopaque, call: *Call) anyerror!void {
                const typed: Ptr = @ptrCast(@alignCast(raw));
                return func(typed, call);
            }
        };
        return .{ .ctx = ctx, .func = gen.invoke };
    }
};

pub const Hook = struct {
    /// Signal name, usually the function's symbol.
    name: []const u8,
    /// Function entry point.
    address: Address,
    handler: Handler,
    /// Cost of a call, in cycles.
    cycles: u64 = default_cycles,
    /// Calls so far.
    calls: u64 = 0,
};

/// Handler of functions whose effect is not modelled: the call returns at once.
pub const return_at_once: Handler = .{ .ctx = &no_context, .func = returnAtOnce };

var no_context: u8 = 0;

fn returnAtOnce(_: *anyopaque, _: *Call) anyerror!void {}

/// Hook on a function given by its symbol (C name).
pub const Spec = struct {
    symbol: []const u8,
    handler: Handler,
    cycles: u64 = default_cycles,
    /// Skipped without error when the executable does not have the symbol:
    /// for models of a whole library, of which an image links only the
    /// functions it calls.
    optional: bool = false,
};

/// Handler error that stopped the CPU.
pub const Failure = struct {
    hook: []const u8,
    err: anyerror,
};

/// Hooked functions of a CPU (`Cpu.attachHooks`). Hooks are added before the
/// table is attached and connected to the trace bus.
pub const Table = struct {
    hooks: std.ArrayList(Hook) = .empty,
    /// Symbols of `addSymbols` missing from the executable.
    missing: std.ArrayList([]const u8) = .empty,
    bus: ?*trace.Bus = null,
    /// Signal of the first hook, the others follow in order.
    first_signal: trace.SignalId = 0,
    /// Set when a handler fails: the CPU then stops with `error.HookFailed`.
    failure: ?Failure = null,

    pub fn deinit(self: *Table, gpa: std.mem.Allocator) void {
        self.hooks.deinit(gpa);
        self.missing.deinit(gpa);
    }

    pub fn add(self: *Table, gpa: std.mem.Allocator, hook: Hook) !void {
        std.debug.assert(self.bus == null);
        try self.hooks.append(gpa, hook);
    }

    /// Hooks every function of `specs` found in `elf`. Missing symbols that
    /// are not optional are all listed in `missing` before failing with
    /// `error.MissingSymbol`.
    pub fn addSymbols(self: *Table, gpa: std.mem.Allocator, elf: *const elf_mod.Elf, specs: []const Spec) !void {
        for (specs) |spec| {
            const found = elf.findSymbol(spec.symbol);
            const symbol = if (found) |sym| if (sym.isUndefined()) null else sym else null;
            if (symbol == null) {
                if (!spec.optional) try self.missing.append(gpa, spec.symbol);
                continue;
            }
            try self.add(gpa, .{
                .name = spec.symbol,
                .address = @intCast(symbol.?.value),
                .handler = spec.handler,
                .cycles = spec.cycles,
            });
        }
        if (self.missing.items.len != 0) return error.MissingSymbol;
    }

    /// Registers one `hook.<name>` signal per hook on `bus`.
    pub fn connect(self: *Table, gpa: std.mem.Allocator, bus: *trace.Bus) !void {
        for (self.hooks.items, 0..) |hook, i| {
            const id = try bus.register(gpa, .{ .scope = "hook", .name = hook.name, .width = 32 });
            if (i == 0) self.first_signal = id;
        }
        self.bus = bus;
    }

    /// Index of the hook at `address`.
    pub fn find(self: *const Table, address: Address) ?u16 {
        for (self.hooks.items, 0..) |hook, i| {
            if (hook.address == address) return @intCast(i);
        }
        return null;
    }

    /// Runs the handler of hook `index` for a call reaching its entry point.
    /// Returns the cycles to charge; returning to the caller is left to the CPU.
    pub fn call(self: *Table, cpu: *Cpu, index: u16) cpu_mod.Error!u64 {
        const hook = &self.hooks.items[index];
        hook.calls += 1;
        if (self.bus) |bus| bus.publish(self.first_signal + index, hook.calls);
        var context: Call = .{ .cpu = cpu, .hook = hook, .cycles = hook.cycles };
        hook.handler.func(hook.handler.ctx, &context) catch |err| {
            self.failure = .{ .hook = hook.name, .err = err };
            return error.HookFailed;
        };
        return context.cycles;
    }
};

// Tests.

const testing = std.testing;

test "argument locations follow the C28x EABI" {
    const sp: Address = 0x500;
    // Fapi_doVerify(uint32 *, uint32, uint32 *, Fapi_FlashStatusWordType *)
    try testing.expectEqualSlices(Location, &.{ .{ .xar = 4 }, .acc, .{ .xar = 5 }, .{ .stack = sp - 4 } }, &locate(&.{ .ptr, .u32, .ptr, .ptr }, sp));
    // Fapi_issueAsyncCommandWithAddress(Fapi_FlashStateCommandsType, uint32 *)
    try testing.expectEqualSlices(Location, &.{ .al, .{ .xar = 4 } }, &locate(&.{ .u16, .ptr }, sp));
    // 16-bit integers after ACC is taken: AR4, AR5, then the stack.
    try testing.expectEqualSlices(Location, &.{ .{ .xar = 4 }, .acc_p, .{ .xar = 5 }, .{ .stack = sp - 3 } }, &locate(&.{ .u16, .u64, .u16, .u16 }, sp));
    try testing.expectEqualSlices(Location, &.{ .al, .ah, .{ .xar = 4 } }, &locate(&.{ .u16, .u16, .u16 }, sp));
    // Second 64-bit integer on the stack, two floats in R0H/R1H.
    try testing.expectEqualSlices(Location, &.{ .acc_p, .{ .stack = sp - 6 }, .{ .rh = 0 }, .{ .rh = 1 } }, &locate(&.{ .u64, .u64, .f32, .f32 }, sp));
    // Leftmost stack argument closest to the return address, 32-bit aligned.
    try testing.expectEqualSlices(Location, &.{
        .{ .xar = 4 }, .{ .xar = 5 }, .acc, .{ .stack = sp - 4 }, .{ .stack = sp - 5 }, .{ .stack = sp - 8 },
    }, &locate(&.{ .ptr, .ptr, .u32, .u32, .u16, .u32 }, sp));
}

const test_device = &@import("device/root.zig").f28p65x;

/// Load of `examples/rts_math`, run until its results block is filled.
const RtsMath = struct {
    elf: elf_mod.Elf,
    mem: memory.Memory,
    cpu: Cpu,
    results: Address,

    /// Slots of `rts_results.value` (enum in the example's `main.c`).
    const slot_atan2f = 12;
    const slot_divu64_lo = 47;
    const slot_count = 69;

    fn init(self: *RtsMath, arena: std.mem.Allocator) !void {
        const loader = @import("loader.zig");
        const Peripherals = @import("peripherals.zig").Peripherals;
        self.elf = try .parse(arena, @embedFile("rts_math_elf"));
        self.mem = try .init(arena, test_device.regions);
        const periph = try arena.create(Peripherals);
        periph.* = .{};
        try periph.attach(&self.mem, arena, &test_device.peripherals);
        self.cpu = .init(&self.mem, try loader.load(&self.mem, &self.elf));
        self.results = @intCast(self.elf.findSymbol("rts_results").?.value);
    }

    fn runToEnd(self: *RtsMath) !void {
        const done_addr = self.results + 2 * (slot_count + 1);
        while (try self.mem.read32(done_addr) != 1) {
            try testing.expect(self.cpu.cycles < 20_000_000);
            try testing.expectEqual(.none, try self.cpu.step());
        }
    }

    fn slot(self: *RtsMath, index: Address) !u32 {
        return self.mem.read32(self.results + 2 * index);
    }
};

/// Replacements of RTS functions, recording their arguments.
const Spy = struct {
    divull_args: ?Args(&.{ .u64, .u64 }) = null,
    atan2f_args: ?Args(&.{ .f32, .f32 }) = null,

    const quotient: u64 = 0x0123_4567_89AB_CDEF;
    const angle: f32 = 1.5;

    fn divull(self: *Spy, call: *Call) anyerror!void {
        self.divull_args = try call.args(&.{ .u64, .u64 });
        call.setReturn(.u64, quotient);
    }

    fn atan2f(self: *Spy, call: *Call) anyerror!void {
        self.atan2f_args = try call.args(&.{ .f32, .f32 });
        call.setReturn(.f32, angle);
        call.cycles = 100;
    }

    fn fail(_: *Spy, _: *Call) anyerror!void {
        return error.NotModelled;
    }
};

test "rts_math: hooked functions receive their arguments, callers store the returned values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rts: RtsMath = undefined;
    try rts.init(arena);

    var spy: Spy = .{};
    var table: Table = .{};
    try table.addSymbols(arena, &rts.elf, &.{
        .{ .symbol = "__c28xabi_divull", .handler = .bind(&spy, Spy.divull) },
        .{ .symbol = "atan2f", .handler = .bind(&spy, Spy.atan2f) },
    });
    var time: @import("timebase.zig").TimeBase = .init(&rts.cpu.cycles, 200_000_000);
    var bus: trace.Bus = .init(&time);
    try table.connect(arena, &bus);
    var buffer: [16]trace.Event = undefined;
    var ring: trace.Ring = .init(&buffer);
    try bus.subscribe(arena, .{ .ring = &ring, .patterns = &.{"hook.*"} });
    try bus.begin(arena);
    rts.cpu.attachHooks(&table);

    try rts.runToEnd();

    // ula / (uint64_t)lb, atan2f(b, a), inputs of the example.
    const dividend, const divisor = spy.divull_args.?;
    try testing.expectEqual(0xFEDC_BA98_7654_3210, dividend);
    try testing.expectEqual(0x123_4567, divisor);
    const y, const x = spy.atan2f_args.?;
    try testing.expectEqual(-1.25, y);
    try testing.expectEqual(3.75, x);
    try testing.expectEqual(@as(u32, @truncate(Spy.quotient)), try rts.slot(RtsMath.slot_divu64_lo));
    try testing.expectEqual(@as(u32, @truncate(Spy.quotient >> 32)), try rts.slot(RtsMath.slot_divu64_lo + 1));
    try testing.expectEqual(@as(u32, @bitCast(Spy.angle)), try rts.slot(RtsMath.slot_atan2f));

    // One call each, atan2f first.
    const events = ring.readable();
    try testing.expectEqual(2, events.len);
    try testing.expectEqual(table.first_signal + 1, events[0].signal);
    try testing.expectEqual(table.first_signal, events[1].signal);
    try testing.expectEqual(1, events[0].value);
    try testing.expectEqual(1, table.hooks.items[0].calls);
}

test "missing symbols are all reported, optional ones skipped, handler errors stop the CPU" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rts: RtsMath = undefined;
    try rts.init(arena);

    var spy: Spy = .{};
    var missing: Table = .{};
    try testing.expectError(error.MissingSymbol, missing.addSymbols(arena, &rts.elf, &.{
        .{ .symbol = "Fapi_initializeAPI", .handler = .bind(&spy, Spy.fail) },
        .{ .symbol = "atan2f", .handler = .bind(&spy, Spy.fail) },
        .{ .symbol = "Fapi_getFsmStatus", .handler = .bind(&spy, Spy.fail), .optional = true },
        .{ .symbol = "Fapi_doVerify", .handler = .bind(&spy, Spy.fail) },
    }));
    try testing.expectEqual(2, missing.missing.items.len);
    try testing.expectEqualStrings("Fapi_initializeAPI", missing.missing.items[0]);
    try testing.expectEqualStrings("Fapi_doVerify", missing.missing.items[1]);

    var table: Table = .{};
    try table.addSymbols(arena, &rts.elf, &.{.{ .symbol = "atan2f", .handler = .bind(&spy, Spy.fail) }});
    rts.cpu.attachHooks(&table);
    while (true) {
        _ = rts.cpu.step() catch |err| {
            try testing.expectEqual(error.HookFailed, err);
            break;
        };
        try testing.expect(rts.cpu.cycles < 20_000_000);
    }
    try testing.expectEqualStrings("atan2f", table.failure.?.hook);
    try testing.expectEqual(error.NotModelled, table.failure.?.err);
    try testing.expectEqual(table.hooks.items[0].address, rts.cpu.pc);
}

test "address-keyed hook without symbol: Device_cal returns at once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (@import("device/root.zig").all) |device| {
        var mem: memory.Memory = try .init(arena, device.regions);
        const cal = device.device_cal;
        // LCR #Device_cal ; NOP
        try mem.write16(0x8000, 0x7640 | @as(u16, @intCast(cal >> 16)));
        try mem.write16(0x8001, @truncate(cal));
        try mem.write16(0x8002, 0x7700);
        var cpu: Cpu = .init(&mem, 0x8000);
        var table: Table = .{};
        try table.add(arena, .{ .name = "Device_cal", .address = cal, .handler = return_at_once });
        cpu.attachHooks(&table);
        try testing.expectEqual(.none, try cpu.step());
        try testing.expectEqual(cal, cpu.pc);
        try testing.expectEqual(.none, try cpu.step());
        try testing.expectEqual(0x8002, cpu.pc);
        try testing.expectEqual(1, table.hooks.items[0].calls);
    }
}
