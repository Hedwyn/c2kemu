//! Board panel: the LEDs, buttons and 7-segment displays of the board file.
//! LEDs and displays follow the levels of their GPIO pins, taken from the
//! sample stream; a button holds its pin at the pressed level while the mouse
//! button is down.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const zgui = @import("zgui");
const model = @import("input_model.zig");
const input_panel = @import("input_panel.zig");
const session_mod = @import("session.zig");
const theme = @import("theme.zig");

const Session = session_mod.Session;
const palette = theme.palette;

const max_buttons = 32;
const lit_color: u32 = 0xff4fdc4a;
const dark_color: u32 = 0xff30333b;
const led_radius: f32 = 9;

pub const Panel = struct {
    /// Buttons held down, by component index.
    held: [max_buttons]bool = @splat(false),

    pub fn draw(self: *Panel, inputs: *input_panel.Panel, session: *Session) void {
        if (inputs.components.items.len == 0) {
            zgui.textColored(palette.text_disabled, "No components (no run, or no [[component]] in the board file)", .{});
            return;
        }
        for (inputs.components.items, 0..) |component, index| {
            zgui.pushIntId(@intCast(index));
            defer zgui.popId();
            switch (component.kind) {
                .led => drawLed(session, component),
                .button => self.drawButton(inputs, session, component, index),
                .segment7 => drawSegments(session, component),
            }
            zgui.spacing();
        }
    }

    /// Level of the pin `name` (`gpio.GPIO23`) in the stream, subscribing to it; low until a sample comes.
    fn level(session: *Session, name: []const u8) bool {
        const dot = std.mem.indexOfScalar(u8, name, '.') orelse return false;
        var found: ?u16 = null;
        {
            session.data.lock();
            defer session.data.unlock();
            for (session.data.sources.items) |source| {
                if (std.mem.eql(u8, source.scope, name[0..dot]) and std.mem.eql(u8, source.name, name[dot + 1 ..])) found = source.id;
            }
        }
        const id = found orelse return false;
        session.subscribe(id);
        session.data.lock();
        defer session.data.unlock();
        const history = if (id < session.data.histories.items.len) session.data.histories.items[id] else null;
        if (history) |kept| {
            if (kept.lastTime()) |last| if (kept.valueAt(last)) |value| return value != 0;
        }
        return session.data.sources.items[id].initial != 0;
    }

    fn lit(session: *Session, component: model.Component, pin: usize) bool {
        return level(session, component.pins[pin]) != component.active_low;
    }

    fn drawLed(session: *Session, component: model.Component) void {
        const on = lit(session, component, 0);
        const origin = zgui.getCursorScreenPos();
        const list = zgui.getWindowDrawList();
        list.addCircleFilled(.{ .p = .{ origin[0] + led_radius, origin[1] + led_radius }, .r = led_radius, .col = if (on) lit_color else dark_color });
        zgui.dummy(.{ .w = led_radius * 2, .h = led_radius * 2 });
        zgui.sameLine(.{});
        zgui.textUnformatted(component.label);
    }

    fn drawButton(self: *Panel, inputs: *input_panel.Panel, session: *Session, component: model.Component, index: usize) void {
        var label: [96:0]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&label, "{s}##button", .{component.label}, 0) catch return;
        _ = zgui.button(text, .{ .w = 120 });
        const down = zgui.isItemActive();
        if (index >= max_buttons or down == self.held[index]) return;
        self.held[index] = down;
        // Pressed is the active level of the pin.
        const high = down != component.active_low;
        inputs.setPin(session, component.pins[0], if (high) 1 else 0);
    }

    fn drawSegments(session: *Session, component: model.Component) void {
        if (component.pins.len != 8) return;
        const width: f32 = 44;
        const height: f32 = 78;
        const thick: f32 = 7;
        const origin = zgui.getCursorScreenPos();
        const list = zgui.getWindowDrawList();
        const x = origin[0] + 4;
        const y = origin[1] + 4;
        const mid = height / 2;
        // a, b, c, d, e, f, g: horizontal bars span the width, vertical ones half the height.
        const bars = [7][4]f32{
            .{ thick, 0, width - thick, thick },
            .{ width - thick, thick, width, mid - thick / 2 },
            .{ width - thick, mid + thick / 2, width, height - thick },
            .{ thick, height - thick, width - thick, height },
            .{ 0, mid + thick / 2, thick, height - thick },
            .{ 0, thick, thick, mid - thick / 2 },
            .{ thick, mid - thick / 2, width - thick, mid + thick / 2 },
        };
        for (bars, 0..) |bar, pin| {
            list.addRectFilled(.{
                .pmin = .{ x + bar[0], y + bar[1] },
                .pmax = .{ x + bar[2], y + bar[3] },
                .col = if (lit(session, component, pin)) lit_color else dark_color,
            });
        }
        list.addCircleFilled(.{ .p = .{ x + width + 8, y + height - 3 }, .r = 3.5, .col = if (lit(session, component, 7)) lit_color else dark_color });
        zgui.dummy(.{ .w = width + 20, .h = height + 8 });
        zgui.sameLine(.{});
        zgui.textUnformatted(component.label);
    }
};
