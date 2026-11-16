//! Types, variables and their locations for the debugger: finds the globals,
//! parameters and locals visible at an address, resolves where each lives
//! (memory, register or constant) in a given frame, and renders its value from
//! target memory according to its type.
//!
//! Every DIE of `.debug_info` and `.debug_types` (type units, referenced by
//! signature) is kept in one table; types, variables and scopes are queried
//! from it by index. Location expressions and `.debug_loc` lists are evaluated
//! on demand against a `Target`, which supplies memory, registers and the frame
//! (PC and CFA).
//!
//! C28x specifics: the smallest addressable unit is a 16-bit word, and DWARF
//! sizes (`DW_AT_byte_size`) and offsets count words, not 8-bit bytes. `char`
//! and `int` are 1 word, `long` and `float` 2, `long long` and `double` 4.
//! Addresses are word addresses. Register numbers in expressions are
//! interpreted by the `Target`; the compiler addresses locals with SP (20).
//!
//! @date: 13.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const elf = @import("../../elf.zig");
const line = @import("line.zig");
const info = @import("info.zig");

const Reader = line.Reader;

pub const ParseError = info.ParseError;

pub const EvalError = line.ParseError || error{
    /// The variable has no location (optimised out, or not covering the PC).
    NoLocation,
    /// Target memory or a register could not be read.
    Unreadable,
    UnsupportedOperation,
    /// Operand stack overflow or underflow.
    BadExpression,
    /// The type has no value that can be shown (e.g. incomplete, over 64 bits).
    UnsupportedType,
};

/// Marks a missing DIE index.
pub const none: u32 = std.math.maxInt(u32);

const tag_array_type = 0x01;
const tag_enumeration_type = 0x04;
const tag_formal_parameter = 0x05;
const tag_lexical_block = 0x0b;
const tag_member = 0x0d;
const tag_pointer_type = 0x0f;
const tag_compile_unit = 0x11;
const tag_structure_type = 0x13;
const tag_subroutine_type = 0x15;
const tag_typedef = 0x16;
const tag_union_type = 0x17;
const tag_subrange_type = 0x21;
const tag_base_type = 0x24;
const tag_const_type = 0x26;
const tag_enumerator = 0x28;
const tag_subprogram = 0x2e;
const tag_variable = 0x34;
const tag_volatile_type = 0x35;
const tag_restrict_type = 0x37;
const tag_class_type = 0x02;
const tag_unspecified = 0x3b;
const tag_lo_user = 0x4080;

const at_location = 0x02;
const at_name = 0x03;
const at_byte_size = 0x0b;
const at_bit_offset = 0x0c;
const at_bit_size = 0x0d;
const at_low_pc = 0x11;
const at_high_pc = 0x12;
const at_lower_bound = 0x22;
const at_const_value = 0x1c;
const at_upper_bound = 0x2f;
const at_count = 0x37;
const at_data_member_location = 0x38;
const at_declaration = 0x3c;
const at_encoding = 0x3e;
const at_external = 0x3f;
const at_frame_base = 0x40;
const at_type = 0x49;
const at_data_bit_offset = 0x6b;

const ate_boolean = 0x02;
const ate_float = 0x04;
const ate_signed = 0x05;
const ate_signed_char = 0x06;
const ate_unsigned = 0x07;
const ate_unsigned_char = 0x08;

const form_addr = 0x01;
const form_sdata = 0x0d;
const form_data4 = 0x06;
const form_sec_offset = 0x17;

pub const Ref = union(enum) {
    none,
    /// Section-qualified DIE offset, see `Program.key_index`.
    key: u64,
    /// Type unit signature.
    signature: u64,
};

pub const Location = union(enum) {
    none,
    expression: []const u8,
    /// Offset in `.debug_loc`.
    list: u32,
};

pub const Die = struct {
    tag: u16,
    parent: u32 = none,
    first_child: u32 = none,
    last_child: u32 = none,
    next_sibling: u32 = none,
    unit: u32 = 0,
    name: ?[]const u8 = null,
    type_ref: Ref = .none,
    /// In words.
    byte_size: ?u32 = null,
    bit_size: ?u32 = null,
    /// DWARF 2 style: from the most significant bit of the storage unit.
    bit_offset: ?u32 = null,
    data_bit_offset: ?u32 = null,
    encoding: u8 = 0,
    location: Location = .none,
    frame_base: Location = .none,
    const_value: ?i64 = null,
    /// Offset in words of a member in its aggregate.
    member_offset: u32 = 0,
    lower_bound: i64 = 0,
    upper_bound: ?i64 = null,
    count: ?i64 = null,
    low_pc: ?u32 = null,
    high_pc: ?u32 = null,
    external: bool = false,
    declaration: bool = false,

    /// DIEs with no code range (lexical blocks of inlined code, say) match every PC.
    fn coversPc(self: Die, pc: u32) bool {
        const low = self.low_pc orelse return true;
        const high = self.high_pc orelse return true;
        return pc >= low and pc < high;
    }
};

pub const VariableKind = enum { global, parameter, local };

pub const Variable = struct {
    die: u32,
    name: []const u8,
    kind: VariableKind,
};

/// Where the debugger reads from: target state at one frame.
pub const Target = struct {
    context: *anyopaque,
    /// Data-space word at a word address, null when unreadable.
    read_word: *const fn (context: *anyopaque, address: u32) ?u16,
    /// Contents of a DWARF register (22-bit values for PC-like ones), null when
    /// unknown in this frame.
    read_register: *const fn (context: *anyopaque, register: u16) ?u32,
    /// Code address used to pick location list entries and lexical blocks.
    pc: u32,
    /// Canonical frame address, the default frame base.
    cfa: u32,
};

pub const Place = union(enum) {
    /// Word address.
    memory: u32,
    register: u16,
    /// Value computed by the expression itself (`DW_OP_stack_value`).
    value: u64,
};

/// A typed object: `type_die` located at `place`. `dim` is the number of
/// leading array dimensions already indexed away; the bit fields describe a
/// bit field member.
pub const Value = struct {
    type_die: ?u32,
    place: Place,
    dim: u8 = 0,
    bit_size: u8 = 0,
    bit_shift: u8 = 0,
};

pub const Unit = struct {
    /// Base address of location list entries.
    base_address: u32 = 0,
};

const max_array_elements = 256;
const max_string_length = 64;

pub const Program = struct {
    dies: []Die,
    units: []Unit,
    /// `(section << 32) | offset` → DIE index; section 0 is `.debug_info`,
    /// 1 is `.debug_types`.
    key_index: std.AutoHashMapUnmanaged(u64, u32),
    signature_index: std.AutoHashMapUnmanaged(u64, u32),
    /// Raw `.debug_loc`.
    location_lists: []const u8,

    /// Names and expressions borrow from the image, which must outlive the program.
    pub fn fromElf(gpa: std.mem.Allocator, image: *const elf.Elf) ParseError!Program {
        const info_section = image.findSection(".debug_info") orelse return error.BadReference;
        const abbrev = image.findSection(".debug_abbrev") orelse return error.BadReference;
        return parse(gpa, .{
            .info = info_section.data,
            .types = if (image.findSection(".debug_types")) |section| section.data else &.{},
            .abbrev = abbrev.data,
            .str = if (image.findSection(".debug_str")) |section| section.data else &.{},
            .loc = if (image.findSection(".debug_loc")) |section| section.data else &.{},
        });
    }

    pub const Sections = struct {
        info: []const u8,
        types: []const u8 = &.{},
        abbrev: []const u8,
        str: []const u8 = &.{},
        loc: []const u8 = &.{},
    };

    pub fn parse(gpa: std.mem.Allocator, sections: Sections) ParseError!Program {
        var builder: Builder = .{ .gpa = gpa };
        errdefer builder.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try builder.parseSection(&arena, sections, sections.info, 0);
        try builder.parseSection(&arena, sections, sections.types, 1);
        return .{
            .dies = try builder.dies.toOwnedSlice(gpa),
            .units = try builder.units.toOwnedSlice(gpa),
            .key_index = builder.key_index,
            .signature_index = builder.signature_index,
            .location_lists = sections.loc,
        };
    }

    pub fn deinit(self: *Program, gpa: std.mem.Allocator) void {
        gpa.free(self.dies);
        gpa.free(self.units);
        self.key_index.deinit(gpa);
        self.signature_index.deinit(gpa);
        self.* = undefined;
    }

    // ---- Variables and scopes ----

    /// Variables defined at file scope with a fixed address (declarations and
    /// optimised-out ones excluded).
    pub fn globals(self: Program, gpa: std.mem.Allocator) std.mem.Allocator.Error![]Variable {
        var found: std.ArrayList(Variable) = .empty;
        errdefer found.deinit(gpa);
        for (self.dies, 0..) |die, index| {
            if (die.tag != tag_variable or die.declaration or die.location == .none) continue;
            const parent = die.parent;
            if (parent == none or self.dies[parent].tag != tag_compile_unit) continue;
            try found.append(gpa, .{ .die = @intCast(index), .name = die.name orelse continue, .kind = .global });
        }
        return found.toOwnedSlice(gpa);
    }

    pub fn findGlobal(self: Program, name: []const u8) ?Variable {
        for (self.dies, 0..) |die, index| {
            if (die.tag != tag_variable or die.declaration or die.location == .none) continue;
            if (die.parent == none or self.dies[die.parent].tag != tag_compile_unit) continue;
            if (die.name) |candidate| {
                if (std.mem.eql(u8, candidate, name)) return .{ .die = @intCast(index), .name = candidate, .kind = .global };
            }
        }
        return null;
    }

    /// Value of the enumerator named `name`, from any enumeration.
    pub fn findEnumerator(self: Program, name: []const u8) ?i64 {
        for (self.dies) |die| {
            if (die.tag != tag_enumerator) continue;
            const candidate = die.name orelse continue;
            if (std.mem.eql(u8, candidate, name)) return die.const_value;
        }
        return null;
    }

    pub const TypeKind = enum { named, structure, union_type, enumeration };

    /// Type named `name`: a base type or typedef (`named`), or the tag of a
    /// struct, union or enum. Complete definitions are preferred to
    /// declarations.
    pub fn findType(self: Program, kind: TypeKind, name: []const u8) ?u32 {
        var declared: ?u32 = null;
        for (self.dies, 0..) |die, index| {
            const matches = switch (kind) {
                .named => die.tag == tag_base_type or die.tag == tag_typedef,
                .structure => die.tag == tag_structure_type or die.tag == tag_class_type,
                .union_type => die.tag == tag_union_type,
                .enumeration => die.tag == tag_enumeration_type,
            };
            if (!matches) continue;
            const candidate = die.name orelse continue;
            if (!std.mem.eql(u8, candidate, name)) continue;
            if (!die.declaration) return @intCast(index);
            declared = declared orelse @intCast(index);
        }
        return declared;
    }

    /// Function DIE whose code range contains `pc`.
    pub fn functionDieAt(self: Program, pc: u32) ?u32 {
        for (self.dies, 0..) |die, index| {
            if (die.tag != tag_subprogram or die.low_pc == null) continue;
            if (die.coversPc(pc)) return @intCast(index);
        }
        return null;
    }

    /// Parameters and locals visible at `pc`, innermost scope first; within a
    /// scope in declaration order. Empty when no function contains `pc`.
    pub fn variablesAt(self: Program, gpa: std.mem.Allocator, pc: u32) std.mem.Allocator.Error![]Variable {
        var found: std.ArrayList(Variable) = .empty;
        errdefer found.deinit(gpa);
        if (self.functionDieAt(pc)) |function| try self.collectScope(gpa, &found, function, pc);
        return found.toOwnedSlice(gpa);
    }

    fn collectScope(self: Program, gpa: std.mem.Allocator, found: *std.ArrayList(Variable), scope: u32, pc: u32) std.mem.Allocator.Error!void {
        var child = self.dies[scope].first_child;
        while (child != none) : (child = self.dies[child].next_sibling) {
            const die = self.dies[child];
            if (die.tag == tag_lexical_block and die.coversPc(pc)) try self.collectScope(gpa, found, child, pc);
        }
        child = self.dies[scope].first_child;
        while (child != none) : (child = self.dies[child].next_sibling) {
            const die = self.dies[child];
            const kind: VariableKind = switch (die.tag) {
                tag_formal_parameter => .parameter,
                tag_variable => .local,
                else => continue,
            };
            try found.append(gpa, .{ .die = child, .name = die.name orelse continue, .kind = kind });
        }
    }

    // ---- Locations ----

    /// Where `variable` lives in the frame described by `target`.
    pub fn locate(self: Program, variable: u32, target: Target) EvalError!Place {
        const die = self.dies[variable];
        const expression = try self.selectExpression(die.location, die.unit, target.pc);
        return self.evaluate(expression, variable, target);
    }

    /// The variable as a typed value, ready to be read or expanded.
    pub fn valueOf(self: Program, variable: u32, target: Target) EvalError!Value {
        return .{ .type_die = self.typeOf(variable), .place = try self.locate(variable, target) };
    }

    fn selectExpression(self: Program, location: Location, unit: u32, pc: u32) EvalError![]const u8 {
        switch (location) {
            .none => return error.NoLocation,
            .expression => |expression| return expression,
            .list => |offset| {
                if (offset > self.location_lists.len) return error.BadExpression;
                var reader: Reader = .{ .bytes = self.location_lists, .pos = offset };
                var base = self.units[unit].base_address;
                while (true) {
                    const begin = try reader.u32le();
                    const end = try reader.u32le();
                    if (begin == 0 and end == 0) return error.NoLocation;
                    if (begin == std.math.maxInt(u32)) {
                        base = end;
                        continue;
                    }
                    const length = try reader.u16le();
                    const expression = try reader.take(length);
                    if (pc >= base +% begin and pc < base +% end) return expression;
                }
            },
        }
    }

    fn evaluate(self: Program, expression: []const u8, variable: u32, target: Target) EvalError!Place {
        var stack: [32]i64 = undefined;
        var depth: usize = 0;
        var register_place: ?u16 = null;
        var is_value = false;
        var reader: Reader = .{ .bytes = expression, .pos = 0 };
        while (reader.pos < expression.len) {
            const op = try reader.byte();
            switch (op) {
                0x03 => try push(&stack, &depth, try reader.u32le()), // addr
                0x06 => { // deref: a 32-bit address is 2 words
                    const address = try pop(&stack, &depth);
                    try push(&stack, &depth, try readLong(target, @intCast(address)));
                },
                0x08 => try push(&stack, &depth, try reader.byte()), // const1u
                0x09 => try push(&stack, &depth, @as(i8, @bitCast(try reader.byte()))),
                0x0a => try push(&stack, &depth, try reader.u16le()),
                0x0b => try push(&stack, &depth, @as(i16, @bitCast(try reader.u16le()))),
                0x0c => try push(&stack, &depth, try reader.u32le()),
                0x0d => try push(&stack, &depth, @as(i32, @bitCast(try reader.u32le()))),
                0x10 => try push(&stack, &depth, @bitCast(try reader.uleb())), // constu
                0x11 => try push(&stack, &depth, try reader.sleb()), // consts
                0x12 => { // dup
                    const top = try pop(&stack, &depth);
                    try push(&stack, &depth, top);
                    try push(&stack, &depth, top);
                },
                0x13 => _ = try pop(&stack, &depth), // drop
                0x1c => { // minus
                    const rhs = try pop(&stack, &depth);
                    const lhs = try pop(&stack, &depth);
                    try push(&stack, &depth, lhs -% rhs);
                },
                0x22 => { // plus
                    const rhs = try pop(&stack, &depth);
                    const lhs = try pop(&stack, &depth);
                    try push(&stack, &depth, lhs +% rhs);
                },
                0x23 => { // plus_uconst
                    const top = try pop(&stack, &depth);
                    try push(&stack, &depth, top +% @as(i64, @bitCast(try reader.uleb())));
                },
                0x30...0x4f => try push(&stack, &depth, op - 0x30), // lit
                0x50...0x6f => register_place = op - 0x50, // reg
                0x70...0x8f => { // breg
                    const base = target.read_register(target.context, op - 0x70) orelse return error.Unreadable;
                    try push(&stack, &depth, @as(i64, base) +% try reader.sleb());
                },
                0x90 => register_place = @intCast(try reader.uleb()), // regx
                0x91 => { // fbreg
                    const base = try self.frameBase(variable, target);
                    try push(&stack, &depth, base +% try reader.sleb());
                },
                0x92 => { // bregx
                    const register: u16 = @intCast(try reader.uleb());
                    const base = target.read_register(target.context, register) orelse return error.Unreadable;
                    try push(&stack, &depth, @as(i64, base) +% try reader.sleb());
                },
                0x9c => try push(&stack, &depth, target.cfa), // call_frame_cfa
                0x9f => is_value = true, // stack_value
                else => return error.UnsupportedOperation,
            }
        }
        if (register_place) |register| return .{ .register = register };
        const top = try pop(&stack, &depth);
        if (is_value) return .{ .value = @bitCast(top) };
        if (top < 0 or top > std.math.maxInt(u32)) return error.BadExpression;
        return .{ .memory = @intCast(top) };
    }

    /// Frame base of the function enclosing `die`: its `DW_AT_frame_base`, or the
    /// CFA when there is none.
    fn frameBase(self: Program, die: u32, target: Target) EvalError!i64 {
        var current = die;
        while (current != none and self.dies[current].tag != tag_subprogram) current = self.dies[current].parent;
        if (current == none or self.dies[current].frame_base == .none) return target.cfa;
        const expression = try self.selectExpression(self.dies[current].frame_base, self.dies[current].unit, target.pc);
        return switch (try self.evaluate(expression, current, target)) {
            .memory => |address| address,
            .value => |number| @bitCast(number),
            .register => |register| target.read_register(target.context, register) orelse error.Unreadable,
        };
    }

    // ---- Types ----

    /// Type DIE referenced by `die`, null for `void` or an unresolved reference.
    pub fn typeOf(self: Program, die: u32) ?u32 {
        return switch (self.dies[die].type_ref) {
            .none => null,
            .key => |key| self.key_index.get(key),
            .signature => |signature| self.signature_index.get(signature),
        };
    }

    /// `type_die` without typedefs and qualifiers.
    pub fn stripped(self: Program, type_die: ?u32) ?u32 {
        var current = type_die;
        while (current) |index| {
            switch (self.dies[index].tag) {
                tag_typedef, tag_const_type, tag_volatile_type, tag_restrict_type => current = self.typeOf(index),
                // The TI compiler wraps qualified array elements in a vendor tag
                // that only carries the underlying type.
                else => if (self.dies[index].tag >= tag_lo_user and self.dies[index].type_ref != .none) {
                    current = self.typeOf(index);
                } else return index,
            }
        }
        return null;
    }

    /// What a type is, for expression evaluation.
    pub const Class = enum { void, signed, unsigned, boolean, float, pointer, structure, array, enumeration, function, unknown };

    pub fn classOf(self: Program, type_die: ?u32) Class {
        const index = self.stripped(type_die) orelse return .void;
        const die = self.dies[index];
        return switch (die.tag) {
            tag_base_type => switch (die.encoding) {
                ate_boolean => .boolean,
                ate_float => .float,
                ate_signed, ate_signed_char => .signed,
                ate_unsigned, ate_unsigned_char => .unsigned,
                else => .unknown,
            },
            tag_pointer_type => .pointer,
            tag_structure_type, tag_class_type, tag_union_type => .structure,
            tag_array_type => .array,
            tag_enumeration_type => .enumeration,
            tag_subroutine_type => .function,
            tag_unspecified => .void,
            else => .unknown,
        };
    }

    /// Type pointed to by a pointer type, or element type of an array type
    /// (null for `void`).
    pub fn targetOf(self: Program, type_die: ?u32) ?u32 {
        const index = self.stripped(type_die) orelse return null;
        return self.typeOf(index);
    }

    /// Number of dimensions of an array type.
    pub fn dimensions(self: Program, type_die: ?u32) usize {
        const index = self.stripped(type_die) orelse return 0;
        if (self.dies[index].tag != tag_array_type) return 0;
        return self.dimensionTotal(index);
    }

    /// Number of elements of dimension `dim` of an array type, null when unknown.
    fn dimensionCount(self: Program, array: u32, dim: usize) ?u32 {
        var child = self.dies[array].first_child;
        var seen: usize = 0;
        while (child != none) : (child = self.dies[child].next_sibling) {
            const die = self.dies[child];
            if (die.tag != tag_subrange_type) continue;
            if (seen == dim) {
                const total = die.count orelse ((die.upper_bound orelse return null) - die.lower_bound + 1);
                return if (total < 0) 0 else @intCast(total);
            }
            seen += 1;
        }
        return null;
    }

    fn dimensionTotal(self: Program, array: u32) usize {
        var total: usize = 0;
        var child = self.dies[array].first_child;
        while (child != none) : (child = self.dies[child].next_sibling) {
            if (self.dies[child].tag == tag_subrange_type) total += 1;
        }
        return total;
    }

    /// Size in words.
    pub fn sizeOf(self: Program, type_die: ?u32) u32 {
        const index = self.stripped(type_die) orelse return 1;
        const die = self.dies[index];
        switch (die.tag) {
            tag_array_type => {
                var size = self.sizeOf(self.typeOf(index));
                var dim: usize = 0;
                while (dim < self.dimensionTotal(index)) : (dim += 1) size *|= self.dimensionCount(index, dim) orelse 0;
                return size;
            },
            tag_pointer_type => return die.byte_size orelse 2,
            else => return die.byte_size orelse 1,
        }
    }

    /// C-like spelling of a type, e.g. `const uint16_t *`, `struct Results`,
    /// `int16_t [6]`.
    pub fn typeName(self: Program, gpa: std.mem.Allocator, out: *std.ArrayList(u8), type_die: ?u32) std.mem.Allocator.Error!void {
        const index = type_die orelse return out.appendSlice(gpa, "void");
        const die = self.dies[index];
        switch (die.tag) {
            tag_base_type, tag_typedef, tag_unspecified => try out.appendSlice(gpa, die.name orelse "?"),
            tag_const_type, tag_volatile_type, tag_restrict_type => {
                try out.appendSlice(gpa, switch (die.tag) {
                    tag_const_type => "const ",
                    tag_volatile_type => "volatile ",
                    else => "restrict ",
                });
                try self.typeName(gpa, out, self.typeOf(index));
            },
            tag_pointer_type => {
                try self.typeName(gpa, out, self.typeOf(index));
                try out.appendSlice(gpa, " *");
            },
            tag_structure_type, tag_class_type, tag_union_type, tag_enumeration_type => {
                try out.appendSlice(gpa, switch (die.tag) {
                    tag_union_type => "union ",
                    tag_enumeration_type => "enum ",
                    else => "struct ",
                });
                try out.appendSlice(gpa, die.name orelse "<anonymous>");
            },
            tag_array_type => {
                try self.typeName(gpa, out, self.typeOf(index));
                try out.appendSlice(gpa, " ");
                var dim: usize = 0;
                while (dim < self.dimensionTotal(index)) : (dim += 1) {
                    if (self.dimensionCount(index, dim)) |count| {
                        try out.print(gpa, "[{d}]", .{count});
                    } else try out.appendSlice(gpa, "[]");
                }
            },
            tag_subroutine_type => try out.appendSlice(gpa, "function"),
            else => if (die.tag >= tag_lo_user and die.type_ref != .none)
                try self.typeName(gpa, out, self.typeOf(index))
            else
                try out.appendSlice(gpa, "?"),
        }
    }

    // ---- Expansion ----

    /// Number of members of a struct or union value.
    pub fn memberCount(self: Program, value: Value) usize {
        const index = self.stripped(value.type_die) orelse return 0;
        if (self.dies[index].tag != tag_structure_type and self.dies[index].tag != tag_union_type and self.dies[index].tag != tag_class_type) return 0;
        var count: usize = 0;
        var child = self.dies[index].first_child;
        while (child != none) : (child = self.dies[child].next_sibling) {
            if (self.dies[child].tag == tag_member) count += 1;
        }
        return count;
    }

    pub const Member = struct { name: []const u8, value: Value };

    pub fn member(self: Program, value: Value, member_index: usize) EvalError!Member {
        const index = self.stripped(value.type_die) orelse return error.UnsupportedType;
        var child = self.dies[index].first_child;
        var seen: usize = 0;
        while (child != none) : (child = self.dies[child].next_sibling) {
            const die = self.dies[child];
            if (die.tag != tag_member) continue;
            if (seen == member_index) {
                var result: Value = .{ .type_die = self.typeOf(child), .place = try offsetPlace(value.place, die.member_offset) };
                if (die.bit_size) |bits| {
                    const storage = (die.byte_size orelse self.sizeOf(result.type_die)) * 16;
                    const shift: u32 = if (die.data_bit_offset) |offset|
                        offset % 16
                    else if (die.bit_offset) |offset|
                        storage -| (offset + bits)
                    else
                        0;
                    result.bit_size = @intCast(bits);
                    result.bit_shift = @intCast(shift);
                }
                return .{ .name = die.name orelse "", .value = result };
            }
            seen += 1;
        }
        return error.UnsupportedType;
    }

    /// Number of elements of an array value along its current dimension.
    pub fn elementCount(self: Program, value: Value) usize {
        const index = self.stripped(value.type_die) orelse return 0;
        if (self.dies[index].tag != tag_array_type) return 0;
        return self.dimensionCount(index, value.dim) orelse 0;
    }

    pub fn element(self: Program, value: Value, element_index: usize) EvalError!Value {
        const index = self.stripped(value.type_die) orelse return error.UnsupportedType;
        if (self.dies[index].tag != tag_array_type) return error.UnsupportedType;
        const element_type = self.typeOf(index);
        var stride = self.sizeOf(element_type);
        const total = self.dimensionTotal(index);
        var dim: usize = value.dim + 1;
        while (dim < total) : (dim += 1) stride *|= self.dimensionCount(index, dim) orelse 0;
        const place = try offsetPlace(value.place, @intCast(element_index * stride));
        if (value.dim + 1 < total) return .{ .type_die = value.type_die, .place = place, .dim = value.dim + 1 };
        return .{ .type_die = element_type, .place = place };
    }

    // ---- Reading and formatting ----

    /// Scalar contents of `value` (at most 4 words), bit fields extracted.
    pub fn readScalar(self: Program, value: Value, target: Target) EvalError!u64 {
        const size = self.sizeOf(value.type_die);
        if (size > 4) return error.UnsupportedType;
        var raw: u64 = switch (value.place) {
            .memory => |address| blk: {
                var number: u64 = 0;
                for (0..size) |word| {
                    const part = target.read_word(target.context, address +% @as(u32, @intCast(word))) orelse return error.Unreadable;
                    number |= @as(u64, part) << @intCast(word * 16);
                }
                break :blk number;
            },
            .register => |register| blk: {
                if (size > 2) return error.UnsupportedType;
                break :blk target.read_register(target.context, register) orelse return error.Unreadable;
            },
            .value => |number| number,
        };
        if (size < 4) raw &= (@as(u64, 1) << @intCast(size * 16)) - 1;
        if (value.bit_size != 0) {
            raw >>= @intCast(value.bit_shift);
            raw &= (@as(u64, 1) << @intCast(value.bit_size)) - 1;
        }
        return raw;
    }

    /// Appends the rendering of `value`: scalars, `{a = 1, b = 2}` for structs,
    /// `{1, 2, 3}` for arrays, enumerator names, strings for `char` data.
    /// Unreadable parts render as `<unreadable>`.
    pub fn format(self: Program, gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: Value, target: Target) std.mem.Allocator.Error!void {
        try self.formatValue(gpa, out, value, target, 0);
    }

    fn formatValue(self: Program, gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: Value, target: Target, depth: u32) std.mem.Allocator.Error!void {
        const index = self.stripped(value.type_die) orelse return out.appendSlice(gpa, "void");
        const die = self.dies[index];
        switch (die.tag) {
            tag_structure_type, tag_class_type, tag_union_type => {
                if (depth > 8) return out.appendSlice(gpa, "{...}");
                try out.append(gpa, '{');
                for (0..self.memberCount(value)) |member_index| {
                    if (member_index != 0) try out.appendSlice(gpa, ", ");
                    const found = self.member(value, member_index) catch {
                        try out.appendSlice(gpa, "<unsupported>");
                        continue;
                    };
                    if (found.name.len != 0) try out.print(gpa, "{s} = ", .{found.name});
                    try self.formatValue(gpa, out, found.value, target, depth + 1);
                }
                try out.append(gpa, '}');
            },
            tag_array_type => try self.formatArray(gpa, out, value, target, depth),
            tag_pointer_type => try self.formatPointer(gpa, out, value, index, target),
            tag_enumeration_type => {
                const number = self.readScalar(value, target) catch return out.appendSlice(gpa, "<unreadable>");
                try self.formatEnum(gpa, out, index, number);
            },
            tag_base_type => try self.formatBase(gpa, out, value, die, target),
            else => try out.appendSlice(gpa, "<unsupported>"),
        }
    }

    fn formatBase(self: Program, gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: Value, die: Die, target: Target) std.mem.Allocator.Error!void {
        const raw = self.readScalar(value, target) catch |err| {
            return out.appendSlice(gpa, if (err == error.UnsupportedType) "<unsupported>" else "<unreadable>");
        };
        const bits: u32 = if (value.bit_size != 0) value.bit_size else self.sizeOf(value.type_die) * 16;
        switch (die.encoding) {
            ate_boolean => try out.appendSlice(gpa, if (raw != 0) "true" else "false"),
            ate_float => switch (self.sizeOf(value.type_die)) {
                2 => try out.print(gpa, "{d}", .{@as(f32, @bitCast(@as(u32, @intCast(raw))))}),
                4 => try out.print(gpa, "{d}", .{@as(f64, @bitCast(raw))}),
                else => try out.print(gpa, "0x{x}", .{raw}),
            },
            ate_signed, ate_signed_char => {
                const shift: u6 = @intCast(64 - bits);
                const number = @as(i64, @bitCast(raw << shift)) >> shift;
                try out.print(gpa, "{d}", .{number});
                if (die.encoding == ate_signed_char and number >= 32 and number < 127) try out.print(gpa, " '{c}'", .{@as(u8, @intCast(number))});
            },
            ate_unsigned_char, ate_unsigned => {
                try out.print(gpa, "{d}", .{raw});
                if (die.encoding == ate_unsigned_char and raw >= 32 and raw < 127) try out.print(gpa, " '{c}'", .{@as(u8, @intCast(raw))});
            },
            else => try out.print(gpa, "0x{x}", .{raw}),
        }
    }

    fn formatEnum(self: Program, gpa: std.mem.Allocator, out: *std.ArrayList(u8), enum_die: u32, raw: u64) std.mem.Allocator.Error!void {
        const bits: u32 = self.sizeOf(enum_die) * 16;
        const mask: u64 = if (bits >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(bits)) - 1;
        var child = self.dies[enum_die].first_child;
        while (child != none) : (child = self.dies[child].next_sibling) {
            const die = self.dies[child];
            if (die.tag != tag_enumerator) continue;
            if (@as(u64, @bitCast(die.const_value orelse continue)) & mask == raw) {
                return out.appendSlice(gpa, die.name orelse "?");
            }
        }
        try out.print(gpa, "{d}", .{raw});
    }

    fn formatPointer(self: Program, gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: Value, pointer: u32, target: Target) std.mem.Allocator.Error!void {
        const address = self.readScalar(value, target) catch return out.appendSlice(gpa, "<unreadable>");
        try out.print(gpa, "0x{x}", .{address});
        const pointee = self.stripped(self.typeOf(pointer)) orelse return;
        if (address == 0 or !self.isCharacter(pointee)) return;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        var terminated = false;
        for (0..max_string_length) |offset| {
            const word = target.read_word(target.context, @intCast(address + offset)) orelse break;
            if (word == 0) {
                terminated = true;
                break;
            }
            try text.append(gpa, @truncate(word));
        }
        if (text.items.len == 0 and !terminated) return;
        try out.appendSlice(gpa, " ");
        try appendQuoted(gpa, out, text.items, !terminated);
    }

    fn isCharacter(self: Program, type_die: ?u32) bool {
        const index = self.stripped(type_die) orelse return false;
        const die = self.dies[index];
        return die.tag == tag_base_type and (die.encoding == ate_signed_char or die.encoding == ate_unsigned_char);
    }

    fn formatArray(self: Program, gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: Value, target: Target, depth: u32) std.mem.Allocator.Error!void {
        const index = self.stripped(value.type_die).?;
        const count = self.elementCount(value);
        const last_dimension = value.dim + 1 >= self.dimensionTotal(index);
        if (last_dimension and self.isCharacter(self.typeOf(index))) {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            for (0..count) |element_index| {
                const item = self.element(value, element_index) catch break;
                const word = self.readScalar(item, target) catch break;
                if (word == 0) break;
                try text.append(gpa, @truncate(word));
            }
            return appendQuoted(gpa, out, text.items, false);
        }
        if (depth > 8) return out.appendSlice(gpa, "{...}");
        try out.append(gpa, '{');
        for (0..@min(count, max_array_elements)) |element_index| {
            if (element_index != 0) try out.appendSlice(gpa, ", ");
            const item = self.element(value, element_index) catch {
                try out.appendSlice(gpa, "<unsupported>");
                continue;
            };
            try self.formatValue(gpa, out, item, target, depth + 1);
        }
        if (count > max_array_elements) try out.appendSlice(gpa, ", ...");
        try out.append(gpa, '}');
    }
};


fn appendQuoted(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, truncated: bool) std.mem.Allocator.Error!void {
    try out.append(gpa, '"');
    for (text) |character| {
        switch (character) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            32...33, 35...91, 93...126 => try out.append(gpa, character),
            else => try out.print(gpa, "\\x{x:0>2}", .{character}),
        }
    }
    try out.append(gpa, '"');
    if (truncated) try out.appendSlice(gpa, "...");
}

fn offsetPlace(place: Place, words: u32) EvalError!Place {
    switch (place) {
        .memory => |address| return .{ .memory = address +% words },
        else => return if (words == 0) place else error.UnsupportedOperation,
    }
}

fn readLong(target: Target, address: u32) EvalError!u32 {
    const low = target.read_word(target.context, address) orelse return error.Unreadable;
    const high = target.read_word(target.context, address +% 1) orelse return error.Unreadable;
    return @as(u32, high) << 16 | low;
}

fn push(stack: *[32]i64, depth: *usize, item: i64) EvalError!void {
    if (depth.* == stack.len) return error.BadExpression;
    stack[depth.*] = item;
    depth.* += 1;
}

fn pop(stack: *[32]i64, depth: *usize) EvalError!i64 {
    if (depth.* == 0) return error.BadExpression;
    depth.* -= 1;
    return stack[depth.*];
}

// ---- Parsing ----

const Value_ = union(enum) {
    number: u64,
    text: []const u8,
    block: []const u8,
    reference: Ref,
};

const Builder = struct {
    gpa: std.mem.Allocator,
    dies: std.ArrayList(Die) = .empty,
    units: std.ArrayList(Unit) = .empty,
    key_index: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    signature_index: std.AutoHashMapUnmanaged(u64, u32) = .empty,

    fn deinit(self: *Builder) void {
        self.dies.deinit(self.gpa);
        self.units.deinit(self.gpa);
        self.key_index.deinit(self.gpa);
        self.signature_index.deinit(self.gpa);
    }

    fn parseSection(self: *Builder, arena: *std.heap.ArenaAllocator, sections: Program.Sections, section: []const u8, section_id: u64) ParseError!void {
        var reader: Reader = .{ .bytes = section, .pos = 0 };
        while (reader.pos < section.len) {
            _ = arena.reset(.retain_capacity);
            try self.parseUnit(arena.allocator(), sections, &reader, section_id);
        }
    }

    fn parseUnit(self: *Builder, arena: std.mem.Allocator, sections: Program.Sections, reader: *Reader, section_id: u64) ParseError!void {
        const unit_start = reader.pos;
        const unit_length = try reader.u32le();
        if (unit_length == 0xffff_ffff) return error.Unsupported64BitFormat;
        if (unit_length > reader.bytes.len - reader.pos) return error.Truncated;
        const unit_end = reader.pos + unit_length;
        var unit: Reader = .{ .bytes = reader.bytes[0..unit_end], .pos = reader.pos };
        defer reader.pos = unit_end;

        const version = try unit.u16le();
        if (version < 2 or version > 4) return error.UnsupportedVersion;
        const abbrev_offset = try unit.u32le();
        const address_size = try unit.byte();
        var signature: u64 = 0;
        var type_offset: u32 = 0;
        if (section_id == 1) {
            signature = try readNumber(&unit, 8);
            type_offset = try unit.u32le();
        }
        const table = try info.parseAbbrevs(arena, sections.abbrev, abbrev_offset);

        const unit_index: u32 = @intCast(self.units.items.len);
        try self.units.append(self.gpa, .{});
        var parent: u32 = none;
        while (unit.pos < unit_end) {
            const die_offset = unit.pos;
            const code = try unit.uleb();
            if (code == 0) {
                if (parent != none) parent = self.dies.items[parent].parent;
                continue;
            }
            const abbrev = table.get(code) orelse return error.BadAbbrev;
            var die: Die = .{ .tag = @intCast(abbrev.tag), .parent = parent, .unit = unit_index };
            var high_is_address = false;
            for (abbrev.attributes) |attribute| {
                const form_value = try readForm(&unit, attribute.form, address_size, sections.str, unit_start, section_id);
                applyAttribute(&die, attribute, form_value, &high_is_address);
            }
            if (die.high_pc != null and !high_is_address) die.high_pc = (die.low_pc orelse 0) + die.high_pc.?;

            const index: u32 = @intCast(self.dies.items.len);
            if (die.tag == tag_compile_unit) self.units.items[unit_index].base_address = die.low_pc orelse 0;
            try self.dies.append(self.gpa, die);
            try self.key_index.put(self.gpa, section_id << 32 | die_offset, index);
            if (section_id == 1 and die_offset == unit_start + type_offset) try self.signature_index.put(self.gpa, signature, index);
            if (parent != none) {
                const owner = &self.dies.items[parent];
                if (owner.last_child != none) self.dies.items[owner.last_child].next_sibling = index else owner.first_child = index;
                self.dies.items[parent].last_child = index;
            }
            if (abbrev.has_children) parent = index;
        }
    }
};

fn applyAttribute(die: *Die, attribute: info.Attribute, form_value: Value_, high_is_address: *bool) void {
    const number: ?u64 = if (form_value == .number) form_value.number else null;
    switch (attribute.name) {
        at_name => if (form_value == .text) {
            die.name = form_value.text;
        },
        at_type => if (form_value == .reference) {
            die.type_ref = form_value.reference;
        },
        at_byte_size => if (number) |n| {
            die.byte_size = @truncate(n);
        },
        at_bit_size => if (number) |n| {
            die.bit_size = @truncate(n);
        },
        at_bit_offset => if (number) |n| {
            die.bit_offset = @truncate(n);
        },
        at_data_bit_offset => if (number) |n| {
            die.data_bit_offset = @truncate(n);
        },
        at_encoding => if (number) |n| {
            die.encoding = @truncate(n);
        },
        at_low_pc => if (number) |n| {
            die.low_pc = @truncate(n);
        },
        at_high_pc => if (number) |n| {
            die.high_pc = @truncate(n);
            high_is_address.* = attribute.form == form_addr;
        },
        at_const_value => if (number) |n| {
            die.const_value = @bitCast(n);
        },
        at_lower_bound => if (number) |n| {
            die.lower_bound = @bitCast(n);
        },
        at_upper_bound => if (number) |n| {
            // An unsigned data form of 0xffff and the like means "unbounded".
            die.upper_bound = @bitCast(n);
        },
        at_count => if (number) |n| {
            die.count = @bitCast(n);
        },
        at_external => die.external = number != null and number.? != 0,
        at_declaration => die.declaration = number != null and number.? != 0,
        at_data_member_location => switch (form_value) {
            .number => |n| die.member_offset = @truncate(n),
            .block => |block| {
                var reader: Reader = .{ .bytes = block, .pos = 0 };
                const op = reader.byte() catch return;
                if (op == 0x23) die.member_offset = @truncate(reader.uleb() catch return);
            },
            else => {},
        },
        at_location, at_frame_base => {
            const location: Location = switch (form_value) {
                .block => |block| .{ .expression = block },
                .number => |n| if (attribute.form == form_sec_offset or attribute.form == form_data4) .{ .list = @truncate(n) } else .none,
                else => .none,
            };
            if (attribute.name == at_location) die.location = location else die.frame_base = location;
        },
        else => {},
    }
}

fn readNumber(reader: *Reader, size: usize) ParseError!u64 {
    const bytes = try reader.take(size);
    var result: u64 = 0;
    for (bytes, 0..) |byte, index| result |= @as(u64, byte) << @as(u6, @intCast(index * 8));
    return result;
}

fn readForm(reader: *Reader, form: u64, address_size: u8, str: []const u8, unit_start: usize, section_id: u64) ParseError!Value_ {
    switch (form) {
        0x01 => return .{ .number = try readNumber(reader, address_size) }, // addr
        0x03 => return .{ .block = try reader.take(try reader.u16le()) }, // block2
        0x04 => return .{ .block = try reader.take(try reader.u32le()) }, // block4
        0x05 => return .{ .number = try readNumber(reader, 2) }, // data2
        0x06 => return .{ .number = try readNumber(reader, 4) }, // data4
        0x07 => return .{ .number = try readNumber(reader, 8) }, // data8
        0x08 => return .{ .text = try reader.cstring() }, // string
        0x09, 0x18 => return .{ .block = try reader.take(@intCast(try reader.uleb())) }, // block, exprloc
        0x0a => return .{ .block = try reader.take(try reader.byte()) }, // block1
        0x0b, 0x0c => return .{ .number = try readNumber(reader, 1) }, // data1, flag
        0x0d => return .{ .number = @bitCast(try reader.sleb()) }, // sdata
        0x0e => { // strp
            const offset = try reader.u32le();
            if (offset >= str.len) return error.BadReference;
            return .{ .text = std.mem.sliceTo(str[offset..], 0) };
        },
        0x0f => return .{ .number = try reader.uleb() }, // udata
        0x10 => return .{ .reference = .{ .key = try readNumber(reader, 4) } }, // ref_addr
        0x11 => return .{ .reference = .{ .key = section_id << 32 | (unit_start + try readNumber(reader, 1)) } },
        0x12 => return .{ .reference = .{ .key = section_id << 32 | (unit_start + try readNumber(reader, 2)) } },
        0x13 => return .{ .reference = .{ .key = section_id << 32 | (unit_start + try readNumber(reader, 4)) } },
        0x14 => return .{ .reference = .{ .key = section_id << 32 | (unit_start + try readNumber(reader, 8)) } },
        0x15 => return .{ .reference = .{ .key = section_id << 32 | (unit_start + try reader.uleb()) } },
        0x16 => return readForm(reader, try reader.uleb(), address_size, str, unit_start, section_id), // indirect
        0x17 => return .{ .number = try readNumber(reader, 4) }, // sec_offset
        0x19 => return .{ .number = 1 }, // flag_present
        0x20 => return .{ .reference = .{ .signature = try readNumber(reader, 8) } }, // ref_sig8
        else => return error.UnsupportedForm,
    }
}

// ---- Tests ----

const testing = std.testing;
const loader = @import("../../loader.zig");
const memory = @import("../../memory.zig");
const cfi = @import("cfi.zig");
const Cpu = @import("../../cpu.zig").Cpu;
const test_device = &@import("../../device/root.zig").f28p65x;

const sp_register = 20;

const TestTarget = struct {
    mem: *memory.Memory,
    cpu: *const Cpu,

    fn readWord(context: *anyopaque, address: u32) ?u16 {
        const self: *TestTarget = @ptrCast(@alignCast(context));
        return self.mem.read16(@intCast(address)) catch null;
    }

    fn readRegister(context: *anyopaque, register: u16) ?u32 {
        const self: *TestTarget = @ptrCast(@alignCast(context));
        return switch (register) {
            0 => self.cpu.acc,
            sp_register => self.cpu.sp,
            else => null,
        };
    }

    fn target(self: *TestTarget, pc: u32, cfa: u32) Target {
        return .{ .context = self, .read_word = readWord, .read_register = readRegister, .pc = pc, .cfa = cfa };
    }
};

fn render(gpa: std.mem.Allocator, program: Program, value: Value, target: Target) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try program.format(gpa, &out, value, target);
    return out.toOwnedSlice(gpa);
}

fn expectRendered(program: Program, value: Value, target: Target, expected: []const u8) !void {
    const text = try render(testing.allocator, program, value, target);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "int_math: globals read back initialised data, arrays and structs expand" {
    const gpa = testing.allocator;
    var image = try elf.Elf.parse(gpa, @embedFile("int_math_elf"));
    defer image.deinit(gpa);
    var mem = try memory.Memory.init(gpa, test_device.regions);
    defer mem.deinit(gpa);
    var program = try Program.fromElf(gpa, &image);
    defer program.deinit(gpa);

    var symbols = try info.Symbols.fromElf(gpa, &image);
    defer symbols.deinit(gpa);
    var cpu = Cpu.init(&mem, try loader.load(&mem, &image));
    // Initialised data is copied by the start-up code, before `main`.
    const main = symbols.findByName("main") orelse return error.MissingFunction;
    try testing.expectEqual(.none, try cpu.runUntil(@intCast(main.low_pc), 100_000_000));
    var probe: TestTarget = .{ .mem = &mem, .cpu = &cpu };
    const target = probe.target(0, 0);

    const in_x = program.findGlobal("in_x") orelse return error.MissingVariable;
    const place = try program.locate(in_x.die, target);
    try testing.expectEqual(image.findSymbol("in_x").?.value, place.memory);
    try testing.expectEqual(@as(usize, 6), program.elementCount(try program.valueOf(in_x.die, target)));
    try expectRendered(program, try program.valueOf(in_x.die, target), target, "{120, -45, 3001, -32768, 77, 9}");

    try expectRendered(program, try program.valueOf(program.findGlobal("in_l").?.die, target), target, "1193046");
    try expectRendered(program, try program.valueOf(program.findGlobal("in_u").?.die, target), target, "48879");
    try expectRendered(program, try program.valueOf(program.findGlobal("div_lla").?.die, target), target, "-1000000000007");
    try expectRendered(program, try program.valueOf(program.findGlobal("div_ulla").?.die, target), target, "18446744073709551601");

    const results = try program.valueOf(program.findGlobal("int_results").?.die, target);
    try testing.expectEqual(@as(usize, 4), program.memberCount(results));
    const value_member = try program.member(results, 0);
    try testing.expectEqualStrings("value", value_member.name);
    try testing.expect(program.elementCount(value_member.value) > 8);
    try testing.expectEqual(@as(usize, 2), program.sizeOf(program.typeOf(program.findGlobal("in_l").?.die)));
    const done_member = try program.member(results, 3);
    try testing.expectEqualStrings("done", done_member.name);
    try testing.expectEqual(@as(u32, @intCast(program.sizeOf(results.type_die))), @as(u32, @intCast(try offsetWords(results, done_member.value) + 2)));
    try expectRendered(program, done_member.value, target, "0");

    var name: std.ArrayList(u8) = .empty;
    defer name.deinit(gpa);
    try program.typeName(gpa, &name, program.typeOf(in_x.die));
    try testing.expectEqualStrings("volatile int16_t [6]", name.items);
}

fn offsetWords(parent: Value, child: Value) !u32 {
    return child.place.memory - parent.place.memory;
}

test "led_blink: parameters and locals of a running function" {
    const gpa = testing.allocator;
    var image = try elf.Elf.parse(gpa, @embedFile("led_blink_elf"));
    defer image.deinit(gpa);
    var mem = try memory.Memory.init(gpa, test_device.regions);
    defer mem.deinit(gpa);
    var program = try Program.fromElf(gpa, &image);
    defer program.deinit(gpa);
    var symbols = try info.Symbols.fromElf(gpa, &image);
    defer symbols.deinit(gpa);
    var frame_info = try cfi.Cfi.fromElf(gpa, &image);
    defer frame_info.deinit(gpa);

    var cpu = Cpu.init(&mem, try loader.load(&mem, &image));
    const set_clock = symbols.findByName("SysCtl_setClock") orelse return error.MissingFunction;
    var probe: TestTarget = .{ .mem = &mem, .cpu = &cpu };

    // At entry the argument is still in ACC.
    try testing.expectEqual(.none, try cpu.runUntil(@intCast(set_clock.low_pc), 10_000_000));
    const argument = cpu.acc;
    {
        const variables = try program.variablesAt(gpa, cpu.pc);
        defer gpa.free(variables);
        var found = false;
        for (variables) |variable| {
            if (variable.kind != .parameter or !std.mem.eql(u8, variable.name, "config")) continue;
            const target = probe.target(cpu.pc, cpu.sp);
            try testing.expectEqual(Place{ .register = 0 }, try program.locate(variable.die, target));
            const expected = try std.fmt.allocPrint(gpa, "{d}", .{argument});
            defer gpa.free(expected);
            try expectRendered(program, try program.valueOf(variable.die, target), target, expected);
            found = true;
        }
        try testing.expect(found);
    }

    // Past the prologue and the spill of the argument.
    try testing.expectEqual(.none, try cpu.runUntil(@intCast(set_clock.low_pc + 2), 10_000_000));
    const row = (try frame_info.rowAt(cpu.pc)) orelse return error.MissingFrameInfo;
    const target = probe.target(cpu.pc, @intCast(@as(i64, cpu.sp) + row.cfa_offset));
    const variables = try program.variablesAt(gpa, cpu.pc);
    defer gpa.free(variables);
    var names: [8][]const u8 = undefined;
    var local_count: usize = 0;
    var checked = false;
    for (variables) |variable| {
        if (variable.kind != .local) continue;
        if (local_count < names.len) names[local_count] = variable.name;
        local_count += 1;
        if (!std.mem.eql(u8, variable.name, "config")) continue;
        try testing.expectEqual(Place{ .memory = cpu.sp - 6 }, try program.locate(variable.die, target));
        const expected = try std.fmt.allocPrint(gpa, "{d}", .{argument});
        defer gpa.free(expected);
        try expectRendered(program, try program.valueOf(variable.die, target), target, expected);
        checked = true;
    }
    try testing.expect(checked);
    try testing.expect(local_count >= 5);
    try testing.expectEqualStrings("config", names[0]);
    try testing.expectEqualStrings("oscSource", names[1]);
}

test "timer_isr: globals are found and an enum type signature resolves" {
    const gpa = testing.allocator;
    var image = try elf.Elf.parse(gpa, @embedFile("timer_isr_elf"));
    defer image.deinit(gpa);
    var program = try Program.fromElf(gpa, &image);
    defer program.deinit(gpa);

    const found = try program.globals(gpa);
    defer gpa.free(found);
    var names: usize = 0;
    for (found) |variable| {
        if (std.mem.eql(u8, variable.name, "millis") or std.mem.eql(u8, variable.name, "use_idle") or std.mem.eql(u8, variable.name, "timer0_count")) names += 1;
    }
    try testing.expectEqual(@as(usize, 3), names);

    // `CPUTimer_EmulationMode`: typedef in a type unit onto an enum in another.
    for (program.dies, 0..) |die, index| {
        if (die.tag != tag_typedef or die.name == null) continue;
        if (!std.mem.eql(u8, die.name.?, "CPUTimer_EmulationMode")) continue;
        const enum_die = program.stripped(@intCast(index)) orelse return error.UnresolvedType;
        try testing.expectEqual(@as(u16, tag_enumeration_type), program.dies[enum_die].tag);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try program.formatEnum(gpa, &out, enum_die, 0x0400);
        try testing.expectEqualStrings("CPUTIMER_EMULATIONMODE_STOPATZERO", out.items);
        return;
    }
    return error.MissingType;
}

test "rejects truncated sections" {
    const gpa = testing.allocator;
    const truncated = [_]u8{ 0xff, 0, 0, 0, 4, 0 };
    try testing.expectError(error.Truncated, Program.parse(gpa, .{ .info = &truncated, .abbrev = &.{0} }));
}
