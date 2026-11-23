//! Test plugin, Zig version of taps.c: pin tap and analog output tap,
//! recording the changes it is told of in exported arrays (the first 32).
//!
//! @date: 20.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const c2k = @import("c2k_plugin");

const records = 32;

export var c2k_test_taps_zig_live: u32 = 0;
export var c2k_test_taps_zig_edges: u32 = 0;
export var c2k_test_taps_zig_edge_cycle: [records]u64 = @splat(0);
export var c2k_test_taps_zig_edge_ps: [records]u64 = @splat(0);
export var c2k_test_taps_zig_edge_pin: [records]u32 = @splat(0);
export var c2k_test_taps_zig_edge_level: [records]u8 = @splat(0);
export var c2k_test_taps_zig_values: u32 = 0;
export var c2k_test_taps_zig_value_cycle: [records]u64 = @splat(0);
export var c2k_test_taps_zig_value_ps: [records]u64 = @splat(0);
export var c2k_test_taps_zig_value_pin: [records][8]u8 = @splat(@splat(0));
export var c2k_test_taps_zig_value_uv: [records]i64 = @splat(0);

fn create(_: *const c2k.Host, _: c2k.Role) callconv(.c) ?*anyopaque {
    c2k_test_taps_zig_live += 1;
    return &c2k_test_taps_zig_live;
}

fn destroy(_: *anyopaque) callconv(.c) void {
    c2k_test_taps_zig_live -= 1;
}

fn onEdge(_: *anyopaque, now: c2k.Time, pin: [*:0]const u8, level: bool) callconv(.c) void {
    const n = c2k_test_taps_zig_edges;
    c2k_test_taps_zig_edges += 1;
    if (n >= records) return;
    c2k_test_taps_zig_edge_cycle[n] = now.cycle;
    c2k_test_taps_zig_edge_ps[n] = now.ps;
    c2k_test_taps_zig_edge_pin[n] = std.fmt.parseInt(u32, std.mem.span(pin)["GPIO".len..], 10) catch 0;
    c2k_test_taps_zig_edge_level[n] = @intFromBool(level);
}

fn onValue(_: *anyopaque, now: c2k.Time, pin: [*:0]const u8, microvolts: i64) callconv(.c) void {
    const n = c2k_test_taps_zig_values;
    c2k_test_taps_zig_values += 1;
    if (n >= records) return;
    c2k_test_taps_zig_value_cycle[n] = now.cycle;
    c2k_test_taps_zig_value_ps[n] = now.ps;
    const name = std.mem.span(pin);
    @memset(&c2k_test_taps_zig_value_pin[n], 0);
    @memcpy(c2k_test_taps_zig_value_pin[n][0..@min(name.len, 7)], name[0..@min(name.len, 7)]);
    c2k_test_taps_zig_value_uv[n] = microvolts;
}

pub const descriptor: c2k.Plugin = .{
    .abi_version = c2k.abi_version,
    .name = "test_taps_zig",
    .create = create,
    .destroy = destroy,
    .pin_tap = &.{ .on_edge = onEdge },
    .analog_output_tap = &.{ .on_value = onValue },
};
