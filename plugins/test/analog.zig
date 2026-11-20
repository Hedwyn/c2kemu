//! Test plugin, Zig version of analog.c: analog input source, parameter
//! `shape` (constant, ramp, step, noslope), `from_uv`, `to_uv`, `period_us`,
//! `step_at_us`.
//!
//! @date: 20.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");
const c2k = @import("c2k_plugin");

const Shape = enum { constant, ramp, step, noslope };

const Source = struct {
    shape: Shape = .constant,
    from_uv: i64 = 0,
    to_uv: i64 = 0,
    period_ps: u64 = 0,
    step_at_ps: u64 = 0,

    fn cast(instance: *anyopaque) *const Source {
        return @ptrCast(@alignCast(instance));
    }
};

fn create(host: *const c2k.Host, _: c2k.Role) callconv(.c) ?*anyopaque {
    var shape_name: [*:0]const u8 = "constant";
    var source: Source = .{};
    var period_us: i64 = 0;
    var step_at_us: i64 = 0;
    if (host.param_string(host.ctx, "shape", &shape_name) == .invalid or
        host.param_int(host.ctx, "from_uv", &source.from_uv) == .invalid or
        host.param_int(host.ctx, "to_uv", &source.to_uv) == .invalid or
        host.param_int(host.ctx, "period_us", &period_us) == .invalid or
        host.param_int(host.ctx, "step_at_us", &step_at_us) == .invalid) return null;
    source.shape = std.meta.stringToEnum(Shape, std.mem.span(shape_name)) orelse {
        host.reject(host.ctx, "unknown shape");
        return null;
    };
    source.period_ps = @as(u64, @intCast(period_us)) * 1_000_000;
    source.step_at_ps = @as(u64, @intCast(step_at_us)) * 1_000_000;
    const self = std.heap.page_allocator.create(Source) catch return null;
    self.* = source;
    return self;
}

fn destroy(instance: *anyopaque) callconv(.c) void {
    std.heap.page_allocator.destroy(@constCast(Source.cast(instance)));
}

fn microvolts(instance: *anyopaque, now_ps: u64, _: [*:0]const u8) callconv(.c) i64 {
    const self = Source.cast(instance);
    switch (self.shape) {
        .step => return if (now_ps < self.step_at_ps) self.from_uv else self.to_uv,
        .ramp, .noslope => {
            if (self.period_ps == 0) return self.from_uv;
            const span: i128 = self.to_uv - self.from_uv;
            const phase: i128 = now_ps % self.period_ps;
            return self.from_uv + @as(i64, @intCast(@divTrunc(span * phase, self.period_ps)));
        },
        .constant => return self.from_uv,
    }
}

fn slope(instance: *anyopaque, now_ps: u64, _: [*:0]const u8, uv_per_ps: *f64, valid_until_ps: *u64) callconv(.c) void {
    const self = Source.cast(instance);
    uv_per_ps.* = 0;
    valid_until_ps.* = std.math.maxInt(u64);
    switch (self.shape) {
        .step => if (now_ps < self.step_at_ps) {
            valid_until_ps.* = self.step_at_ps;
        },
        .ramp => if (self.period_ps != 0) {
            uv_per_ps.* = @as(f64, @floatFromInt(self.to_uv - self.from_uv)) / @as(f64, @floatFromInt(self.period_ps));
            valid_until_ps.* = now_ps - now_ps % self.period_ps + self.period_ps;
        },
        .noslope => valid_until_ps.* = now_ps + 1,
        .constant => {},
    }
}

pub const descriptor: c2k.Plugin = .{
    .abi_version = c2k.abi_version,
    .name = "test_analog_zig",
    .create = create,
    .destroy = destroy,
    .analog_input = &.{ .microvolts = microvolts, .slope = slope },
};
