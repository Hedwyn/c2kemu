//! Small ImGui helpers: zgui's formatted dim text does not build with this Zig.
//!
//! @date: 01.12.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const zgui = @import("zgui");

const dim_color = [4]f32{ 0.55, 0.58, 0.64, 1 };

/// Formatted text in a muted color.
pub fn textDim(comptime fmt: []const u8, args: anytype) void {
    zgui.textColored(dim_color, fmt, args);
}
