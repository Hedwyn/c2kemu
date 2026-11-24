//! CAN networks of a run: one virtual bus per CAN module (MCAN or DCAN) that
//! has something to talk to, created when the first user asks for it.
//!
//! The users are scripted nodes from the board file, host bridges (`--can`),
//! taps (logs, trace signals) and, in lockstep, the master. They all share the
//! bus of a module, so that a script and a host interface can sit on the same
//! network. A module nobody asks for stays unconnected, as on a bare chip.
//!
//! @date: 24.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Io = std.Io;
const can = @import("vbus/can/bus.zig");
const scripted = @import("vbus/can/scripted.zig");
const peripherals = @import("peripherals.zig");
const timebase = @import("timebase.zig");

/// Bus of one module.
pub const Link = struct {
    module: peripherals.CanModule,
    bus: can.Bus,
    /// A host bridge is on the bus.
    bridged: bool = false,
};

/// Candump file the frames received by a scripted node are written to.
pub const ScriptLog = struct {
    node: *scripted.ScriptedNode,
    path: []const u8,
    file: Io.File,
    file_writer: Io.File.Writer,
    buffer: [4096]u8 = undefined,

    /// Flushes and closes the file; returns the first error met.
    pub fn finish(self: *ScriptLog, io: Io) !void {
        defer self.file.close(io);
        try self.node.flushLog();
    }
};

pub const Network = struct {
    gpa: std.mem.Allocator,
    links: std.ArrayList(*Link) = .empty,
    logs: std.ArrayList(*ScriptLog) = .empty,

    pub fn init(gpa: std.mem.Allocator) Network {
        return .{ .gpa = gpa };
    }

    /// Link of the module `name` (`MCANA`), null when it has no bus yet.
    pub fn find(self: *const Network, name: []const u8) ?*Link {
        for (self.links.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.module.name, name)) return entry;
        }
        return null;
    }

    /// Link of the module `name`, created with `config` when the module has
    /// none. `error.UnknownModule` when the device has no such module. An
    /// existing bus keeps its configuration.
    pub fn link(self: *Network, periph: *peripherals.Peripherals, name: []const u8, config: can.Config) !*Link {
        if (self.find(name)) |existing| return existing;
        const module = periph.canModule(name) orelse return error.UnknownModule;
        const created = try self.gpa.create(Link);
        errdefer self.gpa.destroy(created);
        created.* = .{ .module = module, .bus = .init(module.name, config) };
        try module.attachBus(self.gpa, &created.bus);
        try self.links.append(self.gpa, created);
        return created;
    }

    /// Opens the log file of `node` (its received frames) at `path`.
    pub fn openLog(self: *Network, io: Io, node: *scripted.ScriptedNode, path: []const u8) !void {
        const log = try self.gpa.create(ScriptLog);
        errdefer self.gpa.destroy(log);
        const file = try Io.Dir.cwd().createFile(io, path, .{});
        log.* = .{ .node = node, .path = path, .file = file, .file_writer = undefined };
        log.file_writer = .init(file, io, &log.buffer);
        node.log = &log.file_writer.interface;
        try self.logs.append(self.gpa, log);
    }

    /// Runs every bus up to `now`, so that the frames of the end of the run
    /// are delivered and logged.
    pub fn advanceAll(self: *Network, now: can.Time) void {
        for (self.links.items) |entry| entry.bus.advance(now);
    }

    /// Flushes the node logs. Returns the first error, after trying them all.
    pub fn finishLogs(self: *Network, io: Io) !void {
        var first: ?anyerror = null;
        for (self.logs.items) |log| log.finish(io) catch |err| {
            first = first orelse err;
        };
        self.logs.clearRetainingCapacity();
        if (first) |err| return err;
    }

    /// Sets the time base of every bus (frame times to cycle counts).
    pub fn setTimeBase(self: *Network, time: *const timebase.TimeBase) void {
        for (self.links.items) |entry| entry.bus.time_base = time;
    }
};
