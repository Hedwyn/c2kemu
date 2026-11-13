---
milestone: M12
depends: []
---

# M12 Windows support

## Scope
Native Windows (x86-64) build and run of `c2kemu`, without WSL. Sub-milestones M12.1-M12.7. Linux-only pieces today: eventfd/ppoll wake-ups (`util/waker.zig`, `util/spool.zig`, `vbus/can/host_io.zig`), CPU affinity and sysfs topology (`affinity.zig`), `prctl` timer slack (`pacing.zig`), SocketCAN (`canzig` `socketcan` module), `$HOME`/POSIX assumptions in tools, `tools/realtime_check.py` (vcan).

## Done when
* All of M12.1-M12.7 done; `docs/reference/device-support.md` lists Windows as supported.
