//! Source files as the editor sees them: the program names its sources by
//! their path on the machine that built it, which differs from the editor's
//! when the build ran elsewhere (CI, container, another user's checkout).
//!
//! A `PathMap` rewrites path prefixes both ways: build paths of stack frames
//! and breakpoints to editor paths, editor paths of `setBreakpoints` to build
//! paths. Prefixes match whole path components. Paths no prefix matches are
//! kept; `Program.findSource` still matches them by their trailing
//! components.
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const program_mod = @import("../program.zig");

const Allocator = std.mem.Allocator;
const Program = program_mod.Program;

pub const PathMap = struct {
    pairs: []const Pair = &.{},

    pub const Pair = struct {
        /// Prefix of paths as built.
        build: []const u8,
        /// Prefix of the same paths for the editor.
        local: []const u8,
    };

    /// Editor path of build path `path`.
    pub fn toLocal(self: PathMap, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
        for (self.pairs) |pair| {
            if (rest(path, pair.build)) |tail| return std.mem.concat(arena, u8, &.{ trimSeparators(pair.local), tail });
        }
        return path;
    }

    /// Build path of editor path `path`.
    pub fn toBuild(self: PathMap, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
        for (self.pairs) |pair| {
            if (rest(path, pair.local)) |tail| return std.mem.concat(arena, u8, &.{ trimSeparators(pair.build), tail });
        }
        return path;
    }

    /// `path` past `prefix`, separator included, when `prefix` covers whole
    /// components of it.
    fn rest(path: []const u8, prefix: []const u8) ?[]const u8 {
        const trimmed = trimSeparators(prefix);
        if (trimmed.len == 0 or !std.mem.startsWith(u8, path, trimmed)) return null;
        if (path.len == trimmed.len) return "";
        return if (path[trimmed.len] == '/' or path[trimmed.len] == '\\') path[trimmed.len..] else null;
    }
};

fn trimSeparators(prefix: []const u8) []const u8 {
    return std.mem.trimEnd(u8, prefix, "/\\");
}

/// DAP `Source`.
pub const Source = struct {
    name: []const u8,
    path: []const u8,
};

/// `Source` of `program.sources[index]`, with its editor path.
pub fn sourceOf(arena: Allocator, program: *const Program, paths: PathMap, index: u32) Allocator.Error!Source {
    const build = program.sources[index];
    const local = try paths.toLocal(arena, build);
    const slash = std.mem.lastIndexOfAny(u8, local, "/\\");
    return .{ .name = if (slash) |at| local[at + 1 ..] else local, .path = local };
}

// Tests.

const testing = std.testing;

test "prefixes rewritten both ways, on whole components" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const map: PathMap = .{ .pairs = &.{.{ .build = "/build/src/", .local = "/home/me/project" }} };
    try testing.expectEqualStrings("/home/me/project/app/main.c", try map.toLocal(arena, "/build/src/app/main.c"));
    try testing.expectEqualStrings("/build/src/app/main.c", try map.toBuild(arena, "/home/me/project/app/main.c"));
    try testing.expectEqualStrings("/build/srcx/main.c", try map.toLocal(arena, "/build/srcx/main.c"));
    try testing.expectEqualStrings("/other/main.c", try map.toBuild(arena, "/other/main.c"));
}
