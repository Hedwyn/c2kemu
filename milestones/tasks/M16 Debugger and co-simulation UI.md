---
milestone: M16
depends: ["[[M13 Debugger]]", "[[M14 Co-simulation]]"]
---

# M16 Debugger and co-simulation UI

## Scope
One native UI for the two front ends of the emulator, sharing one data model: debugging a firmware (source,
stepping, breakpoints, variables, memory, registers) and following a co-simulation (plant signals, injected inputs,
device outputs). Today the debugger is reached through DAP editors and the signals through VCD viewers, separately.

Principle: every panel is a watch view. A panel holds expressions evaluated against sources and drawn by a
visualizer. Sources: C expressions over target memory, MMIO registers, trace-bus signals (pins, PWM, internal
signals, markers), co-simulation inputs and outputs, plugin signals, emulator figures (cycles, emulated time,
SYSCLK, lag, dropped events). Visualizers: value row, tree, time plot, digital lane, XY plot, bitfields, hex grid,
state lane, array plot, source text, disassembly, LED/gauge, input control. A firmware variable and a plant voltage
can then share one plot. All panels use one time axis: emulated picoseconds.

Architecture:
* The UI is a separate executable; the emulator stays headless. Co-simulation runs the emulator inside another
  process (FMU, lockstep slave) that cannot own a window, and the emulation thread must never wait on rendering.
* Link: control over DAP (requests and events already implemented) extended with custom requests; samples over a
  binary stream, batched per run slice.
* Stack: raylib (raylib-zig) for window, input and GL; Dear ImGui and ImPlot through zgui (Zig build and API);
  rlImGui (raylib-extras, vendored) as the raylib backend of ImGui. Single resizable window, no detachable panels.
* Panel layout: our own split tree (directions, ratios, minimum sizes, tabs) pinning ImGui windows to its rects;
  ImGui's own flow inside panels. Clay as layout solver is an option, decided in [[M16.3 UI skeleton]].

Sub-milestones:
* [[M16.1 Watch protocol]]: what the UI subscribes to and how samples reach it.
* [[M16.2 Live variable sampling]]: firmware variables streamed while the run goes on.
* [[M16.3 UI skeleton]]: window, stack integration, panel split tree, run controls, connection to a run.
* [[M16.4 Plot panel]]: time plots and digital lanes over any source.
* [[M16.5 Watch panel and view rules]]: the generic watch panel and its visualizers.
* [[M16.6 Source view]]: source and disassembly viewer.
* [[M16.7 Debugger panels]]: call stack, memory, registers, peripheral registers, breakpoints, history.
* [[M16.8 Layout persistence and commands]]: saved layouts, command palette, key bindings.
* [[M16.9 Co-simulation panels]]: input controls, board widgets.
* [[M16.11 CAN log and command panel]]: CAN log and CAN commands.
* [[M16.10 Peripheral register bitfields]]: bitfield names and values of the peripheral registers, in the emulator.
* [[M16.13 Observable headless runs]]: attach the UI to a run started headless, detach, attach again.
* [[M16.14 Layout files and panel defaults]]: layout files saved and loaded by the user; panels with nothing to show hidden by default.
* [[M16.15 UI file]]: `[ui]` and `[[component]]` move out of the board file into `ui.toml`.
* [[M16.17 System view panel]]: diagram of the device and of what the board file wires to it, with live values.
* [[M16.18 Plugin manifest]]: optional compile-time manifest that lets plugins describe themselves to the System view.

Order: M16.1 then M16.3; M16.2, M16.4 and M16.5 after M16.3, in any order; M16.6 and M16.7 need M16.5's watch
widgets; M16.8 and M16.9 last.

Out of scope: multi-window / detachable panels, web build (backlog), editing source files.

## Done when
* All of M16.1-M16.11 done. A user opens a firmware image in the UI, runs it, stops at a breakpoint in the source
  view, inspects locals, and plots a firmware variable next to a plant signal of a lockstep or plugin co-simulation
  on one time axis, without a DAP editor or a VCD viewer.
