# Install the emulator

The emulator is built from source with Zig.

!!! note "Supported hosts"

    The emulator builds and runs natively on Linux (x86-64) and Windows
    (x86-64). Firmware can be built on any platform supported by the TI tools
    (see [Set up the TI toolchain](toolchain.md)) and copied over.

## Requirements

* [Zig 0.17.0](https://ziglang.org/download/)
* git

## Download (Windows)

Each release provides a prebuilt `c2kemu-x86_64-windows.zip`. Unzip it and
run `c2kemu.exe --help` from a terminal. Building from source is only needed
to change the emulator or to use `-Dplugin`.

## Get the sources

Dependencies are fetched by Zig during the build.

```
git clone https://github.com/Hedwyn/c2kemu.git
cd c2kemu
```

## Build

```
zig build -Doptimize=ReleaseFast
```

The executable is `zig-out/bin/c2kemu` (`zig-out\bin\c2kemu.exe` on
Windows). Check it:

```
zig-out/bin/c2kemu --help
```

On Windows, the examples in this documentation use `/` as path separator;
`\` works as well. Real-time runs have limits specific to Windows, listed in
[Known limits on Windows](../how-to/real-time.md#known-limits-on-windows).

!!! tip

    Plain `zig build` produces a debug build, about four times slower. Use it
    when working on the emulator itself; use `ReleaseFast` to run firmware.

## Next

The emulator needs a firmware image to run. The repository contains example
firmware as sources: [set up the TI toolchain](toolchain.md) to build them.
