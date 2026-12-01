//! State of the stopped program shared by the debugger panels: the call stack
//! and the selected frame. The source view, the watch lists and the call stack
//! panel all follow the same selection.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const Frame = struct {
    name: []u8,
    /// Empty when the frame has no source.
    path: []u8,
    line: u32,
    /// Address of the frame, `0x......`.
    reference: []u8,
    address: u32,
};

pub const State = struct {
    gpa: std.mem.Allocator,
    frames: std.ArrayList(Frame) = .empty,
    /// Index into `frames`; 0 is the innermost frame.
    selected: usize = 0,
    /// Incremented when `selected` changes, for the panels that follow it.
    generation: u32 = 0,

    pub fn init(gpa: std.mem.Allocator) State {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *State) void {
        self.clear();
        self.frames.deinit(self.gpa);
    }

    /// Drops the frames and selects the innermost one.
    pub fn clear(self: *State) void {
        for (self.frames.items) |frame| {
            self.gpa.free(frame.name);
            self.gpa.free(frame.path);
            self.gpa.free(frame.reference);
        }
        self.frames.clearRetainingCapacity();
        self.select(0);
    }

    pub fn select(self: *State, index: usize) void {
        if (index == self.selected) return;
        self.selected = index;
        self.generation +%= 1;
    }

    /// DAP `frameId` of the selected frame (frame ids are 1-based stack indices).
    pub fn frameId(self: *const State) u32 {
        return @intCast(self.selected + 1);
    }

    pub fn current(self: *const State) ?Frame {
        return if (self.selected < self.frames.items.len) self.frames.items[self.selected] else null;
    }
};

const testing = std.testing;

fn testFrame(gpa: std.mem.Allocator, name: []const u8) !Frame {
    return .{ .name = try gpa.dupe(u8, name), .path = try gpa.dupe(u8, ""), .line = 0, .reference = try gpa.dupe(u8, "0x0"), .address = 0 };
}

test "selection bumps the generation only on change, clear selects the innermost" {
    var state: State = .init(testing.allocator);
    defer state.deinit();
    try state.frames.append(testing.allocator, try testFrame(testing.allocator, "main"));
    try state.frames.append(testing.allocator, try testFrame(testing.allocator, "isr"));
    try testing.expectEqual(1, state.frameId());
    state.select(1);
    try testing.expectEqual(2, state.frameId());
    try testing.expectEqual(1, state.generation);
    state.select(1);
    try testing.expectEqual(1, state.generation);
    try testing.expectEqualStrings("isr", state.current().?.name);
    state.clear();
    try testing.expectEqual(0, state.selected);
    try testing.expectEqual(2, state.generation);
    try testing.expect(state.current() == null);
}
