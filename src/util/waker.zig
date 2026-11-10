//! Wake-up of a thread sleeping on an eventfd (Linux), for producers handing
//! it work through shared memory (rings, atomics), e.g. the host I/O thread.
//!
//! The sleeper announces it sleeps (`announceSleep`), then checks its inputs
//! once more before sleeping. A producer publishes its input, then reads the
//! announcement (`wake`): the two cannot both miss each other, and the eventfd
//! is only written (one syscall) when the thread sleeps. Both sides access
//! `sleeping` with sequentially consistent read-modify-write operations, which
//! order the accesses to the inputs around them.
//!
//! @date: 09.11.2026
//! @author: Baptiste Pestourie
//! SPDX-License-Identifier: LGPL-3.0-only

const std = @import("std");

pub const Waker = struct {
    /// Eventfd the thread waits readable on.
    fd: std.posix.fd_t,
    sleeping: std.atomic.Value(u32) = .init(0),

    /// Producer, after publishing its input.
    pub fn wake(self: *Waker) void {
        if (self.sleeping.fetchAdd(0, .seq_cst) == 0) return;
        const one: u64 = 1;
        _ = std.os.linux.write(self.fd, std.mem.asBytes(&one), @sizeOf(u64));
    }

    /// Sleeping thread, before the last check of its inputs.
    pub fn announceSleep(self: *Waker) void {
        _ = self.sleeping.swap(1, .seq_cst);
    }

    pub fn announceWake(self: *Waker) void {
        self.sleeping.store(0, .monotonic);
    }
};
