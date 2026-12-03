//! Debug Adapter Protocol backend: lets editors (Neovim through nvim-dap, VS
//! Code) drive an emulator run. `transport.zig` carries the messages,
//! `protocol.zig` frames and encodes them, `server.zig` runs the session,
//! `views.zig` shows registers, memory, code and the call stack,
//! `variables.zig` program variables and expressions, `sources.zig` maps
//! source paths between the build and the editor.
//!
//! @date: 16.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const protocol = @import("protocol.zig");
pub const transport = @import("transport.zig");
pub const server = @import("server.zig");
pub const views = @import("views.zig");
pub const sources = @import("sources.zig");
pub const variables = @import("variables.zig");

pub const Server = server.Server;
pub const Clients = server.Clients;

test {
    std.testing.refAllDecls(@This());
}
