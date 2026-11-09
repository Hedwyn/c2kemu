//! Small data structures shared by the emulator's modules.
//!
//! @date: 09.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");

pub const Ring = @import("ring.zig").Ring;

test {
    std.testing.refAllDecls(@This());
    _ = @import("ring.zig");
}
