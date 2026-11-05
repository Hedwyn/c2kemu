//! Virtual buses: how on-chip communication peripherals (I2C, later CAN, SPI,
//! SCI) reach what lies off-chip (memories, other ECUs, host tools).
//!
//! Each protocol has its own bus, with its own interface, carrying its traffic at
//! transaction level rather than pin level. Off-chip devices are targets on that
//! bus (answering transactions); taps observe the traffic without influencing it.
//! One folder per protocol holds the bus and, next to it, the register adapter:
//! the `mmio.Device` turning the peripheral's register sequences into bus calls.
//! The rest of the emulator only sees the adapter.
//!
//! Bus calls are synchronous inside the emulation step, which keeps runs
//! deterministic, and carry the current emulated time.
//!
//! @date: 05.11.2026
//! @author: Baptiste Pestourie

const std = @import("std");

pub const i2c = @import("i2c/bus.zig");
pub const i2c_controller = @import("i2c/controller.zig");
pub const i2c_taps = @import("i2c/taps.zig");

test {
    std.testing.refAllDecls(@This());
}
