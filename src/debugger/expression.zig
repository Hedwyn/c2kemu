//! Integer expressions for breakpoint conditions and log points: C operators
//! over numbers, program variables and CPU registers, evaluated in the
//! innermost frame of a stopped CPU.
//!
//! Grammar: decimal and `0x` numbers, identifiers (a parameter or local
//! visible at PC, else a global), registers as `$name` (`$acc`, `$xar4`,
//! `$pc`), parentheses, unary `! ~ - +` and the binary operators of C with
//! their precedence (`* / % + - << >> < <= > >= == != & ^ | && ||`). Values
//! are 64-bit signed integers; variables must be integer, enumeration or
//! pointer scalars.
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const program_mod = @import("program.zig");
const state = @import("state.zig");
const variables = @import("dwarf/variables.zig");
const cfi = @import("dwarf/cfi.zig");
const memory = @import("../memory.zig");
const Cpu = @import("../cpu.zig").Cpu;

const Program = program_mod.Program;

pub const Error = error{
    Syntax,
    UnknownName,
    /// The variable has no location here, or its memory cannot be read.
    Unreadable,
    /// Not an integer scalar (floats, structures, arrays).
    UnsupportedType,
    DivisionByZero,
    OutOfMemory,
};

/// Values of the names an expression uses.
pub const Names = struct {
    ctx: *anyopaque,
    value_of: *const fn (ctx: *anyopaque, name: []const u8) Error!i64,
};

pub fn evaluate(text: []const u8, names: Names) Error!i64 {
    var parser: Parser = .{ .text = text, .names = names };
    const value = try parser.binary(0);
    parser.skipSpaces();
    if (parser.pos != text.len) return error.Syntax;
    return value;
}

/// Writes `message` with every `{expression}` replaced by its value (decimal),
/// or by `<error>` when it does not evaluate. `{{` and `}}` stand for braces.
pub fn interpolate(w: *std.Io.Writer, message: []const u8, names: Names) std.Io.Writer.Error!void {
    var at: usize = 0;
    while (at < message.len) {
        const c = message[at];
        if ((c == '{' or c == '}') and at + 1 < message.len and message[at + 1] == c) {
            try w.writeByte(c);
            at += 2;
            continue;
        }
        if (c != '{') {
            try w.writeByte(c);
            at += 1;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, message, at + 1, '}') orelse {
            try w.writeAll(message[at..]);
            return;
        };
        if (evaluate(message[at + 1 .. close], names)) |value| {
            try w.print("{d}", .{value});
        } else |err| {
            try w.print("<{t}>", .{err});
        }
        at = close + 1;
    }
}

const Parser = struct {
    text: []const u8,
    pos: usize = 0,
    names: Names,

    const Operator = enum { lor, land, bor, bxor, band, eq, ne, lt, le, gt, ge, shl, shr, add, sub, mul, div, rem };

    const operators = [_]struct { text: []const u8, op: Operator, precedence: u8 }{
        // Two-character ones first.
        .{ .text = "||", .op = .lor, .precedence = 1 },
        .{ .text = "&&", .op = .land, .precedence = 2 },
        .{ .text = "==", .op = .eq, .precedence = 6 },
        .{ .text = "!=", .op = .ne, .precedence = 6 },
        .{ .text = "<=", .op = .le, .precedence = 7 },
        .{ .text = ">=", .op = .ge, .precedence = 7 },
        .{ .text = "<<", .op = .shl, .precedence = 8 },
        .{ .text = ">>", .op = .shr, .precedence = 8 },
        .{ .text = "|", .op = .bor, .precedence = 3 },
        .{ .text = "^", .op = .bxor, .precedence = 4 },
        .{ .text = "&", .op = .band, .precedence = 5 },
        .{ .text = "<", .op = .lt, .precedence = 7 },
        .{ .text = ">", .op = .gt, .precedence = 7 },
        .{ .text = "+", .op = .add, .precedence = 9 },
        .{ .text = "-", .op = .sub, .precedence = 9 },
        .{ .text = "*", .op = .mul, .precedence = 10 },
        .{ .text = "/", .op = .div, .precedence = 10 },
        .{ .text = "%", .op = .rem, .precedence = 10 },
    };

    fn skipSpaces(self: *Parser) void {
        while (self.pos < self.text.len and std.ascii.isWhitespace(self.text[self.pos])) self.pos += 1;
    }

    /// Operators binding tighter than `min_precedence` (precedence climbing).
    fn binary(self: *Parser, min_precedence: u8) Error!i64 {
        var lhs = try self.unary();
        while (true) {
            self.skipSpaces();
            const found = for (operators) |entry| {
                if (std.mem.startsWith(u8, self.text[self.pos..], entry.text)) break entry;
            } else return lhs;
            if (found.precedence <= min_precedence) return lhs;
            self.pos += found.text.len;
            const rhs = try self.binary(found.precedence);
            lhs = try apply(found.op, lhs, rhs);
        }
    }

    fn unary(self: *Parser) Error!i64 {
        self.skipSpaces();
        if (self.pos >= self.text.len) return error.Syntax;
        const c = self.text[self.pos];
        switch (c) {
            '!' => {
                self.pos += 1;
                return @intFromBool(try self.unary() == 0);
            },
            '~' => {
                self.pos += 1;
                return ~try self.unary();
            },
            '-' => {
                self.pos += 1;
                return 0 -% try self.unary();
            },
            '+' => {
                self.pos += 1;
                return self.unary();
            },
            '(' => {
                self.pos += 1;
                const value = try self.binary(0);
                self.skipSpaces();
                if (self.pos >= self.text.len or self.text[self.pos] != ')') return error.Syntax;
                self.pos += 1;
                return value;
            },
            else => {},
        }
        const start = self.pos;
        if (std.ascii.isDigit(c)) {
            while (self.pos < self.text.len and std.ascii.isAlphanumeric(self.text[self.pos])) self.pos += 1;
            const literal = self.text[start..self.pos];
            const number = if (std.ascii.startsWithIgnoreCase(literal, "0x"))
                std.fmt.parseInt(u64, literal[2..], 16)
            else
                std.fmt.parseInt(u64, literal, 10);
            return @bitCast(number catch return error.Syntax);
        }
        if (std.ascii.isAlphabetic(c) or c == '_' or c == '$') {
            self.pos += 1;
            while (self.pos < self.text.len and (std.ascii.isAlphanumeric(self.text[self.pos]) or self.text[self.pos] == '_')) self.pos += 1;
            return self.names.value_of(self.names.ctx, self.text[start..self.pos]);
        }
        return error.Syntax;
    }

    fn apply(op: Operator, lhs: i64, rhs: i64) Error!i64 {
        return switch (op) {
            .lor => @intFromBool(lhs != 0 or rhs != 0),
            .land => @intFromBool(lhs != 0 and rhs != 0),
            .bor => lhs | rhs,
            .bxor => lhs ^ rhs,
            .band => lhs & rhs,
            .eq => @intFromBool(lhs == rhs),
            .ne => @intFromBool(lhs != rhs),
            .lt => @intFromBool(lhs < rhs),
            .le => @intFromBool(lhs <= rhs),
            .gt => @intFromBool(lhs > rhs),
            .ge => @intFromBool(lhs >= rhs),
            .shl => if (rhs < 0 or rhs > 63) 0 else lhs << @intCast(rhs),
            .shr => if (rhs < 0 or rhs > 63) (if (lhs < 0) -1 else 0) else lhs >> @intCast(rhs),
            .add => lhs +% rhs,
            .sub => lhs -% rhs,
            .mul => lhs *% rhs,
            .div => if (rhs == 0) error.DivisionByZero else if (rhs == -1) 0 -% lhs else @divTrunc(lhs, rhs),
            .rem => if (rhs == 0) error.DivisionByZero else if (rhs == -1) 0 else @rem(lhs, rhs),
        };
    }
};

/// Names of the innermost frame of a stopped CPU: registers, then the
/// variables of the program.
pub const FrameNames = struct {
    program: *const Program,
    cpu: *Cpu,
    /// Scratch memory of variable lookups.
    arena: std.mem.Allocator,

    pub fn names(self: *FrameNames) Names {
        return .{ .ctx = self, .value_of = valueOf };
    }

    fn valueOf(ctx: *anyopaque, name: []const u8) Error!i64 {
        const self: *FrameNames = @ptrCast(@alignCast(ctx));
        if (name[0] == '$') {
            var lower: [8]u8 = undefined;
            if (name.len - 1 > lower.len) return error.UnknownName;
            const register = std.meta.stringToEnum(state.Register, std.ascii.lowerString(&lower, name[1..])) orelse return error.UnknownName;
            return state.get(self.cpu, register);
        }
        const cpu = self.cpu;
        if (self.program.imageAt(cpu.pc)) |image| if (image.variables) |*program_variables| {
            const visible = try program_variables.variablesAt(self.arena, cpu.pc);
            for (visible) |variable| {
                if (std.mem.eql(u8, variable.name, name)) return self.scalar(program_variables, variable.die);
            }
        };
        for (self.program.images) |*image| {
            const program_variables = &(image.variables orelse continue);
            if (program_variables.findGlobal(name)) |variable| return self.scalar(program_variables, variable.die);
        }
        return error.UnknownName;
    }

    fn scalar(self: *FrameNames, program_variables: *const variables.Program, die: u32) Error!i64 {
        const cpu = self.cpu;
        const frame = self.program.frameAddress(cpu.pc, cpu.sp);
        const target: variables.Target = .{
            .context = self,
            .read_word = readWord,
            .read_register = readRegister,
            .pc = cpu.pc,
            .cfa = std.math.cast(u32, frame) orelse return error.Unreadable,
        };
        const value = program_variables.valueOf(die, target) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnsupportedType => error.UnsupportedType,
            else => error.Unreadable,
        };
        const type_die = program_variables.stripped(value.type_die) orelse return error.UnsupportedType;
        const type_entry = program_variables.dies[type_die];
        var signed = false;
        switch (type_entry.tag) {
            tag_base_type => switch (type_entry.encoding) {
                encoding_float => return error.UnsupportedType,
                encoding_signed, encoding_signed_char => signed = true,
                else => {},
            },
            tag_enumeration_type, tag_pointer_type => {},
            else => return error.UnsupportedType,
        }
        const raw = program_variables.readScalar(value, target) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnsupportedType => error.UnsupportedType,
            else => error.Unreadable,
        };
        const bits: u32 = if (value.bit_size != 0) value.bit_size else @min(64, program_variables.sizeOf(value.type_die) * 16);
        if (!signed or bits == 0 or bits >= 64) return @bitCast(raw);
        const shift: u6 = @intCast(64 - bits);
        return @as(i64, @bitCast(raw << shift)) >> shift;
    }

    fn readWord(context: *anyopaque, address: u32) ?u16 {
        const self: *FrameNames = @ptrCast(@alignCast(context));
        if (address >= memory.address_space_words) return null;
        return self.cpu.mem.peek16(@intCast(address)) catch null;
    }

    /// DWARF registers the TI compiler is known to use for variables.
    fn readRegister(context: *anyopaque, register: u16) ?u32 {
        const self: *FrameNames = @ptrCast(@alignCast(context));
        return switch (register) {
            0 => self.cpu.acc,
            cfi.sp_register => self.cpu.sp,
            cfi.rpc_register => self.cpu.rpc,
            else => null,
        };
    }
};

const tag_enumeration_type = 0x04;
const tag_pointer_type = 0x0f;
const tag_base_type = 0x24;
const encoding_float = 0x04;
const encoding_signed = 0x05;
const encoding_signed_char = 0x06;

// Tests.

const testing = std.testing;

const TestNames = struct {
    fn valueOf(_: *anyopaque, name: []const u8) Error!i64 {
        if (std.mem.eql(u8, name, "x")) return 5;
        if (std.mem.eql(u8, name, "$acc")) return 0x10000;
        return error.UnknownName;
    }

    fn names() Names {
        return .{ .ctx = undefined, .value_of = valueOf };
    }
};

test "operators, precedence, names" {
    const names = TestNames.names();
    try testing.expectEqual(7, try evaluate("1 + 2 * 3", names));
    try testing.expectEqual(9, try evaluate("(1 + 2) * 3", names));
    try testing.expectEqual(1, try evaluate("x == 5 && $acc > 0xFFFF", names));
    try testing.expectEqual(0, try evaluate("!(x >= 5) || x < 0", names));
    try testing.expectEqual(-6, try evaluate("-x - 1", names));
    try testing.expectEqual(1, try evaluate("x % 2", names));
    try testing.expectEqual(0x50, try evaluate("x << 4", names));
    try testing.expectEqual(1, try evaluate("x & 1 == 1", names));
    try testing.expectError(error.DivisionByZero, evaluate("x / 0", names));
    try testing.expectError(error.UnknownName, evaluate("y", names));
    try testing.expectError(error.Syntax, evaluate("x +", names));
    try testing.expectError(error.Syntax, evaluate("(x", names));
    try testing.expectError(error.Syntax, evaluate("x x", names));
}

test "log messages: expressions in braces" {
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try interpolate(&w, "x={x}, y={y} {{x}}", TestNames.names());
    try testing.expectEqualStrings("x=5, y=<UnknownName> {x}", w.buffered());
}

test "rts_math: globals and registers of a stopped CPU" {
    const elf = @import("../elf.zig");
    const loader = @import("../loader.zig");
    const test_device = &@import("../device/root.zig").f28p65x;
    var image = try elf.Elf.parse(testing.allocator, @embedFile("rts_math_elf"));
    defer image.deinit(testing.allocator);
    var program = try Program.init(testing.allocator, &.{&image});
    defer program.deinit(testing.allocator);
    var mem = try memory.Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    var cpu = Cpu.init(&mem, try loader.load(&mem, &image));
    // Past the C start-up, initialised data copied.
    const main_function = program.findFunction("main").?;
    try testing.expectEqual(.none, try cpu.runUntil(@intCast(main_function.low_pc), 50_000_000));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var frame: FrameNames = .{ .program = &program, .cpu = &cpu, .arena = arena_state.allocator() };
    const names = frame.names();
    // `volatile uint16_t in_shift = 13;`, `volatile int16_t in_sa = -3000;`
    try testing.expectEqual(1, try evaluate("in_shift == 13 && in_sa == -3000", names));
    try testing.expectEqual(-1234567, try evaluate("in_ia", names));
    try testing.expectError(error.UnsupportedType, evaluate("in_fa", names));
    try testing.expectEqual(@as(i64, main_function.low_pc), try evaluate("$PC", names));
}
