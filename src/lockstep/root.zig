//! Lockstep run mode: an external master owns emulated time. It repeatedly
//! grants the emulator "run until `t`", supplies pin levels and voltages from
//! given time stamps and receives what the device drove, with exact edge times.
//!
//! * `protocol`: framed binary messages;
//! * `session`: the exchange with the master (no socket knowledge), the
//!   `Wiring` of the board file;
//! * `inputs`: the pin drivers the master's inputs feed;
//! * `can_port`: a CAN bus the master sends frames on and receives from;
//! * `transport`: TCP and Unix socket links;
//! * `client`: the master side, for tests and masters written in Zig.
//!
//! @date: 23.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

pub const protocol = @import("protocol.zig");
pub const inputs = @import("inputs.zig");
pub const can_port = @import("can_port.zig");
pub const session = @import("session.zig");
pub const transport = @import("transport.zig");
pub const client = @import("client.zig");

pub const CanPort = can_port.CanPort;
pub const Session = session.Session;
pub const Wiring = session.Wiring;
pub const Link = session.Link;

test {
    @import("std").testing.refAllDecls(@This());
}
