//! Console panel: emulator messages and log points (DAP `output` events), and
//! an expression prompt evaluated in the selected frame, with its history
//! (Up / Down).
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const json = std.json;
const zgui = @import("zgui");
const console_log = @import("console_log.zig");
const debug_state = @import("debug_state.zig");
const session_mod = @import("session.zig");
const theme = @import("theme.zig");

const Session = session_mod.Session;
const palette = theme.palette;

const text_len = 256;
const max_history = 64;

pub const Panel = struct {
    gpa: std.mem.Allocator,
    answers: std.ArrayList(session_mod.Answer) = .empty,
    /// Tags of the evaluations waiting for their answer.
    pending: std.AutoHashMapUnmanaged(u32, void) = .empty,
    next_tag: u32 = 1,
    input: [text_len:0]u8 = std.mem.zeroes([text_len:0]u8),
    /// Typed expressions, oldest first, and the one recalled with the arrows (`history.len`: none).
    history: std.ArrayList([]u8) = .empty,
    recall: usize = 0,
    focus_input: bool = false,
    /// `log.generation` last drawn: the view follows the end while it was at the end.
    generation_seen: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) Panel {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Panel) void {
        self.answers.deinit(self.gpa);
        self.pending.deinit(self.gpa);
        for (self.history.items) |text| self.gpa.free(text);
        self.history.deinit(self.gpa);
    }

    fn track(self: *Panel) u32 {
        const tag = session_mod.debug_tag | (self.next_tag & ~(session_mod.debug_tag | session_mod.source_tag));
        self.next_tag +%= 1;
        self.pending.put(self.gpa, tag, {}) catch {};
        return tag;
    }

    /// Once per frame: the answers of the evaluations go to the log.
    pub fn pump(self: *Panel, session: *Session) void {
        self.answers.clearRetainingCapacity();
        session.takeAnswers(&self.answers, .debug);
        defer for (self.answers.items) |reply| session.freeAnswer(reply);
        for (self.answers.items) |reply| {
            if (self.pending.fetchRemove(reply.tag) == null) continue;
            if (!reply.ok) {
                session.logLines(.failure, reply.text);
                continue;
            }
            const parsed = json.parseFromSlice(json.Value, self.gpa, reply.text, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const result = parsed.value.object.get("result") orelse continue;
            session.logLines(.result, if (result == .string) result.string else "");
        }
    }

    fn submit(self: *Panel, session: *Session, state: *const debug_state.State) void {
        const text = std.mem.trim(u8, std.mem.sliceTo(&self.input, 0), " \t");
        if (text.len == 0) return;
        session.logLines(.input, text);
        const copy = self.gpa.dupe(u8, text) catch return;
        if (self.history.items.len >= max_history) self.gpa.free(self.history.orderedRemove(0));
        self.history.append(self.gpa, copy) catch self.gpa.free(copy);
        self.recall = self.history.items.len;
        const frame: ?u32 = if (session.snapshot().state == .held) state.frameId() else null;
        session.call("evaluate", .{ .expression = text, .frameId = frame, .context = "repl" }, self.track());
        @memset(&self.input, 0);
        self.focus_input = true;
    }

    fn color(category: console_log.Category) [4]f32 {
        return switch (category) {
            .console, .stdout, .result => palette.text,
            .stderr, .failure => palette.fault,
            .input => palette.accent,
        };
    }

    pub fn draw(self: *Panel, session: *Session, state: *const debug_state.State, snapshot: *const session_mod.Snapshot) void {
        zgui.text("Run: {s}", .{@tagName(snapshot.state)});
        if (snapshot.text().len != 0) {
            zgui.sameLine(.{});
            zgui.textColored(palette.text_disabled, "{s}", .{snapshot.text()});
        }
        const input_height = zgui.getFrameHeightWithSpacing();
        if (zgui.beginChild("##console_log", .{ .h = -input_height })) {
            session.log_mutex.lockUncancelable(session.io);
            defer session.log_mutex.unlock(session.io);
            const log = &session.log;
            const at_end = zgui.getScrollY() >= zgui.getScrollMaxY() - 1;
            var clipper = zgui.ListClipper.init();
            clipper.begin(@intCast(log.lines.items.len), zgui.getTextLineHeightWithSpacing());
            while (clipper.step()) {
                var row: usize = @intCast(clipper.DisplayStart);
                while (row < @as(usize, @intCast(clipper.DisplayEnd))) : (row += 1) {
                    const line = log.lines.items[row];
                    zgui.pushStyleColor4f(.{ .idx = .text, .c = color(line.category) });
                    defer zgui.popStyleColor(.{});
                    switch (line.category) {
                        .input => zgui.text("> {s}", .{line.text}),
                        else => zgui.textUnformatted(line.text),
                    }
                }
            }
            clipper.end();
            if (log.generation != self.generation_seen) {
                if (at_end) zgui.setScrollHereY(.{ .center_y_ratio = 1 });
                self.generation_seen = log.generation;
            }
        }
        zgui.endChild();
        if (self.focus_input) {
            zgui.setKeyboardFocusHere(0);
            self.focus_input = false;
        }
        zgui.setNextItemWidth(-1);
        const submitted = zgui.inputTextWithHint("##console_input", .{ .hint = "expression (evaluated in the selected frame)", .buf = self.input[0..], .flags = .{ .enter_returns_true = true } });
        if (zgui.isItemActive() and self.history.items.len > 0) {
            if (zgui.isKeyPressed(.up_arrow, true) and self.recall > 0) {
                self.recall -= 1;
                self.recallInto();
            } else if (zgui.isKeyPressed(.down_arrow, true) and self.recall + 1 < self.history.items.len) {
                self.recall += 1;
                self.recallInto();
            }
        }
        if (submitted) self.submit(session, state);
    }

    fn recallInto(self: *Panel) void {
        const text = self.history.items[self.recall];
        const size = @min(text.len, self.input.len);
        @memset(&self.input, 0);
        @memcpy(self.input[0..size], text[0..size]);
    }
};
