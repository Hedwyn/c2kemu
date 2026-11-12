//! Semantic test table of the ISA sweep: one entry per instruction form, with
//! the encoding, the CPU state before one execution and the state expected after.
//!
//! `isa_semantic_test.zig` executes every entry under `zig build test`, and
//! `zig build isa-sweep` lists the decoded forms that have no entry. Forms are
//! named as the sweep report names them (`ADD ACC,#imm << s`).
//!
//! Only the fields that are set are initialized or checked.
//!
//! @date: 12.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

pub const Regs = struct {
    acc: ?u32 = null,
    p: ?u32 = null,
    sxm: ?bool = null,
    n: ?bool = null,
    z: ?bool = null,
    c: ?bool = null,
};

pub const Entry = struct {
    /// Form name as printed by the sweep report.
    form: []const u8,
    /// Encoding words, executed from the start of the test code region.
    words: []const u16,
    init: Regs = .{},
    expect: Regs = .{},
};

pub const entries = [_]Entry{
    .{
        .form = "ADD ACC,#imm << s",
        .words = &.{ 0xFF1A, 0x0003 },
        .init = .{ .acc = 1 },
        .expect = .{ .acc = 0xC01, .n = false, .z = false },
    },
    .{
        .form = "MOV ACC,#imm << s",
        .words = &.{ 0xFF20, 0xFFFF },
        .init = .{ .sxm = true },
        .expect = .{ .acc = 0xFFFF_FFFF, .n = true, .z = false },
    },
};
