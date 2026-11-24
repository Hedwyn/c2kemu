# Debug a stopped run

When an image stops somewhere unexpected, the program counter alone does not
say how execution got there. A return to address 0 and a call through a null
pointer both end in `address 0`, whoever caused it. This page shows how to find
the culprit without a debugger attached, and how to get the same data from one.

## Keep a control-flow history

`--history <n>` keeps the last *n* taken branches, calls, returns and interrupt
entries (rounded up to a power of two), each with its cycle count:

```
zig-out/bin/c2kemu fw.out --history 64
```

The history is printed after the stop reason. The cost on a run is small
(about 3 % on the `control_loop` example with 1024 entries); without
`--history` nothing is recorded and the run is as fast as before.

```
last 3 of 3 control transfers (oldest first):
            41  call      0x008000 <start> -> 0x008100 <outer>
            49  call      0x008100 <outer> -> 0x008200 <inner>
            57  return    0x008200 <inner> -> 0x000000
```

Entry kinds: `branch` (taken jumps and conditional branches), `call`, `return`,
`interrupt` (entry into a handler, the source is the address it returns to)
and `iret`.

## Read a fault report

An emulation error (illegal instruction without a usable vector, access to
unmapped memory, interrupt vector null or not executable) stops the run with a
report:

* the error, with the address for an unmapped access;
* the PC of the offending instruction, its words and its disassembly;
* the registers;
* the stack words around SP (SP marked `>`);
* the control-flow history, when `--history` is on, with function names.

A zero word is an `ITRAP0`: execution falling into cleared memory ends as an
illegal instruction at the address it reached. The last history entry is the
jump that did it.

## Stop on the jump into zeroed memory

`--stop_on_null_exec` stops before the CPU executes a zero word and prints the
report there, instead of after the illegal-instruction trap. It turns on a
history of 64 entries unless `--history` asks for more. The last entry is the
call or return that went wrong, its source being the offending instruction.

## Find who corrupts memory

`--watch_write 0x9000` (or a symbol, or `0x9000+4` for four words, several
comma-separated) stops after the instruction that writes the range and names
it:

```
0x009000 written by the instruction at 0x008042 <task_step+0x6>, value 0x0000
```

PC is then on the next instruction. Use it on a return address slot or a saved
frame when a stack gets destroyed.

## From a debugger

With `--dap`, the history stays available to the debugger: the custom request
`c2k/controlFlowHistory` returns the newest `count` entries (all by default),
oldest first, each with `cycle`, `kind`, `source`, `target` and, when known,
`sourceName` and `targetName`. Enable the ring with `--history <n>` (or the
`history` launch option). `--stop_on_null_exec` and `--watch_write` do not
apply to a debugger session: set an instruction breakpoint or a data
breakpoint instead (see [Debug firmware](debug.md)).
