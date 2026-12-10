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
    QFormLayout,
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
    from .capture import CHANNEL_MAP, DEFAULT_OUT, CsvSink, is_polar, make_client
    from .pmd import PmdClient
    from .signal_quality import estimate_heart_rate
except ImportError:  # pragma: no cover
    from capture import CHANNEL_MAP, DEFAULT_OUT, CsvSink, is_polar, make_client
    from pmd import PmdClient
    from signal_quality import estimate_heart_rate

SCAN_SECONDS = 10.0
RATES = (176, 135, 55, 44, 28)
CHANNEL_COLORS = ("#d62728", "#2ca02c", "#1f77b4", "#7f7f7f")


# --------------------------------------------------------------------------- engine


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
        self._client = None
        self._pmd: PmdClient | None = None
        self._address: str | None = None
        self._rate = RATES[0]

        self.samples: deque[tuple[float, tuple[int, int, int, int]]] = deque()
        self.lock = threading.Lock()
        self.first_ns: int | None = None
        self.last_ns: int | None = None
        self.rows = 0
        self.packets = 0
        self.sink: CsvSink | None = None
        self.devices: list[dict] | None = None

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
            self.devices = devices
            self.devicesFound.emit(devices)
            self.stage.emit(f"掃描完成：{len(devices)} 個 Polar 裝置")
        except Exception as exc:  # noqa: BLE001
            self.failed.emit(f"掃描失敗：{type(exc).__name__}: {exc}")

    def connect_stream(self, address: str, rate: int, record: bool) -> None:
        if self._task is not None and not self._task.done():
            self.failed.emit("已經在串流中")
            return
        self._rate = rate
        self._address = address
        self._submit(self._stream(address, rate, record))

    def stop_stream(self) -> None:
        if self._loop is not None and self._stop is not None:
            self._loop.call_soon_threadsafe(self._stop.set)

    async def _stream(self, address: str, rate: int, record: bool) -> None:
        self.rows = 0
        self.packets = 0
        self.first_ns = None
        self.last_ns = None
        with self.lock:
            self.samples.clear()
        try:
            self.stage.emit("連線中…")
            client = make_client(address)
            await client.connect()
            self._client = client
            self._pmd = PmdClient(client, ppg_callback=self._on_ppg)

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

            if record:
                self._start_sink()

            await self._pmd.start_streaming(
                "PPG",
                SAMPLE_RATE=rate,
                RESOLUTION=22,
                CHANNELS=4,
            )
            self.stage.emit(f"串流中：{rate} Hz")

            self._stop = asyncio.Event()
            while not self._stop.is_set():
                await asyncio.sleep(0.5)
        except asyncio.CancelledError:
            pass
        except Exception as exc:  # noqa: BLE001
            self.failed.emit(f"{type(exc).__name__}: {exc}")
        finally:
            await self._teardown()
            self.streamStopped.emit()

    async def _teardown(self) -> None:
        self._stop = None
        if self._pmd is not None:
            try:
                await asyncio.wait_for(self._pmd.stop_streaming("PPG"), timeout=5)
            except Exception:  # noqa: BLE001
                pass
            self._pmd = None
        if self._client is not None:
            try:
                await self._client.disconnect()
            except Exception:  # noqa: BLE001
                pass
            self._client = None
        sink, self.sink = self.sink, None
        if sink is not None:
            sink.close()
            self.stage.emit(f"已存檔 {sink.path.name}（{sink.rows:,} rows）")

    def _start_sink(self) -> None:
        stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
        DEFAULT_OUT.mkdir(parents=True, exist_ok=True)
        path = DEFAULT_OUT / f"PPG_{stamp}_PolarSense_{self._rate}Hz.csv"
        device = SimpleNamespace(name="Polar Sense", address=self._address)
        self.sink = CsvSink(path, self._rate, device)
        self.stage.emit(f"寫檔：{path.name}")

    # -- data path -----------------------------------------------------------

    def _on_ppg(
        self,
        samples: list[tuple[int, int, int, int]],
        frame_ns: int,
        _rate: int,
    ) -> None:
        received = time.time_ns()
        with self.lock:
            if self.first_ns is None:
                self.first_ns = frame_ns
            self.last_ns = frame_ns
            count = len(samples)
            step = 1_000_000_000 / self._rate
            base = self.first_ns
            for index, sample in enumerate(samples):
                stamp = frame_ns - (count - 1 - index) * step
                self.samples.append(((stamp - base) / 1e9, sample))
            self.rows += count
            self.packets += 1
            sink = self.sink
        if sink is not None:
            sink.add(samples, frame_ns, received)

    def drain(self) -> list[tuple[float, tuple[int, int, int, int]]]:
        with self.lock:
            data = list(self.samples)
            self.samples.clear()
        return data

    def snapshot(self) -> dict:
        with self.lock:
            rows, packets = self.rows, self.packets
            first, last = self.first_ns, self.last_ns
        rate = 0.0
        if first is not None and last is not None and rows > 1:
            span = (last - first) / 1e9
            if span > 0:
                rate = (rows - 1) / span
        return {
            "rows": rows,
            "packets": packets,
            "rate": rate,
            "recording": self.sink is not None,
            "file": self.sink.path.name if self.sink else "",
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
        self.setWindowTitle("Polar Verity Sense · 176 Hz PPG 即時監視")

        central = QWidget()
        layout = QVBoxLayout(central)

        form = QFormLayout()
        self.device_box = QComboBox()
        self.device_box.setMinimumWidth(280)
        self.scan_button = QPushButton("重新掃描")
        self.rate_box = QComboBox()
        for rate in RATES:
            self.rate_box.addItem(f"{rate} Hz", rate)
        self.record_check = QCheckBox("同時寫 CSV")
        self.record_check.setChecked(True)
        self.window_spin = QSpinBox()
        self.window_spin.setRange(3, 60)
        self.window_spin.setValue(10)
        self.window_spin.setSuffix(" s")

        device_row = QHBoxLayout()
        device_row.addWidget(self.device_box, 1)
        device_row.addWidget(self.scan_button)
        form.addRow("裝置", device_row)
        form.addRow("取樣率", self.rate_box)
        form.addRow("波形視窗", self.window_spin)
        form.addRow("存檔", self.record_check)
        layout.addLayout(form)

        buttons = QHBoxLayout()
        self.start_button = QPushButton("連線並開始")
        self.stop_button = QPushButton("停止")
        self.stop_button.setEnabled(False)
        self.export_button = QPushButton("選擇存檔資料夾…")
        buttons.addWidget(self.start_button)
        buttons.addWidget(self.stop_button)
        buttons.addWidget(self.export_button)
        buttons.addStretch(1)
        layout.addLayout(buttons)

        pg.setConfigOptions(antialias=False, background="w", foreground="k")
        self.plot = pg.PlotWidget()
        self.plot.addLegend(offset=(10, 10))
        self.plot.setLabel("left", "PPG raw")
        self.plot.setLabel("bottom", "秒（相對第一個樣本）")
        self.plot.showGrid(x=True, y=True, alpha=0.2)
        self.curves = []
        for index, name in enumerate(CHANNEL_MAP):
            curve = self.plot.plot(
                pen=pg.mkPen(CHANNEL_COLORS[index], width=1), name=name
            )
            self.curves.append(curve)
        layout.addWidget(self.plot, 3)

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
        layout.addWidget(self.info_label)

        self.setCentralWidget(central)

        self.scan_button.clicked.connect(engine.scan)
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

    def _choose_out(self) -> None:
        global DEFAULT_OUT  # noqa: F824
        folder = QFileDialog.getExistingDirectory(self, "選擇存檔資料夾", str(DEFAULT_OUT))
        if folder:
            import capture as capture_module

            capture_module.DEFAULT_OUT = Path(folder)
            self.info_label.setText(f"存檔資料夾：{folder}")

    def _start(self) -> None:
        index = self.device_box.currentIndex()
        if index < 0:
            self._stage("請先掃描並選擇裝置")
            return
        address = self.device_box.itemData(index)
        rate = self.rate_box.currentData()
        self.start_button.setEnabled(False)
        self.stop_button.setEnabled(True)
        self.engine.connect_stream(address, int(rate), self.record_check.isChecked())

    def _devices_found(self, devices: list) -> None:
        self.device_box.clear()
        for item in devices:
            self.device_box.addItem(
                f"{item['name']}  ({item['rssi']} dBm)", item["address"]
            )

    def _stage(self, text: str) -> None:
        self.info_label.setText(text)

    def _failed(self, text: str) -> None:
        self.info_label.setText(f"❌ {text}")
        self.start_button.setEnabled(True)
        self.stop_button.setEnabled(False)

    def _stopped(self) -> None:
        self.start_button.setEnabled(True)
        self.stop_button.setEnabled(False)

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
            for index, curve in enumerate(self.curves):
                values = np.asarray(self.ch_data[index])
                curve.setData(t_arr[mask], values[mask])
        state = self.engine.snapshot()
        if state["rows"]:
            suffix = f"  ·  寫檔 {state['file']}" if state["recording"] else ""
            self.setWindowTitle(
                f"Polar 176 Hz · rows={state['rows']:,} · "
                f"{state['rate']:.2f} Hz · packets={state['packets']:,}{suffix}"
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
        self.engine.stop_stream()
        self.engine.shutdown()
        super().closeEvent(event)


# --------------------------------------------------------------------------- entry


def selftest(address: str) -> int:
    """Headless check of the engine path (no GUI)."""
    app = QApplication.instance() or QApplication([])
    engine = Engine()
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
    engine.connect_stream(target, 176, record=False)
    deadline = time.monotonic() + 30
    while engine.snapshot()["rows"] == 0 and time.monotonic() < deadline:
        time.sleep(0.2)
    state = engine.snapshot()
    if state["rows"] == 0:
        print("no samples received", flush=True)
        engine.stop_stream()
        engine.shutdown()
        return 1
    time.sleep(8)
    state = engine.snapshot()
    print(
        f"rows={state['rows']:,} packets={state['packets']:,} "
        f"rate={state['rate']:.2f} Hz",
        flush=True,
    )
    engine.stop_stream()
    time.sleep(3)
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
