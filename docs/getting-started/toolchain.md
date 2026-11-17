# Set up the TI toolchain

The emulator runs images built with TI's compiler. This page installs what is
needed to build the firmware in `examples/`, or your own.

| Tool | Version tested | Purpose |
|---|---|---|
| C2000 code generation tools (`cl2000`, `hex2000`, `dis2000`) | 22.6.1.LTS | compiler, linker, hex converter |
| C2000Ware | 5.05.00.00 | device headers, driverlib, linker command files, Flash API |
| GNU make | any | builds the examples |

Both TI packages are free downloads; a myTI account is required.

Code Composer Studio is **not** needed to build or to emulate. It is only
needed to load firmware on a real board
([Compare with real hardware](hardware.md)).

## 1. Compiler (C2000-CGT)

Download the installer for your platform from
<https://www.ti.com/tool/C2000-CGT> (version 22.6.1.LTS).

=== "Linux"

    ```
    chmod +x ti_cgt_c2000_22.6.1.LTS_linux-x64_installer.bin
    ./ti_cgt_c2000_22.6.1.LTS_linux-x64_installer.bin
    ```

    Install to `~/ti`. The compiler ends up in
    `~/ti/ti-cgt-c2000_22.6.1.LTS`.

=== "Windows"

    Run `ti_cgt_c2000_22.6.1.LTS_windows-x64_installer.exe`. The default
    destination is `C:\ti\ti-cgt-c2000_22.6.1.LTS`.

=== "macOS"

    Unzip and run `ti_cgt_c2000_22.6.1.LTS_osx_installer.app`. Install to
    `~/ti`; the compiler ends up in `~/ti/ti-cgt-c2000_22.6.1.LTS`.

## 2. C2000Ware

Download the installer for your platform from
<https://www.ti.com/tool/C2000WARE> (version 5.05.00.00).

=== "Linux"

    ```
    chmod +x C2000Ware_5_05_00_00_setup.run
    ./C2000Ware_5_05_00_00_setup.run
    ```

    Install to `~/ti/C2000Ware_5_05_00_00`.

=== "Windows"

    Run `C2000Ware_5_05_00_00_setup.exe`. The default destination is
    `C:\ti\c2000\C2000Ware_5_05_00_00`.

=== "macOS"

    Unzip and run `C2000Ware_5_05_00_00_setup.app`. Install to
    `~/ti/C2000Ware_5_05_00_00`.

C2000Ware ships driverlib prebuilt (`driverlib.lib`); the examples link it as
it is.

## 3. GNU make

=== "Linux"

    Install `make` from the distribution packages, e.g.
    `sudo apt install make`.

=== "Windows"

    The example Makefiles expect a POSIX shell (`mkdir -p`, `rm`). Build the
    examples from WSL 2 or MSYS2 (`pacman -S make`), pointing `CGT` and
    `C2000WARE` at the Windows installation, then run the resulting `.out`
    with the native `c2kemu.exe`.

=== "macOS"

    `xcode-select --install` provides `make`.

## 4. Check the installation

The example Makefiles look for the tools in these locations:

| Variable | Default |
|---|---|
| `CGT` | `~/ti/ti-cgt-c2000_22.6.1.LTS` |
| `C2000WARE` | `~/ti/C2000Ware_5_05_00_00` |

Build one example from the repository root:

```
make -C examples/led_blink
```

With other install locations, pass them on the command line:

```
make -C examples/led_blink CGT=/path/to/ti-cgt-c2000 C2000WARE=/path/to/C2000Ware
```

`examples/led_blink/led_blink.out` is the image the emulator runs. Continue
with the [LED blink tutorial](../tutorials/led-blink.md), or see the other
[examples](examples.md).
