//! Which panels have something to show for a run. A project opened without a layout file starts with the
//! panels that have no data hidden, and the View menu greys their entries with the reason.
//!
//! The predicate is pure: the caller gathers the facts once the run has answered its lists.
//!
//! @date: 03.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

/// What the run holds.
pub const Facts = struct {
    /// The image has line information.
    has_lines: bool = false,
    /// The image has variable information.
    has_variables: bool = false,
    /// Signals of the run (plant, bus, firmware published).
    signal_count: u32 = 0,
    /// Pins the UI drives (`[ui] inputs`).
    input_count: u32 = 0,
    /// Board components (`[[component]]`).
    component_count: u32 = 0,
    /// CAN buses the UI listens to (`[ui] can`).
    can_bus_count: u32 = 0,
};

/// Panels that depend on the run; any other panel is always available.
const Dependent = enum { source, stack, locals, breakpoints, flow, postmortem, signals, plot, inputs, board, can };

/// Why the panel named `name` (a field name of the application's panel enum) has nothing to show, or null
/// when it has.
pub fn reason(facts: Facts, name: []const u8) ?[]const u8 {
    const panel = std.meta.stringToEnum(Dependent, name) orelse return null;
    return switch (panel) {
        .source => if (facts.has_lines) null else "the image has no line information",
        .stack, .locals, .breakpoints, .flow, .postmortem => if (facts.has_lines or facts.has_variables) null else "the image has no debug information",
        .signals, .plot => if (facts.signal_count != 0) null else "the run has no signals",
        .inputs => if (facts.input_count != 0) null else "no `[ui] inputs` in the board file",
        .board => if (facts.component_count != 0) null else "no `[[component]]` in the board file",
        .can => if (facts.can_bus_count != 0) null else "no `[ui] can` in the board file",
    };
}

const testing = std.testing;

test "panels without run dependence are always available" {
    for ([_][]const u8{ "watch", "registers", "memory", "peripherals", "console", "unknown" }) |name| {
        try testing.expectEqual(null, reason(.{}, name));
    }
}

test "source needs line information" {
    try testing.expect(reason(.{}, "source") != null);
    try testing.expect(reason(.{ .has_variables = true }, "source") != null);
    try testing.expectEqual(null, reason(.{ .has_lines = true }, "source"));
}

test "debug panels need lines or variables" {
    for ([_][]const u8{ "stack", "locals", "breakpoints", "flow", "postmortem" }) |name| {
        try testing.expect(reason(.{}, name) != null);
        try testing.expectEqual(null, reason(.{ .has_lines = true }, name));
        try testing.expectEqual(null, reason(.{ .has_variables = true }, name));
    }
}

test "signal panels need signals" {
    for ([_][]const u8{ "signals", "plot" }) |name| {
        try testing.expect(reason(.{}, name) != null);
        try testing.expectEqual(null, reason(.{ .signal_count = 1 }, name));
    }
}

test "board panels need their board file entries" {
    try testing.expect(reason(.{ .component_count = 1, .can_bus_count = 1 }, "inputs") != null);
    try testing.expectEqual(null, reason(.{ .input_count = 2 }, "inputs"));
    try testing.expect(reason(.{ .input_count = 1, .can_bus_count = 1 }, "board") != null);
    try testing.expectEqual(null, reason(.{ .component_count = 1 }, "board"));
    try testing.expect(reason(.{ .input_count = 1, .component_count = 1 }, "can") != null);
    try testing.expectEqual(null, reason(.{ .can_bus_count = 1 }, "can"));
}
