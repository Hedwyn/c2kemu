//! TOML reader for board files.
//!
//! Board files are hand-written TOML. This reader covers what they need: tables
//! (`[a.b]`), arrays of tables (`[[a]]`), dotted keys, basic and literal
//! strings, integers (decimal, hex, octal, binary, `_` separators), floats
//! (decimal point and/or exponent), booleans, arrays and inline tables.
//! Multi-line strings, `inf`/`nan` and dates are rejected as unsupported.
//!
//! Every entry keeps its line and whether it was read (`Table.get`): what a
//! consumer never read is an unknown key, reported by `Fields.finish`. Errors
//! are described in a `Diagnostic`.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{InvalidInput} || Allocator.Error;

/// Description of the first error met, with its line.
pub const Diagnostic = struct {
    /// 1-based, 0 when the error is not tied to a line.
    line: u32 = 0,
    buffer: [512]u8 = undefined,
    message: []const u8 = "",

    pub fn fail(self: *Diagnostic, line: u32, comptime fmt: []const u8, args: anytype) error{InvalidInput} {
        self.line = line;
        self.message = std.fmt.bufPrint(&self.buffer, fmt, args) catch blk: {
            const ellipsis = "...";
            @memcpy(self.buffer[self.buffer.len - ellipsis.len ..], ellipsis);
            break :blk &self.buffer;
        };
        return error.InvalidInput;
    }

    /// `line <n>: <message>`, or the message alone.
    pub fn format(self: *const Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.line != 0) try writer.print("line {d}: ", .{self.line});
        try writer.writeAll(self.message);
    }
};

pub const Value = union(enum) {
    string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
    array: *Array,
    table: *Table,

    pub fn typeName(self: Value) []const u8 {
        return switch (self) {
            .string => "a string",
            .integer => "an integer",
            .float => "a float",
            .boolean => "a boolean",
            .array => "an array",
            .table => "a table",
        };
    }
};

pub const Array = struct {
    items: std.ArrayList(Value) = .empty,
    /// Built by `[[header]]` sections, which append to it. Other arrays are
    /// complete once parsed.
    of_tables: bool = false,
};

pub const Entry = struct {
    key: []const u8,
    value: Value,
    /// Line of the key, or of the header defining the table.
    line: u32,
    /// Read through `Table.get`.
    used: bool = false,
};

pub const Table = struct {
    entries: std.ArrayList(Entry) = .empty,
    /// Line of the header, of the inline table, or of the first key creating it.
    line: u32,
    origin: Origin,

    pub const Origin = enum {
        /// `[header]`, `[[header]]` element, or the root table.
        header,
        /// Parent of a header (`a` for `[a.b]`), until its own header shows up.
        implicit,
        /// Created by a dotted key (`a.b = 1`).
        dotted,
        /// `{ ... }`: complete once parsed.
        inline_table,
    };

    pub fn find(self: *Table, key: []const u8) ?*Entry {
        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry;
        }
        return null;
    }

    /// Entry at `key`, marked as read.
    pub fn get(self: *Table, key: []const u8) ?*Entry {
        const entry = self.find(key) orelse return null;
        entry.used = true;
        return entry;
    }

    pub fn firstUnused(self: *const Table) ?*const Entry {
        for (self.entries.items) |*entry| {
            if (!entry.used) return entry;
        }
        return null;
    }
};

/// Typed access to the entries of a table, reporting type mismatches and
/// unknown keys in a `Diagnostic`.
pub const Fields = struct {
    table: *Table,
    diag: *Diagnostic,
    /// Prefix of messages, naming the table (e.g. `participant`).
    context: []const u8,

    pub fn string(self: Fields, key: []const u8) error{InvalidInput}!?[]const u8 {
        const entry = self.table.get(key) orelse return null;
        return switch (entry.value) {
            .string => |text| text,
            else => self.mismatch(entry, "a string"),
        };
    }

    pub fn integer(self: Fields, key: []const u8) error{InvalidInput}!?i64 {
        const entry = self.table.get(key) orelse return null;
        return switch (entry.value) {
            .integer => |number| number,
            else => self.mismatch(entry, "an integer"),
        };
    }

    /// An integer or a float, as a float.
    pub fn real(self: Fields, key: []const u8) error{InvalidInput}!?f64 {
        const entry = self.table.get(key) orelse return null;
        return switch (entry.value) {
            .integer => |count| @floatFromInt(count),
            .float => |amount| amount,
            else => self.mismatch(entry, "a number"),
        };
    }

    pub fn boolean(self: Fields, key: []const u8) error{InvalidInput}!?bool {
        const entry = self.table.get(key) orelse return null;
        return switch (entry.value) {
            .boolean => |flag| flag,
            else => self.mismatch(entry, "a boolean"),
        };
    }

    pub fn subTable(self: Fields, key: []const u8) error{InvalidInput}!?*Table {
        const entry = self.table.get(key) orelse return null;
        return switch (entry.value) {
            .table => |sub| sub,
            else => self.mismatch(entry, "a table"),
        };
    }

    /// Elements of an array of tables (`[[key]]`, or an array of inline tables).
    pub fn tables(self: Fields, key: []const u8) error{InvalidInput}![]const Value {
        const entry = self.table.get(key) orelse return &.{};
        const array = switch (entry.value) {
            .array => |array| array,
            else => return self.mismatch(entry, "an array of tables"),
        };
        for (array.items.items) |item| {
            if (item != .table) return self.mismatch(entry, "an array of tables");
        }
        return array.items.items;
    }

    /// Fails on the first entry never read.
    pub fn finish(self: Fields) error{InvalidInput}!void {
        const entry = self.table.firstUnused() orelse return;
        return self.diag.fail(entry.line, "{s}: unknown key '{s}'", .{ self.context, entry.key });
    }

    fn mismatch(self: Fields, entry: *const Entry, expected: []const u8) error{InvalidInput} {
        return self.diag.fail(entry.line, "{s}.{s}: expected {s}, got {s}", .{
            self.context,
            entry.key,
            expected,
            entry.value.typeName(),
        });
    }
};

/// Parses `source` into its root table, allocated in `arena` (strings may
/// point into `source`).
pub fn parse(arena: Allocator, source: []const u8, diag: *Diagnostic) Error!*Table {
    var parser: Parser = .{ .arena = arena, .source = source, .diag = diag };
    return parser.document();
}

const Parser = struct {
    arena: Allocator,
    source: []const u8,
    diag: *Diagnostic,
    pos: usize = 0,
    line: u32 = 1,

    fn document(self: *Parser) Error!*Table {
        const root = try self.newTable(.header);
        var current = root;
        while (true) {
            self.skipBlank();
            const char = self.peek() orelse break;
            if (char == '[') {
                current = try self.header(root);
            } else {
                try self.keyValue(current);
            }
            try self.lineEnd();
        }
        return root;
    }

    fn header(self: *Parser, root: *Table) Error!*Table {
        const line = self.line;
        self.pos += 1;
        const is_array = self.peek() == '[';
        if (is_array) self.pos += 1;
        self.skipSpaces();
        const path = try self.key();
        self.skipSpaces();
        if (!self.consume(']') or (is_array and !self.consume(']'))) {
            return self.fail("expected '{s}' closing the header", .{if (is_array) "]]" else "]"});
        }
        var table = root;
        for (path[0 .. path.len - 1]) |part| table = try self.descend(table, part, .implicit, line);
        const last = path[path.len - 1];
        if (is_array) {
            const items = if (table.find(last)) |entry| switch (entry.value) {
                .array => |existing| if (existing.of_tables) existing else return self.fail("'{s}' is a static array, not an array of tables", .{last}),
                else => return self.fail("'{s}' is already defined at line {d}", .{ last, entry.line }),
            } else blk: {
                const created = try self.arena.create(Array);
                created.* = .{ .of_tables = true };
                try table.entries.append(self.arena, .{ .key = last, .value = .{ .array = created }, .line = line });
                break :blk created;
            };
            const element = try self.newTable(.header);
            element.line = line;
            try items.items.append(self.arena, .{ .table = element });
            return element;
        }
        if (table.find(last)) |entry| {
            if (entry.value == .table and entry.value.table.origin == .implicit) {
                entry.value.table.origin = .header;
                entry.value.table.line = line;
                entry.line = line;
                return entry.value.table;
            }
            return self.fail("'{s}' is already defined at line {d}", .{ last, entry.line });
        }
        const created = try self.newTable(.header);
        created.line = line;
        try table.entries.append(self.arena, .{ .key = last, .value = .{ .table = created }, .line = line });
        return created;
    }

    /// Table at `key` in `table`, created with `origin` when missing. The last
    /// element of an array of tables stands for the array.
    fn descend(self: *Parser, table: *Table, key_part: []const u8, origin: Table.Origin, line: u32) Error!*Table {
        if (table.find(key_part)) |entry| {
            switch (entry.value) {
                .table => |sub| {
                    if (sub.origin == .inline_table) return self.fail("inline table '{s}' cannot be extended", .{key_part});
                    return sub;
                },
                .array => |items| if (items.of_tables) return items.items.items[items.items.items.len - 1].table,
                else => {},
            }
            return self.fail("'{s}' is already defined at line {d}", .{ key_part, entry.line });
        }
        const created = try self.newTable(origin);
        created.line = line;
        try table.entries.append(self.arena, .{ .key = key_part, .value = .{ .table = created }, .line = line });
        return created;
    }

    fn keyValue(self: *Parser, table: *Table) Error!void {
        const line = self.line;
        const path = try self.key();
        self.skipSpaces();
        if (!self.consume('=')) return self.fail("expected '=' after the key", .{});
        self.skipSpaces();
        var target = table;
        for (path[0 .. path.len - 1]) |part| target = try self.descend(target, part, .dotted, line);
        const last = path[path.len - 1];
        if (target.find(last)) |entry| return self.fail("'{s}' is already defined at line {d}", .{ last, entry.line });
        const parsed = try self.value();
        try target.entries.append(self.arena, .{ .key = last, .value = parsed, .line = line });
    }

    /// Dotted key, one element per part.
    fn key(self: *Parser) Error![]const []const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        while (true) {
            const char = self.peek() orelse return self.fail("expected a key", .{});
            const part = switch (char) {
                '"' => try self.basicString(),
                '\'' => try self.literalString(),
                else => blk: {
                    const start = self.pos;
                    while (self.peek()) |c| : (self.pos += 1) {
                        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) break;
                    }
                    if (self.pos == start) return self.fail("expected a key, got '{c}'", .{char});
                    break :blk self.source[start..self.pos];
                },
            };
            try parts.append(self.arena, part);
            self.skipSpaces();
            if (!self.consume('.')) break;
            self.skipSpaces();
        }
        return parts.items;
    }

    fn value(self: *Parser) Error!Value {
        const char = self.peek() orelse return self.fail("expected a value", .{});
        return switch (char) {
            '"' => .{ .string = try self.basicString() },
            '\'' => .{ .string = try self.literalString() },
            '[' => .{ .array = try self.arrayValue() },
            '{' => .{ .table = try self.inlineTable() },
            else => self.scalar(),
        };
    }

    /// Integer, float or boolean.
    fn scalar(self: *Parser) Error!Value {
        const start = self.pos;
        while (self.peek()) |c| : (self.pos += 1) {
            if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '+' or c == '-' or c == '.' or c == ':')) break;
        }
        const token = self.source[start..self.pos];
        if (token.len == 0) return self.fail("expected a value, got '{c}'", .{self.source[start]});
        if (std.mem.eql(u8, token, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, token, "false")) return .{ .boolean = false };
        const unsigned = if (token[0] == '+' or token[0] == '-') token[1..] else token;
        const prefixed = unsigned.len > 2 and unsigned[0] == '0' and std.ascii.isAlphabetic(unsigned[1]);
        const unsupported = std.mem.indexOfScalar(u8, token, ':') != null or
            std.mem.endsWith(u8, unsigned, "inf") or std.mem.endsWith(u8, unsigned, "nan");
        if (unsupported) return self.fail("'{s}': dates, inf and nan are not supported", .{token});
        const fractional = std.mem.indexOfScalar(u8, token, '.') != null;
        if (fractional or (!prefixed and std.mem.indexOfAny(u8, unsigned, "eE") != null)) {
            if (fractional) {
                const dot = std.mem.indexOfScalar(u8, token, '.').?;
                if (dot == 0 or dot + 1 == token.len or !std.ascii.isDigit(token[dot - 1]) or !std.ascii.isDigit(token[dot + 1]))
                    return self.fail("invalid value '{s}'", .{token});
            }
            const amount = std.fmt.parseFloat(f64, token) catch return self.fail("invalid value '{s}'", .{token});
            return .{ .float = amount };
        }
        if (!prefixed and unsigned.len > 1 and unsigned[0] == '0') return self.fail("'{s}': leading zeros are not allowed", .{token});
        if (prefixed and unsigned.ptr != token.ptr) return self.fail("'{s}': sign not allowed with a base prefix", .{token});
        const number = std.fmt.parseInt(i64, token, 0) catch return self.fail("invalid value '{s}'", .{token});
        return .{ .integer = number };
    }

    fn arrayValue(self: *Parser) Error!*Array {
        self.pos += 1;
        const items = try self.arena.create(Array);
        items.* = .{};
        while (true) {
            self.skipBlank();
            if (self.consume(']')) return items;
            try items.items.append(self.arena, try self.value());
            self.skipBlank();
            if (self.consume(']')) return items;
            if (!self.consume(',')) return self.fail("expected ',' or ']' in the array", .{});
        }
    }

    fn inlineTable(self: *Parser) Error!*Table {
        self.pos += 1;
        const table = try self.newTable(.dotted);
        self.skipSpaces();
        if (!self.consume('}')) {
            while (true) {
                self.skipSpaces();
                try self.keyValue(table);
                self.skipSpaces();
                if (self.consume('}')) break;
                if (!self.consume(',')) return self.fail("expected ',' or '}}' in the inline table", .{});
            }
        }
        sealInline(table);
        return table;
    }

    /// Marks an inline table, and the tables its dotted keys created, as
    /// complete.
    fn sealInline(table: *Table) void {
        table.origin = .inline_table;
        for (table.entries.items) |entry| {
            if (entry.value == .table and entry.value.table.origin == .dotted) sealInline(entry.value.table);
        }
    }

    fn basicString(self: *Parser) Error![]const u8 {
        if (std.mem.startsWith(u8, self.source[self.pos..], "\"\"\"")) return self.fail("multi-line strings are not supported", .{});
        self.pos += 1;
        var text: std.ArrayList(u8) = .empty;
        while (true) {
            const char = self.peek() orelse return self.fail("unterminated string", .{});
            self.pos += 1;
            switch (char) {
                '"' => return text.items,
                '\n' => return self.fail("unterminated string", .{}),
                '\\' => {
                    const escape = self.peek() orelse return self.fail("unterminated string", .{});
                    self.pos += 1;
                    const decoded: u8 = switch (escape) {
                        '"' => '"',
                        '\\' => '\\',
                        'n' => '\n',
                        't' => '\t',
                        'r' => '\r',
                        'b' => 0x08,
                        'f' => 0x0C,
                        'e' => 0x1B,
                        'u', 'U' => {
                            const digits: usize = if (escape == 'u') 4 else 8;
                            if (self.pos + digits > self.source.len) return self.fail("invalid unicode escape", .{});
                            const hex = self.source[self.pos .. self.pos + digits];
                            self.pos += digits;
                            const code = std.fmt.parseUnsigned(u21, hex, 16) catch return self.fail("invalid unicode escape", .{});
                            var utf8: [4]u8 = undefined;
                            const len = std.unicode.utf8Encode(code, &utf8) catch return self.fail("invalid unicode escape", .{});
                            try text.appendSlice(self.arena, utf8[0..len]);
                            continue;
                        },
                        else => return self.fail("invalid escape '\\{c}'", .{escape}),
                    };
                    try text.append(self.arena, decoded);
                },
                else => try text.append(self.arena, char),
            }
        }
    }

    fn literalString(self: *Parser) Error![]const u8 {
        if (std.mem.startsWith(u8, self.source[self.pos..], "'''")) return self.fail("multi-line strings are not supported", .{});
        self.pos += 1;
        const start = self.pos;
        while (self.peek()) |char| : (self.pos += 1) {
            if (char == '\n') break;
            if (char == '\'') {
                self.pos += 1;
                return self.source[start .. self.pos - 1];
            }
        }
        return self.fail("unterminated string", .{});
    }

    fn newTable(self: *Parser, origin: Table.Origin) Allocator.Error!*Table {
        const table = try self.arena.create(Table);
        table.* = .{ .line = self.line, .origin = origin };
        return table;
    }

    fn peek(self: *const Parser) ?u8 {
        return if (self.pos < self.source.len) self.source[self.pos] else null;
    }

    fn consume(self: *Parser, char: u8) bool {
        if (self.peek() != char) return false;
        self.pos += 1;
        return true;
    }

    fn skipSpaces(self: *Parser) void {
        while (self.peek()) |char| : (self.pos += 1) {
            if (char != ' ' and char != '\t') break;
        }
    }

    fn skipComment(self: *Parser) void {
        if (self.peek() != '#') return;
        while (self.peek()) |char| : (self.pos += 1) {
            if (char == '\n') break;
        }
    }

    /// Spaces, comments and line breaks.
    fn skipBlank(self: *Parser) void {
        while (true) {
            self.skipSpaces();
            self.skipComment();
            _ = self.consume('\r');
            if (!self.consume('\n')) return;
            self.line += 1;
        }
    }

    /// End of a key/value pair or header: optional comment, then line break or
    /// end of input.
    fn lineEnd(self: *Parser) error{InvalidInput}!void {
        self.skipSpaces();
        self.skipComment();
        _ = self.consume('\r');
        if (self.peek() == null) return;
        if (!self.consume('\n')) return self.fail("expected a line break, got '{c}'", .{self.source[self.pos]});
        self.line += 1;
    }

    fn fail(self: *Parser, comptime fmt: []const u8, args: anytype) error{InvalidInput} {
        return self.diag.fail(self.line, fmt, args);
    }
};

const testing = std.testing;

fn parseTest(arena: Allocator, source: []const u8) !*Table {
    var diag: Diagnostic = .{};
    return parse(arena, source, &diag) catch |err| {
        std.debug.print("{f}\n", .{diag});
        return err;
    };
}

fn expectFailure(source: []const u8, line: u32, message: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidInput, parse(arena_state.allocator(), source, &diag));
    try testing.expectEqualStrings(message, diag.message);
    try testing.expectEqual(line, diag.line);
}

test "tables, arrays of tables, dotted keys, values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const root = try parseTest(arena_state.allocator(),
        \\# comment
        \\name = "a \"b\"\t\u00e9" # trailing comment
        \\path = 'C:\dir'
        \\
        \\[clock]
        \\hz = 25_000_000
        \\
        \\[[part]]
        \\address = 0x50
        \\flags = [ 1, -2, 0b11,
        \\  0o17, # inside
        \\]
        \\params = { size = 32768, file.name = "x.bin", wp = true }
        \\
        \\[[part]]
        \\sub.key = false
        \\[part.extra]
        \\n = +7
    );
    try testing.expectEqualStrings("a \"b\"\t\u{e9}", root.get("name").?.value.string);
    try testing.expectEqualStrings("C:\\dir", root.get("path").?.value.string);
    const clock = root.get("clock").?;
    try testing.expectEqual(5, clock.line);
    try testing.expectEqual(25_000_000, clock.value.table.get("hz").?.value.integer);

    const parts = root.get("part").?.value.array.items.items;
    try testing.expectEqual(2, parts.len);
    try testing.expectEqual(8, parts[0].table.line);
    try testing.expectEqual(0x50, parts[0].table.get("address").?.value.integer);
    const flags = parts[0].table.get("flags").?.value.array.items.items;
    try testing.expectEqual(4, flags.len);
    try testing.expectEqual(-2, flags[1].integer);
    try testing.expectEqual(3, flags[2].integer);
    try testing.expectEqual(15, flags[3].integer);
    const params = parts[0].table.get("params").?.value.table;
    try testing.expectEqual(32768, params.get("size").?.value.integer);
    try testing.expectEqualStrings("x.bin", params.get("file").?.value.table.get("name").?.value.string);
    try testing.expectEqual(true, params.get("wp").?.value.boolean);
    try testing.expectEqual(false, parts[1].table.get("sub").?.value.table.get("key").?.value.boolean);
    try testing.expectEqual(7, parts[1].table.get("extra").?.value.table.get("n").?.value.integer);
    try testing.expectEqual(null, root.firstUnused());
}

test "floats" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const root = try parseTest(arena_state.allocator(), "a = 0.0222\nb = -1e3\nc = 3\n");
    try testing.expectEqual(0.0222, root.get("a").?.value.float);
    try testing.expectEqual(-1000.0, root.get("b").?.value.float);
    try testing.expectEqual(3, root.get("c").?.value.integer);
}

test "implicit tables get defined later, once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const root = try parseTest(arena_state.allocator(), "[a.b]\nx = 1\n[a]\ny = 2\n");
    const a = root.get("a").?.value.table;
    try testing.expectEqual(2, a.get("y").?.value.integer);
    try testing.expectEqual(1, a.get("b").?.value.table.get("x").?.value.integer);
    try expectFailure("[a.b]\n[a]\n[a]\n", 3, "'a' is already defined at line 2");
}

test "errors" {
    try expectFailure("a = 1\na = 2\n", 2, "'a' is already defined at line 1");
    try expectFailure("[t]\n[t]\n", 2, "'t' is already defined at line 1");
    try expectFailure("x = 1.\n", 1, "invalid value '1.'");
    try expectFailure("x = .5\n", 1, "invalid value '.5'");
    try expectFailure("x = inf\n", 1, "'inf': dates, inf and nan are not supported");
    try expectFailure("x = 12:30\n", 1, "'12:30': dates, inf and nan are not supported");
    try expectFailure("x = 012\n", 1, "'012': leading zeros are not allowed");
    try expectFailure("x = 0xZZ\n", 1, "invalid value '0xZZ'");
    try expectFailure("x = \"\"\"a\"\"\"\n", 1, "multi-line strings are not supported");
    try expectFailure("x = \"abc\n", 1, "unterminated string");
    try expectFailure("\n\nx = 1 y\n", 3, "expected a line break, got 'y'");
    try expectFailure("x\n", 1, "expected '=' after the key");
    try expectFailure("x = [1 2]\n", 1, "expected ',' or ']' in the array");
    try expectFailure("t = { a = 1 }\n[t]\n", 2, "'t' is already defined at line 1");
    try expectFailure("t = { a = 1 }\nt.b = 2\n", 2, "inline table 't' cannot be extended");
    try expectFailure("a = [1]\n[[a]]\n", 2, "'a' is a static array, not an array of tables");
    try expectFailure("[a\n", 1, "expected ']' closing the header");
}

test "fields: typed access and unknown keys" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const root = try parseTest(arena_state.allocator(), "n = 1\ns = 'x'\ntypo = true\n");
    var diag: Diagnostic = .{};
    const fields: Fields = .{ .table = root, .diag = &diag, .context = "clock" };
    try testing.expectEqual(1, try fields.integer("n"));
    try testing.expectEqual(null, try fields.integer("missing"));
    try testing.expectError(error.InvalidInput, fields.integer("s"));
    try testing.expectEqualStrings("clock.s: expected an integer, got a string", diag.message);
    try testing.expectEqual(2, diag.line);
    try testing.expectError(error.InvalidInput, fields.finish());
    try testing.expectEqualStrings("clock: unknown key 'typo'", diag.message);
    try testing.expectEqual(3, diag.line);
}
