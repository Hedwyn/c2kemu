//! Small data structures and threading helpers shared by the emulator's modules.
//!
//! @date: 09.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const Ring = @import("ring.zig").Ring;
pub const platform = @import("platform.zig");
pub const Waker = @import("waker.zig").Waker;
pub const Spool = @import("spool.zig").Spool;
pub const SpoolThread = @import("spool.zig").SpoolThread;

test {
    std.testing.refAllDecls(@This());
    _ = @import("platform.zig");
    _ = @import("ring.zig");
    _ = @import("spool.zig");
}
