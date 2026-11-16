//! C expressions over a stopped target, for breakpoint conditions, log points
//! and the editor's watches, hovers and debug console. An expression is
//! evaluated in one frame of the call stack: its names are the variables
//! visible there (parameters and locals, then globals), enumeration constants
//! and CPU registers (`$acc`, `$xar4`, `$pc`).
//!
//! Grammar (C): decimal, `0x` and floating-point numbers, identifiers,
//! `$registers`, member access (`.`, `->`), indexing, unary `* & ! ~ - +`,
//! casts (`(uint16_t)x`, `(struct S *)0x9000`) and the binary operators with
//! their C precedence (`* / % + - << >> < <= > >= == != & ^ | && ||`). `&&`
//! and `||` evaluate their right side only when it decides the result.
//!
//! Values keep their DWARF type: objects in target memory or in a register
//! (expanded, assigned), and values computed by the expression. Arithmetic
//! follows C loosely: integers are 64-bit, floating-point is `double`, pointer
//! arithmetic scales by the size of the pointed-to type. Sizes count 16-bit
//! words, the C28x's smallest addressable unit.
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
const Dwarf = variables.Program;
const Allocator = std.mem.Allocator;

pub const Error = error{
    Syntax,
    UnknownName,
    UnknownType,
    /// The variable has no location at this address.
    OptimizedOut,
    /// Memory or a register that cannot be read or written.
    Unreadable,
    /// The operation is not defined on the operand's type.
    UnsupportedType,
    /// Assignment to a value that is not an object in memory or a register.
    NotAssignable,
    DivisionByZero,
    OutOfMemory,
};

/// Short text of an error, for the editor.
pub fn errorText(err: Error) []const u8 {
    return switch (err) {
        error.Syntax => "syntax error",
        error.UnknownName => "unknown name",
        error.UnknownType => "unknown type",
        error.OptimizedOut => "optimized out",
        error.Unreadable => "unreadable",
        error.UnsupportedType => "not supported for this type",
        error.NotAssignable => "not assignable",
        error.DivisionByZero => "division by zero",
        error.OutOfMemory => "out of memory",
    };
}

/// Type without DWARF description: numbers of the expression, casts to C
/// types the program does not use.
pub const Basic = struct {
    kind: Kind = .signed,
    /// Size in words.
    words: u8 = 4,

    pub const Kind = enum { signed, unsigned, float, void };
};

pub const Type = struct {
    /// Debug information `die` belongs to; null for a `basic` type.
    dwarf: ?*const Dwarf = null,
    /// Type DIE, null for `void`.
    die: ?u32 = null,
    basic: Basic = .{},
    /// Pointer levels above that type that have no DIE (`&x`, casts).
    pointers: u8 = 0,

    pub const int: Type = .{};
    pub const double: Type = .{ .basic = .{ .kind = .float } };

    pub fn class(self: Type) Dwarf.Class {
        if (self.pointers > 0) return .pointer;
        if (self.dwarf) |dwarf| return dwarf.classOf(self.die);
        return switch (self.basic.kind) {
            .signed => .signed,
            .unsigned => .unsigned,
            .float => .float,
            .void => .void,
        };
    }

    /// Size in words.
    pub fn size(self: Type) u32 {
        if (self.pointers > 0) return 2;
        if (self.dwarf) |dwarf| return dwarf.sizeOf(self.die);
        return self.basic.words;
    }

    /// Pointed-to type of a pointer, element type of an array.
    pub fn target(self: Type) Type {
        if (self.pointers > 0) {
            var result = self;
            result.pointers -= 1;
            return result;
        }
        if (self.dwarf) |dwarf| return .{ .dwarf = dwarf, .die = dwarf.targetOf(self.die) };
        return .{ .basic = .{ .kind = .void, .words = 1 } };
    }

    pub fn pointerTo(self: Type) Error!Type {
        if (self.pointers == std.math.maxInt(u8)) return error.UnsupportedType;
        var result = self;
        result.pointers += 1;
        return result;
    }

    fn isSigned(self: Type) bool {
        return switch (self.class()) {
            .signed, .enumeration => true,
            else => false,
        };
    }
};

pub const Object = struct {
    place: variables.Place,
    /// Leading array dimensions already indexed away.
    dim: u8 = 0,
    bit_size: u8 = 0,
    bit_shift: u8 = 0,
};

pub const Value = struct {
    type: Type,
    data: Data,

    pub const Data = union(enum) {
        /// Object in target memory or in a register.
        object: Object,
        /// Integer, enumeration or pointer (word address).
        integer: i64,
        float: f64,
    };

    pub fn integer(number: i64) Value {
        return .{ .type = .int, .data = .{ .integer = number } };
    }

    /// Word address of an object in memory.
    pub fn address(self: Value) ?u32 {
        return switch (self.data) {
            .object => |object| switch (object.place) {
                .memory => |addr| addr,
                else => null,
            },
            else => null,
        };
    }
};

/// How a value expands in the editor.
pub const Shape = enum { scalar, structure, array, pointer };

pub fn shape(value: Value) Shape {
    return switch (value.type.class()) {
        .structure => if (value.data == .object) .structure else .scalar,
        .array => if (value.data == .object) .array else .scalar,
        .pointer => switch (value.type.target().class()) {
            .void, .function, .unknown => .scalar,
            else => .pointer,
        },
        else => .scalar,
    };
}

/// Members of a structure or union object.
pub fn memberCount(value: Value) usize {
    if (shape(value) != .structure) return 0;
    return value.type.dwarf.?.memberCount(toDwarf(value));
}

pub const Member = struct { name: []const u8, value: Value };

pub fn memberAt(value: Value, member_index: usize) Error!Member {
    if (shape(value) != .structure) return error.UnsupportedType;
    const dwarf = value.type.dwarf.?;
    const found = dwarf.member(toDwarf(value), member_index) catch |err| return mapError(err);
    return .{ .name = found.name, .value = fromDwarf(dwarf, found.value) };
}

/// Elements of an array object along its current dimension.
pub fn elementCount(value: Value) usize {
    if (shape(value) != .array) return 0;
    return value.type.dwarf.?.elementCount(toDwarf(value));
}

fn toDwarf(value: Value) variables.Value {
    const object = value.data.object;
    return .{ .type_die = value.type.die, .place = object.place, .dim = object.dim, .bit_size = object.bit_size, .bit_shift = object.bit_shift };
}

fn fromDwarf(dwarf: *const Dwarf, value: variables.Value) Value {
    return .{
        .type = .{ .dwarf = dwarf, .die = value.type_die },
        .data = .{ .object = .{ .place = value.place, .dim = value.dim, .bit_size = value.bit_size, .bit_shift = value.bit_shift } },
    };
}

fn mapError(err: variables.EvalError) Error {
    if (err == error.NoLocation) return error.OptimizedOut;
    if (err == error.UnsupportedType) return error.UnsupportedType;
    return error.Unreadable;
}

/// A frame of the call stack: its PC and SP.
pub const Position = struct {
    pc: u32,
    sp: u16,
    /// `pc` is a return address (callers): code lookups use the call.
    return_address: bool = false,
    /// The innermost frame, whose registers are those of the CPU. Outer
    /// frames only know PC and SP.
    innermost: bool = true,

    pub fn lookupPc(self: Position) u32 {
        return if (self.return_address) self.pc -% 1 else self.pc;
    }
};

/// Evaluation context: one frame of a stopped CPU.
pub const Frame = struct {
    program: *const Program,
    cpu: *Cpu,
    /// Scratch memory (variable lookups, rendering).
    arena: Allocator,
    position: Position,

    pub fn innermost(program: *const Program, cpu: *Cpu, arena: Allocator) Frame {
        return .{ .program = program, .cpu = cpu, .arena = arena, .position = .{ .pc = cpu.pc, .sp = cpu.sp } };
    }

    pub fn target(self: *const Frame) variables.Target {
        const pc = self.position.lookupPc();
        const cfa = self.program.frameAddress(pc, self.position.sp);
        return .{
            .context = @constCast(self),
            .read_word = readWord,
            .read_register = readRegister,
            .pc = pc,
            .cfa = std.math.cast(u32, cfa) orelse 0,
        };
    }

    fn readWord(context: *anyopaque, address: u32) ?u16 {
        const self: *const Frame = @ptrCast(@alignCast(context));
        if (address >= memory.address_space_words) return null;
        return self.cpu.mem.peek16(@intCast(address)) catch null;
    }

    /// DWARF registers the TI compiler is known to use for variables.
    fn readRegister(context: *anyopaque, register: u16) ?u32 {
        const self: *const Frame = @ptrCast(@alignCast(context));
        if (register == cfi.sp_register) return self.position.sp;
        if (!self.position.innermost) return null;
        return switch (register) {
            0 => self.cpu.acc,
            cfi.rpc_register => self.cpu.rpc,
            else => null,
        };
    }

    fn writeRegister(self: *const Frame, register: u16, raw: u64, words: u32) Error!void {
        if (!self.position.innermost) return error.NotAssignable;
        const cpu = self.cpu;
        switch (register) {
            // A one-word variable in ACC lives in AL.
            0 => cpu.acc = if (words == 1) (cpu.acc & 0xFFFF_0000) | @as(u16, @truncate(raw)) else @truncate(raw),
            cfi.sp_register => state.set(cpu, .sp, @as(u16, @truncate(raw))) catch return error.NotAssignable,
            else => return error.NotAssignable,
        }
    }

    // ---- Names ----

    /// Value of `name`: a register (`$pc`), a variable visible at the frame
    /// (parameters and locals, globals of its image, then of the others), or
    /// an enumeration constant.
    pub fn lookup(self: *const Frame, name: []const u8) Error!Value {
        if (name.len > 1 and name[0] == '$') return self.registerValue(name[1..]);
        const pc = self.position.lookupPc();
        const home = self.program.imageAt(pc);
        if (home) |image| if (image.variables) |*dwarf| {
            const visible = try dwarf.variablesAt(self.arena, pc);
            for (visible) |variable| {
                if (std.mem.eql(u8, variable.name, name)) return self.variableValue(dwarf, variable.die);
            }
            if (dwarf.findGlobal(name)) |variable| return self.variableValue(dwarf, variable.die);
        };
        for (self.program.images) |*image| {
            if (image.variables) |*dwarf| {
                if (dwarf.findGlobal(name)) |variable| return self.variableValue(dwarf, variable.die);
            }
        }
        for (self.program.images) |*image| {
            if (image.variables) |*dwarf| {
                if (dwarf.findEnumerator(name)) |number| return Value.integer(number);
            }
        }
        return error.UnknownName;
    }

    /// Variable DIE `die` of `dwarf`, located in this frame.
    pub fn variableValue(self: *const Frame, dwarf: *const Dwarf, die: u32) Error!Value {
        const found = dwarf.valueOf(die, self.target()) catch |err| return mapError(err);
        return fromDwarf(dwarf, found);
    }

    fn registerValue(self: *const Frame, name: []const u8) Error!Value {
        var lower: [8]u8 = undefined;
        if (name.len > lower.len) return error.UnknownName;
        const reg = std.meta.stringToEnum(state.Register, std.ascii.lowerString(&lower, name)) orelse return error.UnknownName;
        const register_type: Type = .{ .basic = .{ .kind = .unsigned, .words = 2 } };
        if (!self.position.innermost) return switch (reg) {
            .pc => .{ .type = register_type, .data = .{ .integer = self.position.pc } },
            .sp => .{ .type = register_type, .data = .{ .integer = self.position.sp } },
            else => error.Unreadable,
        };
        const raw = state.get(self.cpu, reg);
        return switch (reg) {
            .r0h, .r1h, .r2h, .r3h, .r4h, .r5h, .r6h, .r7h => .{
                .type = .{ .basic = .{ .kind = .float, .words = 2 } },
                .data = .{ .float = @as(f32, @bitCast(raw)) },
            },
            else => .{ .type = register_type, .data = .{ .integer = raw } },
        };
    }

    /// Type named `name` (`kind` as in `variables.Program.findType`), in the
    /// frame's image first.
    fn findType(self: *const Frame, kind: Dwarf.TypeKind, name: []const u8) ?Type {
        if (self.program.imageAt(self.position.lookupPc())) |image| if (image.variables) |*dwarf| {
            if (dwarf.findType(kind, name)) |die| return .{ .dwarf = dwarf, .die = die };
        };
        for (self.program.images) |*image| {
            if (image.variables) |*dwarf| {
                if (dwarf.findType(kind, name)) |die| return .{ .dwarf = dwarf, .die = die };
            }
        }
        return null;
    }

    /// `word` names a type (typedef or base type) and no variable.
    fn isTypeName(self: *const Frame, word: []const u8) Error!bool {
        if (self.findType(.named, word) == null) return false;
        _ = self.lookup(word) catch |err| return err == error.UnknownName;
        return false;
    }

    // ---- Reading and writing ----

    /// Value of an object, read: scalars become numbers, arrays decay to a
    /// pointer to their first element. Structures stay objects.
    pub fn rvalue(self: *const Frame, value: Value) Error!Value {
        const object = switch (value.data) {
            .object => |object| object,
            else => return value,
        };
        const value_type = value.type;
        switch (value_type.class()) {
            .structure, .function => return value,
            .array => {
                const addr = value.address() orelse return error.UnsupportedType;
                // Arrays of arrays decay to a pointer to their rows: no type for it.
                if (object.dim + 1 < value_type.dwarf.?.dimensions(value_type.die)) return error.UnsupportedType;
                return .{ .type = try value_type.target().pointerTo(), .data = .{ .integer = addr } };
            },
            .void, .unknown => return error.UnsupportedType,
            else => {},
        }
        const raw = if (value_type.dwarf != null and value_type.pointers == 0)
            value_type.dwarf.?.readScalar(toDwarf(value), self.target()) catch |err| return mapError(err)
        else
            try self.readWords(object.place, value_type.size());
        return fromRaw(value_type, raw, object.bit_size);
    }

    fn readWords(self: *const Frame, place: variables.Place, words: u32) Error!u64 {
        if (words > 4) return error.UnsupportedType;
        return switch (place) {
            .memory => |addr| blk: {
                var raw: u64 = 0;
                for (0..words) |k| {
                    const word = readWord(@constCast(self), addr +% @as(u32, @intCast(k))) orelse return error.Unreadable;
                    raw |= @as(u64, word) << @intCast(k * 16);
                }
                break :blk raw;
            },
            .register => |reg| readRegister(@constCast(self), reg) orelse error.Unreadable,
            .value => |number| number,
        };
    }

    /// Writes `source`, converted to the type of `destination` as by C
    /// assignment, to the object `destination`.
    pub fn assign(self: *const Frame, destination: Value, source: Value) Error!void {
        const object = switch (destination.data) {
            .object => |object| object,
            else => return error.NotAssignable,
        };
        const value_type = destination.type;
        const converted = try convert(value_type, try self.rvalue(source));
        const words = value_type.size();
        if (words > 4) return error.UnsupportedType;
        var raw = rawBits(value_type, converted);
        if (object.bit_size != 0) {
            const storage = try self.readWords(object.place, words);
            const mask = ((@as(u64, 1) << @intCast(object.bit_size)) - 1) << @intCast(object.bit_shift);
            raw = (storage & ~mask) | ((raw << @intCast(object.bit_shift)) & mask);
        }
        switch (object.place) {
            .memory => |addr| for (0..words) |k| {
                const word_addr = addr +% @as(u32, @intCast(k));
                if (word_addr >= memory.address_space_words) return error.Unreadable;
                self.cpu.mem.poke16(@intCast(word_addr), @truncate(raw >> @intCast(k * 16))) catch return error.Unreadable;
            },
            .register => |reg| try self.writeRegister(reg, raw, words),
            .value => return error.NotAssignable,
        }
    }

    // ---- Operators ----

    pub fn member(self: *const Frame, value: Value, name: []const u8) Error!Value {
        _ = self;
        return findMember(value, name) orelse error.UnknownName;
    }

    /// Member `name`, looked up through anonymous structures and unions.
    fn findMember(value: Value, name: []const u8) ?Value {
        for (0..memberCount(value)) |member_index| {
            const found = memberAt(value, member_index) catch continue;
            if (std.mem.eql(u8, found.name, name)) return found.value;
            if (found.name.len == 0) if (findMember(found.value, name)) |nested| return nested;
        }
        return null;
    }

    /// `value[position]`, on an array or a pointer.
    pub fn index(self: *const Frame, value: Value, position: i64) Error!Value {
        if (shape(value) == .array and position >= 0) {
            const dwarf = value.type.dwarf.?;
            const found = dwarf.element(toDwarf(value), @intCast(position)) catch |err| return mapError(err);
            return fromDwarf(dwarf, found);
        }
        const pointer = try self.rvalue(value);
        if (pointer.type.class() != .pointer) return error.UnsupportedType;
        return self.deref(offsetPointer(pointer, position));
    }

    pub fn deref(self: *const Frame, value: Value) Error!Value {
        const pointer = try self.rvalue(value);
        if (pointer.type.class() != .pointer) return error.UnsupportedType;
        const pointee = pointer.type.target();
        switch (pointee.class()) {
            .void, .function => return error.UnsupportedType,
            else => {},
        }
        const addr = pointer.data.integer;
        if (addr < 0 or addr >= memory.address_space_words) return error.Unreadable;
        return .{ .type = pointee, .data = .{ .object = .{ .place = .{ .memory = @intCast(addr) } } } };
    }

    pub fn addressOf(value: Value) Error!Value {
        const object = switch (value.data) {
            .object => |object| object,
            else => return error.UnsupportedType,
        };
        if (object.bit_size != 0 or object.dim != 0) return error.UnsupportedType;
        const addr = value.address() orelse return error.UnsupportedType;
        return .{ .type = try value.type.pointerTo(), .data = .{ .integer = addr } };
    }

    /// `(cast_type)value`.
    pub fn cast(self: *const Frame, cast_type: Type, value: Value) Error!Value {
        return convert(cast_type, try self.rvalue(value));
    }

    pub fn truth(self: *const Frame, value: Value) Error!bool {
        const loaded = try self.rvalue(value);
        return switch (loaded.data) {
            .integer => |number| number != 0,
            .float => |number| number != 0,
            .object => error.UnsupportedType,
        };
    }

    fn integerOf(self: *const Frame, value: Value) Error!i64 {
        const loaded = try self.rvalue(value);
        return switch (loaded.data) {
            .integer => |number| number,
            else => error.UnsupportedType,
        };
    }

    fn unaryOp(self: *const Frame, op: u8, value: Value) Error!Value {
        const loaded = try self.rvalue(value);
        switch (loaded.data) {
            .object => return error.UnsupportedType,
            .float => |number| return switch (op) {
                '-' => .{ .type = .double, .data = .{ .float = -number } },
                '+' => .{ .type = .double, .data = .{ .float = number } },
                else => error.UnsupportedType,
            },
            .integer => |number| return switch (op) {
                '-' => Value.integer(0 -% number),
                '+' => Value.integer(number),
                '~' => Value.integer(~number),
                else => error.UnsupportedType,
            },
        }
    }

    fn binaryOp(self: *const Frame, op: Operator, lhs_value: Value, rhs_value: Value) Error!Value {
        const lhs = try self.rvalue(lhs_value);
        const rhs = try self.rvalue(rhs_value);
        if (lhs.data == .object or rhs.data == .object) return error.UnsupportedType;
        const lhs_pointer = lhs.type.class() == .pointer;
        const rhs_pointer = rhs.type.class() == .pointer;
        if (op == .add or op == .sub) {
            if (lhs_pointer and !rhs_pointer) {
                const offset = try integerOf(self, rhs);
                return offsetPointer(lhs, if (op == .add) offset else 0 -% offset);
            }
            if (rhs_pointer and !lhs_pointer and op == .add) return offsetPointer(rhs, try integerOf(self, lhs));
            if (lhs_pointer and rhs_pointer and op == .sub) {
                const stride: i64 = @max(1, lhs.type.target().size());
                return Value.integer(@divTrunc(lhs.data.integer -% rhs.data.integer, stride));
            }
        }
        if (lhs.data == .float or rhs.data == .float) {
            const a = toFloat(lhs);
            const b = toFloat(rhs);
            const result: f64 = switch (op) {
                .add => a + b,
                .sub => a - b,
                .mul => a * b,
                .div => a / b,
                .eq => return Value.integer(@intFromBool(a == b)),
                .ne => return Value.integer(@intFromBool(a != b)),
                .lt => return Value.integer(@intFromBool(a < b)),
                .le => return Value.integer(@intFromBool(a <= b)),
                .gt => return Value.integer(@intFromBool(a > b)),
                .ge => return Value.integer(@intFromBool(a >= b)),
                else => return error.UnsupportedType,
            };
            return .{ .type = .double, .data = .{ .float = result } };
        }
        return Value.integer(try applyInteger(op, lhs.data.integer, rhs.data.integer));
    }

    // ---- Rendering ----

    /// Appends the text of `value`, as the editor shows it. Errors are
    /// rendered in the text.
    pub fn format(self: *const Frame, out: *std.ArrayList(u8), value: Value) Allocator.Error!void {
        const value_type = value.type;
        if (value_type.dwarf) |dwarf| if (value_type.pointers == 0) {
            const dwarf_value: variables.Value = switch (value.data) {
                .object => toDwarf(value),
                else => .{ .type_die = value_type.die, .place = .{ .value = rawBits(value_type, value) } },
            };
            return dwarf.format(self.arena, out, dwarf_value, self.target());
        };
        const loaded = self.rvalue(value) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return out.print(self.arena, "<{s}>", .{errorText(err)});
        };
        switch (loaded.data) {
            .integer => |number| if (loaded.type.class() == .pointer)
                try out.print(self.arena, "0x{x}", .{@as(u64, @bitCast(number))})
            else if (loaded.type.class() == .unsigned)
                try out.print(self.arena, "{d}", .{@as(u64, @bitCast(number))})
            else
                try out.print(self.arena, "{d}", .{number}),
            .float => |number| try out.print(self.arena, "{d}", .{number}),
            .object => try out.appendSlice(self.arena, "<unsupported>"),
        }
    }

    /// C spelling of `value_type`.
    pub fn typeName(self: *const Frame, value_type: Type) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        if (value_type.dwarf) |dwarf| {
            try dwarf.typeName(self.arena, &out, value_type.die);
        } else try out.appendSlice(self.arena, basicName(value_type.basic));
        for (0..value_type.pointers) |_| {
            try out.appendSlice(self.arena, if (out.items.len > 0 and out.items[out.items.len - 1] == '*') "*" else " *");
        }
        return out.items;
    }
};

fn basicName(basic: Basic) []const u8 {
    return switch (basic.kind) {
        .void => "void",
        .float => if (basic.words <= 2) "float" else "double",
        .signed => switch (basic.words) {
            1 => "int",
            2 => "long",
            else => "long long",
        },
        .unsigned => switch (basic.words) {
            1 => "unsigned int",
            2 => "unsigned long",
            else => "unsigned long long",
        },
    };
}

/// Number of type `value_type` from its raw words.
fn fromRaw(value_type: Type, raw: u64, bit_size: u8) Value {
    const bits: u32 = if (bit_size != 0) bit_size else @min(64, value_type.size() * 16);
    switch (value_type.class()) {
        .float => return .{
            .type = value_type,
            .data = .{ .float = if (value_type.size() == 2) @as(f32, @bitCast(@as(u32, @truncate(raw)))) else @bitCast(raw) },
        },
        else => {},
    }
    if (!value_type.isSigned() or bits == 0 or bits >= 64) return .{ .type = value_type, .data = .{ .integer = @bitCast(raw) } };
    const shift: u6 = @intCast(64 - bits);
    return .{ .type = value_type, .data = .{ .integer = @as(i64, @bitCast(raw << shift)) >> shift } };
}

/// Raw words of a number of type `value_type`.
fn rawBits(value_type: Type, value: Value) u64 {
    return switch (value.data) {
        .integer => |number| @bitCast(number),
        .float => |number| if (value_type.size() == 2) @as(u32, @bitCast(@as(f32, @floatCast(number)))) else @bitCast(number),
        .object => 0,
    };
}

/// Number `value` converted to `to` (C conversion).
fn convert(to: Type, value: Value) Error!Value {
    switch (to.class()) {
        .float => {
            const number = switch (value.data) {
                .integer => |integer| if (value.type.class() == .unsigned)
                    @as(f64, @floatFromInt(@as(u64, @bitCast(integer))))
                else
                    @as(f64, @floatFromInt(integer)),
                .float => |float| float,
                .object => return error.UnsupportedType,
            };
            const rounded = if (to.size() == 2) @as(f64, @as(f32, @floatCast(number))) else number;
            return .{ .type = to, .data = .{ .float = rounded } };
        },
        .signed, .unsigned, .boolean, .enumeration, .pointer => {
            const number: i64 = switch (value.data) {
                .integer => |integer| integer,
                .float => |float| if (std.math.isNan(float)) 0 else std.math.lossyCast(i64, float),
                .object => return error.UnsupportedType,
            };
            if (to.class() == .boolean) return .{ .type = to, .data = .{ .integer = @intFromBool(number != 0) } };
            const bits = @min(64, to.size() * 16);
            if (bits >= 64) return .{ .type = to, .data = .{ .integer = number } };
            const shift: u6 = @intCast(64 - bits);
            const shifted = @as(u64, @bitCast(number)) << shift;
            const truncated: i64 = if (to.isSigned()) @as(i64, @bitCast(shifted)) >> shift else @bitCast(shifted >> shift);
            return .{ .type = to, .data = .{ .integer = truncated } };
        },
        else => return error.UnsupportedType,
    }
}

fn toFloat(value: Value) f64 {
    return switch (value.data) {
        .float => |number| number,
        .integer => |number| if (value.type.class() == .unsigned)
            @floatFromInt(@as(u64, @bitCast(number)))
        else
            @floatFromInt(number),
        .object => 0,
    };
}

fn offsetPointer(pointer: Value, count: i64) Value {
    const stride: i64 = pointer.type.target().size();
    return .{ .type = pointer.type, .data = .{ .integer = pointer.data.integer +% count *% stride } };
}

const Operator = enum { lor, land, bor, bxor, band, eq, ne, lt, le, gt, ge, shl, shr, add, sub, mul, div, rem };

fn applyInteger(op: Operator, lhs: i64, rhs: i64) Error!i64 {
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

// ---- Entry points ----

pub fn evaluate(frame: *const Frame, text: []const u8) Error!Value {
    var parser: Parser = .{ .frame = frame, .text = text };
    const value = try parser.binary(0);
    parser.skipSpaces();
    if (parser.pos != text.len) return error.Syntax;
    return value;
}

/// Whether condition `text` holds (is non-zero).
pub fn holds(frame: *const Frame, text: []const u8) Error!bool {
    return frame.truth(try evaluate(frame, text));
}

/// Writes `message` with every `{expression}` replaced by its value, or by
/// `<Error>` when it does not evaluate. `{{` and `}}` stand for braces.
pub fn interpolate(w: *std.Io.Writer, message: []const u8, frame: *const Frame) std.Io.Writer.Error!void {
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
        if (evaluate(frame, message[at + 1 .. close])) |value| {
            var text: std.ArrayList(u8) = .empty;
            frame.format(&text, value) catch return error.WriteFailed;
            try w.writeAll(text.items);
        } else |err| {
            try w.print("<{t}>", .{err});
        }
        at = close + 1;
    }
}

const Parser = struct {
    frame: *const Frame,
    text: []const u8,
    pos: usize = 0,
    /// Inside the side of `&&` / `||` that does not decide the result: it is
    /// parsed, and evaluation errors give 0.
    skipping: bool = false,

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

    /// `result`, or `fallback` for an evaluation error while skipping.
    fn checked(self: *Parser, comptime T: type, result: Error!T, fallback: T) Error!T {
        return result catch |err| {
            if (!self.skipping or err == error.Syntax or err == error.OutOfMemory) return err;
            return fallback;
        };
    }

    fn skipSpaces(self: *Parser) void {
        while (self.pos < self.text.len and std.ascii.isWhitespace(self.text[self.pos])) self.pos += 1;
    }

    fn startsWith(self: *Parser, prefix: []const u8) bool {
        return std.mem.startsWith(u8, self.text[self.pos..], prefix);
    }

    fn expect(self: *Parser, c: u8) Error!void {
        self.skipSpaces();
        if (self.pos >= self.text.len or self.text[self.pos] != c) return error.Syntax;
        self.pos += 1;
    }

    /// Identifier at the current position, empty when there is none.
    fn word(self: *Parser) []const u8 {
        self.skipSpaces();
        const start = self.pos;
        if (self.pos < self.text.len and (std.ascii.isAlphabetic(self.text[self.pos]) or self.text[self.pos] == '_' or self.text[self.pos] == '$')) {
            self.pos += 1;
            while (self.pos < self.text.len and (std.ascii.isAlphanumeric(self.text[self.pos]) or self.text[self.pos] == '_')) self.pos += 1;
        }
        return self.text[start..self.pos];
    }

    /// Operators binding tighter than `min_precedence` (precedence climbing).
    fn binary(self: *Parser, min_precedence: u8) Error!Value {
        var lhs = try self.unary();
        while (true) {
            self.skipSpaces();
            const found = for (operators) |entry| {
                if (self.startsWith(entry.text)) break entry;
            } else return lhs;
            if (found.precedence <= min_precedence) return lhs;
            self.pos += found.text.len;
            switch (found.op) {
                .land, .lor => {
                    const left = try self.checked(bool, self.frame.truth(lhs), false);
                    const decided = if (found.op == .land) !left else left;
                    const was_skipping = self.skipping;
                    self.skipping = was_skipping or decided;
                    const rhs = try self.binary(found.precedence);
                    self.skipping = was_skipping;
                    const right = if (decided) false else try self.checked(bool, self.frame.truth(rhs), false);
                    lhs = Value.integer(@intFromBool(if (found.op == .land) left and right else left or right));
                },
                else => {
                    const rhs = try self.binary(found.precedence);
                    lhs = try self.checked(Value, self.frame.binaryOp(found.op, lhs, rhs), Value.integer(0));
                },
            }
        }
    }

    fn unary(self: *Parser) Error!Value {
        self.skipSpaces();
        if (self.pos >= self.text.len) return error.Syntax;
        const c = self.text[self.pos];
        switch (c) {
            '!' => {
                self.pos += 1;
                const operand = try self.unary();
                return Value.integer(@intFromBool(!try self.checked(bool, self.frame.truth(operand), false)));
            },
            '~', '-', '+' => {
                self.pos += 1;
                const operand = try self.unary();
                return self.checked(Value, self.frame.unaryOp(c, operand), Value.integer(0));
            },
            '*' => {
                self.pos += 1;
                const operand = try self.unary();
                return self.checked(Value, self.frame.deref(operand), Value.integer(0));
            },
            '&' => {
                self.pos += 1;
                const operand = try self.unary();
                return self.checked(Value, Frame.addressOf(operand), Value.integer(0));
            },
            '(' => {
                if (try self.castType()) |cast_type| {
                    const operand = try self.unary();
                    return self.checked(Value, self.frame.cast(cast_type, operand), Value.integer(0));
                }
                self.pos += 1;
                const inner = try self.binary(0);
                try self.expect(')');
                return self.postfix(inner);
            },
            else => return self.postfix(try self.primary()),
        }
    }

    fn postfix(self: *Parser, base: Value) Error!Value {
        var value = base;
        while (true) {
            self.skipSpaces();
            if (self.startsWith("->")) {
                self.pos += 2;
                const name = self.word();
                if (name.len == 0) return error.Syntax;
                const pointed = try self.checked(Value, self.frame.deref(value), Value.integer(0));
                value = try self.checked(Value, self.frame.member(pointed, name), Value.integer(0));
            } else if (self.startsWith(".")) {
                self.pos += 1;
                const name = self.word();
                if (name.len == 0) return error.Syntax;
                value = try self.checked(Value, self.frame.member(value, name), Value.integer(0));
            } else if (self.startsWith("[")) {
                self.pos += 1;
                const position = try self.binary(0);
                try self.expect(']');
                const number = try self.checked(i64, self.frame.integerOf(position), 0);
                value = try self.checked(Value, self.frame.index(value, number), Value.integer(0));
            } else return value;
        }
    }

    fn primary(self: *Parser) Error!Value {
        self.skipSpaces();
        if (self.pos >= self.text.len) return error.Syntax;
        if (std.ascii.isDigit(self.text[self.pos])) return self.literal();
        const name = self.word();
        if (name.len == 0) return error.Syntax;
        return self.checked(Value, self.frame.lookup(name), Value.integer(0));
    }

    fn literal(self: *Parser) Error!Value {
        const text = self.text;
        const start = self.pos;
        var value: Value = undefined;
        if (std.ascii.startsWithIgnoreCase(text[start..], "0x")) {
            self.pos += 2;
            while (self.pos < text.len and std.ascii.isHex(text[self.pos])) self.pos += 1;
            const digits = text[start + 2 .. self.pos];
            value = Value.integer(@bitCast(std.fmt.parseInt(u64, digits, 16) catch return error.Syntax));
            self.skipSuffix("uUlL");
        } else {
            while (self.pos < text.len and std.ascii.isDigit(text[self.pos])) self.pos += 1;
            var is_float = false;
            if (self.pos < text.len and text[self.pos] == '.') {
                is_float = true;
                self.pos += 1;
                while (self.pos < text.len and std.ascii.isDigit(text[self.pos])) self.pos += 1;
            }
            if (self.pos < text.len and (text[self.pos] == 'e' or text[self.pos] == 'E')) {
                var at = self.pos + 1;
                if (at < text.len and (text[at] == '+' or text[at] == '-')) at += 1;
                if (at < text.len and std.ascii.isDigit(text[at])) {
                    is_float = true;
                    self.pos = at;
                    while (self.pos < text.len and std.ascii.isDigit(text[self.pos])) self.pos += 1;
                }
            }
            const digits = text[start..self.pos];
            if (is_float) {
                value = .{ .type = .double, .data = .{ .float = std.fmt.parseFloat(f64, digits) catch return error.Syntax } };
                self.skipSuffix("fFlL");
            } else {
                value = Value.integer(@bitCast(std.fmt.parseInt(u64, digits, 10) catch return error.Syntax));
                self.skipSuffix("uUlL");
            }
        }
        if (self.pos < text.len and (std.ascii.isAlphanumeric(text[self.pos]) or text[self.pos] == '_')) return error.Syntax;
        return value;
    }

    fn skipSuffix(self: *Parser, letters: []const u8) void {
        while (self.pos < self.text.len and std.mem.indexOfScalar(u8, letters, self.text[self.pos]) != null) self.pos += 1;
    }

    const type_keywords = [_][]const u8{ "unsigned", "signed", "char", "short", "int", "long", "float", "double", "void", "_Bool", "struct", "union", "enum", "const", "volatile" };

    fn isTypeKeyword(text: []const u8) bool {
        for (type_keywords) |keyword| if (std.mem.eql(u8, keyword, text)) return true;
        return false;
    }

    /// `(type)` at the current position, consumed; null (nothing consumed)
    /// when the parenthesis opens an expression.
    fn castType(self: *Parser) Error!?Type {
        const saved = self.pos;
        self.pos += 1;
        const first = self.word();
        self.pos = saved + 1;
        if (first.len == 0 or (!isTypeKeyword(first) and !try self.frame.isTypeName(first))) {
            self.pos = saved;
            return null;
        }
        var cast_type = try self.typeName();
        while (true) {
            self.skipSpaces();
            if (!self.startsWith("*")) break;
            self.pos += 1;
            cast_type = try cast_type.pointerTo();
        }
        try self.expect(')');
        return cast_type;
    }

    /// Type name: qualifiers, then `struct` / `union` / `enum` and a tag, C
    /// base type keywords, or a typedef name.
    fn typeName(self: *Parser) Error!Type {
        var unsigned = false;
        var signed = false;
        var longs: u8 = 0;
        var seen: enum { none, char, short, int, float, double, void, bool } = .none;
        var any = false;
        while (true) {
            const saved = self.pos;
            const name = self.word();
            if (name.len == 0) break;
            if (std.mem.eql(u8, name, "const") or std.mem.eql(u8, name, "volatile")) continue;
            const tag_kind: ?Dwarf.TypeKind = if (std.mem.eql(u8, name, "struct"))
                .structure
            else if (std.mem.eql(u8, name, "union"))
                .union_type
            else if (std.mem.eql(u8, name, "enum"))
                .enumeration
            else
                null;
            if (tag_kind) |kind| {
                const tag = self.word();
                if (tag.len == 0) return error.Syntax;
                return self.frame.findType(kind, tag) orelse error.UnknownType;
            }
            if (std.mem.eql(u8, name, "unsigned")) {
                unsigned = true;
            } else if (std.mem.eql(u8, name, "signed")) {
                signed = true;
            } else if (std.mem.eql(u8, name, "long")) {
                longs += 1;
            } else if (std.mem.eql(u8, name, "char")) {
                seen = .char;
            } else if (std.mem.eql(u8, name, "short")) {
                seen = .short;
            } else if (std.mem.eql(u8, name, "int")) {
                if (seen == .none) seen = .int;
            } else if (std.mem.eql(u8, name, "float")) {
                seen = .float;
            } else if (std.mem.eql(u8, name, "double")) {
                seen = .double;
            } else if (std.mem.eql(u8, name, "void")) {
                seen = .void;
            } else if (std.mem.eql(u8, name, "_Bool")) {
                seen = .bool;
            } else if (!any) {
                return self.frame.findType(.named, name) orelse error.UnknownType;
            } else {
                self.pos = saved;
                break;
            }
            any = true;
        }
        if (!any) return error.Syntax;
        // Name of the DWARF base type, and the type to use without one.
        var basic: Basic = .{ .kind = if (unsigned) .unsigned else .signed, .words = 1 };
        const name: []const u8 = switch (seen) {
            .void => return .{ .basic = .{ .kind = .void, .words = 1 } },
            .bool => blk: {
                basic.kind = .unsigned;
                break :blk "_Bool";
            },
            .float => blk: {
                basic = .{ .kind = .float, .words = 2 };
                break :blk "float";
            },
            .double => blk: {
                basic = .{ .kind = .float, .words = 4 };
                break :blk if (longs > 0) "long double" else "double";
            },
            .char => if (unsigned) "unsigned char" else if (signed) "signed char" else "char",
            .short => if (unsigned) "unsigned short" else "short",
            .none, .int => blk: {
                if (longs >= 2) {
                    basic.words = 4;
                    break :blk if (unsigned) "unsigned long long" else "long long";
                }
                if (longs == 1) {
                    basic.words = 2;
                    break :blk if (unsigned) "unsigned long" else "long";
                }
                break :blk if (unsigned) "unsigned int" else "int";
            },
        };
        if (self.frame.findType(.named, name)) |found| return found;
        return .{ .basic = basic };
    }
};

// Tests.

const testing = std.testing;
const test_device = &@import("../device/root.zig").f28p65x;
const elf_mod = @import("../elf.zig");
const loader = @import("../loader.zig");

/// A CPU stopped at the entry of `function` of `elf_bytes`, with its program.
const TestRun = struct {
    image: elf_mod.Elf,
    program: Program,
    mem: memory.Memory,
    cpu: Cpu,
    arena: std.heap.ArenaAllocator,

    fn init(self: *TestRun, elf_bytes: []const u8, function: []const u8) !void {
        self.image = try elf_mod.Elf.parse(testing.allocator, elf_bytes);
        errdefer self.image.deinit(testing.allocator);
        self.program = try Program.init(testing.allocator, &.{&self.image});
        errdefer self.program.deinit(testing.allocator);
        self.mem = try memory.Memory.init(testing.allocator, test_device.regions);
        errdefer self.mem.deinit(testing.allocator);
        self.cpu = Cpu.init(&self.mem, try loader.load(&self.mem, &self.image));
        self.arena = .init(testing.allocator);
        const entry = self.program.findFunction(function) orelse return error.MissingFunction;
        try testing.expectEqual(.none, try self.cpu.runUntil(@intCast(entry.low_pc), 100_000_000));
    }

    fn deinit(self: *TestRun) void {
        self.arena.deinit();
        self.mem.deinit(testing.allocator);
        self.program.deinit(testing.allocator);
        self.image.deinit(testing.allocator);
    }

    fn frame(self: *TestRun) Frame {
        return .innermost(&self.program, &self.cpu, self.arena.allocator());
    }

    fn render(self: *TestRun, text: []const u8) ![]const u8 {
        const current = self.frame();
        var out: std.ArrayList(u8) = .empty;
        try current.format(&out, try evaluate(&current, text));
        return out.items;
    }

    fn integer(self: *TestRun, text: []const u8) !i64 {
        const current = self.frame();
        const value = try current.rvalue(try evaluate(&current, text));
        return value.data.integer;
    }
};

test "operators, precedence, registers, short-circuit" {
    var mem = try memory.Memory.init(testing.allocator, test_device.regions);
    defer mem.deinit(testing.allocator);
    var cpu = Cpu.init(&mem, 0x8000);
    cpu.xar[0] = 5;
    cpu.acc = 0x10000;
    const program: Program = .{};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const frame = Frame.innermost(&program, &cpu, arena.allocator());
    const cases = [_]struct { []const u8, i64 }{
        .{ "1 + 2 * 3", 7 },
        .{ "(1 + 2) * 3", 9 },
        .{ "$xar0 == 5 && $acc > 0xFFFF", 1 },
        .{ "!($XAR0 >= 5) || $xar0 < 0", 0 },
        .{ "-$xar0 - 1", -6 },
        .{ "$xar0 % 2", 1 },
        .{ "$xar0 << 4", 0x50 },
        .{ "$xar0 & 1 == 1", 1 },
        .{ "$pc", 0x8000 },
        .{ "10UL / 4", 2 },
        // The right side is not needed: its errors do not count.
        .{ "0 && missing", 0 },
        .{ "1 || 1 / 0", 1 },
        .{ "(int)2.75 + (unsigned int)-1", 2 + 0xFFFF },
    };
    for (cases) |case| {
        const value = try frame.rvalue(try evaluate(&frame, case[0]));
        try testing.expectEqual(case[1], value.data.integer);
    }
    try testing.expectEqual(1.25, (try evaluate(&frame, "5 / 4.0")).data.float);
    try testing.expectEqual(true, try holds(&frame, "1.5 > 1"));
    try testing.expectError(error.DivisionByZero, evaluate(&frame, "$xar0 / 0"));
    try testing.expectError(error.UnknownName, evaluate(&frame, "y"));
    try testing.expectError(error.UnknownName, evaluate(&frame, "1 && y"));
    try testing.expectError(error.Syntax, evaluate(&frame, "$xar0 +"));
    try testing.expectError(error.Syntax, evaluate(&frame, "($xar0"));
    try testing.expectError(error.Syntax, evaluate(&frame, "$xar0 $xar0"));
    try testing.expectError(error.Syntax, evaluate(&frame, "12ab"));
    try testing.expectError(error.UnsupportedType, evaluate(&frame, "1.5 % 2"));

    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try interpolate(&w, "x={$xar0}, y={y} {{x}} {$xar0 / 2.0}", &frame);
    try testing.expectEqualStrings("x=5, y=<UnknownName> {x} 2.5", w.buffered());
}

test "rts_math: globals, floats and registers" {
    var run: TestRun = undefined;
    try run.init(@embedFile("rts_math_elf"), "main");
    defer run.deinit();
    // `volatile uint16_t in_shift = 13;`, `volatile int16_t in_sa = -3000;`
    try testing.expectEqual(1, try run.integer("in_shift == 13 && in_sa == -3000"));
    try testing.expectEqual(-1234567, try run.integer("in_ia"));
    // `volatile float in_fa = 3.75f;`
    try testing.expectEqualStrings("3.75", try run.render("in_fa"));
    try testing.expectEqualStrings("2.5", try run.render("in_fa + in_fb"));
    try testing.expectEqual(3, try run.integer("(int)in_fa"));
    try testing.expectEqual(1, try run.integer("in_fa * 2 == 7.5"));
    try testing.expectEqual(@as(i64, run.cpu.pc), try run.integer("$PC"));

    const frame = run.frame();
    const in_ia = try evaluate(&frame, "in_ia");
    try testing.expectEqualStrings("volatile int32_t", try frame.typeName(in_ia.type));
    try testing.expectEqualStrings("volatile int32_t *", try frame.typeName((try evaluate(&frame, "&in_ia")).type));
    // Assignment converts to the destination's type.
    try frame.assign(try evaluate(&frame, "in_fa"), try evaluate(&frame, "in_ia"));
    try testing.expectEqualStrings("-1234567", try run.render("in_fa"));
    try frame.assign(try evaluate(&frame, "in_sa"), try evaluate(&frame, "70000"));
    try testing.expectEqual(70000 - 65536, try run.integer("in_sa"));
    try testing.expectError(error.NotAssignable, frame.assign(try evaluate(&frame, "in_sa + 1"), Value.integer(0)));
}

test "int_math: members, indexing, pointers, casts" {
    var run: TestRun = undefined;
    try run.init(@embedFile("int_math_elf"), "main");
    defer run.deinit();
    // `volatile int16_t in_x[6] = { 120, -45, 3001, -32768, 77, 9 };`
    try testing.expectEqualStrings("{120, -45, 3001, -32768, 77, 9}", try run.render("in_x"));
    try testing.expectEqual(3001, try run.integer("in_x[2]"));
    try testing.expectEqual(3001, try run.integer("*(in_x + 2)"));
    try testing.expectEqual(3001, try run.integer("*(&in_x[0] + 2)"));
    try testing.expectEqual(2, try run.integer("&in_x[2] - &in_x[0]"));
    try testing.expectEqual(@as(i64, run.image.findSymbol("in_x").?.value) + 1, try run.integer("&in_x[1]"));
    try testing.expectEqual(-45, try run.integer("((int16_t *)&in_x)[1]"));
    // `volatile int32_t in_l = 0x00123456L;`
    try testing.expectEqual(0x3456, try run.integer("(uint16_t)in_l"));
    try testing.expectEqual(0x3456, try run.integer("*(unsigned int *)&in_l"));
    try testing.expectEqual(0x12, try run.integer("((unsigned short *)&in_l)[1]"));
    // Struct members, through a pointer too.
    try testing.expectEqual(0, try run.integer("int_results.done"));
    try testing.expectEqual(0, try run.integer("(&int_results)->checksum"));
    try testing.expectEqual(0, try run.integer("int_results.value[2]"));
    const frame = run.frame();
    try testing.expectEqualStrings("Results", try frame.typeName((try evaluate(&frame, "(Results *)0")).type.target()));
    try testing.expectError(error.UnknownName, evaluate(&frame, "int_results.missing"));
    try testing.expectError(error.UnsupportedType, evaluate(&frame, "int_results + 1"));
    try testing.expectError(error.UnknownType, evaluate(&frame, "(struct Missing *)0"));
    const results = try evaluate(&frame, "int_results");
    try testing.expectEqual(.structure, shape(results));
    try testing.expectEqual(4, memberCount(results));
    try testing.expectEqualStrings("done", (try memberAt(results, 3)).name);
    try frame.assign(try evaluate(&frame, "int_results.done"), Value.integer(1));
    try testing.expectEqual(1, try run.integer("int_results.done"));
    try frame.assign(try evaluate(&frame, "in_x[5]"), Value.integer(-2));
    try testing.expectEqualStrings("{120, -45, 3001, -32768, 77, -2}", try run.render("in_x"));
}

test "timer_isr: enumeration constants of type units" {
    var run: TestRun = undefined;
    try run.init(@embedFile("timer_isr_elf"), "main");
    defer run.deinit();
    try testing.expectEqual(0x0400, try run.integer("CPUTIMER_EMULATIONMODE_STOPATZERO"));
}
