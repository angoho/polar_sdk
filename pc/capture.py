"""Single-shot raw PPG capture from a Polar Verity Sense to CSV.

Examples
--------
    python pc/capture.py --list
    python pc/capture.py --duration 60
    python pc/capture.py --device "Verity" --rate 176 --duration 600

The CSV layout is byte-for-byte compatible with the Android/iOS app, so
`tools/analyze_ppg_csv.py` can validate a PC recording without changes.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import signal
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from bleak import BleakClient, BleakScanner
from bleak.backends.device import BLEDevice

try:  # `python pc/capture.py` and `python -m pc.capture` both work.
    from .pmd import PMD_SERVICE, PmdClient, PmdError
except ImportError:  # pragma: no cover - depends on how the script is launched
    from pmd import PMD_SERVICE, PmdClient, PmdError

if sys.platform == "win32":
    try:
        from .winrt_gatt import WinRtGattClient
    except ImportError:
        from winrt_gatt import WinRtGattClient

DEFAULT_OUT = Path(__file__).resolve().parent / "data"
DEVICE_INFO_FIRMWARE = "00002a26-0000-1000-8000-00805f9b34fb"
CHANNEL_MAP = ("ppg0", "ppg1", "ppg2", "ambient")
ACC_CHANNEL_MAP = ("acc_x", "acc_y", "acc_z")
ACC_PREFERRED_RATE = 52


# --------------------------------------------------------------------------- helpers


def iso_utc(ns: int) -> str:
    """Format a Unix nanosecond timestamp like Dart's toIso8601String()."""
    seconds, remainder = divmod(int(ns), 1_000_000_000)
    value = datetime.fromtimestamp(seconds, timezone.utc).replace(
        microsecond=remainder // 1000
    )
    return value.isoformat(timespec="microseconds").replace("+00:00", "Z")


def local_iso() -> str:
    return datetime.now().astimezone().isoformat(timespec="microseconds")


def utc_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="microseconds").replace(
        "+00:00", "Z"
    )


def error(error: BaseException) -> str:
    return f"{type(error).__name__}: {error}"


async def stop_quietly(pmd: PmdClient, measurement: str) -> None:
    """Best-effort PMD STOP, used on error paths and during teardown."""
    try:
        await asyncio.wait_for(pmd.stop_streaming(measurement), timeout=5)
    except Exception:  # noqa: BLE001 - teardown must never raise
        pass


# --------------------------------------------------------------------------- CSV sink


class PacketSink:
    """Writes one BLE packet at a time, mirroring the phone recorder."""

    columns: tuple[str, ...] = ()
    trailing_comma = False

    def __init__(self, path: Path, rate: int, device: BLEDevice) -> None:
        self.path = path
        self.rate = rate
        self.device = device
        self.rows = 0
        self.bytes = 0
        self.first_ns: int | None = None
        self.last_ns: int | None = None
        self.packets = 0
        self._last_sample_ns = 0
        self._last_flush = time.monotonic()
        self._buffer: list[str] = []
        self._file = path.open("w", encoding="utf-8", newline="", buffering=1 << 20)
        header = ",".join(("seq", "device_time_utc", "phone_time_utc", *self.columns))
        if self.trailing_comma:
            header += ","
        self._file.write(header + "\n")

    def add(
        self,
        samples: list[tuple[int, ...]],
        frame_ns: int,
        received_ns: int,
    ) -> None:
        if not samples:
            return
        self.packets += 1
        phone_time = iso_utc(received_ns)
        step = 1_000_000_000 / self.rate
        count = len(samples)
        for index, sample in enumerate(samples):
            # The PMD frame timestamp belongs to its last sample. Spread the
            # earlier samples evenly across one sample interval.
            stamp = int(frame_ns - (count - 1 - index) * step)
            # PMD frames occasionally carry a timestamp that overlaps the
            # previous frame by a few microseconds. Nudge by a full
            # microsecond, not 1 ns: the CSV only writes 6 fractional digits,
            # so a 1 ns bump would print as an identical timestamp again.
            if stamp <= self._last_sample_ns:
                stamp = self._last_sample_ns + 1000
            self._last_sample_ns = stamp
            self.first_ns = stamp if self.first_ns is None else self.first_ns
            self.last_ns = stamp
            self.rows += 1
            values = ",".join(str(value) for value in sample)
            # status is empty: PMD compressed PPG frames carry no per-sample
            # status bits, matching the phone app for these frames.
            line = f"{self.rows},{iso_utc(stamp)},{phone_time},{values}"
            if self.trailing_comma:
                line += ","
            self._buffer.append(line + "\n")
        if time.monotonic() - self._last_flush >= 2:
            self.flush()

    def flush(self) -> None:
        if not self._buffer:
            return
        chunk = "".join(self._buffer)
        self._buffer.clear()
        self._file.write(chunk)
        self._file.flush()
        self.bytes += len(chunk.encode("utf-8"))
        self._last_flush = time.monotonic()

    def close(self) -> None:
        self.flush()
        self._file.close()

    @property
    def measured_rate(self) -> float:
        if self.first_ns is None or self.last_ns is None or self.rows < 2:
            return 0.0
        span = (self.last_ns - self.first_ns) / 1e9
        return (self.rows - 1) / span if span > 0 else 0.0


class CsvSink(PacketSink):
    """PPG CSV: same eight columns as the Android/iOS app."""

    columns = CHANNEL_MAP
    trailing_comma = True


class AccSink(PacketSink):
    """ACC CSV: three axes in milli-G, one row per accelerometer sample."""

    columns = ACC_CHANNEL_MAP


def pick_acc_settings(available: dict[str, Any], requested: int) -> dict[str, int]:
    """Choose 52 Hz / 16 bit / 8 G / 3 channels when the sensor offers them."""
    rates = available.get("SAMPLE_RATE") or []
    resolutions = available.get("RESOLUTION") or []
    ranges = available.get("RANGE") or []
    channel_options = available.get("CHANNELS") or []
    if requested in rates:
        rate = requested
    elif ACC_PREFERRED_RATE in rates:
        rate = ACC_PREFERRED_RATE
    else:
        rate = max(rates) if rates else requested
    resolution = (
        16 if 16 in resolutions else (max(resolutions) if resolutions else 16)
    )
    range_g = 8 if 8 in ranges else (max(ranges) if ranges else 8)
    channels = (
        3 if 3 in channel_options else (max(channel_options) if channel_options else 3)
    )
    return {
        "SAMPLE_RATE": int(rate),
        "RESOLUTION": int(resolution),
        "RANGE": int(range_g),
        "CHANNELS": int(channels),
    }


def write_meta(
    path: Path,
    sink: CsvSink,
    rate: int,
    device: BLEDevice,
    firmware: str | None,
    session_id: str,
    started_at: str,
    started_utc: str,
    finished: bool,
    acc_sink: AccSink | None = None,
    acc_settings: dict[str, int] | None = None,
) -> None:
    meta: dict[str, Any] = {
        "app": "polar_ppg_recorder",
        "platform": "windows_pc",
        "device_id": device.address,
        "device_name": device.name or "Polar",
        "firmware": firmware,
        "ppg_type": "ppg3_ambient1",
        "session_id": session_id,
        "segment": 1,
        "mode": "manual_pc",
        "requested_sample_rate_hz": rate,
        "channels": len(CHANNEL_MAP),
        "channel_map": list(CHANNEL_MAP),
        "started_at": started_at,
        "started_at_utc": started_utc,
        "csv_columns": [
            "seq",
            "device_time_utc",
            "phone_time_utc",
            *CHANNEL_MAP,
            "status",
        ],
        "notes": (
            "device_time_utc comes from the sensor clock (PMD frame timestamp, "
            "distributed across the samples in the frame); phone_time_utc is "
            "the moment the BLE notification was received on the PC. The PMD "
            "compressed PPG frame has no per-sample status field, so status is "
            "empty. Same schema as the Android/iOS app."
        ),
        "acc": None,
    }
    if acc_sink is not None and acc_settings is not None:
        acc_meta: dict[str, Any] = {
            "enabled": True,
            "csv": acc_sink.path.name,
            "requested_sample_rate_hz": acc_settings["SAMPLE_RATE"],
            "resolution_bit": acc_settings["RESOLUTION"],
            "range_g": acc_settings["RANGE"],
            "channels": acc_settings["CHANNELS"],
            "channel_map": list(ACC_CHANNEL_MAP),
            "unit": "mG",
            "csv_columns": [
                "seq",
                "device_time_utc",
                "phone_time_utc",
                *ACC_CHANNEL_MAP,
            ],
            "notes": (
                "Raw accelerometer samples in milli-G. device_time_utc uses the "
                "same sensor clock as the PPG CSV, so both files can be aligned "
                "directly. Recorded simultaneously with PPG."
            ),
        }
        if finished:
            acc_meta.update(
                rows=acc_sink.rows,
                bytes=acc_sink.bytes,
                duration_s=(
                    (acc_sink.last_ns - acc_sink.first_ns) / 1e9
                    if acc_sink.first_ns is not None
                    and acc_sink.last_ns is not None
                    else 0.0
                ),
                effective_rate_hz=round(acc_sink.measured_rate, 3),
            )
        meta["acc"] = acc_meta
    if finished:
        meta.update(
            rows=sink.rows,
            bytes=sink.bytes,
            stopped_at=local_iso(),
            stopped_at_utc=utc_iso(),
            duration_s=(
                (sink.last_ns - sink.first_ns) / 1e9
                if sink.first_ns is not None and sink.last_ns is not None
                else 0.0
            ),
            effective_rate_hz=round(sink.measured_rate, 3),
        )
    try:
        path.write_text(
            json.dumps(meta, ensure_ascii=False, indent=2), encoding="utf-8"
        )
    except OSError:
        pass


# --------------------------------------------------------------------------- scanning


def make_client(address: str):  # noqa: ANN201 - bleak/WinRT client
    """Windows uses the paired DeviceInformation path; other platforms bleak."""
    if sys.platform == "win32":
        return WinRtGattClient(address)
    return BleakClient(address, timeout=20.0)


async def ensure_bluetooth_on() -> None:
    """Windows often has the BLE radio powered off; turn it on if possible."""
    if sys.platform != "win32":
        return
    try:
        from winrt.windows.devices.radios import Radio, RadioState
    except ImportError:
        return
    try:
        radios = await Radio.get_radios_async()
        for radio in radios:
            # WinRT RadioKind.Bluetooth reports as 3 on Windows 11.
            if int(radio.kind) == 3 and radio.state != RadioState.ON:
                print("Bluetooth radio is off; turning it on...")
                await radio.set_state_async(RadioState.ON)
                print("Bluetooth radio is now on.")
    except Exception as exc:  # noqa: BLE001 - best effort only
        print(f"Could not check Bluetooth radio: {error(exc)}")


def is_polar(device: BLEDevice, service_uuids: set[str]) -> bool:
    name = (device.name or "").lower()
    return (
        any(word in name for word in ("polar", "verity", "sense"))
        or PMD_SERVICE.lower() in service_uuids
    )


async def pick_device(address_or_name: str | None, timeout: float) -> BLEDevice | None:
    print(f"Scanning for Polar devices ({timeout:.0f} s)...")
    await ensure_bluetooth_on()
    found = await BleakScanner.discover(timeout=timeout, return_adv=True)
    devices = [device for device, _adv in found.values()]
    devices.sort(key=lambda d: (d.name or "").lower())
    named = [d for d in devices if d.name]
    print(f"Found {len(devices)} BLE devices ({len(named)} with a name):")
    for device in named:
        print(f"  {device.name:<32} {device.address}")
    if not devices:
        print("No BLE devices found. Make sure Bluetooth is on and the sensor is awake.")
        return None

    if address_or_name:
        needle = address_or_name.lower()
        matches = [
            d
            for d in devices
            if needle in (d.name or "").lower() or needle in d.address.lower()
        ]
        if not matches:
            print(f"No device matches '{address_or_name}'.")
            return None
        return matches[0]

    preferred = [
        device
        for device, adv in found.values()
        if is_polar(device, {str(uuid).lower() for uuid in adv.service_uuids})
    ]
    if len(preferred) == 1:
        print("Polar candidate:", preferred[0].name or "(unnamed)", preferred[0].address)
        return preferred[0]
    if len(preferred) > 1:
        print("Multiple Polar candidates found:")
        for device in preferred:
            print(f"  {device.name or '(unnamed)'} {device.address}")
        print("Use --device <name or address> to choose one.")
        return None
    print(
        "No Polar device found. Turn on the sensor (LED lit) and make sure it "
        "is not connected to a phone; then use --device <address> if needed."
    )
    return None


# --------------------------------------------------------------------------- capture


async def run(args: argparse.Namespace) -> int:
    device = await pick_device(args.device, args.scan_timeout)
    if device is None:
        return 2
    print(f"Selected: {device.name or '(unnamed)'} [{device.address}]")

    async with make_client(device.address) as client:
        print("Connected.")
        # PMD characteristics require a bonded link on Windows. Polar's
        # Android SDK calls requestPermissions() for the same reason.
        if hasattr(client, "pair"):
            try:
                await client.pair()
                print("Paired.")
            except Exception as exc:  # noqa: BLE001 - pairing may already be in flight
                print(f"Pairing note: {error(exc)}")
        firmware: str | None = None
        try:
            firmware = bytes(
                await client.read_gatt_char(DEVICE_INFO_FIRMWARE)
            ).decode("utf-8", errors="replace").strip("\x00 ")
            print(f"Firmware: {firmware}")
        except Exception:
            pass

        # Captured in the notify callback; mirrors the phone's packet stamp.
        sink: CsvSink | None = None
        acc_sink: AccSink | None = None

        def on_ppg(samples: list[tuple[int, int, int, int]], frame_ns: int, _rate: int) -> None:
            if sink is not None:
                sink.add(samples, frame_ns, time.time_ns())

        def on_acc(samples: list[tuple[int, int, int]], frame_ns: int, _rate: int) -> None:
            if acc_sink is not None:
                acc_sink.add(samples, frame_ns, time.time_ns())

        pmd = PmdClient(client, ppg_callback=on_ppg, acc_callback=on_acc)

        try:
            available = await pmd.available_measurements()
        except Exception as exc:  # noqa: BLE001 - report GATT auth errors clearly
            if "Authentication" in str(exc) or "Insufficient" in str(exc):
                print(
                    "PMD needs a bonded link. Go to Windows Settings → "
                    "Bluetooth & devices → Add device → Bluetooth → "
                    "'Polar Sense 25BEEF3C' and pair it, then run this again."
                )
            raise
        print(f"PMD measurements: {', '.join(available)}")
        if "PPG" not in available:
            print("This device does not expose PPG over PMD.")
            return 2

        # 176 Hz is only offered in SDK mode. Starting the SDK measurement is
        # the same operation the official SDK performs (LED blinks R/G/B).
        code, message = await pmd.start_streaming("SDK")
        print(f"SDK mode: {message}")
        await asyncio.sleep(1.0)

        try:
            settings = await pmd.available_settings("PPG")
        except PmdError as exc:
            print(f"Cannot read PPG settings: {error(exc)}")
            await stop_quietly(pmd, "SDK")
            return 2
        rates = settings.get("SAMPLE_RATE", [])
        resolutions = settings.get("RESOLUTION", [])
        channels = settings.get("CHANNELS", [])
        print(f"PPG settings: rates={rates}, resolution={resolutions}, channels={channels}")
        if args.rate not in rates:
            print(
                f"{args.rate} Hz is not available. Check firmware (need >= 1.1.5, "
                f"recommended >= 2.1.0) and SDK mode."
            )
            await stop_quietly(pmd, "SDK")
            return 2

        acc_settings: dict[str, int] | None = None
        if args.no_acc:
            print("ACC: disabled (--no-acc).")
        elif "ACC" not in available:
            print("ACC: this device does not expose accelerometer data over PMD.")
        else:
            try:
                acc_available = await pmd.available_settings("ACC")
            except PmdError as exc:
                print(f"ACC settings unavailable: {error(exc)}")
            else:
                acc_settings = pick_acc_settings(acc_available, args.acc_rate)
                print(
                    "ACC settings: "
                    f"rate={acc_available.get('SAMPLE_RATE', [])}, "
                    f"resolution={acc_available.get('RESOLUTION', [])}, "
                    f"range={acc_available.get('RANGE', [])}, "
                    f"channels={acc_available.get('CHANNELS', [])} -> "
                    f"{acc_settings['SAMPLE_RATE']} Hz / "
                    f"{acc_settings['RESOLUTION']} bit / "
                    f"{acc_settings['RANGE']} G / "
                    f"{acc_settings['CHANNELS']} ch"
                )
                if acc_settings["SAMPLE_RATE"] != args.acc_rate and args.acc_rate:
                    print(
                        f"Note: {args.acc_rate} Hz is not offered; "
                        f"using {acc_settings['SAMPLE_RATE']} Hz."
                    )

        started_at = local_iso()
        started_utc = utc_iso()
        stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
        safe_name = "".join(
            char if char.isalnum() else "_" for char in (device.name or "polar")
        ).strip("_") or "polar"
        args.out.mkdir(parents=True, exist_ok=True)
        csv_path = args.out / f"PPG_{stamp}_{safe_name}_{args.rate}Hz.csv"
        meta_path = csv_path.with_suffix(".meta.json")
        session_id = f"pc_{stamp}"
        sink = CsvSink(csv_path, args.rate, device)
        if acc_settings is not None:
            acc_path = args.out / (
                f"ACC_{stamp}_{safe_name}_{acc_settings['SAMPLE_RATE']}Hz.csv"
            )
            acc_sink = AccSink(acc_path, acc_settings["SAMPLE_RATE"], device)
        write_meta(
            meta_path, sink, args.rate, device, firmware, session_id,
            started_at, started_utc, finished=False,
            acc_sink=acc_sink, acc_settings=acc_settings,
        )
        print(f"Writing: {csv_path}")
        if acc_sink is not None and acc_settings is not None:
            pmd.acc_rate = acc_settings["SAMPLE_RATE"]
            print(f"Writing: {acc_sink.path}")

        # Start the clock before issuing START. The sensor begins streaming
        # immediately, while its control-point response can lag many seconds
        # behind the data on Windows; timing the recording around that response
        # would add the whole lag to the requested duration.
        started = time.monotonic()

        # Start the low-rate ACC stream first. Starting it after PPG means the
        # control-point write has to queue behind the incoming PPG packets; on
        # Windows that can delay the START response by many seconds.
        acc_started = False
        if acc_sink is not None and acc_settings is not None:
            try:
                code, message = await pmd.start_streaming("ACC", **acc_settings)
            except PmdError as exc:
                print(f"ACC failed, continuing with PPG only: {error(exc)}")
                acc_sink.close()
                acc_sink = None
                acc_settings = None
                pmd.acc_callback = None
                write_meta(
                    meta_path, sink, args.rate, device, firmware, session_id,
                    started_at, started_utc, finished=False,
                )
            else:
                acc_started = True
                print(f"ACC stream: {message}")

        try:
            code, message = await pmd.start_streaming(
                "PPG",
                SAMPLE_RATE=args.rate,
                RESOLUTION=args.resolution,
                CHANNELS=args.channels,
            )
        except PmdError as exc:
            print(f"Cannot start PPG: {error(exc)}")
            if acc_started:
                await stop_quietly(pmd, "ACC")
            sink.close()
            if acc_sink is not None:
                acc_sink.close()
            await stop_quietly(pmd, "SDK")
            return 2
        print(f"PPG stream: {message}")

        loop = asyncio.get_running_loop()
        stop = asyncio.Event()
        try:
            loop.add_signal_handler(signal.SIGINT, stop.set)
        except (NotImplementedError, RuntimeError):
            pass

        next_report = 1.0
        warned = False
        try:
            while True:
                wall = time.monotonic() - started
                # Count recorded sensor time, not wall-clock time: the sensor
                # starts streaming before its START response arrives, and that
                # response can lag ~20 s on Windows.
                span = (
                    (sink.last_ns - sink.first_ns) / 1e9
                    if sink.rows > 1 and sink.first_ns is not None
                    and sink.last_ns is not None
                    else 0.0
                )
                if args.duration > 0 and span >= args.duration:
                    break
                # Safety net: never wait forever if the stream is silent.
                if args.duration > 0 and wall >= args.duration + 60:
                    print("WARNING: duration reached without enough samples.")
                    break
                try:
                    await asyncio.wait_for(stop.wait(), timeout=0.25)
                    print("Interrupted, stopping...")
                    break
                except TimeoutError:
                    pass
                if wall >= next_report:
                    next_report = wall + 1.0
                    rate = sink.measured_rate
                    acc_text = ""
                    if acc_sink is not None:
                        acc_text = (
                            f"  acc={acc_sink.rows:>8,} rows "
                            f"({acc_sink.measured_rate:5.2f} Hz)"
                        )
                    print(
                        f"  {span:6.1f}s  rows={sink.rows:>9,}  "
                        f"packets={sink.packets:>7,}  device rate={rate:7.2f} Hz"
                        f"{acc_text}"
                    )
                if not warned and sink.rows == 0 and wall > 8:
                    warned = True
                    print(
                        "WARNING: no PPG samples after 8 s. Check that the "
                        "sensor is worn / has skin contact and not connected "
                        "to another phone."
                    )
        finally:
            try:
                await asyncio.wait_for(pmd.stop_streaming("PPG"), timeout=5)
            except Exception as exc:
                print(f"Stop PPG stream: {error(exc)}")
            if acc_sink is not None:
                try:
                    await asyncio.wait_for(pmd.stop_streaming("ACC"), timeout=5)
                except Exception as exc:
                    print(f"Stop ACC stream: {error(exc)}")
            # Leave SDK mode too: it keeps the sensor's extra sensors powered
            # and its LED blinking. Ignore failures - the recording is done.
            await stop_quietly(pmd, "SDK")

        sink.close()
        if acc_sink is not None:
            acc_sink.close()
        write_meta(
            meta_path, sink, args.rate, device, firmware, session_id,
            started_at, started_utc, finished=True,
            acc_sink=acc_sink, acc_settings=acc_settings,
        )

    print()
    print(f"Rows       : {sink.rows:,}")
    print(f"Duration   : {(sink.last_ns - sink.first_ns) / 1e9:.2f} s" if sink.first_ns and sink.last_ns else "Duration   : 0 s")
    print(f"Measured   : {sink.measured_rate:.3f} Hz (requested {args.rate})")
    print(f"CSV        : {sink.path}")
    if acc_sink is not None:
        print(f"ACC rows   : {acc_sink.rows:,} @ {acc_sink.measured_rate:.3f} Hz")
        print(f"ACC CSV    : {acc_sink.path}")
    print(f"Meta       : {meta_path}")
    print(f"Verify     : python tools\\analyze_ppg_csv.py \"{sink.path}\"")
    return 0


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--list", action="store_true", help="scan and print BLE devices")
    parser.add_argument("--device", help="device name or address substring")
    parser.add_argument("--scan-timeout", type=float, default=8.0)
    parser.add_argument("--rate", type=int, default=176, help="PPG sample rate (default 176)")
    parser.add_argument("--resolution", type=int, default=22)
    parser.add_argument("--channels", type=int, default=4)
    parser.add_argument(
        "--no-acc",
        action="store_true",
        help="do not record the accelerometer stream",
    )
    parser.add_argument(
        "--acc-rate",
        type=int,
        default=ACC_PREFERRED_RATE,
        help=f"preferred ACC sample rate; 52 Hz used when available (default {ACC_PREFERRED_RATE})",
    )
    parser.add_argument(
        "--duration",
        type=float,
        default=60.0,
        help="recording seconds; 0 = until Ctrl+C (default 60)",
    )
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.list:
        return asyncio.run(_list_only(args))
    try:
        return asyncio.run(run(args))
    except KeyboardInterrupt:
        print("\nInterrupted.")
        return 130
    except PmdError as exc:
        print(f"PMD error: {error(exc)}", file=sys.stderr)
        return 1
    except Exception as exc:  # noqa: BLE001 - CLI should report everything
        print(f"Error: {error(exc)}", file=sys.stderr)
        return 1


async def _list_only(args: argparse.Namespace) -> int:
    await pick_device(None, args.scan_timeout)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
