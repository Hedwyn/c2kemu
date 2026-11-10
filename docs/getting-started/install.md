# Install the emulator

The emulator is built from source with Zig.

!!! note "Supported hosts"

    The emulator builds and runs on Linux (x86-64). On Windows, use WSL 2.
    Firmware itself can be built on any platform supported by the TI tools
    (see [Set up the TI toolchain](toolchain.md)) and copied over.

## Requirements

* [Zig 0.17.0](https://ziglang.org/download/)
* git

## Get the sources

The CAN library `canzig` is expected next to the emulator's directory:

```
git clone https://github.com/Hedwyn/canzig.git
git clone https://github.com/Hedwyn/c2000-emulator.git
cd c2000-emulator
```

## Build

```
zig build -Doptimize=ReleaseFast
```

The executable is `zig-out/bin/c2000_emulator`. Check it:

```
zig-out/bin/c2000_emulator --help
```

!!! tip

    Plain `zig build` produces a debug build, about four times slower. Use it
    when working on the emulator itself; use `ReleaseFast` to run firmware.

## Next

The emulator needs a firmware image to run. The repository contains example
firmware as sources: [set up the TI toolchain](toolchain.md) to build them.
