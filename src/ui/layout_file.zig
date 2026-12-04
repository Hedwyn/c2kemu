//! Layout file of a project: named layouts (panel tree, user watches, plots)
//! plus the name of the one in use, so closing and reopening the UI restores
//! the same arrangement.
//!
//! The file lives in the user config directory, keyed by the image name, so a
//! build directory is never touched; `--layout` points to another file, which
//! is how a layout is moved to another machine. Paths are never stored, and
//! the image hash only serves to tell the user the layout was saved for
//! another build.
//!
//! This module handles the file as text and has no toolkit dependency. The
//! panels render their own state (`panel_state.zig`), which is embedded here
//! as ready-made JSON.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;
const layout = @import("layout.zig");
const layout_store = @import("layout_store.zig");
const panel_state = @import("panel_state.zig");

pub const Error = error{ InvalidLayout, EmptyLayout, OutOfMemory };

pub const version = 1;

/// Name of the layout used when the file has none.
pub const default_name = "debug";

/// Digits of a SHA-256 in hexadecimal.
pub const hash_len = 64;

/// Content of the file: layouts kept as JSON text until one is loaded, so
/// saving one layout leaves the others untouched.
pub const Document = struct {
    gpa: std.mem.Allocator,
    active: []u8,
    /// Image the file was saved for: its file name and SHA-256 (hex); empty when unknown.
    image_name: []u8,
    image_hash: []u8,
    layouts: std.StringArrayHashMapUnmanaged([]u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) !Document {
        return .{
            .gpa = gpa,
            .active = try gpa.dupe(u8, default_name),
            .image_name = try gpa.dupe(u8, ""),
            .image_hash = try gpa.dupe(u8, ""),
        };
    }

    pub fn deinit(self: *Document) void {
        self.gpa.free(self.active);
        self.gpa.free(self.image_name);
        self.gpa.free(self.image_hash);
        for (self.layouts.keys(), self.layouts.values()) |key, text| {
            self.gpa.free(key);
            self.gpa.free(text);
        }
        self.layouts.deinit(self.gpa);
    }

    /// Reads a file's text. A file of another version or a broken one is `InvalidLayout`.
    pub fn parse(gpa: std.mem.Allocator, text: []const u8) Error!Document {
        const parsed = json.parseFromSlice(json.Value, gpa, text, .{}) catch return error.InvalidLayout;
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |object| object,
            else => return error.InvalidLayout,
        };
        switch (root.get("version") orelse return error.InvalidLayout) {
            .integer => |number| if (number != version) return error.InvalidLayout,
            else => return error.InvalidLayout,
        }
        var document = try Document.init(gpa);
        errdefer document.deinit();
        if (root.get("active")) |active| switch (active) {
            .string => |name| try document.setText(&document.active, name),
            else => return error.InvalidLayout,
        };
        if (root.get("image")) |image| switch (image) {
            .object => |object| {
                if (object.get("name")) |name| if (name == .string) try document.setText(&document.image_name, name.string);
                if (object.get("hash")) |hash| if (hash == .string) try document.setText(&document.image_hash, hash.string);
            },
            else => return error.InvalidLayout,
        };
        const layouts = switch (root.get("layouts") orelse return document) {
            .object => |object| object,
            else => return error.InvalidLayout,
        };
        var iterator = layouts.iterator();
        while (iterator.next()) |entry| {
            var text_out: std.Io.Writer.Allocating = .init(gpa);
            defer text_out.deinit();
            json.Stringify.value(entry.value_ptr.*, .{}, &text_out.writer) catch return error.OutOfMemory;
            try document.put(entry.key_ptr.*, text_out.written());
        }
        return document;
    }

    fn setText(self: *Document, slot: *[]u8, text: []const u8) !void {
        const copy = try self.gpa.dupe(u8, text);
        self.gpa.free(slot.*);
        slot.* = copy;
    }

    /// Stores the layout `name` (JSON of `composeLayout`), replacing the previous one.
    pub fn put(self: *Document, name: []const u8, text: []const u8) !void {
        const copy = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(copy);
        const entry = try self.layouts.getOrPut(self.gpa, name);
        if (entry.found_existing) {
            self.gpa.free(entry.value_ptr.*);
        } else {
            entry.key_ptr.* = self.gpa.dupe(u8, name) catch |err| {
                _ = self.layouts.swapRemove(name);
                return err;
            };
        }
        entry.value_ptr.* = copy;
    }

    pub fn get(self: *const Document, name: []const u8) ?[]const u8 {
        return self.layouts.get(name);
    }

    pub fn setActive(self: *Document, name: []const u8) !void {
        try self.setText(&self.active, name);
    }

    pub fn setImage(self: *Document, name: []const u8, hash: []const u8) !void {
        try self.setText(&self.image_name, name);
        try self.setText(&self.image_hash, hash);
    }

    pub fn write(self: *const Document, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{{\"version\":{d},\"image\":{{\"name\":", .{version});
        try json.Stringify.encodeJsonString(self.image_name, .{}, writer);
        try writer.writeAll(",\"hash\":");
        try json.Stringify.encodeJsonString(self.image_hash, .{}, writer);
        try writer.writeAll("},\"active\":");
        try json.Stringify.encodeJsonString(self.active, .{}, writer);
        try writer.writeAll(",\"layouts\":{");
        for (self.layouts.keys(), self.layouts.values(), 0..) |name, text, i| {
            if (i != 0) try writer.writeByte(',');
            try json.Stringify.encodeJsonString(name, .{}, writer);
            try writer.writeByte(':');
            try writer.writeAll(text);
        }
        try writer.writeAll("}}");
    }
};

/// One layout: the panel tree and the JSON the panels rendered for their own state.
pub fn composeLayout(
    writer: *std.Io.Writer,
    tree: *const layout.Tree,
    names: []const []const u8,
    watches_json: []const u8,
    plots_json: []const u8,
) std.Io.Writer.Error!void {
    try writer.writeAll("{\"tree\":");
    try layout_store.write(writer, tree, names);
    try writer.writeAll(",\"watches\":");
    try writer.writeAll(watches_json);
    try writer.writeAll(",\"plots\":");
    try writer.writeAll(plots_json);
    try writer.writeByte('}');
}

/// A layout read back. The watch and plot strings live in `arena`.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    tree: layout.Tree,
    watches: []const []const u8,
    plots: panel_state.PlotsState,
    report: layout_store.Report,

    pub fn deinit(self: *Loaded, gpa: std.mem.Allocator) void {
        self.tree.deinit(gpa);
        self.arena.deinit();
    }
};

/// Reads the text of one layout. A part the panels cannot make sense of (watches, plots) is left out rather
/// than failing the whole layout; a broken tree fails it.
pub fn readLayout(gpa: std.mem.Allocator, text: []const u8, names: []const []const u8) Error!Loaded {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const scratch = arena.allocator();
    const value = json.parseFromSliceLeaky(json.Value, scratch, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidLayout,
    };
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidLayout,
    };
    var report: layout_store.Report = .{};
    var tree = try layout_store.read(gpa, object.get("tree") orelse return error.InvalidLayout, names, &report);
    errdefer tree.deinit(gpa);
    const watches = if (object.get("watches")) |watches_value|
        panel_state.readWatches(scratch, watches_value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidState => &.{},
        }
    else
        &.{};
    const plots = if (object.get("plots")) |plots_value|
        panel_state.readPlots(scratch, plots_value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidState => panel_state.PlotsState{},
        }
    else
        panel_state.PlotsState{};
    return .{ .arena = arena, .tree = tree, .watches = watches, .plots = plots, .report = report };
}

/// File name (without directory) of the layout file of `image_path`: its base name with anything but letters,
/// digits, `.`, `-` and `_` replaced. Without an image the name is `session`.
pub fn fileName(buffer: []u8, image_path: ?[]const u8) []const u8 {
    const path = image_path orelse return "session.json";
    const base = std.fs.path.basename(path);
    const suffix = ".json";
    const length = @min(base.len, buffer.len - suffix.len);
    for (base[0..length], buffer[0..length]) |character, *slot| {
        slot.* = if (std.ascii.isAlphanumeric(character) or character == '.' or character == '-' or character == '_') character else '_';
    }
    if (length == 0) return "session.json";
    @memcpy(buffer[length..][0..suffix.len], suffix);
    return buffer[0 .. length + suffix.len];
}

/// Directory of the layout files: `$XDG_CONFIG_HOME/c2kemu/layouts`, or `$HOME/.config/c2kemu/layouts`.
pub fn directory(gpa: std.mem.Allocator, xdg_config_home: ?[]const u8, home: ?[]const u8) !?[]u8 {
    if (xdg_config_home) |base| if (base.len != 0) return try std.fs.path.join(gpa, &.{ base, "c2kemu", "layouts" });
    if (home) |base| if (base.len != 0) return try std.fs.path.join(gpa, &.{ base, ".config", "c2kemu", "layouts" });
    return null;
}

/// SHA-256 of `bytes`, in lowercase hexadecimal.
pub fn hashHex(bytes: []const u8) [hash_len]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

const testing = std.testing;

const test_names = [_][]const u8{ "source", "console", "plot", "watch", "signals", "locals", "registers", "stack", "breakpoints", "flow", "memory", "postmortem", "peripherals", "inputs", "board", "can", "system" };

fn testTree() !layout.Tree {
    return layout.defaultTree(testing.allocator, .{ .source = 0, .console = 1, .plot = 2, .watch = 3, .locals = 5, .registers = 6, .signals = 4, .stack = 7, .breakpoints = 8, .flow = 9, .memory = 10, .postmortem = 11, .peripherals = 12, .inputs = 13, .board = 14, .can = 15, .system = 16 });
}

test "layout round trip through a document" {
    var tree = try testTree();
    defer tree.deinit(testing.allocator);
    var plots_json: std.Io.Writer.Allocating = .init(testing.allocator);
    defer plots_json.deinit();
    try panel_state.writePlots(&plots_json.writer, .{ .following = false, .span_ps = 4e9, .plots = &.{.{ .group = "bus", .traces = &.{"v_dc [plot: group=bus]"} }} });
    var entry: std.Io.Writer.Allocating = .init(testing.allocator);
    defer entry.deinit();
    try composeLayout(&entry.writer, &tree, &test_names, "[\"v_dc [plot: group=bus]\",\"i_l\"]", plots_json.written());

    var document = try Document.init(testing.allocator);
    defer document.deinit();
    try document.put("debug", entry.written());
    try document.put("co-simulation", entry.written());
    try document.setActive("co-simulation");
    try document.setImage("app.out", "abc");
    var file: std.Io.Writer.Allocating = .init(testing.allocator);
    defer file.deinit();
    try document.write(&file.writer);

    var again = try Document.parse(testing.allocator, file.written());
    defer again.deinit();
    try testing.expectEqualStrings("co-simulation", again.active);
    try testing.expectEqualStrings("abc", again.image_hash);
    try testing.expectEqual(2, again.layouts.count());
    var loaded = try readLayout(testing.allocator, again.get("debug").?, &test_names);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(2, loaded.watches.len);
    try testing.expectEqualStrings("i_l", loaded.watches[1]);
    try testing.expect(!loaded.plots.following);
    try testing.expectEqualStrings("bus", loaded.plots.plots[0].group);
    try testing.expectEqual(tree.nodes.items.len, loaded.tree.nodes.items.len);
}

test "put replaces a layout and keeps the others" {
    var document = try Document.init(testing.allocator);
    defer document.deinit();
    try document.put("a", "{\"x\":1}");
    try document.put("b", "{\"x\":2}");
    try document.put("a", "{\"x\":3}");
    try testing.expectEqual(2, document.layouts.count());
    try testing.expectEqualStrings("{\"x\":3}", document.get("a").?);
    try testing.expectEqualStrings("{\"x\":2}", document.get("b").?);
}

test "a broken watch part does not fail the layout, a broken tree does" {
    var loaded = try readLayout(testing.allocator, "{\"tree\":{\"tabs\":[\"plot\"]},\"watches\":3,\"plots\":[]}", &test_names);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(0, loaded.watches.len);
    try testing.expectEqual(0, loaded.plots.plots.len);
    try testing.expectError(error.InvalidLayout, readLayout(testing.allocator, "{\"watches\":[]}", &test_names));
    try testing.expectError(error.InvalidLayout, readLayout(testing.allocator, "not json", &test_names));
}

test "document of another version or broken is rejected" {
    try testing.expectError(error.InvalidLayout, Document.parse(testing.allocator, "{\"version\":2}"));
    try testing.expectError(error.InvalidLayout, Document.parse(testing.allocator, "{}"));
    try testing.expectError(error.InvalidLayout, Document.parse(testing.allocator, "["));
    var document = try Document.parse(testing.allocator, "{\"version\":1}");
    defer document.deinit();
    try testing.expectEqualStrings(default_name, document.active);
}

test "file name is sanitized" {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("app.out.json", fileName(&buffer, "/build/dir/app.out"));
    try testing.expectEqualStrings("my_fw_v1.hex.json", fileName(&buffer, "my fw/my fw v1.hex"[3..]));
    try testing.expectEqualStrings("session.json", fileName(&buffer, null));
}

test "directory follows XDG then HOME" {
    const xdg = (try directory(testing.allocator, "/cfg", "/home/u")).?;
    defer testing.allocator.free(xdg);
    try testing.expectEqualStrings("/cfg/c2kemu/layouts", xdg);
    const home = (try directory(testing.allocator, null, "/home/u")).?;
    defer testing.allocator.free(home);
    try testing.expectEqualStrings("/home/u/.config/c2kemu/layouts", home);
    try testing.expectEqual(null, try directory(testing.allocator, "", null));
}

test "hash is stable hex" {
    const hash = hashHex("abc");
    try testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &hash);
}
