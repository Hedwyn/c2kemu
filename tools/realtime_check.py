#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-3.0-only
"""Real-time timing check of the emulator against a host SocketCAN interface.

Timing of host CAN traffic (M8 real-time modes) can only be observed from the
host: this script runs the emulator bridged to a virtual CAN interface, captures
the interface with `candump`, and checks frame timing and the emulator's
real-time report against thresholds. Requires a `vcan` interface and can-utils
(`cangen`, `candump`); skipped (exit code 0) when either is missing, and on
other platforms than Linux.

Scenarios:

* `echo` (default): `examples/mcan_echo` firmware, `cangen` bursts of extended
  frames. Each request is matched with its echo (ID + 1, same payload) to get the
  response delay, the echo spacing error against the request spacing and its
  jitter.
* `passive`: any firmware, no host traffic. Reports the period and jitter of the
  frames the firmware sends, per identifier; checks that no frame was sent late.

Each run is `<mode>:<resolution>` (`--real_time_mode`, `--real_time_resolution`).
Arguments after `--` go to the emulator (e.g. `--board`).

    python3 tools/realtime_check.py
    python3 tools/realtime_check.py --runs accurate:100us --count 7000
    python3 tools/realtime_check.py --scenario passive --image fw.hex --duration 60 \\
        --runs accurate:100us -- --board board.toml

@date: 09.11.2026
@author: Baptiste Pestourie
"""

from __future__ import annotations

import argparse
import dataclasses
import os
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
REQUEST_ID = 0x18FF0010
ECHO_ID = REQUEST_ID + 1
BIT_TIME_US = 2.0  # virtual bus at 500 kbit/s
# Extended data frame with 8 data bytes, without stuff bits (SOF to end of EOF):
# the shortest the emulated echo can last on the virtual bus.
ECHO_FRAME_MIN_US = 128 * BIT_TIME_US
# Kernel receive timestamps of the same frame on two sockets (emulator, candump).
TIMESTAMP_TOLERANCE_US = 10.0

# Thresholds, from the numbers recorded on the reference host (bridged
# `mcan_echo`, `cangen -g 1`, ReleaseFast, on AC).
# Response delay − S, median: echo frame on the virtual bus + firmware
# reaction, 293 us recorded.
MAX_RESIDUAL_P50_US = 343.0
# p97 − p1 of the response delay (and p97 of the echo spacing error): within the
# sleep error of the pacer (~50 us worst), 12 us recorded.
MAX_JITTER_US = 50.0
# Frames sent late because of host scheduling stalls, 5 % recorded.
MAX_LATE_TX_RATIO = 0.10
# Real-time load per resolution in `accurate` mode: baseline + 5 points.
MAX_LOAD_PERCENT = {100.0: 62.4}

DURATION_UNITS_US = {"ns": 1e-3, "us": 1.0, "ms": 1e3, "s": 1e6}


def parse_duration_us(text: str) -> float:
    match = re.fullmatch(r"([0-9.]+)(ns|us|ms|s)", text.strip())
    if match is None:
        raise argparse.ArgumentTypeError(f"invalid duration: {text} (e.g. 100us, 1ms)")
    return float(match.group(1)) * DURATION_UNITS_US[match.group(2)]


@dataclasses.dataclass
class Run:
    mode: str
    resolution: str

    @property
    def resolution_us(self) -> float:
        return parse_duration_us(self.resolution)

    def __str__(self) -> str:
        return f"{self.mode} S={self.resolution}"


def parse_run(text: str) -> Run:
    mode, _, resolution = text.partition(":")
    if mode not in ("lazy", "accurate") or not resolution:
        raise argparse.ArgumentTypeError(
            f"invalid run: {text} (expected lazy|accurate:<resolution>)"
        )
    parse_duration_us(resolution)
    return Run(mode, resolution)


@dataclasses.dataclass
class Report:
    """Numbers from the emulator's exit report."""

    to_host: int = 0
    from_host: int = 0
    run_ahead: int = 0
    max_run_ahead_us: float = 0.0
    late_rx: int = 0
    max_late_rx_us: float = 0.0
    late_tx: int = 0
    max_late_tx_us: float = 0.0
    load_percent: float | None = None
    max_wait_error_us: float = 0.0
    late_slices: int = 0
    max_lag_us: float = 0.0
    drift_us: float = 0.0


REPORT_PATTERNS = {
    "bridge": re.compile(r"^can \S+ <-> \S+: (\d+) frames to host, (\d+) from host"),
    "run_ahead": re.compile(
        r"^\s+(\d+) host frames delivered late, emulation ahead.*\(max ([0-9.]+) s\)"
    ),
    "late_rx": re.compile(
        r"^\s+(\d+) host frames read past their due time \(max ([0-9.]+) s\)"
    ),
    "late_tx": re.compile(
        r"^\s+(\d+) frames sent to the host past their due time \(max ([0-9.]+) s\)"
    ),
    "drift": re.compile(r"drift (-?[0-9.]+) s"),
    "load": re.compile(r"^real-time load ([0-9.]+) %.*?(?:([0-9.]+) us max)?\)"),
    "slices": re.compile(r"^(\d+) slices behind real time .* max lag ([0-9.]+) s"),
}


def parse_report(text: str) -> Report:
    report = Report()
    for line in text.splitlines():
        if match := REPORT_PATTERNS["bridge"].match(line):
            report.to_host, report.from_host = int(match.group(1)), int(match.group(2))
        elif match := REPORT_PATTERNS["run_ahead"].match(line):
            report.run_ahead, report.max_run_ahead_us = (
                int(match.group(1)),
                float(match.group(2)) * 1e6,
            )
        elif match := REPORT_PATTERNS["late_rx"].match(line):
            report.late_rx, report.max_late_rx_us = (
                int(match.group(1)),
                float(match.group(2)) * 1e6,
            )
        elif match := REPORT_PATTERNS["late_tx"].match(line):
            report.late_tx, report.max_late_tx_us = (
                int(match.group(1)),
                float(match.group(2)) * 1e6,
            )
        elif match := REPORT_PATTERNS["load"].match(line):
            report.load_percent = float(match.group(1))
            if match.group(2):
                report.max_wait_error_us = float(match.group(2))
        elif match := REPORT_PATTERNS["slices"].match(line):
            report.late_slices, report.max_lag_us = (
                int(match.group(1)),
                float(match.group(2)) * 1e6,
            )
        if match := REPORT_PATTERNS["drift"].search(line):
            report.drift_us = float(match.group(1)) * 1e6
    return report


@dataclasses.dataclass
class Frame:
    timestamp_us: float
    can_id: int
    data: str


CANDUMP_LINE = re.compile(r"^\(([0-9.]+)\) \S+ ([0-9A-Fa-f]+)#([0-9A-Fa-f]*)")


def parse_capture(text: str) -> list[Frame]:
    frames = []
    for line in text.splitlines():
        if match := CANDUMP_LINE.match(line):
            seconds, _, fraction = match.group(1).partition(".")
            timestamp_us = int(seconds) * 1e6 + int(fraction.ljust(6, "0")[:6])
            frames.append(
                Frame(timestamp_us, int(match.group(2), 16), match.group(3).upper())
            )
    return frames


def percentile(values: list[float], percent: float) -> float:
    """Nearest-rank percentile."""
    ordered = sorted(values)
    rank = max(
        0, min(len(ordered) - 1, round(percent / 100.0 * len(ordered) + 0.5) - 1)
    )
    return ordered[rank]


def spread(values: list[float]) -> str:
    if not values:
        return "n/a"
    return (
        " ".join(f"p{p} {percentile(values, p):.1f}" for p in (1, 50, 97, 99))
        + f" max {max(values):.1f} us"
    )


class Checks:
    def __init__(self) -> None:
        self.failures: list[str] = []

    def expect(self, ok: bool, what: str) -> None:
        print(f"    [{'ok' if ok else 'FAIL'}] {what}")
        if not ok:
            self.failures.append(what)


def run_emulator(
    args: argparse.Namespace, run: Run, traffic: list[str] | None, duration_s: float
) -> tuple[Report, list[Frame], str]:
    """Runs the emulator bridged to the interface while `candump` captures it.
    `traffic`: `cangen` command started once the firmware runs, None for none.
    The run lasts `duration_s` of wall clock after the traffic ends."""
    command = [
        str(args.emulator),
        args.image,
        "--can",
        f"{args.module}:{args.interface}",
        "--real_time_mode",
        run.mode,
        "--real_time_resolution",
        run.resolution,
        *args.emulator_args,
    ]
    # Capture to a file: a pipe read only after the run fills up, and candump then drops frames.
    capture_file = tempfile.TemporaryFile(mode="w+")
    capture = subprocess.Popen(
        ["candump", "-L", args.interface], stdout=capture_file, text=True
    )
    emulator = subprocess.Popen(
        command,
        cwd=args.cwd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    try:
        # Firmware past its peripheral setup before host traffic starts.
        time.sleep(args.warmup)
        if emulator.poll() is not None:
            raise RuntimeError(f"emulator exited early:\n{emulator.stdout.read()}")
        if traffic is not None:
            subprocess.run(traffic, check=True)
        time.sleep(duration_s)
    finally:
        emulator.send_signal(signal.SIGINT)
        output, _ = emulator.communicate(timeout=30)
        capture.send_signal(signal.SIGINT)
        capture.wait(timeout=10)
        capture_file.seek(0)
        captured = capture_file.read()
        capture_file.close()
    return parse_report(output), parse_capture(captured), output


def report_emulator(report: Report, run: Run, checks: Checks, max_late_tx: int) -> None:
    load = "n/a" if report.load_percent is None else f"{report.load_percent:.1f} %"
    print(
        f"    emulator: {report.to_host} to host, {report.from_host} from host, real-time load {load}, "
        f"max wait error {report.max_wait_error_us:.1f} us"
    )
    print(
        f"    late RX {report.late_rx} (max {report.max_late_rx_us:.1f} us), late TX {report.late_tx} "
        f"(max {report.max_late_tx_us:.1f} us), run-ahead {report.run_ahead} "
        f"(max {report.max_run_ahead_us:.1f} us)"
    )
    if run.mode == "accurate":
        print(
            f"    late slices {report.late_slices} (max lag {report.max_lag_us:.1f} us), "
            f"drift {report.drift_us:.1f} us"
        )
    checks.expect(report.load_percent is not None, "exit report read")
    checks.expect(
        report.late_tx <= max_late_tx, f"late TX {report.late_tx} <= {max_late_tx}"
    )
    max_load = (
        MAX_LOAD_PERCENT.get(run.resolution_us) if run.mode == "accurate" else None
    )
    if max_load is not None and report.load_percent is not None:
        checks.expect(
            report.load_percent <= max_load,
            f"real-time load {report.load_percent:.1f} % <= {max_load} %",
        )


def check_echo(args: argparse.Namespace, run: Run) -> list[str]:
    checks = Checks()
    traffic = [
        "cangen",
        args.interface,
        "-g",
        str(args.gap),
        "-n",
        str(args.count),
        "-e",
        "-I",
        f"{REQUEST_ID:08X}",
        "-L",
        "8",
        "-D",
        "r",
    ]
    report, frames, _ = run_emulator(args, run, traffic, duration_s=1.0)

    # Echo payload = request payload: random 8-byte payloads identify the pairs.
    requests: dict[str, Frame] = {}
    pairs: list[tuple[Frame, Frame]] = []
    for frame in frames:
        if frame.can_id == REQUEST_ID:
            requests[frame.data] = frame
        elif (
            frame.can_id == ECHO_ID
            and (request := requests.pop(frame.data, None)) is not None
        ):
            pairs.append((request, frame))
    sent = sum(1 for frame in frames if frame.can_id == REQUEST_ID)
    delays = [echo.timestamp_us - request.timestamp_us for request, echo in pairs]
    # `accurate`: the round trip takes one slice more than on hardware.
    offset_us = run.resolution_us if run.mode == "accurate" else 0.0
    residuals = [delay - offset_us for delay in delays]
    # Spacing of consecutive echoes against the spacing of their requests.
    spacing_errors = [
        abs((e1.timestamp_us - e0.timestamp_us) - (r1.timestamp_us - r0.timestamp_us))
        for (r0, e0), (r1, e1) in zip(pairs, pairs[1:])
    ]

    print(f"    echoed {len(pairs)} / {sent}")
    print(f"    response delay: {spread(delays)}")
    if run.mode == "accurate":
        print(f"    delay - S: {spread(residuals)}")
    print(f"    echo spacing error: {spread(spacing_errors)}")
    checks.expect(sent == args.count, f"{sent} requests captured, {args.count} sent")
    # `lazy`: the host is not read while the emulation is frozen on a TX due time, up to the run-ahead built
    # before the burst; requests overflowing the socket buffer meanwhile are lost.
    if run.mode == "accurate":
        checks.expect(len(pairs) == sent, "every request echoed")
    if delays:
        lowest = ECHO_FRAME_MIN_US - TIMESTAMP_TOLERANCE_US
        checks.expect(
            min(residuals) >= lowest,
            f"no echo sent early: min delay - offset {min(residuals):.1f} us >= {lowest:.1f} us",
        )
        if run.mode == "accurate":
            p50 = percentile(residuals, 50)
            jitter = percentile(delays, 97) - percentile(delays, 1)
            spacing = percentile(spacing_errors, 97) if spacing_errors else 0.0
            checks.expect(
                p50 <= MAX_RESIDUAL_P50_US,
                f"delay - S p50 {p50:.1f} us <= {MAX_RESIDUAL_P50_US} us",
            )
            checks.expect(
                jitter <= MAX_JITTER_US,
                f"delay jitter p97 - p1 {jitter:.1f} us <= {MAX_JITTER_US} us",
            )
            checks.expect(
                spacing <= MAX_JITTER_US,
                f"echo spacing error p97 {spacing:.1f} us <= {MAX_JITTER_US} us",
            )
    report_emulator(
        report, run, checks, max_late_tx=int(MAX_LATE_TX_RATIO * args.count)
    )
    return checks.failures


def check_passive(args: argparse.Namespace, run: Run) -> list[str]:
    checks = Checks()
    report, frames, _ = run_emulator(args, run, traffic=None, duration_s=args.duration)
    by_id: dict[int, list[float]] = {}
    for frame in frames:
        by_id.setdefault(frame.can_id, []).append(frame.timestamp_us)
    print(f"    {len(frames)} frames captured")
    for can_id, timestamps in sorted(by_id.items()):
        periods = [t1 - t0 for t0, t1 in zip(timestamps, timestamps[1:])]
        if len(periods) < 2:
            print(f"    {can_id:08X}: {len(timestamps)} frames")
            continue
        median = statistics.median(periods)
        deviations = [abs(period - median) for period in periods]
        print(
            f"    {can_id:08X}: {len(timestamps)} frames, period {median / 1e3:.3f} ms, "
            f"deviation {spread(deviations)}"
        )
    checks.expect(bool(frames), "frames captured")
    report_emulator(report, run, checks, max_late_tx=0)
    return checks.failures


def missing_requirements(interface: str) -> str | None:
    if not sys.platform.startswith("linux"):
        return "Linux only (vcan, can-utils)"
    if not Path(f"/sys/class/net/{interface}").exists():
        return f"interface {interface} not found"
    for tool in ("cangen", "candump"):
        if shutil.which(tool) is None:
            return f"{tool} not found (can-utils)"
    return None


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--scenario", choices=("echo", "passive"), default="echo")
    parser.add_argument(
        "--emulator",
        type=Path,
        default=REPO / "zig-out/bin/c2kemu",
        help="emulator binary (build with -Doptimize=ReleaseFast)",
    )
    parser.add_argument(
        "--image",
        default=str(REPO / "examples/mcan_echo/mcan_echo.out"),
        help="program image, relative to --cwd",
    )
    parser.add_argument("--cwd", default=os.getcwd(), help="emulator working directory")
    parser.add_argument("--interface", default="vcan0")
    parser.add_argument("--module", default="MCANA")
    parser.add_argument(
        "--runs",
        nargs="+",
        type=parse_run,
        default=[
            parse_run(text)
            for text in (
                "lazy:100us",
                "accurate:20us",
                "accurate:100us",
                "accurate:1ms",
            )
        ],
        help="<mode>:<resolution> per run (default: lazy:100us accurate:20us accurate:100us accurate:1ms)",
    )
    parser.add_argument(
        "--count", type=int, default=3000, help="echo: frames per burst"
    )
    parser.add_argument(
        "--gap", type=float, default=1.0, help="echo: gap between frames, ms"
    )
    parser.add_argument(
        "--duration",
        type=float,
        default=60.0,
        help="passive: wall-clock seconds per run",
    )
    parser.add_argument(
        "--warmup",
        type=float,
        default=1.0,
        help="wall-clock seconds before host traffic",
    )
    parser.add_argument(
        "emulator_args", nargs="*", help="after --: extra emulator arguments"
    )
    args = parser.parse_args()

    if (reason := missing_requirements(args.interface)) is not None:
        print(f"SKIP: {reason}")
        return 0
    if not args.emulator.exists():
        print(f"error: {args.emulator} not found (zig build -Doptimize=ReleaseFast)")
        return 2

    check = check_echo if args.scenario == "echo" else check_passive
    failures: list[str] = []
    for run in args.runs:
        print(f"{args.scenario}, {run}:")
        failures += [f"{run}: {failure}" for failure in check(args, run)]
    if failures:
        print(f"FAIL ({len(failures)}):")
        for failure in failures:
            print(f"  {failure}")
        return 1
    print("PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
