//! Syntax colouring for the source view: a line-oriented lexer for C (with the
//! TI extensions: `interrupt`, `__cregister`, `#pragma CODE_SECTION`, intrinsics,
//! inline `asm`) and for C28x assembly. It only has to tell token classes apart
//! for colouring, not to parse, so it never fails: unknown bytes stay plain.
//!
//! The result is one flat token array plus, per line, the index of its first
//! token, so the view reads the tokens of the visible lines only. Plain text
//! (spaces, punctuation) has no token. State carried from one line to the next
//! is limited to block comments and preprocessor continuations.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const Language = enum { c, assembly, plain };

pub const Kind = enum(u8) {
    keyword,
    type_name,
    /// TI extensions: `interrupt`, `__cregister`, pragma names.
    extension,
    /// Compiler intrinsics (`__disable_interrupts`, `__byte`...).
    intrinsic,
    number,
    string,
    comment,
    preprocessor,
    /// Assembly mnemonic.
    instruction,
    /// Assembly register.
    register,
    /// Assembly directive (`.sect`, `.word`).
    directive,
    /// Assembly label.
    label,
    /// Any identifier that is none of the above: the DWARF overlay colours it by what it resolves to.
    identifier,
};

pub const Token = struct {
    /// Byte offset from the start of the line.
    column: u32,
    length: u16,
    kind: Kind,
};

pub const Lexed = struct {
    tokens: []Token,
    /// `line_tokens[n]..line_tokens[n + 1]`: tokens of line `n` (0-based); `lineCount() + 1` entries.
    line_tokens: []u32,
    /// `line_offsets[n]`: byte offset of line `n` in the text; `lineCount() + 1` entries, the last is the text length.
    line_offsets: []u32,

    pub fn deinit(self: *Lexed, gpa: std.mem.Allocator) void {
        gpa.free(self.tokens);
        gpa.free(self.line_tokens);
        gpa.free(self.line_offsets);
    }

    pub fn lineCount(self: Lexed) usize {
        return self.line_offsets.len - 1;
    }

    pub fn tokensOf(self: Lexed, line: usize) []const Token {
        return self.tokens[self.line_tokens[line]..self.line_tokens[line + 1]];
    }

    /// Text of line `line`, without its line break.
    pub fn lineText(self: Lexed, text: []const u8, line: usize) []const u8 {
        var end: usize = self.line_offsets[line + 1];
        if (end > self.line_offsets[line] and text[end - 1] == '\n') end -= 1;
        if (end > self.line_offsets[line] and text[end - 1] == '\r') end -= 1;
        return text[self.line_offsets[line]..end];
    }
};

pub fn languageOf(path: []const u8) Language {
    const extension = std.fs.path.extension(path);
    const c_extensions = [_][]const u8{ ".c", ".h", ".cpp", ".hpp", ".cc", ".cla", ".inl" };
    for (c_extensions) |known| if (std.ascii.eqlIgnoreCase(extension, known)) return .c;
    const assembly_extensions = [_][]const u8{ ".asm", ".s", ".inc", ".sa" };
    for (assembly_extensions) |known| if (std.ascii.eqlIgnoreCase(extension, known)) return .assembly;
    return .plain;
}

const keywords = std.StaticStringMap(Kind).initComptime(.{
    .{ "if", .keyword },          .{ "else", .keyword },            .{ "for", .keyword },           .{ "while", .keyword },
    .{ "do", .keyword },          .{ "switch", .keyword },          .{ "case", .keyword },          .{ "default", .keyword },
    .{ "break", .keyword },       .{ "continue", .keyword },        .{ "return", .keyword },        .{ "goto", .keyword },
    .{ "sizeof", .keyword },      .{ "typedef", .keyword },         .{ "struct", .keyword },        .{ "union", .keyword },
    .{ "enum", .keyword },        .{ "static", .keyword },          .{ "extern", .keyword },        .{ "const", .keyword },
    .{ "volatile", .keyword },    .{ "register", .keyword },        .{ "inline", .keyword },        .{ "restrict", .keyword },
    .{ "auto", .keyword },        .{ "class", .keyword },           .{ "namespace", .keyword },     .{ "template", .keyword },
    .{ "true", .keyword },        .{ "false", .keyword },           .{ "NULL", .keyword },          .{ "void", .type_name },
    .{ "char", .type_name },      .{ "short", .type_name },         .{ "int", .type_name },         .{ "long", .type_name },
    .{ "float", .type_name },     .{ "double", .type_name },        .{ "signed", .type_name },      .{ "unsigned", .type_name },
    .{ "bool", .type_name },      .{ "_Bool", .type_name },         .{ "uint8_t", .type_name },     .{ "uint16_t", .type_name },
    .{ "uint32_t", .type_name },  .{ "uint64_t", .type_name },      .{ "int8_t", .type_name },      .{ "int16_t", .type_name },
    .{ "int32_t", .type_name },   .{ "int64_t", .type_name },       .{ "size_t", .type_name },      .{ "Uint16", .type_name },
    .{ "Uint32", .type_name },    .{ "Uint64", .type_name },        .{ "int16", .type_name },       .{ "int32", .type_name },
    .{ "int64", .type_name },     .{ "float32", .type_name },       .{ "float64", .type_name },     .{ "bool_t", .type_name },
    .{ "interrupt", .extension }, .{ "__interrupt", .extension },   .{ "__cregister", .extension }, .{ "cregister", .extension },
    .{ "asm", .extension },       .{ "__asm", .extension },         .{ "far", .extension },         .{ "near", .extension },
    .{ "__far", .extension },     .{ "__attribute__", .extension }, .{ "__section__", .extension },
});

const registers = std.StaticStringMap(void).initComptime(.{
    .{ "ACC", {} },  .{ "AH", {} },   .{ "AL", {} },   .{ "P", {} },    .{ "PH", {} },   .{ "PL", {} },
    .{ "XT", {} },   .{ "T", {} },    .{ "TL", {} },   .{ "SP", {} },   .{ "ST0", {} },  .{ "ST1", {} },
    .{ "DP", {} },   .{ "PC", {} },   .{ "RPC", {} },  .{ "IER", {} },  .{ "IFR", {} },  .{ "DBGIER", {} },
    .{ "XAR0", {} }, .{ "XAR1", {} }, .{ "XAR2", {} }, .{ "XAR3", {} }, .{ "XAR4", {} }, .{ "XAR5", {} },
    .{ "XAR6", {} }, .{ "XAR7", {} }, .{ "AR0", {} },  .{ "AR1", {} },  .{ "AR2", {} },  .{ "AR3", {} },
    .{ "AR4", {} },  .{ "AR5", {} },  .{ "AR6", {} },  .{ "AR7", {} },  .{ "AR0H", {} }, .{ "AR1H", {} },
    .{ "R0H", {} },  .{ "R1H", {} },  .{ "R2H", {} },  .{ "R3H", {} },  .{ "R4H", {} },  .{ "R5H", {} },
    .{ "R6H", {} },  .{ "R7H", {} },  .{ "STF", {} },  .{ "SP", {} },
});

const Lexer = struct {
    gpa: std.mem.Allocator,
    tokens: std.ArrayList(Token) = .empty,
    in_block_comment: bool = false,
    /// The previous line of a preprocessor directive ended with a backslash.
    continued_directive: bool = false,

    fn emit(self: *Lexer, column: usize, end: usize, kind: Kind) std.mem.Allocator.Error!void {
        var start = column;
        // A token longer than a `u16` is cut: the view only needs spans.
        while (end - start > std.math.maxInt(u16)) : (start += std.math.maxInt(u16)) {
            try self.tokens.append(self.gpa, .{ .column = @intCast(start), .length = std.math.maxInt(u16), .kind = kind });
        }
        try self.tokens.append(self.gpa, .{ .column = @intCast(start), .length = @intCast(end - start), .kind = kind });
    }

    /// Ends the block comment starting at `from` (inside it) on this line; returns the index past it.
    fn blockCommentEnd(self: *Lexer, line: []const u8, from: usize) usize {
        if (std.mem.indexOfPos(u8, line, from, "*/")) |close| {
            self.in_block_comment = false;
            return close + 2;
        }
        self.in_block_comment = true;
        return line.len;
    }

    fn lineC(self: *Lexer, line: []const u8) std.mem.Allocator.Error!void {
        var i: usize = 0;
        var directive = self.continued_directive;
        self.continued_directive = false;
        var pragma_word_pending = false;
        var include = false;
        if (self.in_block_comment) {
            const end = self.blockCommentEnd(line, 0);
            if (end > 0) try self.emit(0, end, .comment);
            i = end;
        }
        while (i < line.len) {
            const byte = line[i];
            switch (byte) {
                ' ', '\t', '\r' => i += 1,
                '/' => {
                    if (i + 1 < line.len and line[i + 1] == '/') {
                        try self.emit(i, line.len, .comment);
                        // A comment ending with a backslash continues a directive all the same.
                        i = line.len;
                    } else if (i + 1 < line.len and line[i + 1] == '*') {
                        const end = self.blockCommentEnd(line, i + 2);
                        try self.emit(i, end, .comment);
                        i = end;
                    } else i += 1;
                },
                '#' => {
                    // A directive starts the line (after blanks); elsewhere `#` is an operator (macros).
                    if (!directive and std.mem.trim(u8, line[0..i], " \t").len == 0) {
                        directive = true;
                        var end = i + 1;
                        while (end < line.len and (line[end] == ' ' or line[end] == '\t')) end += 1;
                        const word_start = end;
                        while (end < line.len and std.ascii.isAlphabetic(line[end])) end += 1;
                        const word = line[word_start..end];
                        include = std.mem.eql(u8, word, "include");
                        pragma_word_pending = std.mem.eql(u8, word, "pragma");
                        try self.emit(i, end, .preprocessor);
                        i = end;
                    } else i += 1;
                },
                '"', '\'' => {
                    var end = i + 1;
                    while (end < line.len and line[end] != byte) end += if (line[end] == '\\') 2 else 1;
                    end = @min(end + 1, line.len);
                    try self.emit(i, end, .string);
                    i = end;
                },
                '<' => {
                    if (include) {
                        const close = std.mem.indexOfScalarPos(u8, line, i, '>') orelse line.len - 1;
                        try self.emit(i, close + 1, .string);
                        i = close + 1;
                    } else i += 1;
                },
                '0'...'9' => {
                    var end = i + 1;
                    while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '.' or line[end] == '_' or
                        ((line[end] == '+' or line[end] == '-') and (line[end - 1] == 'e' or line[end - 1] == 'E') and !std.mem.startsWith(u8, line[i..], "0x")))) end += 1;
                    try self.emit(i, end, .number);
                    i = end;
                },
                'a'...'z', 'A'...'Z', '_' => {
                    var end = i + 1;
                    while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '_')) end += 1;
                    const word = line[i..end];
                    if (pragma_word_pending) {
                        pragma_word_pending = false;
                        try self.emit(i, end, .extension);
                    } else if (keywords.get(word)) |kind| {
                        try self.emit(i, end, kind);
                    } else if (word.len > 2 and word[0] == '_' and word[1] == '_') {
                        try self.emit(i, end, .intrinsic);
                    } else {
                        try self.emit(i, end, .identifier);
                    }
                    i = end;
                },
                else => i += 1,
            }
        }
        if (directive and std.mem.endsWith(u8, std.mem.trimEnd(u8, line, " \t\r"), "\\")) self.continued_directive = true;
    }

    fn lineAssembly(self: *Lexer, line: []const u8) std.mem.Allocator.Error!void {
        var i: usize = 0;
        if (self.in_block_comment) {
            const end = self.blockCommentEnd(line, 0);
            if (end > 0) try self.emit(0, end, .comment);
            i = end;
        }
        // TI assembly: `*` or `;` in the first column starts a comment; a name in the first column is a label.
        if (i == 0 and line.len > 0) {
            if (line[0] == '*' or line[0] == ';') return self.emit(0, line.len, .comment);
            if (std.ascii.isAlphabetic(line[0]) or line[0] == '_' or line[0] == '$') {
                var end: usize = 1;
                while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '_' or line[end] == '$' or line[end] == '.')) end += 1;
                try self.emit(0, end, .label);
                i = end;
                if (i < line.len and line[i] == ':') i += 1;
            }
        }
        var mnemonic_pending = true;
        while (i < line.len) {
            const byte = line[i];
            switch (byte) {
                ' ', '\t', '\r' => i += 1,
                ';' => {
                    try self.emit(i, line.len, .comment);
                    i = line.len;
                },
                '/' => {
                    if (i + 1 < line.len and line[i + 1] == '/') {
                        try self.emit(i, line.len, .comment);
                        i = line.len;
                    } else if (i + 1 < line.len and line[i + 1] == '*') {
                        const end = self.blockCommentEnd(line, i + 2);
                        try self.emit(i, end, .comment);
                        i = end;
                    } else i += 1;
                },
                '"', '\'' => {
                    var end = i + 1;
                    while (end < line.len and line[end] != byte) end += 1;
                    end = @min(end + 1, line.len);
                    try self.emit(i, end, .string);
                    i = end;
                },
                '0'...'9' => {
                    var end = i + 1;
                    while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '_')) end += 1;
                    try self.emit(i, end, .number);
                    i = end;
                    mnemonic_pending = false;
                },
                '.', 'a'...'z', 'A'...'Z', '_', '$' => {
                    var end = i + 1;
                    while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '_' or line[end] == '$' or line[end] == '.')) end += 1;
                    const word = line[i..end];
                    if (word[0] == '.' and word.len > 1) {
                        try self.emit(i, end, .directive);
                    } else if (mnemonic_pending) {
                        try self.emit(i, end, .instruction);
                    } else if (registers.has(word)) {
                        try self.emit(i, end, .register);
                    } else if (word.len > 1 or word[0] != '.') {
                        try self.emit(i, end, .identifier);
                    }
                    mnemonic_pending = false;
                    i = end;
                },
                else => i += 1,
            }
        }
    }
};

/// Lexes `text` as `language`. Line breaks are `\n`, with an optional `\r` before it.
pub fn lex(gpa: std.mem.Allocator, text: []const u8, language: Language) std.mem.Allocator.Error!Lexed {
    var lexer: Lexer = .{ .gpa = gpa };
    errdefer lexer.tokens.deinit(gpa);
    var line_offsets: std.ArrayList(u32) = .empty;
    errdefer line_offsets.deinit(gpa);
    var line_tokens: std.ArrayList(u32) = .empty;
    errdefer line_tokens.deinit(gpa);
    // Roughly one token per five bytes of source.
    try lexer.tokens.ensureTotalCapacity(gpa, text.len / 5 + 16);
    try line_offsets.ensureTotalCapacity(gpa, text.len / 24 + 2);
    try line_tokens.ensureTotalCapacity(gpa, text.len / 24 + 2);

    var start: usize = 0;
    while (start < text.len) {
        try line_offsets.append(gpa, @intCast(start));
        try line_tokens.append(gpa, @intCast(lexer.tokens.items.len));
        const newline = std.mem.indexOfScalarPos(u8, text, start, '\n');
        const end = newline orelse text.len;
        switch (language) {
            .c => try lexer.lineC(text[start..end]),
            .assembly => try lexer.lineAssembly(text[start..end]),
            .plain => {},
        }
        start = if (newline) |at| at + 1 else text.len;
    }
    try line_offsets.append(gpa, @intCast(text.len));
    try line_tokens.append(gpa, @intCast(lexer.tokens.items.len));
    return .{
        .tokens = try lexer.tokens.toOwnedSlice(gpa),
        .line_tokens = try line_tokens.toOwnedSlice(gpa),
        .line_offsets = try line_offsets.toOwnedSlice(gpa),
    };
}

// Tests.

const testing = std.testing;
const builtin = @import("builtin");

fn expectKinds(lexed: Lexed, line: usize, expected: []const Kind) !void {
    const tokens = lexed.tokensOf(line);
    try testing.expectEqual(expected.len, tokens.len);
    for (expected, tokens) |kind, token| try testing.expectEqual(kind, token.kind);
}

test "c tokens of a line" {
    var lexed = try lex(testing.allocator, "static uint16_t count = 0x10; // note\n", .c);
    defer lexed.deinit(testing.allocator);
    try expectKinds(lexed, 0, &.{ .keyword, .type_name, .identifier, .number, .comment });
    try testing.expectEqual(@as(usize, 1), lexed.lineCount());
}

test "block comment spans lines" {
    var lexed = try lex(testing.allocator, "a /* x\ny */ b\nc\n", .c);
    defer lexed.deinit(testing.allocator);
    try expectKinds(lexed, 0, &.{ .identifier, .comment });
    try expectKinds(lexed, 1, &.{ .comment, .identifier });
    try expectKinds(lexed, 2, &.{.identifier});
}

test "preprocessor, pragma and include" {
    var lexed = try lex(testing.allocator, "#include <stdint.h>\n#pragma CODE_SECTION(isr, \"ramfuncs\")\n  #define X \\\n 1\n", .c);
    defer lexed.deinit(testing.allocator);
    try expectKinds(lexed, 0, &.{ .preprocessor, .string });
    try expectKinds(lexed, 1, &.{ .preprocessor, .extension, .identifier, .string });
    try expectKinds(lexed, 2, &.{ .preprocessor, .identifier });
    try expectKinds(lexed, 3, &.{.number});
}

test "ti extensions and intrinsics" {
    var lexed = try lex(testing.allocator, "__interrupt void isr(void) { __disable_interrupts(); asm(\" NOP\"); }\n", .c);
    defer lexed.deinit(testing.allocator);
    try expectKinds(lexed, 0, &.{ .extension, .type_name, .identifier, .type_name, .intrinsic, .extension, .string });
}

test "assembly line" {
    var lexed = try lex(testing.allocator, "_main: MOV AL, #0x10 ; load\n .sect \".text\"\n* comment\n", .assembly);
    defer lexed.deinit(testing.allocator);
    try expectKinds(lexed, 0, &.{ .label, .instruction, .register, .number, .comment });
    try expectKinds(lexed, 1, &.{ .directive, .string });
    try expectKinds(lexed, 2, &.{.comment});
}

test "line text without break, crlf" {
    const text = "ab\r\ncd";
    var lexed = try lex(testing.allocator, text, .c);
    defer lexed.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), lexed.lineCount());
    try testing.expectEqualStrings("ab", lexed.lineText(text, 0));
    try testing.expectEqualStrings("cd", lexed.lineText(text, 1));
}

test "language of a path" {
    try testing.expectEqual(Language.c, languageOf("a/b.H"));
    try testing.expectEqual(Language.assembly, languageOf("boot.asm"));
    try testing.expectEqual(Language.plain, languageOf("notes.txt"));
}

test "lexing 20k lines takes under 10 ms" {
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    for (0..20_000) |line| {
        switch (line % 4) {
            0 => try text.writer.print("static uint16_t counter_{d} = 0x{x}; // comment {d}\n", .{ line, line, line }),
            1 => try text.writer.print("    if (state->value[{d}] > 3.5f && flag) {{ return __byte(x, {d}); }}\n", .{ line, line }),
            2 => try text.writer.print("/* block {d} */ #define MACRO_{d}(a) ((a) + \"s\")\n", .{ line, line }),
            else => try text.writer.print("void handler_{d}(volatile struct regs *r) {{ r->x = 'c'; }}\n", .{line}),
        }
    }
    const io = testing.io;
    const before: std.Io.Timestamp = .now(io, .awake);
    var lexed = try lex(testing.allocator, text.written(), .c);
    const after: std.Io.Timestamp = .now(io, .awake);
    defer lexed.deinit(testing.allocator);
    const microseconds = @divFloor(before.durationTo(after).nanoseconds, 1000);
    std.debug.print("lexer: {d} lines, {d} bytes, {d} tokens in {d} us ({s})\n", .{ lexed.lineCount(), text.written().len, lexed.tokens.len, microseconds, @tagName(builtin.mode) });
    try testing.expectEqual(@as(usize, 20_000), lexed.lineCount());
    // Debug builds are not representative.
    if (builtin.mode != .debug) try testing.expect(microseconds < 10_000);
}
