# Licensing

## Relation to Texas Instruments

This project is independent. It is not affiliated with, sponsored or endorsed
by Texas Instruments. "Texas Instruments", "C2000" and "TMS320" are trademarks
of Texas Instruments Incorporated, used here only to name the devices the
emulator is compatible with.

The emulator contains no TI firmware, boot ROM image or TI library code. TI's
software (C2000Ware, the compiler) is obtained from TI and stays under TI's
licenses. The [examples](../getting-started/examples.md) build against it from
a local install.

The emulator recognises some compiler run-time support routines in firmware
images by hashes of their code. The tests run these routines, so the test data
holds their machine code (`src/ti_rts_code.zig`), under the licenses of their
sources in TI's compiler: BSD-3-Clause (Texas Instruments) and SunPro (Sun
Microsystems, for `logf`). That file is only compiled into the test builds,
never into the emulator.

## Which license applies where

| Part | License |
|---|---|
| Emulator (`src/`, `tools/`, `plugins/`, `build.zig`) | LGPL-3.0-only |
| Plugin API (`include/c2k_plugin.h`, `include/c2k_plugin.zig`) | MIT |
| Plugins you write | your choice, including closed source |
| Examples (`examples/`) | MIT, except the linker script (TI's BSD-3-Clause) |
| Test data: TI run-time support routines (`src/ti_rts_code.zig`) | BSD-3-Clause AND SunPro (TI's and Sun's notices in the file) |

Each source file carries an `SPDX-License-Identifier` tag; the tag is
authoritative. The texts are in `LICENSE` (LGPL-3.0), `COPYING` (GPL-3.0, which
the LGPL builds on) and `NOTICE`.

## Using the emulator

* **Running it** (for development, tests, CI): no obligation, commercial use
  included.
* **Distributing it** (modified or not): keep the license texts and notices,
  and make the emulator's source, including your changes to it, available
  under the LGPL.
* **Embedding it** in a larger program: allowed without opening that program,
  as long as users can replace the emulator with a modified version, as the LGPL
  requires.

## Plugins

A [plugin](../how-to/plugins.md) that only uses the plugin API is not a work
based on the emulator. It can be proprietary and its source need not be
published, even when compiled into the emulator build you distribute. The API
headers are MIT so that including them places no condition on the plugin. The
exact wording is the plugin exception in `NOTICE`. A work that goes beyond the
plugin API and uses emulator internals is not covered by it.

## Examples

The files under `examples/` are not part of the LGPL-covered work. They are
original code under the MIT license, plus one linker script derived from
C2000Ware and kept under TI's BSD-3-Clause license, with TI's notice in
`examples/NOTICE`. They call TI's driverlib, which is not distributed here;
check the C2000Ware manifest for its terms.
