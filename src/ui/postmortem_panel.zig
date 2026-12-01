//! Post-mortem view of a fault stop (illegal instruction, NMI, watchdog
//! reset): the reason, the instruction the trap was taken at, where the CPU
//! stopped and the control transfers that led there.
//!
//! The trap entry is the newest `interrupt` entry of the control-flow history:
//! its source is the faulting instruction, its target the handler.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const zgui = @import("zgui");
const debug_state = @import("debug_state.zig");
const flow_model = @import("flow_model.zig");
const session_mod = @import("session.zig");
const theme = @import("theme.zig");

const palette = theme.palette;

/// Transfers shown before the stop.
const tail_entries = 8;

/// Draws the view; returns the address (`0x......`) clicked, valid until `entries` changes.
pub fn draw(snapshot: *const session_mod.Snapshot, state: *const debug_state.State, entries: []const flow_model.Entry) ?[]const u8 {
    if (snapshot.state != .held) {
        zgui.textColored(palette.text_disabled, "No stopped program", .{});
        return null;
    }
    if (snapshot.stop_reason != .exception) {
        zgui.textColored(palette.text_disabled, "The last stop is not a fault", .{});
        return null;
    }
    var clicked: ?[]const u8 = null;
    zgui.textColored(palette.fault, "Stopped on {s}", .{snapshot.stopDescription()});
    if (flow_model.lastInterrupt(entries)) |index| {
        const trap = entries[index];
        zgui.text("Faulting instruction:", .{});
        zgui.sameLine(.{});
        if (zgui.selectable(if (trap.source_name.len > 0) addressLabel(trap.source_name) else addressLabel(trap.source), .{ .w = 260 })) clicked = trap.source;
        zgui.text("Handler:", .{});
        zgui.sameLine(.{});
        if (zgui.selectable(if (trap.target_name.len > 0) addressLabel(trap.target_name) else addressLabel(trap.target), .{ .w = 260 })) clicked = trap.target;
    } else {
        zgui.textColored(palette.text_disabled, "No trap entry in the history (the emulator keeps it with --history N)", .{});
    }
    if (state.frames.items.len > 0) {
        const frame = state.frames.items[0];
        zgui.text("Stopped in: {s} ({s})", .{ frame.name, frame.reference });
    }
    zgui.separator();
    zgui.textUnformatted("Last control transfers (newest first)");
    const shown = @min(entries.len, tail_entries);
    for (0..shown) |offset| {
        const entry = entries[entries.len - 1 - offset];
        zgui.text("{d:>12}  {s:<9} {s} -> {s}", .{
            entry.cycle,
            entry.kind,
            if (entry.source_name.len > 0) entry.source_name else entry.source,
            if (entry.target_name.len > 0) entry.target_name else entry.target,
        });
    }
    return clicked;
}

/// A label for `selectable` from text that outlives the frame: ImGui copies it, but needs a sentinel.
fn addressLabel(text: []const u8) [:0]const u8 {
    const buffer = struct {
        threadlocal var storage: [2][160:0]u8 = undefined;
        threadlocal var which: usize = 0;
    };
    buffer.which ^= 1;
    const slot = &buffer.storage[buffer.which];
    const size = @min(text.len, slot.len - 1);
    @memcpy(slot[0..size], text[0..size]);
    slot[size] = 0;
    return slot[0..size :0];
}
