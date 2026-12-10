# UI file

The UI file (`ui.toml`) tells the [UI](../how-to/ui.md) of a debug session what to drive and
draw: pins it sets, parts of the board it shows, CAN buses it follows. It is separate from the
[board file](board-file.md), which describes the board alone.

The emulator reads it in runs with a debug session (`--dap`, `--observable`, `--ui`) or with
`--ui_file`; a plain headless run never opens it. It is loaded after the board file, which
must exist (`--board`). Without a UI file the pins sit at their idle level (a GPIO pin low,
an analog pin at mid-scale), and the UI has no inputs, parts or CAN buses to show.

| Selection | |
|---|---|
| `--ui_file <file>` | this file |
| none | `ui.toml` in the directory of the board file, when it exists |

Under `--lockstep` the master drives the pins and the CAN buses: a UI file using `inputs`, `can`, `can_db` or button components is rejected; the other entries apply.

```toml
inputs = ["analog.A2", "gpio.GPIO8"]
can = ["MCANA"]
can_db = "commands.kcd"
preloaded_signals = [
  "gpio.GPIO23",
  { signal = "buck_plant.il1_mA", label = "Inductor current" },
]

[view]
source = false
can = true

[[component]]
kind = "led"
pin = "GPIO23"
label = "LED1"
```

Unknown keys are rejected; errors name the file and the line.

## Keys

| Key | Type | Description |
|---|---|---|
| `inputs` | array of strings | pins the UI drives, named as in [`[lockstep]`](board-file.md#lockstep): `analog.<pin>` (set in the quantity of the pin when it has an `[analog_scale]`, in volts otherwise) or `gpio.GPIO<n>`. A pin takes one source: it cannot also be in `[analog]`, `[gpio]` or `[lockstep]` of the board file, nor a participant |
| `can` | array of strings | CAN modules (`MCANA`, `CANA`, ...) the CAN panel shows and sends frames on. Each needs a node on the board: a [`[[can]]`](board-file.md#can) entry without `script`, which acknowledges frames in every run and sends what the panel queues |
| `can_db` | string | signal database in KCD (Kayak XML) format (relative paths as for `[[can]]` scripts). The panel names and decodes the frames of its messages and builds frames from signal values. The `<Bus>` of the file named like the module is used, or the only bus of the file. Needs `can` |

| `preloaded_signals` | array of strings or tables | signals the UI follows and plots (one plot each) as soon as the run lists them, named by their label as with `--plot` (no globs). Added to the `--plot` options. A name the run does not list gives a console warning. An entry is a string (the signal label) or a table `{ signal = "...", label = "..." }`: `signal` is required, `label` is the name the plot shows for it instead of the signal label (non-empty; it changes the display only, not the lookup or the VCD export). A signal listed twice is an error |

The UI sets a value at any time; the emulator applies it at the start of its next run slice,
stamped with the emulated time reached then (a value set while the run is stopped applies
when it resumes). The Inputs panel lists the pins of other sources read-only, with their owner.

## `[view]`

One boolean per panel, named as in the layout file: `source`, `stack`, `locals`, `breakpoints`,
`flow`, `postmortem`, `signals`, `plot`, `inputs`, `board`, `can`, `system`, `watch`, `registers`,
`memory`, `peripherals`, `console`.

| Value | Panel at start |
|---|---|
| `false` | hidden |
| `true` | shown, even with nothing to show |
| absent | hidden when it has nothing to show (no line information, no signals, no `inputs`...), shown otherwise |

An unknown panel name gives a console warning and is ignored.

`preloaded_signals` and `[view]` apply once, when the UI links to the run; the View menu and
the plots stay the user's afterwards. With `--layout <file>` on the UI neither applies: the
layout file holds the plots and the panel visibility. An emulator without the `c2k/ui/config`
request leaves the availability rule alone.

## `[[component]]`

Parts of the board the Board panel draws:

| Key | Type | Default | Description |
|---|---|---|---|
| `kind` | string | required | `"led"` (follows its pin), `"button"` (holds its pin at the pressed level while the mouse button is down; the pin is an input of the UI), `"segment7"` (a 7-segment display) |
| `pin` | string | required for `led`, `button` | `GPIO<n>` |
| `pins` | array of strings | required for `segment7` | eight `GPIO<n>`: segments a to g, then the decimal point |
| `label` | string | the pin | name shown next to the part |
| `active_low` | boolean | `false` | lit (or pressed) when the pin is low; a button idles high, a display is a common anode |

LEDs and displays read the pin level from the [sample stream](watch.md), which the panel
subscribes to when it draws them.
