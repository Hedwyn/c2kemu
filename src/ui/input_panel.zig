//! Inputs panel: sliders and toggles bound to the pins the board file hands
//! to the UI (`[ui]`), the pins of other sources listed read-only with their
//! owner. A change is sent at once (`c2k/inputs/set`) and applied by the
//! emulator at its next run slice.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const zgui = @import("zgui");
const model = @import("input_model.zig");
const session_mod = @import("session.zig");
const theme = @import("theme.zig");

const Session = session_mod.Session;
const palette = theme.palette;

pub const Panel = struct {
    gpa: std.mem.Allocator,
    inputs: std.ArrayList(model.Input) = .empty,
    /// LEDs, buttons and displays of the board file, drawn by the Board panel.
    components: std.ArrayList(model.Component) = .empty,
    answers: std.ArrayList(session_mod.Answer) = .empty,
    list_tag: u32 = 0,
    next_tag: u32 = 1,
    asked: bool = false,
    /// The emulator answered the list of the current run (with inputs, none, or a refusal).
    listed: bool = false,
    run_seen: u64 = std.math.maxInt(u64),
    message: [96]u8 = undefined,
    message_len: u8 = 0,

    pub fn init(gpa: std.mem.Allocator) Panel {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Panel) void {
        model.freeInputs(self.gpa, &self.inputs);
        self.inputs.deinit(self.gpa);
        model.freeComponents(self.gpa, &self.components);
        self.components.deinit(self.gpa);
        self.answers.deinit(self.gpa);
    }

    fn newTag(self: *Panel) u32 {
        const tag = session_mod.debugTag(.inputs, self.next_tag);
        self.next_tag +%= 1;
        return tag;
    }

    fn setMessage(self: *Panel, text: []const u8) void {
        const size = @min(text.len, self.message.len);
        @memcpy(self.message[0..size], text[0..size]);
        self.message_len = @intCast(size);
    }

    /// Once per frame: answers, and the list of inputs of a new run.
    pub fn pump(self: *Panel, session: *Session, snapshot: *const session_mod.Snapshot) void {
        self.answers.clearRetainingCapacity();
        session.takeAnswers(&self.answers, .{ .debug = .inputs });
        defer for (self.answers.items) |reply| session.freeAnswer(reply);
        var run: u64 = 0;
        {
            session.data.lock();
            defer session.data.unlock();
            run = session.data.run_generation;
        }
        if (run != self.run_seen) {
            self.run_seen = run;
            model.freeInputs(self.gpa, &self.inputs);
            model.freeComponents(self.gpa, &self.components);
            self.asked = false;
            self.listed = false;
            self.message_len = 0;
        }
        for (self.answers.items) |reply| {
            if (reply.tag == self.list_tag) self.listed = true;
            if (!reply.ok) {
                self.setMessage(reply.text);
                continue;
            }
            if (reply.tag != self.list_tag) continue;
            model.parseInputs(self.gpa, reply.text, &self.inputs);
            model.parseComponents(self.gpa, reply.text, &self.components);
        }
        const linked = snapshot.state == .held or snapshot.state == .running;
        if (linked and !self.asked) {
            self.asked = true;
            self.list_tag = self.newTag();
            session.call("c2k/inputs/list", null, self.list_tag);
        }
    }

    /// Sends `value` to the pin `name` (a button of the Board panel).
    pub fn setPin(self: *Panel, session: *Session, name: []const u8, value: f64) void {
        session.call("c2k/inputs/set", .{ .name = name, .value = value }, self.newTag());
    }

    pub fn draw(self: *Panel, session: *Session) void {
        if (self.message_len > 0) zgui.textColored(palette.fault, "{s}", .{self.message[0..self.message_len]});
        if (self.inputs.items.len == 0) {
            zgui.textColored(palette.text_disabled, "No inputs (no run, or no [ui] section in the board file)", .{});
            return;
        }
        if (!zgui.beginTable("##inputs", .{ .column = 3, .flags = .{ .row_bg = true, .sizing = .stretch_prop } })) return;
        defer zgui.endTable();
        zgui.tableSetupColumn("Pin", .{ .init_width_or_height = 1 });
        zgui.tableSetupColumn("Owner", .{ .init_width_or_height = 0.6 });
        zgui.tableSetupColumn("Value", .{ .init_width_or_height = 3 });
        zgui.tableHeadersRow();
        for (self.inputs.items, 0..) |*input, index| {
            zgui.tableNextRow(.{});
            _ = zgui.tableNextColumn();
            zgui.textUnformatted(input.name);
            _ = zgui.tableNextColumn();
            zgui.textColored(palette.text_disabled, "{t}", .{input.owner});
            _ = zgui.tableNextColumn();
            if (self.drawControl(input, index)) {
                session.call("c2k/inputs/set", .{ .name = input.name, .value = input.value }, self.newTag());
            }
        }
    }

    /// The control of one pin; true when the user changed the value.
    fn drawControl(self: *Panel, input: *model.Input, index: usize) bool {
        _ = self;
        var label: [32:0]u8 = undefined;
        const id = std.fmt.bufPrintSentinel(&label, "##input{d}", .{index}, 0) catch return false;
        if (!input.editable()) {
            zgui.textColored(palette.text_disabled, "set by the {t}", .{input.owner});
            return false;
        }
        switch (input.kind) {
            .gpio => {
                const high = input.value != 0;
                if (!drawToggle(id, high)) return false;
                input.value = if (high) 0 else 1;
                return true;
            },
            .analog => {
                var shown: f32 = @floatCast(input.value);
                var format: [24:0]u8 = undefined;
                const text = std.fmt.bufPrintSentinel(&format, "%.3f {s}", .{if (input.unit.len == 0) "V" else input.unit[0..@min(input.unit.len, 8)]}, 0) catch "%.3f";
                zgui.setNextItemWidth(-1);
                if (!zgui.sliderFloat(id, .{ .v = &shown, .min = @floatCast(input.min), .max = @floatCast(input.max), .cfmt = text })) return false;
                input.value = shown;
                return true;
            },
        }
    }
};

/// Pill switch with a HIGH/LOW label; true when clicked (caller flips the value).
fn drawToggle(id: [:0]const u8, high: bool) bool {
    const height = zgui.getFrameHeight();
    const width = height * 1.8;
    const origin = zgui.getCursorScreenPos();
    const clicked = zgui.invisibleButton(id, .{ .w = width, .h = height });
    const hovered = zgui.isItemHovered(.{});
    const radius = height / 2;
    const track = if (high)
        (if (hovered) palette.accent_hover else palette.accent)
    else
        (if (hovered) palette.raised_hover else palette.raised);
    const list = zgui.getWindowDrawList();
    list.addRectFilled(.{ .pmin = origin, .pmax = .{ origin[0] + width, origin[1] + height }, .col = zgui.colorConvertFloat4ToU32(track), .rounding = radius });
    if (!high) list.addRect(.{ .pmin = origin, .pmax = .{ origin[0] + width, origin[1] + height }, .col = zgui.colorConvertFloat4ToU32(palette.border), .rounding = radius });
    const knob_x = if (high) origin[0] + width - radius else origin[0] + radius;
    const knob = if (high) palette.accent_ink else palette.text_dim;
    list.addCircleFilled(.{ .p = .{ knob_x, origin[1] + radius }, .r = radius - 3, .col = zgui.colorConvertFloat4ToU32(knob) });
    zgui.sameLine(.{});
    zgui.textColored(if (high) palette.accent else palette.text_dim, "{s}", .{if (high) "HIGH" else "LOW"});
    return clicked;
}
