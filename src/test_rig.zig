//! Test helper running an example program on an emulated device: the image
//! parsed and loaded into memory with the device peripherals attached, and a
//! CPU at its start address. Further wiring (CPU to reset controller and PIE,
//! emulated time, trace bus connections) stays explicit in each test, which
//! picks the parts of the emulator it exercises.
//!
//! The parts point at each other (CPU to memory, time base to the CPU cycle
//! count, ...): a rig is initialized in place and never copied.
//!
//! @date: 24.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const device = @import("device/root.zig");
const elf_mod = @import("elf.zig");
const coff = @import("coff.zig");
const loader = @import("loader.zig");
const memory = @import("memory.zig");
const Peripherals = @import("peripherals.zig").Peripherals;
const Cpu = @import("cpu.zig").Cpu;
const TimeBase = @import("timebase.zig").TimeBase;
const trace = @import("trace.zig");

pub const Options = struct {
    /// Device the image is built for.
    target: *const device.Device = &device.f28p65x,
    format: enum { elf, coff } = .elf,
    /// CPU start address: the image entry point, or the one `--boot auto`
    /// picks (the flash entry for images with flash content).
    entry: enum { image, boot_auto } = .boot_auto,
    /// Allocates from an arena freed by `deinit`, for setups that do not free
    /// everything they allocate (COFF images, full trace bus connections).
    arena: bool = false,
};

pub const Rig = struct {
    /// Allocator of the parts, the arena if requested.
    gpa: std.mem.Allocator,
    arena_state: std.heap.ArenaAllocator,
    target: *const device.Device,
    elf: elf_mod.Elf,
    mem: memory.Memory,
    periph: Peripherals,
    cpu: Cpu,
    /// Set by `startTime`.
    time: TimeBase,
    /// Set by `startTime`.
    bus: trace.Bus,
    time_started: bool,

    pub fn init(self: *Rig, gpa: std.mem.Allocator, image: []const u8, options: Options) !void {
        self.arena_state = .init(gpa);
        errdefer self.arena_state.deinit();
        self.gpa = if (options.arena) self.arena_state.allocator() else gpa;
        self.target = options.target;
        self.time_started = false;
        self.elf = switch (options.format) {
            .elf => try elf_mod.Elf.parse(self.gpa, image),
            .coff => try coff.parse(self.gpa, image),
        };
        errdefer self.elf.deinit(self.gpa);
        self.mem = try memory.Memory.init(self.gpa, self.target.regions);
        errdefer self.mem.deinit(self.gpa);
        self.periph = .{};
        try self.periph.attach(&self.mem, self.gpa, &self.target.peripherals);
        const image_entry = try loader.load(&self.mem, &self.elf);
        const entry = switch (options.entry) {
            .image => image_entry,
            .boot_auto => try loader.entryPoint(&self.elf, .auto, self.target.flash_entry),
        };
        self.cpu = .init(&self.mem, entry);
    }

    pub fn deinit(self: *Rig) void {
        if (self.time_started) self.bus.deinit(self.gpa);
        self.mem.deinit(self.gpa);
        self.elf.deinit(self.gpa);
        self.arena_state.deinit();
    }

    /// Connects the CPU to the reset controller, the PIE and LPMCR, as the
    /// emulator does.
    pub fn wireCpu(self: *Rig) void {
        self.cpu.reset_controller = &self.periph.reset_controller;
        self.cpu.pie = &self.periph.pie;
        self.cpu.lpmcr = self.target.peripherals.lpmcr;
    }

    /// Starts emulated time at the current SYSCLK, counted from the CPU
    /// cycles, and creates the trace bus on it. Nothing is connected to the bus.
    pub fn startTime(self: *Rig) void {
        self.time = .init(&self.cpu.cycles, self.periph.clocks.sysclkHz());
        self.periph.clocks.time_base = &self.time;
        self.bus = .init(&self.time);
        self.time_started = true;
    }

    /// Address of the image symbol `name`, which must exist.
    pub fn symbol(self: *const Rig, name: []const u8) memory.Address {
        return @intCast(self.elf.findSymbol(name).?.value);
    }
};
