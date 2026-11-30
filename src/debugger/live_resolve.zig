//! Resolves a watch expression to a fixed memory location, for sampling a
//! variable while the run goes on (`live_watch.zig`).
//!
//! A live watch is read many times without a stopped frame to evaluate in, so
//! the expression must name storage that does not move: a global variable,
//! then members (`.name`) and constant indexes (`[3]`) of it. Locals (on the
//! stack), registers, pointer chains and arithmetic are refused.
//!
//! @date: 30.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const expression = @import("expression.zig");
const live_watch = @import("../live_watch.zig");
const Dwarf = @import("dwarf/variables.zig").Program;

pub const Error = expression.Error || error{
    /// Not a global variable, member and constant index chain.
    NotStatic,
    /// A structure, an array, a bit field, a type wider than a watch.
    UnsupportedWatch,
};

pub fn errorText(err: Error) []const u8 {
    return switch (err) {
        error.NotStatic => "not a global variable (members and constant indexes only)",
        error.UnsupportedWatch => "not a scalar of at most 4 words",
        else => |known| expression.errorText(known),
    };
}

/// How the front end decodes the raw words.
pub const Kind = enum { signed, unsigned, boolean, float, pointer, enumeration };

pub const Resolved = struct {
    address: u32,
    words: u8,
    kind: Kind,
    /// C type of the variable.
    type_name: []const u8,
};

/// Location of the global (or member, or element) `text` names. Allocations
/// (type name) come from the frame's arena.
pub fn resolve(frame: *const expression.Frame, text: []const u8) Error!Resolved {
    var rest = std.mem.trim(u8, text, " \t");
    const name_len = identifierLength(rest);
    if (name_len == 0) return error.NotStatic;
    const name = rest[0..name_len];
    rest = rest[name_len..];

    var value = blk: {
        for (frame.program.images) |*image| {
            if (image.variables) |*dwarf| {
                if (dwarf.findGlobal(name)) |variable| break :blk try frame.variableValue(dwarf, variable.die);
            }
        }
        return error.UnknownName;
    };
    while (rest.len != 0) {
        switch (rest[0]) {
            '.' => {
                const member_len = identifierLength(rest[1..]);
                if (member_len == 0 or expression.shape(value) != .structure) return error.NotStatic;
                value = try frame.member(value, rest[1..][0..member_len]);
                rest = rest[1 + member_len ..];
            },
            '[' => {
                const close = std.mem.indexOfScalar(u8, rest, ']') orelse return error.Syntax;
                const position = std.fmt.parseInt(i64, std.mem.trim(u8, rest[1..close], " \t"), 0) catch return error.NotStatic;
                // Indexing a pointer would read memory: not static.
                if (expression.shape(value) != .array) return error.NotStatic;
                value = try frame.index(value, position);
                rest = rest[close + 1 ..];
            },
            else => return error.NotStatic,
        }
    }

    const object = switch (value.data) {
        .object => |object| object,
        else => return error.UnsupportedWatch,
    };
    if (object.bit_size != 0) return error.UnsupportedWatch;
    const address = switch (object.place) {
        .memory => |address| address,
        else => return error.NotStatic,
    };
    const kind: Kind = switch (value.type.class()) {
        .signed => .signed,
        .unsigned => .unsigned,
        .boolean => .boolean,
        .float => .float,
        .pointer => .pointer,
        .enumeration => .enumeration,
        else => return error.UnsupportedWatch,
    };
    const words = value.type.size();
    if (words == 0 or words > live_watch.max_words) return error.UnsupportedWatch;
    return .{
        .address = address,
        .words = @intCast(words),
        .kind = kind,
        .type_name = try frame.typeName(value.type),
    };
}

fn identifierLength(text: []const u8) usize {
    var length: usize = 0;
    while (length < text.len and (std.ascii.isAlphanumeric(text[length]) or text[length] == '_')) length += 1;
    if (length != 0 and std.ascii.isDigit(text[0])) return 0;
    return length;
}

// Tests.

const testing = std.testing;
const memory = @import("../memory.zig");
const Cpu = @import("../cpu.zig").Cpu;
const Program = @import("program.zig").Program;
const elf_mod = @import("../elf.zig");
const loader = @import("../loader.zig");
const test_device = &@import("../device/root.zig").f28p65x;

test "int_math: globals, members and constant indexes only" {
    var image = try elf_mod.Elf.parse(testing.allocator, @embedFile("int_math_elf"));
    defer image.deinit(testing.allocator);
    var program = try Program.init(testing.allocator, &.{&image});
    defer program.deinit(testing.allocator);
    var mem = try memory.Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    var cpu = Cpu.init(&mem, try loader.load(&mem, &image));
    // Stopped inside a function, so that it has locals.
    const function = program.findFunction("main") orelse return error.MissingFunction;
    try testing.expectEqual(.none, try cpu.runUntil(@intCast(function.low_pc), 100_000_000));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const frame = expression.Frame.innermost(&program, &cpu, arena.allocator());

    const in_l = try resolve(&frame, "in_l");
    try testing.expectEqual(image.findSymbol("in_l").?.value, in_l.address);
    try testing.expectEqual(2, in_l.words);
    try testing.expectEqual(.signed, in_l.kind);
    const element = try resolve(&frame, " in_x[2] ");
    try testing.expectEqual(image.findSymbol("in_x").?.value + 2, element.address);
    try testing.expectEqual(1, element.words);
    _ = try resolve(&frame, "int_results.value[2]");
    _ = try resolve(&frame, "int_results.done");

    try testing.expectError(error.UnsupportedWatch, resolve(&frame, "int_results"));
    try testing.expectError(error.UnsupportedWatch, resolve(&frame, "in_x"));
    try testing.expectError(error.NotStatic, resolve(&frame, "*(&in_l)"));
    try testing.expectError(error.NotStatic, resolve(&frame, "(&int_results)->done"));
    try testing.expectError(error.NotStatic, resolve(&frame, "$sp"));
    try testing.expectError(error.NotStatic, resolve(&frame, "in_l + 1"));
    try testing.expectError(error.NotStatic, resolve(&frame, "in_x[in_n]"));
    try testing.expectError(error.NotStatic, resolve(&frame, "in_l.x"));
    try testing.expectError(error.UnknownName, resolve(&frame, "not_a_variable"));
}
