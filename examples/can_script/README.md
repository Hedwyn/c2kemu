# can_script

Scripted CAN traffic on CANA, no host interface and no firmware of its own: the
board file plays a host controller against `dcan_echo`, which echoes every frame
`0x100..0x1FF` with the identifier + 1.

| File | Content |
|---|---|
| `board.toml` | two `[[can]]` entries on CANA: the commands, and a keep-alive repeated every millisecond |
| `commands.log` | a mode frame (`100#01`) at 10 ms and a setpoint frame (`110#00000FA0`) at 12 ms |
| `keepalive.log` | `1F0#AA`, played every 1 ms from 0.5 ms (`repeat`, `offset`) |

From the repository root, with the F28004x build of `dcan_echo` (`make -C examples/dcan_echo DEVICE=f28004x`):

```
zig-out/bin/c2kemu examples/dcan_echo/f28004x/dcan_echo.out \
    --board examples/can_script/board.toml --max_time 16ms --log_bus 'can.*' \
    --vcd can.vcd --vcd_signals 'can.*'
```

`--log_bus` shows the commands, the keep-alive and the firmware's answers
(`101#01`, `111#00000FA0`). The firmware accepts frames from about 6.7 ms, once
its startup is done; frames sent before are acknowledged by the other node but
never seen by the device. `can_script_rx.log` (the `log` key) holds what the
command node received.

The same run in lockstep mode (`--lockstep`, grants of any size from a master)
gives the same log and the same waveforms: CAN scripts run on the emulated time
base. `plugins/test/lockstep_test.zig` checks it.
