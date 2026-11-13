---
milestone: M13
depends: []
---

# M13 Debugger

## Scope
Debugger support for editors (Neovim first via nvim-dap, VS Code as a second client) through a Debug Adapter Protocol server embedded in `c2kemu`. Sub-milestones M13.1-M13.11.

Source layout:
* `src/debugger/`: run control, breakpoints, unwinder.
* `src/debugger/dwarf/`: DWARF parsing (line table, CFI, DIEs).
* `src/debugger/dap/`: DAP backend (transport, request handlers).

Order: DWARF (M13.1-M13.5), run control (M13.6), DAP (M13.7-M13.11).

## Done when
* All of M13.1-M13.11 done; a C28x EABI `.out` can be debugged from Neovim at source level (breakpoints, step, stack, variables).
