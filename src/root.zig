//! C2000 (C28x) emulator library: emulated memory, executable loading, CPU core.
//!
//! @date: 26.10.2026
//! @author: Baptiste Pestourie

pub const memory = @import("memory.zig");
pub const elf = @import("elf.zig");
pub const loader = @import("loader.zig");
pub const decode = @import("decode.zig");
pub const cpu = @import("cpu.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("cpu_test.zig");
}
