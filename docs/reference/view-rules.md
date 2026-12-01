# View rules

A view rule says how a watch is shown. The watch panel takes a watch as text, `expression` optionally followed by
a rule in brackets:

```text
v_dc [plot: group=bus, unit=V, scale=0.01, sample=isr_end]
status [bits: ready=0, mode=4..7]
state [names: 0=IDLE, 1=RUN, 2=FAULT]
```

A rule is the last `[...]` of the text, set off by a space, whose first word is a visualizer. Anything else is part of
the expression (`in_x[2]` is an index). Options are separated by commas.

## Expressions

* C expressions of the debugger (globals, members, indexes, pointers, arithmetic), read at each stop.
* `$name`: CPU registers (`$acc`, `$st0`).
* `scope.name`: a trace signal of the run (`gpio.GPIO0`), shown live.
* `@time`, `@cycles`, `@sysclk`, `@ratio`, `@lag`, `@dropped`: figures of the status bar.

## Visualizers

| Visualizer | Shows |
| --- | --- |
| `tree` | Value with its members or elements underneath (default). |
| `value` | One row, nothing to expand. |
| `bits` | An integer split into the named fields given as `name=low` or `name=low..high`. |
| `names` | An integer as a name from the table `number=name`. |
| `curve` | An array drawn as a curve under its row. |
| `spark` | The recent history of a sampled value drawn in the row. |
| `plot` | The value is sampled during the run and streamed into a plot of the plot panel. |

`bits` and `names` apply to values the debugger prints as numbers; an enumeration it prints by name is shown as is.

## Options

| Option | Meaning |
| --- | --- |
| `format=` | `hex`, `dec`, `bin`, `char`, `float` (an integer read as the bits of a 32-bit float), `auto`. |
| `unit=` | Unit text, at most 7 characters. |
| `scale=`, `offset=` | Shown value = raw value * scale + offset. Also applied to the trace of a plot. |
| `color=` | `#rrggbb`, color of the trace. |
| `group=` | `plot`: name of the plot that takes the trace; plots of the same group share one. |
| `sample=` | Sampling of the variable during the run: `boundary` (every run slice) or a symbol or address (each time execution reaches it). `plot` and `spark` sample at slice boundaries when it is not given. |

Only variables with a fixed address can be sampled (globals, members, constant indexes); other expressions are read
at stops. A value that differs from the previous stop is highlighted. Values are edited in place with a double click
at a stop; the write goes through the debugger, so it takes effect when the run resumes.

Text of a rule is made and parsed by `src/ui/view_rule.zig`; writing a parsed rule back gives the same text.
