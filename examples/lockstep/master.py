#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-3.0-only
"""Lockstep master for `control_loop`: reference client of the lockstep protocol.

Connects to `c2kemu --lockstep unix:<path>`, runs a three-phase interleaved buck
stage written here (no emulator code involved) and grants the device time in
fixed steps. The plant sees the gate edges at their exact time; the device sees
the new current sense from the end of the step, with the slope of the current
(one step of latency, see docs/reference/lockstep.md).

    python3 examples/lockstep/master.py /tmp/c2k.sock --stop-ms 60

With `sample_stops = ["analog.A2"]` in the board file the device returns before
each conversion of the current sense, and the plant value at the sampling
instant reaches it (docs/reference/lockstep.md, "Analog input latency"). The
loop handles it without change: a grant may end before its time, the next one
starts from the time reached. `--samples` measures what the device sampled
against the plant (the board file must bind `epwm1.SOCA` as an output).

Standard library only. Frames are described in docs/reference/lockstep.md.

@date: 23.11.2026
@author: Baptiste Pestourie
"""
import argparse
import socket
import struct
import sys
import time

HELLO, BINDINGS, ADVANCE, REACHED, END, ERROR, BYE = range(1, 8)
PS = 1_000_000_000_000


class Link:
    """Frames over a socket: `u32` length, `u8` type, payload, little endian."""

    def __init__(self, sock):
        self.sock = sock

    def send(self, frame_type, payload=b""):
        self.sock.sendall(struct.pack("<IB", 1 + len(payload), frame_type) + payload)

    def receive(self):
        length, = struct.unpack("<I", self._exactly(4))
        body = self._exactly(length)
        return body[0], body[1:]

    def _exactly(self, count):
        data = b""
        while len(data) < count:
            chunk = self.sock.recv(count - len(data))
            if not chunk:
                raise ConnectionError("the emulator closed the connection")
            data += chunk
        return data


def name_at(payload, offset):
    size, = struct.unpack_from("<H", payload, offset)
    return payload[offset + 2:offset + 2 + size].decode(), offset + 2 + size


def read_bindings(payload):
    """Returns the input names and the output names, in index order."""
    offset = 2  # protocol version
    inputs, outputs = [], []
    count, = struct.unpack_from("<H", payload, offset)
    offset += 2
    for _ in range(count):
        offset += 1  # kind: 0 pin level, 1 pin voltage
        name, offset = name_at(payload, offset)
        inputs.append(name)
    count, = struct.unpack_from("<H", payload, offset)
    offset += 2
    for _ in range(count):
        offset += 2  # kind and bit width
        name, offset = name_at(payload, offset)
        outputs.append(name)
    return inputs, outputs


def advance(link, to_ps, changes):
    """Grants time up to `to_ps`; `changes` are (input, stamp_ps, microvolts, slope).

    Returns (reached_ps, events, end_reason, can_frames), events being (output, ps, value)."""
    payload = struct.pack("<QI", to_ps, len(changes))
    for index, stamp_ps, value, slope in changes:
        payload += struct.pack("<HBQqq", index, 0 if slope is None else 1, stamp_ps, value, slope or 0)
    payload += struct.pack("<I", 0)  # CAN frames: none (no CAN bus bound)
    link.send(ADVANCE, payload)
    frame_type, payload = link.receive()
    if frame_type == ERROR:
        code, = struct.unpack_from("<H", payload)
        raise RuntimeError(f"emulator error {code}: {name_at(payload, 2)[0]}")
    end_reason = None
    if frame_type == END:
        end_reason, payload = payload[0], payload[1:]
    elif frame_type != REACHED:
        raise RuntimeError(f"unexpected frame {frame_type}")
    reached_ps, count = struct.unpack_from("<QI", payload)
    events = [struct.unpack_from("<HQQ", payload, 12 + 18 * i) for i in range(count)]
    return reached_ps, events, end_reason, can_frames(payload, 12 + 18 * count)


def can_frames(payload, offset):
    """CAN frames of a reply, from the offset of their count: (bus, ps, id, data)."""
    frames = []
    count, = struct.unpack_from("<I", payload, offset)
    offset += 4
    for _ in range(count):
        bus, ps, identifier, _flags, _dlc, size = struct.unpack_from("<HQIBBB", payload, offset)
        offset += 17
        frames.append((bus, ps, identifier, payload[offset:offset + size]))
        offset += size
    return frames


class Buck:
    """Three interleaved buck phases into a capacitor and a resistive load.

    Per phase: the switch node is Vin when the gate is high, 0 when low (the
    freewheel diode carries a positive current, the phase is open at zero
    current: discontinuous conduction). Explicit Euler with a fixed substep.
    """

    def __init__(self, args):
        self.vin = args.vin
        self.inductance = args.l_uh * 1e-6
        self.capacitance = args.c_uf * 1e-6
        self.dcr = args.dcr_mohm * 1e-3
        self.load = args.r_mohm * 1e-3
        self.substep = args.substep_ns * 1e-9
        # Load changes (time in s, resistance in ohm), in time order.
        self.changes = sorted((ms * 1e-3, mohm * 1e-3) for ms, mohm in args.load_change)
        self.current = [0.0, 0.0, 0.0]
        self.vout = 0.0
        self.gate = [False, False, False]
        self.time = 0.0

    def total(self):
        return sum(self.current)

    def run_to(self, target):
        while self.time < target:
            dt = min(self.substep, target - self.time)
            while self.changes and self.time >= self.changes[0][0]:
                self.load = self.changes.pop(0)[1]
            for phase in range(3):
                node = self.vin if self.gate[phase] else 0.0
                di = (node - self.dcr * self.current[phase] - self.vout) / self.inductance * dt
                new = self.current[phase] + di
                self.current[phase] = new if (new > 0.0 or self.gate[phase]) else 0.0
            self.vout += (self.total() - self.vout / self.load) / self.capacitance * dt
            self.time += dt

    def slope_a_per_s(self):
        """Rate of the total current at this instant."""
        rate = 0.0
        for phase in range(3):
            if self.current[phase] <= 0.0 and not self.gate[phase]:
                continue
            node = self.vin if self.gate[phase] else 0.0
            rate += (node - self.dcr * self.current[phase] - self.vout) / self.inductance
        return rate


class Samples:
    """What the device sampled, against the plant at the sampling instant.

    The device holds the last value the master stamped at or before the instant
    (zero-order, with the slope up to the end of its grant), which is what the
    conversion reads."""

    def __init__(self, gain):
        self.gain = gain
        self.held = []      # (stamp_ps, microvolts, slope uV/s, end_ps)
        self.instants = []  # instants the plant was not read at yet (edges before them unknown)
        self.waiting = []   # (instant_ps, plant current in A), not compared to the device yet
        self.errors = []    # held minus plant, in A

    def sent(self, stamp_ps, microvolts, slope, end_ps):
        self.held.append((stamp_ps, microvolts, slope or 0, end_ps))

    def seen_at(self, instant_ps):
        stamp_ps, microvolts, slope, end_ps = [h for h in self.held if h[0] <= instant_ps][-1]
        return (microvolts + slope * (min(instant_ps, end_ps) - stamp_ps) / PS) * 1e-6

    def resolve(self, reached_ps):
        """Values stamped from now on are at `reached_ps` or later."""
        for instant_ps, current in [w for w in self.waiting if w[0] <= reached_ps]:
            self.errors.append((self.seen_at(instant_ps) - self.sense_offset) / self.gain - current)
        self.waiting = [w for w in self.waiting if w[0] > reached_ps]
        del self.held[:max(0, len([h for h in self.held if h[0] <= reached_ps]) - 1)]

    def report(self, label):
        if not self.errors:
            return
        mean = sum(self.errors) / len(self.errors)
        rms = (sum(e * e for e in self.errors) / len(self.errors)) ** 0.5
        print(f"{label}: {len(self.errors)} samples, device minus plant: "
              f"mean {mean:+.3f} A, rms {rms:.3f} A, worst {max(self.errors, key=abs):+.3f} A")


def load_change(text):
    at_ms, _, mohm = text.partition(":")
    return float(at_ms), float(mohm)


def connect(path, wait_s):
    deadline = time.monotonic() + wait_s
    while True:
        try:
            sock = socket.socket(socket.AF_UNIX)
            sock.connect(path)
            return sock
        except OSError:
            sock.close()
            if time.monotonic() > deadline:
                raise
            time.sleep(0.05)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("socket", help="Unix socket of the emulator (--lockstep unix:<path>)")
    parser.add_argument("--stop-ms", type=float, default=60.0, help="emulated time to run")
    parser.add_argument("--step-us", type=float, default=2.0, help="grant length")
    parser.add_argument("--substep-ns", type=float, default=100.0, help="integration step of the plant")
    parser.add_argument("--vin", type=float, default=24.0)
    parser.add_argument("--l-uh", type=float, default=220.0)
    parser.add_argument("--c-uf", type=float, default=470.0)
    parser.add_argument("--dcr-mohm", type=float, default=20.0)
    parser.add_argument("--r-mohm", type=float, default=1200.0, help="load")
    parser.add_argument("--load-change", metavar="MS:MOHM", action="append", default=[], type=load_change,
                        help="the load becomes MOHM at MS of emulated time (repeatable)")
    parser.add_argument("--sense-offset", type=float, default=1.70, help="sense volts at zero current")
    parser.add_argument("--sense-gain", type=float, default=0.1, help="sense volts per amp")
    parser.add_argument("--window-ms", type=float, default=5.0, help="length of a line of the report")
    parser.add_argument("--no-slope", action="store_true", help="send the sense as a plain value, with no slope")
    parser.add_argument("--samples", action="store_true",
                        help="report the sense the device sampled against the plant (binds epwm1.SOCA)")
    parser.add_argument("--sample-delay-ns", type=float, default=170.0,
                        help="trigger latency and acquisition window after SOCA (2 + 15 cycles of 10 ns)")
    parser.add_argument("--telemetry", action="store_true",
                        help="print the filtered current of the CAN telemetry frames (CANA bound in the board file)")
    parser.add_argument("--connect-wait", type=float, default=30.0, help="seconds to wait for the socket")
    args = parser.parse_args()

    link = Link(connect(args.socket, args.connect_wait))
    link.send(HELLO, struct.pack("<H", 2))
    frame_type, payload = link.receive()
    if frame_type != BINDINGS:
        sys.exit(f"expected the bindings, got frame {frame_type}")
    inputs, outputs = read_bindings(payload)
    sense = inputs.index("analog.A2")
    gates = [outputs.index(f"gpio.GPIO{pin}") for pin in (0, 2, 4)]
    soc = outputs.index("epwm1.SOCA") if args.samples else None
    samples = Samples(args.sense_gain)
    samples.sense_offset = args.sense_offset
    samples.delay_ps = round(args.sample_delay_ns * 1e3)
    plant = Buck(args)
    telemetry = []

    step_ps = round(args.step_us * 1e6)
    stop_ps = round(args.stop_ms * 1e9)
    window_ps = round(args.window_ms * 1e9)
    reached_ps = 0
    last_edge_ps = None
    window = [0.0, 0, 0.0]  # sums of total current, vout, sample count
    print("   t_ms   mean_A   vout_V")

    while reached_ps < stop_ps:
        # The sense the device reads from here on: the plant state at the end of
        # the previous step, with its slope, in microvolts.
        volts = args.sense_offset + args.sense_gain * plant.total()
        slope = None if args.no_slope else args.sense_gain * plant.slope_a_per_s() * 1e6
        change = (sense, reached_ps, round(volts * 1e6), None if slope is None else round(slope))
        to_ps = reached_ps + step_ps
        new_reached, events, end_reason, frames = advance(link, to_ps, [change])
        samples.sent(reached_ps, round(volts * 1e6), None if slope is None else round(slope), to_ps)
        samples.resolve(reached_ps)
        for _bus, _ps, identifier, data in frames:
            if identifier == 0x200 and len(data) >= 2:
                telemetry.append((reached_ps, struct.unpack_from("<h", data)[0] * 0.01))

        # The plant sees every edge at its own time, then runs to the time reached.
        # The instants the device sampled (after a SOCA) are read off the plant in
        # the same order, once the edges before them are known.
        samples.instants += [ps + samples.delay_ps for output, ps, _ in events if output == soc]
        timeline = [(ps, 0, output, value) for output, ps, value in events if output in gates]
        timeline += [(instant, 1, None, None) for instant in samples.instants if instant <= new_reached]
        samples.instants = [instant for instant in samples.instants if instant > new_reached]
        for ps, kind, output, value in sorted(timeline):
            plant.run_to(ps / PS)
            if kind == 0:
                plant.gate[gates.index(output)] = bool(value)
                last_edge_ps = ps
            else:
                samples.waiting.append((ps, plant.total()))
        plant.run_to(new_reached / PS)
        previous, reached_ps = reached_ps, new_reached

        window[0] += plant.total()
        window[1] += plant.vout
        window[2] += 1
        if reached_ps // window_ps != previous // window_ps or end_reason is not None:
            print(f"{reached_ps / 1e9:7.2f} {window[0] / window[2]:8.2f} {window[1] / window[2]:8.2f}")
            window = [0.0, 0.0, 0]
        if end_reason is not None:
            print(f"the emulator ended the run, stop reason {end_reason}")
            break

    if last_edge_ps is not None:
        print(f"last gate edge at {last_edge_ps / 1e9:.4f} ms")
    samples.report("sense sampled by the device")
    tail = [current for at_ps, current in telemetry if at_ps >= reached_ps - round(20e9)]
    if tail:
        print(f"telemetry, last 20 ms: {sum(tail) / len(tail):.2f} A filtered current of the device")
    link.send(BYE)


if __name__ == "__main__":
    main()
