r"""Live PPG monitor for the Polar Verity Sense (PC).

    python pc\monitor.py                 # scan, pick device, watch 176 Hz live
    python pc\monitor.py --selftest      # headless check: connect + stream 8 s

Qt (PySide6) runs on the main thread; asyncio (BLE) runs on a worker thread.
Samples cross threads through a lock-protected deque that the GUI drains at
20 Hz, so a slow paint can never stall the BLE callbacks.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import math
import sys
import threading
from collections import deque
import time
from datetime import datetime
from pathlib import Path
from types import SimpleNamespace

from PySide6.QtCore import QObject, Qt, QTimer, Signal
from PySide6.QtWidgets import (
    QApplication,
    QCheckBox,
    QComboBox,
    QFileDialog,
    QHBoxLayout,
    QLabel,
    QMainWindow,
    QPushButton,
    QSpinBox,
    QVBoxLayout,
    QWidget,
)
import numpy as np
import pyqtgraph as pg

from bleak import BleakScanner

try:  # `python pc/monitor.py` and `python -m pc.monitor` both work.
    from .capture import (
        CHANNEL_MAP,
        DEFAULT_OUT,
        AccSink,
        CsvSink,
        is_polar,
        iso_utc,
        local_iso,
        make_client,
        pick_acc_settings,
        stop_quietly,
        utc_iso,
        write_meta,
    )
    from .pmd import PmdClient
    from .signal_quality import estimate_heart_rate
except ImportError:  # pragma: no cover
    from capture import (
        CHANNEL_MAP,
        DEFAULT_OUT,
        AccSink,
        CsvSink,
        is_polar,
        iso_utc,
        local_iso,
        make_client,
        pick_acc_settings,
        stop_quietly,
        utc_iso,
        write_meta,
    )
    from pmd import PmdClient
    from signal_quality import estimate_heart_rate

if sys.platform == "win32":
    try:
        from .pair_windows import ensure_paired, pairing_status
    except ImportError:  # pragma: no cover
        from pair_windows import ensure_paired, pairing_status
else:  # macOS / Linux need no Windows bond
    async def pairing_status(_address: str) -> tuple[bool, str]:
        return True, ""

    async def ensure_paired(_address: str) -> tuple[bool, str]:
        return True, "不需要配對"

SCAN_SECONDS = 10.0
# Streaming is considered dead only after double confirmation, so Windows
# radio hiccups cannot end the stage by mistake:
#   * BLE link reported gone AND no frame for LINK_DROP_SECONDS: a real drop
#     (walk away) is caught in 2-3 s, a transient Disconnected flicker is not.
#   * No frame at all for LINK_LOSS_SECONDS: Windows can stall notify delivery
#     for several seconds, so a shorter stall must not trigger it.
LINK_DROP_SECONDS = 2.0
LINK_LOSS_SECONDS = 8.0
RATES = (176, 135, 55, 44, 28)
CHANNEL_COLORS = ("#d62728", "#2ca02c", "#1f77b4", "#7f7f7f")
ACC_COLORS = ("#ff7f0e", "#9467bd", "#8c564b")



# --------------------------------------------------------------------------- engine


def last_stamp_text(ns: int | None) -> str:
    """The CSV's exact `device_time_utc` value plus the local time beside it.

    Showing the byte-identical ISO string lets the user match the last row
    against the CSV in Excel; the local time (UTC+8 here) is for the clock on
    the wall.
    """
    if ns is None:
        return ""
    utc = iso_utc(int(ns))
    local = datetime.fromtimestamp(int(ns) / 1e9).strftime("%H:%M:%S.%f")[:-3]
    return f"{utc}（本地 {local}）"


class Engine(QObject):
    """Owns the asyncio loop (worker thread) and the BLE session."""

    devicesFound = Signal(list)
    stage = Signal(str)
    streamStopped = Signal()
    failed = Signal(str)

    def __init__(self) -> None:
        super().__init__()
        self._loop: asyncio.AbstractEventLoop | None = None
        self._ready = threading.Event()
        self._thread = threading.Thread(target=self._run_loop, daemon=True)
        self._stop: asyncio.Event | None = None
        self._task: asyncio.Task | None = None
        # Set once `_stream` has stopped the PMD streams and disconnected.
        # Without it, closing the window would kill the loop before the sensor
        # got its STOP commands, leaving the ACC stream stuck on the device.
        self._session_done = threading.Event()
        self._session_done.set()
        self._client = None
        self._pmd: PmdClient | None = None
        self._address: str | None = None
        self._rate = RATES[0]

        self.samples: deque[tuple[float, tuple[int, int, int, int]]] = deque()
        self.acc_samples: deque[tuple[float, tuple[int, int, int]]] = deque()
        self.lock = threading.Lock()
        self.first_ns: int | None = None
        self.last_ns: int | None = None
        self.rows = 0
        self.packets = 0
        self.sink: CsvSink | None = None
        self.acc_first_ns: int | None = None
        self.acc_last_ns: int | None = None
        self.acc_rows = 0
        self.acc_packets = 0
        self.acc_rate = 52
        self.acc_sink: AccSink | None = None
        self.acc_state = "off"
        self.devices: list[dict] | None = None
        self.battery_start: int | None = None
        self.battery_stop: int | None = None
        # Session bookkeeping for the meta.json sidecars (same schema as the
        # CLI and the phone app).
        self.session_started_at: str | None = None
        self.session_started_utc: str | None = None
        self.session_id: str | None = None
        self.firmware: str | None = None
        self.acc_settings_used: dict[str, int] | None = None
        # Watchdog state for "user walked out of radio range".
        self._last_data_mono = 0.0
        self.link_lost = False

    # -- thread plumbing -----------------------------------------------------

    def start(self) -> None:
        self._thread.start()
        self._ready.wait(timeout=10)

    def _run_loop(self) -> None:
        self._loop = asyncio.new_event_loop()
        asyncio.set_event_loop(self._loop)
        self._ready.set()
        self._loop.run_forever()

    def _submit(self, coro) -> None:  # noqa: ANN001
        if self._loop is not None:
            asyncio.run_coroutine_threadsafe(coro, self._loop)

    def shutdown(self) -> None:
        if self._loop is not None:
            self._loop.call_soon_threadsafe(self._loop.stop)

    def wait_session_end(self, timeout: float = 20.0) -> bool:
        """Block until the BLE session stopped its streams and disconnected."""
        return self._session_done.wait(timeout)

    @staticmethod
    async def _battery(client) -> int | None:  # noqa: ANN001
        """Read the battery level (0-100 %) from the standard BLE characteristic."""
        try:
            if hasattr(client, "battery_level"):
                value = await asyncio.wait_for(client.battery_level(), timeout=5)
                return int(value) if value is not None else None
            data = await asyncio.wait_for(
                client.read_gatt_char("00002a19-0000-1000-8000-00805f9b34fb"),
                timeout=5,
            )
            return int(data[0]) if data else None
        except Exception:  # noqa: BLE001 - battery is optional
            return None

    # -- BLE session ---------------------------------------------------------

    def scan(self) -> None:
        self._submit(self._scan())

    async def _scan(self) -> None:
        self.stage.emit(f"掃描中（{SCAN_SECONDS:.0f} s）…")
        try:
            await ensure_bluetooth_on()
            found = await BleakScanner.discover(timeout=SCAN_SECONDS, return_adv=True)
            devices = []
            for device, adv in found.values():
                uuids = {str(uuid).lower() for uuid in adv.service_uuids}
                if is_polar(device, uuids):
                    devices.append(
                        {
                            "name": device.name or "(unnamed)",
                            "address": device.address,
                            "rssi": int(adv.rssi),
                        }
                    )
            devices.sort(key=lambda item: item["rssi"], reverse=True)
            for item in devices:
                paired, _ = await pairing_status(item["address"])
                item["paired"] = paired
            self.devices = devices
            self.devicesFound.emit(devices)
            unpaired = sum(1 for item in devices if not item["paired"])
            note = (
                f"，其中 {unpaired} 個尚未配對（請先按「配對」）"
                if unpaired
                else "，皆已配對"
            )
            self.stage.emit(f"掃描完成：{len(devices)} 個 Polar 裝置{note}")
        except Exception as exc:  # noqa: BLE001
            self.failed.emit(f"掃描失敗：{type(exc).__name__}: {exc}")

    def pair(self, address: str) -> None:
        self._submit(self._pair(address))

    async def _pair(self, address: str) -> None:
        self.stage.emit("正在與 Windows 配對…（可能需要十幾秒）")
        ok, message = await ensure_paired(address)
        if self.devices:
            for item in self.devices:
                if item["address"] == address:
                    item["paired"] = ok
        self.stage.emit(
            f"配對{'成功' if ok else '失敗'}：{message}"
        )
        self.devicesFound.emit(self.devices or [])

    def connect_stream(
        self, address: str, rate: int, record: bool, acc: bool = True
    ) -> None:
        if self.devices:
            item = next(
                (item for item in self.devices if item["address"] == address), None
            )
            if item is not None and not item.get("paired", True):
                self.failed.emit("此裝置尚未與 Windows 配對，請先按「配對」")
                return
        if self._task is not None and not self._task.done():
            self.failed.emit("已經在串流中")
            return
        self._rate = rate
        self._address = address
        self._session_done.clear()
        self._submit(self._stream(address, rate, record, acc))

    def stop_stream(self) -> None:
        if self._loop is not None and self._stop is not None:
            self._loop.call_soon_threadsafe(self._stop.set)

    async def _stream(
        self, address: str, rate: int, record: bool, acc: bool
    ) -> None:
        self.rows = 0
        self.packets = 0
        self.first_ns = None
        self.last_ns = None
        self.acc_rows = 0
        self.acc_packets = 0
        self.acc_first_ns = None
        self.acc_last_ns = None
        self.acc_state = "off"
        self.battery_start = None
        self.battery_stop = None
        self.link_lost = False
        with self.lock:
            self.samples.clear()
            self.acc_samples.clear()
        try:
            self.stage.emit("連線中…")
            client = make_client(address)
            await client.connect()
            self._client = client
            self.battery_start = await self._battery(client)
            self.acc_settings_used = None
            try:
                raw = await asyncio.wait_for(
                    client.read_gatt_char("00002a26-0000-1000-8000-00805f9b34fb"),
                    timeout=5,
                )
                self.firmware = (
                    bytes(raw).decode("utf-8", errors="replace").strip("\x00 ")
                )
            except Exception:  # noqa: BLE001 - firmware is optional
                self.firmware = None
            self._pmd = PmdClient(
                client, ppg_callback=self._on_ppg, acc_callback=self._on_acc
            )

            available = await self._pmd.available_measurements()
            if "PPG" not in available:
                raise RuntimeError(f"此裝置不提供 PPG（{', '.join(available)}）")

            self.stage.emit("開啟 SDK mode…")
            await self._pmd.start_streaming("SDK")
            await asyncio.sleep(1.0)

            settings = await self._pmd.available_settings("PPG")
            rates = settings.get("SAMPLE_RATE", [])
            if rate not in rates:
                raise RuntimeError(f"{rate} Hz 不支援，可用：{rates}")

            acc_settings: dict[str, int] | None = None
            if acc:
                if "ACC" not in available:
                    self.acc_state = "unsupported"
                    self.stage.emit("此裝置不提供 ACC，只錄 PPG")
                else:
                    try:
                        acc_available = await self._pmd.available_settings("ACC")
                    except Exception as exc:  # noqa: BLE001
                        self.acc_state = "unsupported"
                        self.stage.emit(f"ACC 設定讀取失敗：{exc}")
                    else:
                        acc_settings = pick_acc_settings(acc_available, self.acc_rate)
                        self.acc_rate = acc_settings["SAMPLE_RATE"]
                        self.acc_state = "on"
                        self.acc_settings_used = acc_settings

            if record:
                self._start_sink()
                if acc_settings is not None:
                    self._start_acc_sink()

            stage_text = f"串流中：PPG {rate} Hz"
            if acc_settings is not None:
                try:
                    await self._pmd.start_streaming("ACC", **acc_settings)
                except Exception as exc:  # noqa: BLE001
                    self.acc_state = "unsupported"
                    self.acc_settings_used = None
                    self.stage.emit(f"ACC 啟動失敗，只錄 PPG：{exc}")
                    acc_sink, self.acc_sink = self.acc_sink, None
                    if acc_sink is not None:
                        acc_sink.close()
                else:
                    stage_text += (
                        f" + ACC {acc_settings['SAMPLE_RATE']} Hz / "
                        f"{acc_settings['RESOLUTION']} bit / "
                        f"{acc_settings['RANGE']} G"
                    )
            # PPG last: its data flood would otherwise delay the ACC START
            # response on Windows by many seconds.
            await self._pmd.start_streaming(
                "PPG",
                SAMPLE_RATE=rate,
                RESOLUTION=22,
                CHANNELS=4,
            )
            self.stage.emit(stage_text)
            if record and self.sink is not None:
                self._write_session_meta(finished=False)

            self._stop = asyncio.Event()
            self._last_data_mono = time.monotonic()
            while not self._stop.is_set():
                await asyncio.sleep(0.5)
                # Out-of-range handling with double confirmation (see the
                # constants above): the sink keeps whatever it already has and
                # is closed in _teardown below.
                idle = time.monotonic() - self._last_data_mono
                connected = self._client is None or getattr(
                    self._client, "is_connected", True
                )
                if not connected and idle > LINK_DROP_SECONDS:
                    self.link_lost = True
                    self.stage.emit(
                        f"連線中斷且 {LINK_DROP_SECONDS:.0f} 秒無資料，"
                        "判定已超出收訊範圍"
                    )
                    break
                if idle > LINK_LOSS_SECONDS:
                    self.link_lost = True
                    self.stage.emit(
                        f"超過 {LINK_LOSS_SECONDS:.0f} 秒收不到任何資料，"
                        "判定已超出收訊範圍"
                    )
                    break
        except asyncio.CancelledError:
            pass
        except Exception as exc:  # noqa: BLE001
            self.failed.emit(f"{type(exc).__name__}: {exc}")
        finally:
            await self._teardown()
            self._session_done.set()
            self.streamStopped.emit()

    async def _teardown(self) -> None:
        self._stop = None
        if self._pmd is not None:
            # Always send both STOPs: a stream started by an earlier, aborted
            # session may still be running on the sensor.
            await stop_quietly(self._pmd, "PPG")
            await stop_quietly(self._pmd, "ACC")
            await stop_quietly(self._pmd, "SDK")
            self._pmd = None
        if self._client is not None:
            # Read the battery again before disconnecting, so the drop during
            # this session can be shown when the user presses Stop. A lost
            # link would only burn the 5 s timeout, so skip it there.
            if getattr(self._client, "is_connected", False):
                self.battery_stop = await self._battery(self._client)
            try:
                await self._client.disconnect()
            except Exception:  # noqa: BLE001
                pass
            self._client = None
        sink, self.sink = self.sink, None
        if sink is not None:
            sink.close()
            stamp = f"，最後一筆 {last_stamp_text(sink.last_ns)}" if sink.rows else ""
            self.stage.emit(f"已存檔 {sink.path.name}（{sink.rows:,} rows{stamp}）")
        acc_sink, self.acc_sink = self.acc_sink, None
        if acc_sink is not None:
            acc_sink.close()
            stamp = (
                f"，最後一筆 {last_stamp_text(acc_sink.last_ns)}"
                if acc_sink.rows
                else ""
            )
            self.stage.emit(
                f"已存檔 {acc_sink.path.name}（{acc_sink.rows:,} rows ACC{stamp}）"
            )
        if sink is not None and self.session_id is not None:
            self._write_session_meta(finished=True, ppg_sink=sink, acc_sink=acc_sink)

    def _start_sink(self) -> None:
        stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
        DEFAULT_OUT.mkdir(parents=True, exist_ok=True)
        path = DEFAULT_OUT / f"PPG_{stamp}_PolarSense_{self._rate}Hz.csv"
        device = SimpleNamespace(name="Polar Sense", address=self._address)
        self.sink = CsvSink(path, self._rate, device)
        self.session_started_at = local_iso()
        self.session_started_utc = utc_iso()
        self.session_id = f"pc_{stamp}"
        self.stage.emit(f"寫檔：{path.name}")

    def _start_acc_sink(self) -> None:
        stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
        DEFAULT_OUT.mkdir(parents=True, exist_ok=True)
        path = DEFAULT_OUT / f"ACC_{stamp}_PolarSense_{self.acc_rate}Hz.csv"
        device = SimpleNamespace(name="Polar Sense", address=self._address)
        self.acc_sink = AccSink(path, self.acc_rate, device)
        self.stage.emit(f"寫檔：{path.name}")

    def _write_session_meta(
        self,
        finished: bool,
        ppg_sink: CsvSink | None = None,
        acc_sink: AccSink | None = None,
    ) -> None:
        """Write the PPG meta.json (+ ACC sidecar) like the CLI and phone app."""
        sink = ppg_sink if ppg_sink is not None else self.sink
        acc = acc_sink if acc_sink is not None else self.acc_sink
        if sink is None:
            return
        try:
            write_meta(
                sink.path.with_suffix(".meta.json"),
                sink,
                sink.rate,
                sink.device,
                self.firmware,
                self.session_id or "",
                self.session_started_at or "",
                self.session_started_utc or "",
                finished,
                acc_sink=acc,
                acc_settings=self.acc_settings_used,
            )
            if acc is not None:
                self._write_acc_meta(acc, finished)
        except Exception as exc:  # noqa: BLE001 - never stop the recording...
            print(f"session meta write failed: {exc!r}", file=sys.stderr, flush=True)

    def _write_acc_meta(self, acc: AccSink, finished: bool) -> None:
        """ACC sidecar meta, mirroring the phone recorder's ACC fields."""
        try:
            settings = self.acc_settings_used or {}
            meta: dict[str, object] = {
                "app": "polar_ppg_recorder",
                "platform": "windows_pc",
                "device_id": acc.device.address,
                "device_name": acc.device.name or "Polar",
                "firmware": self.firmware,
                "session_id": self.session_id or "",
                "file": acc.path.name,
                "requested_sample_rate_hz": acc.rate,
                "range_g": settings.get("RANGE", 8),
                "resolution_bit": settings.get("RESOLUTION", 16),
                "channels": settings.get("CHANNELS", 3),
                "unit": "mG",
                "csv_columns": [
                    "seq",
                    "device_time_utc",
                    "phone_time_utc",
                    "acc_x",
                    "acc_y",
                    "acc_z",
                ],
                "notes": (
                    "Raw accelerometer samples in milli-G. device_time_utc "
                    "uses the same sensor clock as the PPG CSV, so both files "
                    "can be aligned directly."
                ),
            }
            if finished:
                meta.update(
                    rows=acc.rows,
                    bytes=acc.bytes,
                    duration_s=(
                        (acc.last_ns - acc.first_ns) / 1e9
                        if acc.first_ns is not None and acc.last_ns is not None
                        else 0.0
                    ),
                    effective_rate_hz=round(acc.measured_rate, 3),
                )
            acc.path.with_suffix(".meta.json").write_text(
                json.dumps(meta, ensure_ascii=False, indent=2), encoding="utf-8"
            )
        except Exception as exc:  # noqa: BLE001
            print(f"ACC meta write failed: {exc!r}", file=sys.stderr, flush=True)

    # -- data path -----------------------------------------------------------

    def _on_ppg(
        self,
        samples: list[tuple[int, int, int, int]],
        frame_ns: int,
        _rate: int,
    ) -> None:
        received = time.time_ns()
        with self.lock:
            count = len(samples)
            step = 1_000_000_000 / self._rate
            first_sample = frame_ns - (count - 1) * step
            if self.first_ns is None:
                self.first_ns = int(first_sample)
            self.last_ns = frame_ns
            base = self.first_ns
            for index, sample in enumerate(samples):
                stamp = frame_ns - (count - 1 - index) * step
                self.samples.append(((stamp - base) / 1e9, sample))
            self.rows += count
            self.packets += 1
            sink = self.sink
        self._last_data_mono = time.monotonic()
        if sink is not None:
            sink.add(samples, frame_ns, received)

    def _on_acc(
        self,
        samples: list[tuple[int, int, int]],
        frame_ns: int,
        _rate: int,
    ) -> None:
        received = time.time_ns()
        with self.lock:
            count = len(samples)
            step = 1_000_000_000 / self.acc_rate
            first_sample = frame_ns - (count - 1) * step
            if self.acc_first_ns is None:
                self.acc_first_ns = int(first_sample)
            self.acc_last_ns = frame_ns
            base = self.acc_first_ns
            for index, sample in enumerate(samples):
                stamp = frame_ns - (count - 1 - index) * step
                self.acc_samples.append(((stamp - base) / 1e9, sample))
            self.acc_rows += count
            self.acc_packets += 1
            sink = self.acc_sink
        self._last_data_mono = time.monotonic()
        if sink is not None:
            sink.add(samples, frame_ns, received)

    def drain(self) -> list[tuple[float, tuple[int, int, int, int]]]:
        with self.lock:
            data = list(self.samples)
            self.samples.clear()
        return data

    def drain_acc(self) -> list[tuple[float, tuple[int, int, int]]]:
        with self.lock:
            data = list(self.acc_samples)
            self.acc_samples.clear()
        return data

    def snapshot(self) -> dict:
        with self.lock:
            rows, packets = self.rows, self.packets
            first, last = self.first_ns, self.last_ns
            acc_rows, acc_packets = self.acc_rows, self.acc_packets
            acc_first, acc_last = self.acc_first_ns, self.acc_last_ns
        rate = 0.0
        if first is not None and last is not None and rows > 1:
            span = (last - first) / 1e9
            if span > 0:
                rate = (rows - 1) / span
        acc_rate = 0.0
        if acc_first is not None and acc_last is not None and acc_rows > 1:
            span = (acc_last - acc_first) / 1e9
            if span > 0:
                acc_rate = (acc_rows - 1) / span
        return {
            "rows": rows,
            "packets": packets,
            "rate": rate,
            "recording": self.sink is not None,
            "file": self.sink.path.name if self.sink else "",
            "acc_rows": acc_rows,
            "acc_packets": acc_packets,
            "acc_rate": acc_rate,
            "acc_recording": self.acc_sink is not None,
            "acc_file": self.acc_sink.path.name if self.acc_sink else "",
            "acc_state": self.acc_state,
        }


async def ensure_bluetooth_on() -> None:
    if sys.platform != "win32":
        return
    try:
        from winrt.windows.devices.radios import Radio, RadioState
    except ImportError:
        return
    try:
        for radio in await Radio.get_radios_async():
            if int(radio.kind) == 3 and radio.state != RadioState.ON:
                print("Bluetooth radio is off; turning it on...", flush=True)
                await radio.set_state_async(RadioState.ON)
    except Exception as exc:  # noqa: BLE001
        print(f"Bluetooth check: {exc}", flush=True)


# --------------------------------------------------------------------------- GUI


class MonitorWindow(QMainWindow):
    def __init__(self, engine: Engine) -> None:
        super().__init__()
        self.engine = engine
        self.t_data: list[float] = []
        self.ch_data: list[list[int]] = [[], [], [], []]
        self.acc_t: list[float] = []
        self.acc_data: list[list[int]] = [[], [], []]
        self.acc_mag: list[float] = []
        self.setWindowTitle("Polar Verity Sense · 176 Hz PPG + ACC 即時監視")

        central = QWidget()
        layout = QVBoxLayout(central)
        layout.setContentsMargins(2, 2, 2, 2)
        layout.setSpacing(2)

        # One compact settings row: most of the window belongs to the plots.
        self.device_box = QComboBox()
        self.device_box.setMinimumWidth(200)
        self.scan_button = QPushButton("掃描")
        self.scan_button.setToolTip("重新掃描 Polar 裝置")
        self.pair_button = QPushButton("配對")
        self.pair_button.setToolTip("與 Windows 建立 bonding（PMD 功能需要）")
        self.pair_button.setVisible(sys.platform == "win32")
        self.rate_box = QComboBox()
        for rate in RATES:
            self.rate_box.addItem(f"{rate} Hz", rate)
        self.record_check = QCheckBox("寫 CSV")
        self.record_check.setToolTip("同時錄 PPG 與 ACC 到 CSV")
        self.record_check.setChecked(True)
        self.acc_check = QCheckBox("ACC")
        self.acc_check.setToolTip("同時錄加速度（52 Hz / 3 軸）")
        self.acc_check.setChecked(True)
        self.dc_check = QCheckBox("去 DC")
        self.dc_check.setToolTip("畫面減去各通道平均值，放大 PPG 微小波動；CSV 不受影響")
        self.dc_check.setChecked(True)
        self.dc_check.toggled.connect(self._update_ppg_label)
        self.window_spin = QSpinBox()
        self.window_spin.setRange(3, 60)
        self.window_spin.setValue(10)
        self.window_spin.setSuffix(" s")

        self.start_button = QPushButton("開始")
        self.start_button.setEnabled(False)
        self.stop_button = QPushButton("停止")
        self.stop_button.setEnabled(False)
        self.export_button = QPushButton("存檔資料夾")

        controls = QHBoxLayout()
        controls.setSpacing(6)
        controls.addWidget(QLabel("裝置"))
        controls.addWidget(self.device_box, 2)
        controls.addWidget(self.scan_button)
        controls.addWidget(self.pair_button)
        controls.addWidget(QLabel("取樣"))
        controls.addWidget(self.rate_box)
        controls.addWidget(QLabel("視窗"))
        controls.addWidget(self.window_spin)
        controls.addWidget(self.record_check)
        controls.addWidget(self.acc_check)
        controls.addWidget(self.dc_check)
        controls.addWidget(self.start_button)
        controls.addWidget(self.stop_button)
        controls.addWidget(self.export_button)
        layout.addLayout(controls)

        # Prominent out-of-range banner: shown when the link drops mid-stage,
        # hidden again as soon as the user scans or starts a new stage.
        self.banner = QLabel("")
        self.banner.setStyleSheet(
            "color:#b30000; font-weight:bold; font-size:14px;"
            "background:#ffecec; border:1px solid #b30000; border-radius:4px;"
            "padding:6px;"
        )
        self.banner.setWordWrap(True)
        self.banner.setVisible(False)
        layout.addWidget(self.banner)

        pg.setConfigOptions(antialias=False, background="w", foreground="k")
        self.ppg_dc_label = QLabel("PPG DC（原始均值）：--")
        self.ppg_dc_label.setStyleSheet("color:#555;")
        layout.addWidget(self.ppg_dc_label)
        self.plot = pg.PlotWidget()
        self.plot.addLegend(offset=(10, 10))
        self._update_ppg_label(self.dc_check.isChecked())
        self.plot.setLabel("bottom", "秒（相對第一個樣本）")
        self.plot.showGrid(x=True, y=True, alpha=0.2)
        self.curves = []
        for index, name in enumerate(CHANNEL_MAP):
            curve = self.plot.plot(
                pen=pg.mkPen(CHANNEL_COLORS[index], width=1), name=name
            )
            self.curves.append(curve)
        layout.addWidget(self.plot, 3)

        self.acc_plot = pg.PlotWidget()
        self.acc_plot.addLegend(offset=(10, 10))
        self.acc_plot.setLabel("left", "ACC (mG)")
        self.acc_plot.setLabel("bottom", "秒（相對第一個 ACC 樣本）")
        self.acc_plot.showGrid(x=True, y=True, alpha=0.2)
        self.acc_curves = []
        for index, name in enumerate(("acc_x", "acc_y", "acc_z")):
            curve = self.acc_plot.plot(
                pen=pg.mkPen(ACC_COLORS[index], width=1), name=name
            )
            self.acc_curves.append(curve)
        self.acc_mag_curve = self.acc_plot.plot(
            pen=pg.mkPen("#000000", width=1, style=Qt.DashLine), name="|a|"
        )
        layout.addWidget(self.acc_plot, 1)

        # Numeric readout so the three axes are readable even when the plot is
        # squeezed or the user is not wearing the sensor (near-constant |a|).
        self.acc_label = QLabel("ACC：等待資料…（請勾選「同時錄 ACC」）")
        acc_font = self.acc_label.font()
        acc_font.setBold(True)
        self.acc_label.setFont(acc_font)
        layout.addWidget(self.acc_label)

        self.hr_label = QLabel("心跳：-- bpm · 品質：--")
        hr_font = self.hr_label.font()
        hr_font.setPointSize(16)
        hr_font.setBold(True)
        self.hr_label.setFont(hr_font)
        layout.addWidget(self.hr_label)

        self.quality_plot = pg.PlotWidget()
        self.quality_plot.setLabel("bottom", "秒（相對第一個樣本）")
        self.quality_plot.showGrid(x=True, y=True, alpha=0.2)
        self.quality_plot.setLabel("left", "ppg0 band-pass 0.7–3.5 Hz")
        self.filtered_curve = self.quality_plot.plot(
            pen=pg.mkPen("#444444", width=1)
        )
        self.peak_scatter = pg.ScatterPlotItem(
            size=9, brush=pg.mkBrush("#d62728"), symbol="o"
        )
        self.quality_plot.addItem(self.peak_scatter)
        layout.addWidget(self.quality_plot, 1)

        self.info_label = QLabel("等待連線…")
        self.info_label.setStyleSheet("color:#555;")
        self.battery_label = QLabel("電量：--")
        self.battery_label.setStyleSheet("color:#555;")
        status_row = QHBoxLayout()
        status_row.setSpacing(10)
        status_row.addWidget(self.info_label, 1)
        status_row.addWidget(self.battery_label)
        layout.addLayout(status_row)

        self.setCentralWidget(central)

        self.scan_button.clicked.connect(engine.scan)
        self.pair_button.clicked.connect(self._pair_clicked)
        self.device_box.currentIndexChanged.connect(self._on_device_changed)
        self.start_button.clicked.connect(self._start)
        self.stop_button.clicked.connect(engine.stop_stream)
        self.export_button.clicked.connect(self._choose_out)
        engine.devicesFound.connect(self._devices_found)
        engine.stage.connect(self._stage)
        engine.failed.connect(self._failed)
        engine.streamStopped.connect(self._stopped)

        self._timer = QTimer(self)
        self._timer.setInterval(50)
        self._timer.timeout.connect(self._tick)
        self._timer.start()
        self._tick_count = 0
        self._acc_warned = False
        self._paired: dict[str, bool] = {}
        self._streaming = False

    def _update_ppg_label(self, remove_dc: bool) -> None:
        self.plot.setLabel(
            "left",
            "PPG AC (減 DC)" if remove_dc else "PPG raw",
        )

    def _choose_out(self) -> None:
        global DEFAULT_OUT  # noqa: F824
        folder = QFileDialog.getExistingDirectory(self, "選擇存檔資料夾", str(DEFAULT_OUT))
        if folder:
            import capture as capture_module

            DEFAULT_OUT = Path(folder)
            capture_module.DEFAULT_OUT = Path(folder)
            self.info_label.setText(f"存檔資料夾：{folder}")

    def _start(self) -> None:
        self.banner.setVisible(False)
        index = self.device_box.currentIndex()
        if index < 0:
            self._stage("請先掃描並選擇裝置")
            return
        address = self.device_box.itemData(index)
        if not self._paired.get(address, True):
            self._stage("⚠️ 此裝置尚未與 Windows 配對，請先按「配對」")
            return
        rate = self.rate_box.currentData()
        self._streaming = True
        self.start_button.setEnabled(False)
        self.stop_button.setEnabled(True)
        self._acc_warned = False
        self.acc_label.setText("ACC：等待資料…")
        self.battery_label.setText("電量：讀取中…")
        self.engine.connect_stream(
            address,
            int(rate),
            self.record_check.isChecked(),
            self.acc_check.isChecked(),
        )

    def _devices_found(self, devices: list) -> None:
        self.banner.setVisible(False)
        self._paired = {
            item["address"]: bool(item.get("paired", True)) for item in devices
        }
        self.device_box.clear()
        for item in devices:
            paired = self._paired[item["address"]]
            mark = " ✓已配對" if paired else " ⚠未配對"
            self.device_box.addItem(
                f"{item['name']}  ({item['rssi']} dBm){mark}", item["address"]
            )
        self.pair_button.setEnabled(bool(devices))
        self._on_device_changed()

    def _on_device_changed(self, *_args: object) -> None:
        if self._streaming:
            return
        index = self.device_box.currentIndex()
        if index < 0:
            self.start_button.setEnabled(False)
            return
        address = self.device_box.itemData(index)
        paired = self._paired.get(address, True)
        self.start_button.setEnabled(paired)
        if not paired:
            self._stage("⚠️ 此裝置尚未與 Windows 配對，請按「配對」後再開始")

    def _pair_clicked(self) -> None:
        index = self.device_box.currentIndex()
        if index < 0:
            self._stage("請先掃描並選擇裝置")
            return
        self.pair_button.setEnabled(False)
        self.start_button.setEnabled(False)
        self._stage("正在與 Windows 配對…")
        self.engine.pair(self.device_box.itemData(index))

    def _stage(self, text: str) -> None:
        self.info_label.setText(text)

    def _failed(self, text: str) -> None:
        self._streaming = False
        hint = ""
        lowered = text.lower()
        if any(word in lowered for word in ("auth", "insufficient", "bond", "gatt")):
            hint = "（若為授權錯誤，請先按「配對」）"
        self.info_label.setText(f"❌ {text}{hint}")
        self.stop_button.setEnabled(False)
        self._on_device_changed()

    def _stopped(self) -> None:
        self._streaming = False
        self.stop_button.setEnabled(False)
        self.pair_button.setEnabled(True)
        self._on_device_changed()
        if self.engine.link_lost:
            lines = [
                "⚠️ 與感測器失去連線（超出收訊範圍？）— 上一階段已結束，"
                "檔案已存檔。",
                "請重新掃描、配對後，再按「開始」。",
            ]
            # The exact device_time_utc of the last written row, so the user
            # can match it against the CSV in Excel.
            for label, ns in (
                ("PPG", self.engine.last_ns),
                ("ACC", self.engine.acc_last_ns),
            ):
                if ns is not None:
                    lines.append(
                        f"{label} 最後一筆 device_time_utc：{last_stamp_text(ns)}"
                    )
            self.banner.setText("\n".join(lines))
            self.banner.setVisible(True)
        start, stop = self.engine.battery_start, self.engine.battery_stop
        if start is not None and stop is not None:
            delta = stop - start
            change = "（無變化）" if delta == 0 else f"（{delta:+d}%）"
            self.battery_label.setText(
                f"電量：開始 {start}% → 停止 {stop}% {change}"
            )
        elif start is not None:
            self.battery_label.setText(f"電量：開始 {start}%")
        elif stop is not None:
            self.battery_label.setText(f"電量：停止 {stop}%")
        else:
            self.battery_label.setText("電量：此裝置未提供")

    def _tick(self) -> None:
        self._tick_count += 1
        data = self.engine.drain()
        if data:
            for stamp, sample in data:
                self.t_data.append(stamp)
                for index in range(len(CHANNEL_MAP)):
                    self.ch_data[index].append(sample[index])
            limit = self.window_spin.value() * 200 * 1.5
            if len(self.t_data) > limit:
                cut = len(self.t_data) - int(limit)
                self.t_data = self.t_data[cut:]
                self.ch_data = [channel[cut:] for channel in self.ch_data]
            window = self.window_spin.value()
            t_arr = np.asarray(self.t_data)
            mask = t_arr >= (t_arr[-1] - window) if len(t_arr) else None
            remove_dc = self.dc_check.isChecked()
            dc_text = []
            for index, curve in enumerate(self.curves):
                values = np.asarray(self.ch_data[index])
                if mask is None or not len(values):
                    continue
                visible = values[mask]
                mean = float(np.mean(visible))
                dc_text.append(f"{CHANNEL_MAP[index]}={mean:+.0f}")
                curve.setData(
                    t_arr[mask], visible - mean if remove_dc else visible
                )
            self.ppg_dc_label.setText(
                "PPG DC（原始均值）：" + ("  ".join(dc_text) if dc_text else "--")
            )
        acc_data = self.engine.drain_acc()
        if acc_data:
            for stamp, sample in acc_data:
                self.acc_t.append(stamp)
                for index in range(3):
                    self.acc_data[index].append(sample[index])
                self.acc_mag.append(math.sqrt(sum(value * value for value in sample)))
            limit = self.window_spin.value() * 60 * 1.5
            if len(self.acc_t) > limit:
                cut = len(self.acc_t) - int(limit)
                self.acc_t = self.acc_t[cut:]
                self.acc_data = [channel[cut:] for channel in self.acc_data]
                self.acc_mag = self.acc_mag[cut:]
            window = self.window_spin.value()
            acc_arr = np.asarray(self.acc_t)
            acc_mask = acc_arr >= (acc_arr[-1] - window)
            for index, curve in enumerate(self.acc_curves):
                values = np.asarray(self.acc_data[index])
                curve.setData(acc_arr[acc_mask], values[acc_mask])
            self.acc_mag_curve.setData(
                acc_arr[acc_mask], np.asarray(self.acc_mag)[acc_mask]
            )
        state = self.engine.snapshot()
        if (
            self.engine.battery_start is not None
            and self.battery_label.text() == "電量：讀取中…"
        ):
            self.battery_label.setText(f"電量：開始 {self.engine.battery_start}%")
        if state["acc_rows"]:
            latest = (
                [self.acc_data[index][-1] for index in range(3)]
                if self.acc_data[0]
                else [0, 0, 0]
            )
            magnitude = self.acc_mag[-1] if self.acc_mag else 0.0
            recording = "  ·  寫檔中" if state["acc_recording"] else ""
            self.acc_label.setText(
                f"ACC：x={latest[0]:+5d}  y={latest[1]:+5d}  z={latest[2]:+5d} mG"
                f"  ·  |a|={magnitude:7.1f} mG  ·  {state['acc_rate']:.1f} Hz"
                f"{recording}"
            )
        elif state["acc_state"] == "unsupported":
            self.acc_label.setText("ACC：此感測器不提供 ACC")
        elif not self.acc_check.isChecked():
            self.acc_label.setText("ACC：未啟用（勾選「同時錄 ACC」後重新連線）")
        if (
            not self._acc_warned
            and state["acc_state"] == "on"
            and state["acc_rows"] == 0
            and state["rows"] > 176 * 6
        ):
            self._acc_warned = True
            self.info_label.setText(
                "⚠️ ACC 已啟動但收不到資料：感測器可能卡住，"
                "請放上充電器一下或關機重開再試（PPG 不受影響）"
            )
        if state["rows"]:
            suffix = f"  ·  寫檔 {state['file']}" if state["recording"] else ""
            acc_text = ""
            if state["acc_rows"]:
                acc_text = (
                    f"  ·  acc={state['acc_rows']:,} "
                    f"({state['acc_rate']:.1f} Hz)"
                )
                if state["acc_recording"]:
                    acc_text += " 寫檔"
            self.setWindowTitle(
                f"Polar 176 Hz · rows={state['rows']:,} · "
                f"{state['rate']:.2f} Hz · packets={state['packets']:,}"
                f"{acc_text}{suffix}"
            )
        if self._tick_count % 20 == 0:
            self._update_hr()

    def _update_hr(self) -> None:
        window = self.window_spin.value()
        count = int(window * 200) + 400
        times = np.asarray(self.t_data[-count:])
        values = np.asarray(self.ch_data[0][-count:])
        if len(times) < 200:
            return
        bpm, peaks, filtered, quality = estimate_heart_rate(times, values)
        self.filtered_curve.setData(times, filtered)
        if len(peaks):
            values_at_peaks = np.interp(peaks, times, filtered)
            self.peak_scatter.setData(peaks, values_at_peaks)
        else:
            self.peak_scatter.setData([], [])
        shown = "--" if bpm is None else f"{bpm:.0f}"
        self.hr_label.setText(f"心跳：{shown} bpm · 品質：{quality}")

    def closeEvent(self, event) -> None:  # noqa: ANN001
        # Ask the worker to stop, then let it send PMD STOP + disconnect before
        # the process (and the asyncio loop) goes away.
        self.engine.stop_stream()
        self.engine.wait_session_end(20)
        self.engine.shutdown()
        super().closeEvent(event)


# --------------------------------------------------------------------------- entry


def selftest(address: str) -> int:
    """Headless check of the engine path (no GUI)."""
    app = QApplication.instance() or QApplication([])
    engine = Engine()
    engine.failed.connect(lambda text: print("ERROR:", text, flush=True))
    engine.stage.connect(lambda text: print("stage:", text, flush=True))
    engine.start()
    engine.scan()
    deadline = time.monotonic() + SCAN_SECONDS + 5
    while engine.devices is None and time.monotonic() < deadline:
        time.sleep(0.2)
    devices = engine.devices or []
    if not devices:
        print("scan found no Polar devices", flush=True)
        engine.shutdown()
        return 2
    print("devices:", [(d["name"], d["address"]) for d in devices], flush=True)
    target = address or devices[0]["address"]
    engine.connect_stream(target, 176, record=False, acc=True)
    deadline = time.monotonic() + 60
    while engine.snapshot()["rows"] == 0 and time.monotonic() < deadline:
        time.sleep(0.2)
    state = engine.snapshot()
    if state["rows"] == 0:
        print("no samples received", flush=True)
        engine.stop_stream()
        engine.wait_session_end(25)
        engine.shutdown()
        return 1
    # ACC may start a little later than PPG; give it up to 8 s.
    acc_deadline = time.monotonic() + 8
    while True:
        acc_state = engine.snapshot()
        if acc_state["acc_rows"] > 0 or acc_state["acc_state"] != "on":
            break
        if time.monotonic() >= acc_deadline:
            break
        time.sleep(0.2)
    time.sleep(8)
    state = engine.snapshot()
    print(
        f"rows={state['rows']:,} packets={state['packets']:,} "
        f"rate={state['rate']:.2f} Hz",
        flush=True,
    )
    print(
        f"acc_rows={state['acc_rows']:,} acc_packets={state['acc_packets']:,} "
        f"acc_rate={state['acc_rate']:.2f} Hz state={state['acc_state']}",
        flush=True,
    )
    engine.drain()
    acc = engine.drain_acc()
    if acc:
        print(
            f"first acc sample t={acc[0][0]:.3f} s "
            f"(x,y,z)={acc[0][1]}",
            flush=True,
        )
    engine.stop_stream()
    if not engine.wait_session_end(25):
        print("warning: session did not stop cleanly", flush=True)
    print(
        f"battery: start={engine.battery_start}% stop={engine.battery_stop}%",
        flush=True,
    )
    print("selftest ok", flush=True)
    engine.shutdown()
    _ = app
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", help="address substring to preselect")
    parser.add_argument("--selftest", action="store_true", help="headless engine test")
    args = parser.parse_args(argv)
    if args.selftest:
        return selftest(args.device or "")
    app = QApplication(sys.argv)
    engine = Engine()
    engine.start()
    window = MonitorWindow(engine)
    window.show()
    engine.scan()
    if args.device:
        # Keep scanning anyway; the user picks from the refreshed list.
        pass
    return app.exec()


if __name__ == "__main__":
    raise SystemExit(main())
