//! Program variables in the editor: the `Locals` and `Globals` scopes of a
//! stack frame, their expansion (struct members, array elements, pointed-to
//! objects), `setVariable` on them, and `evaluate` (watches, hovers, debug
//! console), on the C expressions of `expression.zig`.
//!
//! A `variablesReference` names a scope or an expandable value. The ones
//! handed out here (`Handles`) hold until the target resumes; they start at
//! `first_reference`, above the fixed references of the register views
//! (`views.Group`).
//!
//! Like `views.zig`, these functions read the target directly: the server
//! calls them with exclusive access to it.
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const expression = @import("../expression.zig");
const program_mod = @import("../program.zig");
const views = @import("views.zig");
const Cpu = @import("../../cpu.zig").Cpu;

const Program = program_mod.Program;
const Allocator = std.mem.Allocator;
const Position = expression.Position;
const Value = expression.Value;

pub const Error = expression.Error;

/// First reference of `Handles`.
pub const first_reference: u32 = 1 << 16;
/// Elements listed for an array when the client does not page them.
const max_elements = 1024;

pub const Entry = union(enum) {
    locals: Position,
    globals: Position,
    /// An expandable value, `path` the expression that evaluates to it.
    value: struct { position: Position, value: Value, path: []const u8 },
};

/// Variables references handed out since the target last stopped.
pub const Handles = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(gpa: Allocator) Handles {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Handles) void {
        self.arena.deinit();
    }

    /// The target resumes: every reference is stale.
    pub fn clear(self: *Handles) void {
        self.entries = .empty;
        _ = self.arena.reset(.retain_capacity);
    }

    pub fn add(self: *Handles, entry: Entry) Allocator.Error!u32 {
        const arena = self.arena.allocator();
        var copy = entry;
        if (copy == .value) copy.value.path = try arena.dupe(u8, copy.value.path);
        try self.entries.append(arena, copy);
        return first_reference + @as(u32, @intCast(self.entries.items.len - 1));
    }

    pub fn get(self: *const Handles, reference: u32) ?Entry {
        if (reference < first_reference) return null;
        const index = reference - first_reference;
        if (index >= self.entries.items.len) return null;
        return self.entries.items[index];
    }
};

/// A variable listed in a scope or under a value.
const Named = struct {
    name: []const u8,
    /// Expression that evaluates to it.
    path: []const u8,
    value: Error!Value,
};

pub const Inspector = struct {
    arena: Allocator,
    handles: *Handles,
    program: *const Program,
    cpu: *Cpu,

    fn frame(self: Inspector, position: Position) expression.Frame {
        return .{ .program = self.program, .cpu = self.cpu, .arena = self.arena, .position = position };
    }

    /// Position of frame `frame_id` of the stopped CPU (1: innermost, as in
    /// `views.stackTrace`); null when the stack has no such frame.
    pub fn framePosition(self: Inspector, frame_id: u32) Allocator.Error!?Position {
        if (frame_id <= 1) return .{ .pc = self.cpu.pc, .sp = self.cpu.sp };
        const frames = try views.backtrace(self.arena, self.cpu, self.program);
        if (frame_id > frames.len) return null;
        const found = frames[frame_id - 1];
        return .{ .pc = found.pc, .sp = found.sp, .return_address = found.return_address, .innermost = false };
    }

    /// `Locals` and `Globals` of frame `frame_id`, and `Registers` for the
    /// innermost one.
    pub fn scopes(self: Inspector, frame_id: u32) Allocator.Error![]const views.Scope {
        const at = try self.framePosition(frame_id) orelse return &.{};
        var list: std.ArrayList(views.Scope) = .empty;
        try list.append(self.arena, .{ .name = "Locals", .presentationHint = "locals", .variablesReference = try self.handles.add(.{ .locals = at }) });
        try list.append(self.arena, .{ .name = "Globals", .variablesReference = try self.handles.add(.{ .globals = at }) });
        if (at.innermost) try list.append(self.arena, views.registers_scope);
        return list.items;
    }

    /// Variables under `entry`, from `start`; `count` 0 for all of them.
    pub fn variables(self: Inspector, entry: Entry, start: u32, count: u32) Allocator.Error![]const views.Variable {
        const at = entryPosition(entry);
        const current = self.frame(at);
        const list = try self.children(&current, entry, start, count);
        const first = if (entry == .value and expression.shape(entry.value.value) == .array) 0 else @min(start, list.len);
        const last = if (count == 0) list.len else @min(list.len, first + count);
        const result = try self.arena.alloc(views.Variable, last - first);
        for (result, list[first..last]) |*out, named| out.* = try self.describe(&current, at, named.name, named.path, named.value);
        return result;
    }

    /// Writes `text`, evaluated in the frame of `entry`, to its variable
    /// `name`. Returns the variable as it now reads.
    pub fn setVariable(self: Inspector, entry: Entry, name: []const u8, text: []const u8) Error!views.Variable {
        const at = entryPosition(entry);
        const current = self.frame(at);
        const list = try self.children(&current, entry, 0, 0);
        const named = for (list) |item| {
            if (std.mem.eql(u8, item.name, name)) break item;
        } else return error.UnknownName;
        const destination = try named.value;
        try current.assign(destination, try expression.evaluate(&current, text));
        return self.describe(&current, at, named.name, named.path, destination);
    }

    /// `text` evaluated in frame `frame_id` (the innermost one when null).
    pub fn evaluate(self: Inspector, frame_id: ?u32, text: []const u8) Error!views.Variable {
        const at = try self.framePosition(frame_id orelse 1) orelse return error.Unreadable;
        const current = self.frame(at);
        const value = try expression.evaluate(&current, text);
        return self.describe(&current, at, text, text, value);
    }

    /// Writes `text` to the object `target` names, both evaluated in frame
    /// `frame_id` (the innermost one when null). Returns the object as it now reads.
    pub fn setExpression(self: Inspector, frame_id: ?u32, target: []const u8, text: []const u8) Error!views.Variable {
        const at = try self.framePosition(frame_id orelse 1) orelse return error.Unreadable;
        const current = self.frame(at);
        const destination = try expression.evaluate(&current, target);
        try current.assign(destination, try expression.evaluate(&current, text));
        return self.describe(&current, at, target, target, destination);
    }

    fn children(self: Inspector, current: *const expression.Frame, entry: Entry, start: u32, count: u32) Allocator.Error![]const Named {
        var list: std.ArrayList(Named) = .empty;
        switch (entry) {
            .locals => |at| {
                const pc = at.lookupPc();
                const image = self.program.imageAt(pc) orelse return &.{};
                if (image.variables) |*dwarf| {
                    const visible = try dwarf.variablesAt(self.arena, pc);
                    // Innermost scope first: a shadowed variable is left out.
                    outer: for (visible) |variable| {
                        for (list.items) |seen| if (std.mem.eql(u8, seen.name, variable.name)) continue :outer;
                        try list.append(self.arena, .{ .name = variable.name, .path = variable.name, .value = current.variableValue(dwarf, variable.die) });
                    }
                }
            },
            .globals => for (self.program.images) |*image| {
                if (image.variables) |*dwarf| {
                    for (try dwarf.globals(self.arena)) |variable| {
                        try list.append(self.arena, .{ .name = variable.name, .path = variable.name, .value = current.variableValue(dwarf, variable.die) });
                    }
                }
            },
            .value => |parent| {
                const value = parent.value;
                const base = try operand(self.arena, parent.path);
                switch (expression.shape(value)) {
                    .scalar => {},
                    .structure => for (0..expression.memberCount(value)) |member_index| {
                        const found = expression.memberAt(value, member_index) catch |err| {
                            try list.append(self.arena, .{ .name = "?", .path = "", .value = err });
                            continue;
                        };
                        const name = if (found.name.len == 0) "<anonymous>" else found.name;
                        const path = if (found.name.len == 0) parent.path else try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ base, found.name });
                        try list.append(self.arena, .{ .name = name, .path = path, .value = found.value });
                    },
                    .array => {
                        const total = expression.elementCount(value);
                        const first = @min(start, total);
                        const last = @min(total, first + if (count == 0) max_elements else count);
                        for (first..last) |element| {
                            try list.append(self.arena, .{
                                .name = try std.fmt.allocPrint(self.arena, "[{d}]", .{element}),
                                .path = try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ base, element }),
                                .value = current.index(value, @intCast(element)),
                            });
                        }
                    },
                    .pointer => {
                        const path = try std.fmt.allocPrint(self.arena, "*{s}", .{base});
                        try list.append(self.arena, .{ .name = path, .path = path, .value = current.deref(value) });
                    },
                }
            },
        }
        return list.items;
    }

    fn describe(self: Inspector, current: *const expression.Frame, at: Position, name: []const u8, path: []const u8, result: Error!Value) Allocator.Error!views.Variable {
        const value = result catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return .{ .name = name, .value = try std.fmt.allocPrint(self.arena, "<{s}>", .{expression.errorText(err)}), .evaluateName = path };
        };
        var text: std.ArrayList(u8) = .empty;
        try current.format(&text, value);
        var variable: views.Variable = .{
            .name = name,
            .value = text.items,
            .type = try current.typeName(value.type),
            .evaluateName = if (path.len == 0) null else path,
        };
        if (value.address()) |addr| variable.memoryReference = try views.formatAddress(self.arena, addr);
        const expandable = switch (expression.shape(value)) {
            .scalar => false,
            .structure => true,
            .array => blk: {
                variable.indexedVariables = @intCast(expression.elementCount(value));
                break :blk true;
            },
            .pointer => blk: {
                const loaded = current.rvalue(value) catch break :blk false;
                const addr = std.math.cast(u32, loaded.data.integer) orelse break :blk false;
                variable.memoryReference = try views.formatAddress(self.arena, addr);
                break :blk addr != 0;
            },
        };
        if (expandable) variable.variablesReference = try self.handles.add(.{ .value = .{ .position = at, .value = value, .path = path } });
        return variable;
    }
};

fn entryPosition(entry: Entry) Position {
    return switch (entry) {
        .locals, .globals => |at| at,
        .value => |parent| parent.position,
    };
}

/// `path` as the operand of a postfix operator: in parentheses unless it is
/// a name followed by member accesses and indexing.
fn operand(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    for (path) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c == '.' or c == '[' or c == ']')) {
            return std.fmt.allocPrint(arena, "({s})", .{path});
        }
    }
    return path;
}

// Tests.

const testing = std.testing;
const test_device = &@import("../../device/root.zig").f28p65x;
const memory = @import("../../memory.zig");
const elf_mod = @import("../../elf.zig");
const loader = @import("../../loader.zig");

test "int_math: globals, struct and array expansion, paths, setVariable" {
    var image = try elf_mod.Elf.parse(testing.allocator, @embedFile("int_math_elf"));
    defer image.deinit(testing.allocator);
    var program = try Program.init(testing.allocator, &.{&image});
    defer program.deinit(testing.allocator);
    var mem = try memory.Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    var cpu = Cpu.init(&mem, try loader.load(&mem, &image));
    try testing.expectEqual(.none, try cpu.runUntil(@intCast(program.findFunction("main").?.low_pc), 100_000_000));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var handles: Handles = .init(testing.allocator);
    defer handles.deinit();
    const inspector: Inspector = .{ .arena = arena.allocator(), .handles = &handles, .program = &program, .cpu = &cpu };

    const scopes = try inspector.scopes(1);
    try testing.expectEqual(3, scopes.len);
    try testing.expectEqualStrings("Globals", scopes[1].name);
    const globals = try inspector.variables(handles.get(scopes[1].variablesReference).?, 0, 0);
    const in_x = findVariable(globals, "in_x") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("{120, -45, 3001, -32768, 77, 9}", in_x.value);
    try testing.expectEqual(6, in_x.indexedVariables.?);
    const elements = try inspector.variables(handles.get(in_x.variablesReference).?, 2, 2);
    try testing.expectEqual(2, elements.len);
    try testing.expectEqualStrings("[2]", elements[0].name);
    try testing.expectEqualStrings("3001", elements[0].value);
    try testing.expectEqualStrings("in_x[2]", elements[0].evaluateName.?);

    const results = findVariable(globals, "int_results") orelse return error.TestUnexpectedResult;
    const members = try inspector.variables(handles.get(results.variablesReference).?, 0, 0);
    try testing.expectEqual(4, members.len);
    try testing.expectEqualStrings("done", members[3].name);
    try testing.expectEqualStrings("int_results.done", members[3].evaluateName.?);
    const done = try inspector.setVariable(handles.get(results.variablesReference).?, "done", "0x10 + 2");
    try testing.expectEqualStrings("18", done.value);
    try testing.expectEqualStrings("18", (try inspector.evaluate(null, "int_results.done")).value);
    try testing.expectError(error.UnknownName, inspector.setVariable(handles.get(results.variablesReference).?, "missing", "1"));
    const assigned = try inspector.setExpression(null, "int_results.done", "7");
    try testing.expectEqualStrings("7", assigned.value);
    try testing.expectEqualStrings("7", (try inspector.evaluate(null, "int_results.done")).value);
    try testing.expectError(error.NotAssignable, inspector.setExpression(null, "int_results.done + 1", "7"));

    // A pointer expands to the object it points to.
    const pointer = try inspector.evaluate(1, "&int_results.value[1]");
    const pointed = try inspector.variables(handles.get(pointer.variablesReference).?, 0, 0);
    try testing.expectEqualStrings("*(&int_results.value[1])", pointed[0].name);
    try testing.expectEqualStrings(pointer.memoryReference.?, pointed[0].memoryReference.?);
    try testing.expectError(error.Syntax, inspector.evaluate(null, "in_x["));

    handles.clear();
    try testing.expectEqual(null, handles.get(results.variablesReference));
}

fn findVariable(list: []const views.Variable, name: []const u8) ?views.Variable {
    for (list) |variable| if (std.mem.eql(u8, variable.name, name)) return variable;
    return null;
}
