"""Signal-quality helpers: bandpass filtering and heart-rate estimation.

`estimate_heart_rate` works on a small rolling window of raw PPG samples
(about 8-12 s is enough). It returns the filtered waveform, the peak
positions and a quality verdict so the UI can tell "this looks like a pulse
wave" from "there is barely any pulsatile component".
"""

from __future__ import annotations

import numpy as np

try:
    from scipy.signal import butter, filtfilt, find_peaks
    HAVE_SCIPY = True
except ImportError:  # pragma: no cover
    HAVE_SCIPY = False

BAND_LOW = 0.7     # Hz (~42 bpm)
BAND_HIGH = 3.5    # Hz (~210 bpm)
FILTER_ORDER = 3
MIN_PEAKS = 3


def sampling_rate(times: np.ndarray) -> float:
    diffs = np.diff(times)
    if len(diffs) == 0:
        return 0.0
    median = float(np.median(diffs))
    return 1.0 / median if median > 0 else 0.0


def bandpass(values: np.ndarray, fs: float) -> np.ndarray:
    values = np.asarray(values, dtype=float)
    if not HAVE_SCIPY or fs <= 2 * BAND_HIGH or len(values) < 4 * FILTER_ORDER:
        return values - values.mean()
    nyquist = fs / 2.0
    b, a = butter(FILTER_ORDER, (BAND_LOW / nyquist, BAND_HIGH / nyquist), btype="band")
    return filtfilt(b, a, values)


def estimate_heart_rate(
    times: np.ndarray, values: np.ndarray
) -> tuple[float | None, np.ndarray, np.ndarray, str]:
    """Return (bpm, peak_times, filtered_wave, quality).

    quality is one of: "良好", "訊號弱", "資料不足".
    """
    times = np.asarray(times, dtype=float)
    values = np.asarray(values, dtype=float)
    if len(times) < 40 or not HAVE_SCIPY:
        return None, np.empty(0), values, "資料不足"

    fs = sampling_rate(times)
    if fs <= 0:
        return None, np.empty(0), values, "資料不足"

    filtered = bandpass(values, fs)
    span = times[-1] - times[0]
    if span <= 0:
        return None, np.empty(0), filtered, "資料不足"

    amplitude = float(np.percentile(filtered, 95) - np.percentile(filtered, 5))
    noise = float(np.median(np.abs(np.diff(filtered)))) * 6 or 1.0
    prominence = max(amplitude * 0.25, noise * 0.5)

    peaks, _ = find_peaks(
        filtered,
        distance=fs * 0.3,        # at most ~200 bpm
        prominence=prominence,
    )
    peaks = peaks[(times[peaks] >= times[0] + 0.5) & (times[peaks] <= times[-1] - 0.5)]
    if len(peaks) < MIN_PEAKS:
        return None, times[peaks], filtered, "訊號弱"

    rr = np.diff(times[peaks])
    rr = rr[(rr > 0.3) & (rr < 1.6)]   # 38..200 bpm
    if len(rr) < MIN_PEAKS - 1:
        return None, times[peaks], filtered, "訊號弱"

    bpm = 60.0 / float(np.median(rr))
    cv = float(np.std(rr) / np.mean(rr)) if np.mean(rr) > 0 else 1.0
    quality = "良好" if cv < 0.35 and 40 <= bpm <= 180 else "不穩定"
    return bpm, times[peaks], filtered, quality


def load_csv_ppg0(path: str) -> tuple[np.ndarray, np.ndarray]:
    """Read device_time_utc + ppg0 from one of our CSV files."""
    import csv
    from datetime import datetime, timezone

    times: list[float] = []
    values: list[float] = []
    with open(path, newline="", encoding="utf-8-sig") as handle:
        for row in csv.DictReader(handle):
            text = (row.get("device_time_utc") or "").strip()
            raw = (row.get("ppg0") or "").strip()
            if not text or not raw:
                continue
            stamp = datetime.strptime(text, "%Y-%m-%dT%H:%M:%S.%f%z")
            times.append(stamp.timestamp())
            values.append(int(raw))
    epoch = times[0] if times else 0.0
    return np.asarray(times) - epoch, np.asarray(values)
