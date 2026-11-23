//! Test plugin: the plant of `plant_model.zig` as an analog input (the
//! voltage) and a pin tap (the pin driving it). One plant per process, shared
//! by the instances of both roles.
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const c2k = @import("c2k_plugin");
const model = @import("plant_model.zig");

var plant: model.Plant = .{ .gpa = std.heap.page_allocator };

fn create(_: *const c2k.Host, _: c2k.Role) callconv(.c) ?*anyopaque {
    return &plant;
}

fn destroy(_: *anyopaque) callconv(.c) void {}

fn onEdge(_: *anyopaque, now: c2k.Time, _: [*:0]const u8, level: bool) callconv(.c) void {
    plant.onEdge(now.ps, level) catch {};
}

fn microvolts(_: *anyopaque, now_ps: u64, _: [*:0]const u8) callconv(.c) i64 {
    return plant.microvolts(now_ps);
}

pub const descriptor: c2k.Plugin = .{
    .abi_version = c2k.abi_version,
    .name = "test_plant",
    .create = create,
    .destroy = destroy,
    .analog_input = &.{ .microvolts = microvolts },
    .pin_tap = &.{ .on_edge = onEdge },
};
