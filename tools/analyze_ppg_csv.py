#!/usr/bin/env python3
"""Verify that a Polar Verity Sense PPG CSV really contains 176 Hz samples.

Usage:
    python tools/analyze_ppg_csv.py path/to/PPG_....csv
    python tools/analyze_ppg_csv.py path/to/PPG_....csv --expected 176 --channel ppg0

Only the Python standard library is required. The script checks:

* how many rows / channels the file has,
* the sampling rate derived from the sensor timestamps (device clock),
* the sampling rate derived from the phone receive timestamps,
* gaps (dropped BLE packets) and out-of-order timestamps,
* the share of invalid status bits,
* basic signal statistics per channel.
"""

from __future__ import annotations

import argparse
import csv
import statistics
import sys
from datetime import datetime, timezone
from pathlib import Path

ISO_FORMATS = (
    "%Y-%m-%dT%H:%M:%S.%fZ",
    "%Y-%m-%dT%H:%M:%SZ",
)


def parse_time(text: str) -> float:
    text = text.strip()
    for fmt in ISO_FORMATS:
        try:
            return datetime.strptime(text, fmt).replace(tzinfo=timezone.utc).timestamp()
        except ValueError:
            continue
    raise ValueError(f"Unsupported timestamp: {text!r}")


def percentile(values: list[float], fraction: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    index = min(len(ordered) - 1, max(0, int(round(fraction * (len(ordered) - 1)))))
    return ordered[index]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("csv", type=Path)
    parser.add_argument(
        "--expected",
        type=float,
        default=176.0,
        help="expected sampling rate in Hz (default: 176)",
    )
    parser.add_argument(
        "--tolerance",
        type=float,
        default=0.02,
        help="allowed relative deviation from --expected (default: 0.02 = 2%%)",
    )
    args = parser.parse_args()

    if not args.csv.exists():
        print(f"File not found: {args.csv}", file=sys.stderr)
        return 2

    with args.csv.open("r", encoding="utf-8-sig", newline="") as handle:
        reader = csv.DictReader(handle)
        if reader.fieldnames is None:
            print("Empty CSV", file=sys.stderr)
            return 2
        fields = [name.strip() for name in reader.fieldnames]
        channel_names = [
            name
            for name in fields
            if name.startswith(("ppg", "ambient", "ch"))
        ]
        required = {"device_time_utc", "phone_time_utc"}
        if not required.issubset(fields):
            print(
                f"Unexpected CSV header. Found: {fields}\n"
                f"Expected columns {sorted(required)} plus channel columns.",
                file=sys.stderr,
            )
            return 2

        device_times: list[float] = []
        phone_times: list[float] = []
        channels: dict[str, list[int]] = {name: [] for name in channel_names}
        status_total = 0
        status_invalid = 0
        rows = 0

        for row in reader:
            if not row or not (row.get("seq") or "").strip():
                continue
            try:
                device_times.append(parse_time(row["device_time_utc"]))
                phone_times.append(parse_time(row["phone_time_utc"]))
            except ValueError as exc:
                print(str(exc), file=sys.stderr)
                return 2
            rows += 1
            for name in channel_names:
                value = (row.get(name) or "").strip()
                if value:
                    channels[name].append(int(value))
            status = (row.get("status") or "").strip()
            if status:
                for bit in status.split("|"):
                    status_total += 1
                    if bit.strip() not in {"1", "1.0", "true", "True"}:
                        status_invalid += 1

    if rows == 0:
        print("CSV contains no samples.", file=sys.stderr)
        return 1

    def intervals(times: list[float]) -> list[float]:
        return [b - a for a, b in zip(times, times[1:]) if b > a]

    def summarise(times: list[float]) -> dict[str, float]:
        deltas = intervals(times)
        if not deltas:
            return {"rate": 0.0, "median": 0.0, "max": 0.0, "span": 0.0}
        span = times[-1] - times[0]
        return {
            "rate": (len(times) - 1) / span if span > 0 else 0.0,
            "median": statistics.median(deltas),
            "max": max(deltas),
            "span": span,
        }

    device = summarise(device_times)

    # phone_time_utc is stamped once per BLE packet, so several samples share
    # the same value. Report the packet rate instead of a fake sample rate.
    packet_times = [
        value
        for index, value in enumerate(phone_times)
        if index == 0 or value != phone_times[index - 1]
    ]
    packet_span = packet_times[-1] - packet_times[0] if len(packet_times) > 1 else 0.0
    packet_rate = (
        (len(packet_times) - 1) / packet_span if packet_span > 0 else 0.0
    )
    samples_per_packet = rows / len(packet_times) if packet_times else 0.0
    device_deltas = intervals(device_times)
    median_delta = statistics.median(device_deltas) if device_deltas else 0.0
    gaps = [
        delta
        for delta in device_deltas
        if median_delta > 0 and delta > median_delta * 2.5
    ]
    out_of_order = sum(1 for a, b in zip(device_times, device_times[1:]) if b <= a)
    duplicates = sum(1 for delta in device_deltas if delta == 0)

    print(f"File            : {args.csv.name}")
    print(f"Rows (samples)  : {rows:,}")
    print(f"Channels        : {', '.join(channel_names) or '(none)'}")
    print(f"Duration        : {device['span']:.3f} s")
    print()
    print(f"Device-clock rate : {device['rate']:.3f} Hz")
    print(
        f"Phone packet rate : {packet_rate:.2f} packets/s"
        f"  ({samples_per_packet:.1f} samples/packet)"
    )
    print(
        f"Sample interval   : median {median_delta * 1e3:.3f} ms"
        f"  (expected {1000 / args.expected:.3f} ms)"
        f"  max {device['max'] * 1e3:.3f} ms"
    )
    print(f"Gaps > 2.5x median: {len(gaps)}")
    if gaps:
        worst = max(gaps)
        print(f"Largest gap       : {worst * 1e3:.3f} ms ({worst * args.expected:.1f} samples)")
    print(f"Duplicates / out-of-order: {duplicates} / {out_of_order}")
    if status_total:
        print(
            f"Status bits       : {status_invalid}/{status_total} invalid "
            f"({status_invalid / status_total * 100:.2f} %)"
        )
    else:
        print("Status bits       : not provided by the device")
    print()

    print("Channel statistics")
    for name, values in channels.items():
        if not values:
            continue
        print(
            f"  {name:8s} n={len(values):7d}  "
            f"min={min(values):10d}  max={max(values):10d}  "
            f"mean={statistics.fmean(values):12.1f}  "
            f"p05={percentile(values, 0.05):10.0f}  "
            f"p95={percentile(values, 0.95):10.0f}"
        )

    # A wrong delta bit order (MSB-first instead of LSB-first) still produces
    # plausible-looking waveforms, but every BLE packet boundary jumps by the
    # accumulated error. Compare sample-to-sample jumps inside a packet with
    # the jumps at packet boundaries to catch that class of bug.
    primary = next(
        (name for name in channel_names if name.startswith("ppg")),
        channel_names[0] if channel_names else None,
    )
    boundary_ok: bool | None = None
    boundary_line = ""
    if primary:
        values = channels[primary]
        if len(values) == rows and len(phone_times) == rows:
            diffs = [abs(b - a) for a, b in zip(values, values[1:])]
            within: list[float] = []
            edges: list[float] = []
            for index, diff in enumerate(diffs):
                row = index + 1  # diff spans row-1 -> row
                if phone_times[row] != phone_times[row - 1]:
                    edges.append(diff)
                else:
                    within.append(diff)
            if len(within) >= 10 and len(edges) >= 5:
                inside = statistics.median(within)
                edge = statistics.median(edges)
                ratio = edge / inside if inside else float("inf")
                boundary_ok = ratio <= 3.0
                boundary_line = (
                    f"Packet boundary  : |diff| median {inside:,.0f} in-frame vs "
                    f"{edge:,.0f} at boundaries (x{ratio:.2f}) -> "
                    f"{'PASS' if boundary_ok else 'FAIL'}"
                )

    print()
    if boundary_line:
        print(boundary_line)
    low = args.expected * (1 - args.tolerance)
    high = args.expected * (1 + args.tolerance)
    ok = low <= device["rate"] <= high
    print(
        f"Result: device rate {device['rate']:.3f} Hz "
        f"({low:.1f}..{high:.1f} Hz expected) -> "
        f"{'PASS' if ok else 'FAIL'}"
    )
    if not ok and device["rate"] < high:
        print(
            "Hint: 55 Hz usually means SDK mode was off or the Verity Sense "
            "firmware is older than 2.1.0 (the device reports 176 Hz but "
            "streams 55 Hz)."
        )
    if boundary_ok is False:
        print(
            "Hint: sample values look corrupted. A decoder that reads the "
            "compressed delta bits MSB-first (instead of LSB-first) produces "
            "exactly this packet-boundary sawtooth. Re-record with an "
            "up-to-date recorder."
        )
    return 0 if ok and boundary_ok is not False else 1


if __name__ == "__main__":
    raise SystemExit(main())
