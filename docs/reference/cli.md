# Command line

```
c2kemu <program> [options]
c2kemu --dap <stdio|port> [<program>] [options]
c2kemu <program> --observable [--name <name>] [--dap <port>] [options]
c2kemu <program> --ui [--name <name>] [--dap <port>] [options]
```

`<program>`: C28x executable (`.out`, ELF or COFF) or Intel hex image
(`hex2000 --romwidth=16 --memwidth=16 -i`). Left out with `--dap` when the
debugger launches the program.

`c2kemu --help` prints the same list, with short option names.

Durations are written as a number and a unit: `10s`, `250ms`, `50us`.

## Run limits

| Option | Value | Default | Description |
|---|---|---|---|
| `--max_cycles` | integer | none | stops after this many CPU cycles; `0` for no limit |
| `--max_time` | duration | none | stops after this much emulated time |
| `--stop_at` | symbol | none | stops when execution reaches the symbol |
| `--stop_on_null_exec` | flag | off | stops before the CPU executes a zero word (call through a null pointer, return to address 0) and reports the jump that got there; keeps 64 control transfers unless `--history` asks for more. Not combined with `--dap` nor `--observable` |
| `--watch_write` | `<address \| symbol>[+<words>]`, comma-separated | none | stops after an instruction writes one of the words and names the writer. Not combined with `--dap` nor `--observable` |
| `--history` | integer | 0 (off) | keeps the last N taken branches, calls, returns and interrupt entries (rounded up to a power of two); printed at the end of the run and in fault reports, served to debuggers by `c2k/controlFlowHistory` |

## Images and boot

| Option | Value | Default | Description |
|---|---|---|---|
| `--boot` | `auto`, `flash`, `app`, address | `auto` | start address: `flash` 0x80000, `app` entry point of the image (`elf` is an alias), an address such as `0x88000`, `auto` flash when the image programs 0x80000, app otherwise |
| `--load` | file | none | other image loaded after the program, executable (ELF, COFF) or Intel hex; repeatable |
| `--flash_image` | file | none | flash and OTP content: restored before loading images, saved at the end of the run |

## Board and host interfaces

| Option | Value | Default | Description |
|---|---|---|---|
| `--board` | file | LAUNCHXL-F28P65X, no external part | [board file](board-file.md) |
| `--ui_file` | path | `ui.toml` beside the board file | [UI file](ui-file.md): pins the UI drives, parts it draws, CAN buses it shows. Needs `--board`; read by runs with `--dap`, `--observable` or `--ui`, or when given; under `--lockstep`, rejected if it uses `inputs`, `can`, `can_db` or button components (the master drives them) |
| `--can` | `<module>:<interface>[,...]` | none | bridges CAN modules of the device (F28P65x: `MCANA`, `MCANB`, `CANA`; F28004x: `CANA`, `CANB`) to host CAN interfaces: SocketCAN on Linux, PEAK PCAN channels (`PCAN_USBBUS1`...) on Windows |
| `--can_bit_rate` | bit/s | 500000 | Windows only: bit rate of the PCAN channels opened by `--can`; ignored on Linux |
| `--list_plugins` | flag | | lists the plugins compiled in and exits |

## Real time

| Option | Value | Default | Description |
|---|---|---|---|
| `--real_time_mode` | `fast`, `lazy`, `accurate`, `lockstep` | `accurate` with `--can`, `lockstep` with `--lockstep`, `fast` otherwise | how emulated time follows the wall clock |
| `--real_time_resolution` | duration | `100us` | `lazy`, `accurate`: emulated time between host interface polls (and pacing points in `accurate`) |
| `--can_late_tolerance` | duration | `1ms` | `lazy`, `accurate`: how long past its due time a frame sent to the host may leave before it is reported late |
| `--real_time_cpu` | CPU number, `none` | CPU the emulator starts on | `lazy`, `accurate`: CPU the emulation thread is pinned to |
| `--lockstep` | TCP port, `unix:<path>` | none | `lockstep` mode: waits for a master that owns emulated time, on `127.0.0.1:<port>` (`0`: a free port, printed at startup) or on a Unix socket. See [Lockstep session](lockstep.md). Not combined with `--can`, `--real_time_resolution`, `--real_time_cpu` |
| `--lockstep_timeout` | duration | `10s`, none with `--dap` (but `10s` with `--observable`) | `lockstep` mode: longest wait for the next grant before the run stops (`grant_timeout`); `0s` for none |

## Debugger

| Option | Value | Default | Description |
|---|---|---|---|
| `--dap` | `stdio`, TCP port | none | serves a debugger over the Debug Adapter Protocol, on stdin / stdout or on `127.0.0.1:<port>` (one client at a time). The run waits at its entry point until the debugger is configured (`configurationDone`); its text output goes to the debugger. Not combined with `--stop_at` nor `--vcd_mark` |
| `--observable` | flag | off | the run starts at once, as without a debugger, and debuggers and the UI attach to it and detach from it while it goes on, one at a time, on `127.0.0.1:<port>` of `--dap` (a free port without it). `--name` tells the run apart in `c2kemu-ui --attach`. Text output stays on the terminal and also goes to an attached debugger. Not combined with `--stop_on_null_exec` nor `--watch_write` |
| `--ui` | flag | off | `--observable`, and the run opens `c2kemu-ui` (next to `c2kemu`) attached to itself once it is listed. The UI is a process of its own: closing it detaches, the run goes on; the run ending leaves it open, showing the run ended; Ctrl-C in the terminal stops the run only. A `c2kemu-ui` missing or failing to start is reported, and the run goes on, observable |
| `--name` | text | the program's file name | with `--observable`, `--ui` or `C2KEMU_OBSERVABLE`: name the run is listed under in `c2kemu-ui --attach` |

Without a program on the command line, the debugger starts the run with a
`launch` request whose arguments are the options above under the same names
(`max_cycles`, `board`, `can`, ...), plus `program`, `load` and `export` (lists
of strings for the last two), `cwd` (directory relative paths are taken from)
and `stop_on_entry`. With a program, the run is configured by the command line
and the debugger sends `attach` instead. Both requests take `sourceMap`, an
object of path prefixes, as built to as seen by the editor
(`{"/build/src": "/home/me/project/src"}`), for programs built elsewhere.

Detaching: on a TCP port, a debugger that attached to the run of the command
line may leave without ending it: `disconnect` with `terminateDebuggee` false
(the default after `attach`), or, on an observable run, its connection closing
(elsewhere a closed connection ends the run, as when an editor or the UI that
started it goes away). Its breakpoints, data
breakpoints, exception filters, variable watches, stream subscriptions and
speed are cleared, a CPU it stopped resumes, and the next debugger attaches to
the run where it is. `terminate`, or `disconnect` with `terminateDebuggee`,
ends the run. A debugger connecting while another one is attached has its
connection closed. A launched run, or one on stdio, ends with its debugger.

Observable runs (`--observable`):

* `C2KEMU_OBSERVABLE=1` in the environment makes a plain run (a program, no
  `--dap`) observable, as `--observable`: set it in a development shell and
  leave it out in CI, and the command of a test procedure stays the same.
  Empty or `0`: no effect. With `--stop_on_null_exec` or `--watch_write` the
  run stays plain, with a note.

* No hold at the entry point: `attach` joins the run where it is, and
  `configurationDone` only completes the handshake. Without a debugger,
  nothing is traced for the stream and no breakpoint is set.
* As without a debugger, an `ESTOP0` / `ESTOP1` ends the run, a debugger
  attached or not; `--stop_at` and `--vcd_mark` work.
* Run registry: the run is listed, for `c2kemu-ui --attach`, in a file named
  after its process id in `$XDG_RUNTIME_DIR/c2kemu/` (`/tmp/c2kemu-<uid>/`
  without it; `%LOCALAPPDATA%\c2kemu\run\` on Windows), with its debug port,
  program, board file, name and start time. The file is removed when the run
  ends, Ctrl-C and `SIGTERM` included; one left by a killed run is deleted by
  the next listing.
* Attaching and detaching do not change what the run computes: a lockstep
  master or a scripted procedure sees the same run, as long as the debugger
  does not stop the CPU (emulated time stops with it, and a lockstep master
  waits meanwhile).

Supported debugging:

* Run control: one thread (`CPU1`), pause, continue. `next`, `stepIn` and
  `stepOut` follow the source lines (`next` steps over calls, `stepIn` stops
  in called functions that have line information, past their prologue,
  `stepOut` returns to the caller); with the `instruction` granularity, and
  `stepInstruction`, they step by instruction. Interrupts taken during a step
  run without stopping.
* Breakpoints: on source lines (a line without code moves to the next one
  with code), on functions (`main`, assembly routines by their symbol), on
  instructions, on data (read, write or both, on a word range), and on
  exceptions: `illegal_instruction` and `nmi` stop in the handler, entered;
  `watchdog_reset` stops before a watchdog or NMI watchdog reset, which
  happens when the run resumes.
* Breakpoint options (source, function and instruction breakpoints):
  conditions, hit conditions (`N` or `>= N`: from the Nth hit on, `> N`,
  `== N`, `< N`, `<= N`, `% N`: every Nth) and log points (source breakpoints;
  `{expression}` is replaced by its value, the run does not stop). A
  condition that cannot be evaluated stops the run, with a message.
* Variables: each stack frame has `Locals` (parameters and locals) and
  `Globals` scopes, the innermost one also `Registers` (core, status flags,
  FPU). Structures, arrays and pointers expand; `setVariable` writes
  variables, members, elements and registers, its value being an expression;
  `setExpression` writes the object an expression names.
  Variables held in registers are only known in the innermost frame.
* Expressions (conditions, log points, watches, hovers, debug console): C
  expressions over numbers (integer and floating-point), the variables
  visible in the frame (locals and parameters, then globals), enumeration
  constants and registers (`$acc`, `$xar4`, `$pc`). Member access (`.`,
  `->`), indexing, `*`, `&`, casts to C types and typedefs
  (`(uint16_t)x`, `(struct S *)0x9000`), and the C arithmetic, comparison,
  bitwise and logical operators. Sizes and pointer arithmetic count 16-bit
  words, as on the C28x.
* Views: memory reads and writes, disassembly in TI syntax, the call stack
  with source positions, loaded sources and source contents (`source`).

Addresses are word addresses, as in TI's tools (`0x008000`). Memory and
instruction references are an address, a symbol of the program (`main`,
`counter`, with or without the `_` prefix of COFF names), either followed by
`+n` / `-n`. Memory requests count bytes, two per word, low byte first;
instruction breakpoint offsets count words. A data breakpoint on a symbol
covers the whole object.

## Output

| Option | Value | Default | Description |
|---|---|---|---|
| `--log_pins` | flag | off | prints GPIO pin changes as they happen |
| `--log_bus` | globs | none | prints the transactions of the board buses, e.g. `i2c.*`, and the frames of the CAN buses in use, e.g. `can.*` (candump format) |
| `--stats` | flag | off | prints executed instructions and emulation speed at the end |
| `--export` | `<kind>:<file\|->` | none | exports traced signals; repeatable. Kinds: `vcd` |
| `--vcd` | file | none | short for `--export vcd:<file>` |
| `--vcd_signals` | globs | `gpio.*,marker.*` | [signals](signals.md) exported to VCD |
| `--vcd_mark` | symbols | none | adds a `marker.<symbol>` signal pulsing when execution reaches each symbol |
| `--flush_ms` | integer | 50 | wall-clock time between writes of exports streamed to stdout or a named pipe |

With an export to stdout (`-`) or `--dap stdio`, the emulator's text output
goes to stderr.

## Output format

```
device: F28P65x
entry point: 0x000000

sections (words):
  codestart        0x000000 0x000002  RAMM0
  ...

global symbols:
  0x00c3f9 main
  ...

run:
cycle         4398 0.000630230002 s: GPIO12 = 1
stopped at 0x0001b1 after 400000003 cycles, 2.000608255002 s (cycle_budget)
```

* Sections: name, run address and size in 16-bit words, memory region.
* Run lines: CPU cycle count, emulated time in seconds, event.
* Last line: PC, cycles, emulated time and stop reason.

| Stop reason | Cause |
|---|---|
| `cycle_budget` | `--max_cycles` reached |
| `time_limit` | `--max_time` reached |
| `--stop_at` symbol | execution reached the symbol |
| `ESTOP0` | firmware executed `ESTOP0` or `ESTOP1` |
| `null_execution` | `--stop_on_null_exec`: the CPU is about to execute a zero word |
| `watch_write` | `--watch_write`: a watched word was written |
| emulation error | unsupported instruction or access; a fault report is printed (see [Debug a stopped run](../how-to/post-mortem.md)) |
| Ctrl-C | interrupted by the user |

After the run, when relevant: number of device resets, ignored writes to
flash, real-time report (drift, late slices, largest lag, real-time load, late
host frames).

## Flash image file

File written by `--flash_image`: the magic `C2KFLASH`, then for each flash
and OTP region of the memory map its start address and length in words,
followed by the words, little-endian.
