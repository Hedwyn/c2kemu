# Connect to a host CAN interface

Each emulated CAN module (MCANA, MCANB, and the DCAN modules CANA, CANB) sits
on its own virtual CAN bus. `--can` bridges that bus to a Linux SocketCAN
interface, so that firmware exchanges frames with host tools (`candump`,
`cansend`, a flashing tool) or, through a USB adapter, with real ECUs.

## With a virtual interface

Create `vcan0`:

```
sudo modprobe vcan
sudo ip link add dev vcan0 type vcan
sudo ip link set vcan0 up
```

Run the `mcan_echo` example, which sends back every accepted frame with
ID + 1:

```
zig-out/bin/c2kemu examples/mcan_echo/mcan_echo.out --can MCANA:vcan0
```

In two other terminals:

```
candump vcan0
```

```
cansend vcan0 12345678#DEADBEEF
```

`candump` shows the request and its echo:

```
  vcan0  12345678   [4]  DE AD BE EF
  vcan0  12345679   [4]  DE AD BE EF
```

With `--can`, the run has no time budget by default: stop it with Ctrl-C, or
give `--max_time`.

## With a CAN adapter

Any SocketCAN adapter works the same way. Set the interface to the bit rate
of the bus, then name it in `--can`:

```
sudo ip link set can0 type can bitrate 500000
sudo ip link set can0 up
zig-out/bin/c2kemu fw.out --can MCANA:can0
```

The emulated device then appears on the physical bus as a node.

## On Windows (PEAK PCAN)

Windows has no SocketCAN. `--can` opens a PEAK PCAN-Basic channel instead; the
PEAK driver (`PCANBasic.dll`) must be installed, it is loaded at run time. Name
the channel (`PCAN_USBBUS1`, `PCAN_USBBUS2`...) and set the bus bit rate with
`--can_bit_rate` (default 500000):

```
zig-out\bin\c2kemu.exe examples\mcan_echo\mcan_echo.out --can MCANA:PCAN_USBBUS1 --can_bit_rate 250000
```

Without the driver, `--can` fails with an error naming the missing DLL; runs
without `--can` (virtual buses, scripted nodes, candump replay) do not need it.
This backend has not been tested against hardware.

## DCAN modules

DCAN modules are bridged the same way, by name. `dcan_echo` echoes frames
through CANA on both devices; the F28004x build needs a board file selecting
the device (`preset = "LAUNCHXL-F280049C"`):

```
zig-out/bin/c2kemu examples/dcan_echo/dcan_echo.out --can CANA:vcan0
zig-out/bin/c2kemu examples/dcan_echo/f28004x/dcan_echo.out --board f280049.toml --can CANA:vcan0
```

## Several modules

```
zig-out/bin/c2kemu fw.out --can MCANA:vcan0,MCANB:vcan1
```

## Timing

Host traffic runs on wall-clock time, so runs with `--can` are paced to real
time by default (`accurate` profile). See
[Choose a real-time profile](real-time.md) for the alternatives and their
cost.

!!! tip

    Use a `ReleaseFast` build with `--can`: the debug build is slower than
    the device and cannot keep up with the wall clock.

## Limits

* The virtual bus runs at 500 kbit/s.
* Classic CAN only: FD frames are not forwarded to the host.
