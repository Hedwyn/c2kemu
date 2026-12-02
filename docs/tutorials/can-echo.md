# Talk to emulated firmware over CAN

This tutorial runs the `mcan_echo` example in the emulator and exchanges CAN
frames with it from the host: on Linux through a virtual CAN interface, on
Windows through a PEAK USB adapter. It ends by inspecting the firmware's
counters from a debugger.

Before starting:

* [the emulator is built](../getting-started/install.md) in release mode (the
  debug build is too slow to keep up with a real bus);
* [the TI toolchain is installed](../getting-started/toolchain.md);
* host tools for your system:

    === "Linux"

        `can-utils` provides `candump` and `cansend`:

        === "Debian / Ubuntu"

            ```
            sudo apt install can-utils
            ```

        === "Fedora"

            ```
            sudo dnf install can-utils
            ```

        === "Arch"

            ```
            sudo pacman -S can-utils
            ```

        No hardware is needed: the tutorial uses a virtual interface.

    === "Windows"

        Windows has no virtual CAN interface, so a **PEAK PCAN-USB adapter**
        is required, with:

        * the [PEAK driver](https://www.peak-system.com/) installed
          (`PCANBasic.dll`, loaded by the emulator at run time);
        * PCAN-View, PEAK's monitor and transmitter, to play the host side.

        The adapter must be connected to a CAN bus with a second node or
        termination; see the adapter's documentation.

All commands run from the repository root.

## 1. The firmware

`examples/mcan_echo/main.c` configures the MCANA controller for classic CAN at
500 kbit/s with extended (29-bit) IDs. Its main loop polls the receive FIFO
and, for each frame, queues a copy with ID + 1 in the transmit FIFO.

The controller only accepts two groups of IDs:

| Filter | Accepts |
|---|---|
| range | `0x12345600`..`0x123456FF` |
| ID / mask | `0x18FFxxxx` |

Standard IDs, other extended IDs and remote frames are rejected by the
controller and never reach the program. Nothing in the firmware is specific to
the emulator: the same image runs on a LaunchPad.

## 2. Build it

```
make can-echo
```

This builds the emulator and `examples/mcan_echo/mcan_echo.out`.

??? note "What the recipe runs"

    ```
    make -C examples/mcan_echo
    zig build -Doptimize=ReleaseFast
    ```

## 3. Create the host side of the bus

=== "Linux"

    Create a virtual CAN interface, `vcan0`:

    ```
    sudo modprobe vcan
    sudo ip link add dev vcan0 type vcan
    sudo ip link set vcan0 up
    ```

    The interface stays until reboot or `sudo ip link del vcan0`.

=== "Windows"

    Plug in the adapter. It appears to the emulator as channel
    `PCAN_USBBUS1` (`PCAN_USBBUS2` for a second adapter, and so on).

    Open PCAN-View and connect to the same adapter at 500 kbit/s. It is the
    host node: it sends the frames and shows the echoes.

## 4. Run the emulator on the bus

=== "Linux"

    ```
    zig-out/bin/c2kemu examples/mcan_echo/mcan_echo.out --can MCANA:vcan0
    ```

=== "Windows"

    ```
    zig-out\bin\c2kemu.exe examples\mcan_echo\mcan_echo.out --can MCANA:PCAN_USBBUS1
    ```

    The bit rate defaults to 500 kbit/s, which is what the firmware uses. For
    firmware with another rate, add `--can_bit_rate <bit/s>`.

`--can <module>:<interface>` bridges the emulated MCANA module to the host
interface: frames the firmware sends appear on it, and frames sent on it reach
the firmware. The run has no time budget; stop it with Ctrl-C.

!!! info "Pacing"

    Runs with `--can` are paced to the wall clock. See
    [Choose a real-time profile](../how-to/real-time.md) if frames arrive late.

## 5. Send frames

Send a frame inside the range filter:

=== "Linux"

    In a second terminal, watch the bus:

    ```
    candump vcan0
    ```

    In a third, send:

    ```
    cansend vcan0 12345678#DEADBEEF
    ```

    `candump` shows the request and its echo, ID + 1 and same data:

    ```
      vcan0  12345678   [4]  DE AD BE EF
      vcan0  12345679   [4]  DE AD BE EF
    ```

=== "Windows"

    In PCAN-View, choose *Transmit → New Message*: ID `12345678`, extended
    frame, length 4, data `DE AD BE EF`. Send it. The receive list shows the
    frame and its echo with ID `12345679`.

Now the other cases. Each line is a frame to send (`ID#DATA` for `cansend`; the
same values in PCAN-View):

| Frame | Expected |
|---|---|
| `18FF1234#0102030405060708` | echoed as `18FF1235`, 8 bytes |
| `12345700#AA` | no reply: extended ID outside both filters |
| `123#AA` | no reply: standard ID |

The firmware only answers what its filters accept: the last two frames are
dropped by the controller, exactly as on the device.

## 6. Inspect the firmware

So far the firmware was a black box. The emulator can also serve a debugger
(see [Debug firmware](../how-to/debug.md)) to look at its state while it
handles frames. The program keeps counters in global variables:

| Symbol | Meaning |
|---|---|
| `rxCount` | frames read from the receive FIFO |
| `txCount` | echoes queued |
| `lastRx` | last received frame |

Stop the run. The steps differ by editor: Neovim attaches to an emulator you
start, VS Code starts it itself.

=== "Neovim"

    Start the emulator as a debug server on a TCP port, keeping the bus
    bridge:

    === "Linux"

        ```
        zig-out/bin/c2kemu examples/mcan_echo/mcan_echo.out --can MCANA:vcan0 --dap 4711
        ```

    === "Windows"

        ```
        zig-out\bin\c2kemu.exe examples\mcan_echo\mcan_echo.out --can MCANA:PCAN_USBBUS1 --dap 4711
        ```

    The emulator waits for a debugger at the entry point. For breakpoints that
    land on the lines you ask for, rebuild the firmware without optimization
    first (the build is otherwise `-O4`, which reorders lines):

    ```
    make -C examples/mcan_echo clean all EXTRA_CFLAGS=--opt_level=0
    ```

    Then, with [nvim-dap](https://github.com/mfussenegger/nvim-dap) and
    [nvim-dap-ui](https://github.com/rcarriga/nvim-dap-ui) set up as in
    [Debug firmware](../how-to/debug.md#neovim):

    1. Open `examples/mcan_echo/main.c` in Neovim and set a breakpoint on the
       `rxCount++;` line of the main loop, shown here:

        ```c
            for(;;)
            {
                MCAN_getRxFIFOStatus(MCAN_BASE, &rxStatus);
                // ...
                if(rxStatus.fillLvl != 0U)
                {
                    MCAN_readMsgRam(MCAN_BASE, MCAN_MEM_TYPE_FIFO, 0U,
                                    MCAN_RX_FIFO_NUM_0, &lastRx);
                    MCAN_writeRxFIFOAck(MCAN_BASE, MCAN_RX_FIFO_NUM_0, rxStatus.getIdx);
                    rxCount++;  // <-- put the cursor here, then:
                                //     :DapToggleBreakpoint

                    if(echo(&lastRx))
                    {
                        txCount++;
                        GPIO_togglePin(DEVICE_GPIO_PIN_LED1);
                    }
                    // ...
                }
            }
        ```

       The loop reaches that line once per accepted frame, with the frame
       already stored in `lastRx`.
    2. Attach with `:DapContinue` (it picks the `c2kemu: attach`
       configuration, and asks only if there are several). The breakpoint is
       sent to the emulator and the program starts running at once: the
       debugger is attached but nothing is stopped yet.
    3. Send `12345678#DEADBEEF` (step 5). Execution stops on the breakpoint;
       Neovim jumps to the line, and the dap-ui panels fill in.
    4. Read the values:
        * the **Scopes** panel lists the globals: `rxCount`, `txCount`, and
          `lastRx`, which expands to its fields (`id`, `dlc`, `data`...);
        * the **Watches** panel takes any C expression: add `rxCount`,
          `txCount` and `lastRx.id`;
        * with the cursor on a symbol in the source,
          `:lua require("dap.ui.widgets").hover()` shows its value in a
          floating window;
        * the **Console** (`:DapToggleRepl`) evaluates C expressions typed
          at its prompt, e.g. `rxCount` or `lastRx.id`. It is not a gdb
          prompt: `print rxCount` is rejected, type the expression alone.
          Its own commands start with a dot: `.next`, `.into`, `.out`,
          `.continue`, `.pause`, `.frames`, `.scopes`, `.help`.

       Values can only be read while the program is stopped; while it runs,
       evaluating reports "the program is running".

       The stop is before the increment: `rxCount` is still 0 and `lastRx.id`
       is already `0x12345678`.
    5. Step over twice (`:DapStepOver`): `rxCount` becomes 1
       once the `rxCount++` line has run, then `txCount` becomes 1 after
       `echo()`. The echo frame is only sent when execution continues.
    6. Continue and send `18FF1234#0102030405060708`: the breakpoint is hit
       again, `lastRx.id` is `0x18FF1234`. Send `12345700#AA` and
       `123#AA` too: the breakpoint does not trigger, the controller
       dropped them.
    7. Remove the breakpoint (`:DapToggleBreakpoint` on the same line) and
       continue, or end the session with `:DapTerminate`.

=== "VS Code"

    Use an extension that runs an arbitrary debug adapter executable (see
    [Debug firmware](../how-to/debug.md#vs-code)), with `c2kemu --dap stdio` as
    the adapter. Do not start the emulator yourself: the debugger launches it,
    and the `can` entry of the launch configuration is the `--can` option.
    Add to `.vscode/launch.json`:

    === "Linux"

        ```json
        {
          "version": "0.2.0",
          "configurations": [
            {
              "name": "c2kemu: mcan_echo",
              "type": "c2kemu",
              "request": "launch",
              "program": "${workspaceFolder}/examples/mcan_echo/mcan_echo.out",
              "cwd": "${workspaceFolder}",
              "can": "MCANA:vcan0",
              "stop_on_entry": true
            }
          ]
        }
        ```

    === "Windows"

        ```json
        {
          "version": "0.2.0",
          "configurations": [
            {
              "name": "c2kemu: mcan_echo",
              "type": "c2kemu",
              "request": "launch",
              "program": "${workspaceFolder}/examples/mcan_echo/mcan_echo.out",
              "cwd": "${workspaceFolder}",
              "can": "MCANA:PCAN_USBBUS1",
              "stop_on_entry": true
            }
          ]
        }
        ```

    Start the configuration (F5), then:

    1. continue (F5), and send the frames of step 5 again;
    2. pause;
    3. add `rxCount`, `txCount` and `lastRx.id` to the Watch view, or read them
       in the Variables view (Globals).

After the two accepted frames of step 5, `rxCount` and `txCount` are both 2
and `lastRx.id` is `0x18FF1234`. The rejected frames did not change them: they
never reached the program.

The firmware's code is built with `-O4`, which is enough to read globals. For
source-level stepping, rebuild with
`make -C examples/mcan_echo clean all EXTRA_CFLAGS=--opt_level=0`.

## What next

* Echo from the interrupt handler instead of polling: `mcan_echo_isr`, see
  [Examples](../getting-started/examples.md).
* The DCAN controller, with standard IDs and remote-frame answers:
  `dcan_echo`, see [Connect to a host CAN interface](../how-to/host-can.md#dcan-modules).
* Bridge several modules, or tune pacing:
  [Connect to a host CAN interface](../how-to/host-can.md),
  [Choose a real-time profile](../how-to/real-time.md).
* Run the same image on a LaunchPad and compare:
  [Compare with real hardware](../getting-started/hardware.md).
