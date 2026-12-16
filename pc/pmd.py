"""Minimal Polar Measurement Data (PMD) client built on bleak.

Polar's official SDK only ships for Android / iOS, but Verity Sense exposes
its raw streams over a documented BLE service.  This module implements just
enough of PMD to enable SDK mode and stream PPG at 176 Hz, 22 bit, 4 channels.

Reference: polar-ble-sdk technical_documentation/online_measurement.pdf and
the open source bleakheart decoder (MPL-2.0):
https://github.com/fsmeraldi/bleakheart
"""

from __future__ import annotations

import asyncio
import math
import time
from collections.abc import Callable
from typing import Any

from bleak import BleakClient, BleakGATTCharacteristic

PMD_SERVICE = "FB005C80-02E7-F387-1CAD-8ACD2D8DF0C8"
PMD_CONTROL = "FB005C81-02E7-F387-1CAD-8ACD2D8DF0C8"
PMD_DATA = "FB005C82-02E7-F387-1CAD-8ACD2D8DF0C8"

MEASUREMENTS = (
    "ECG", "PPG", "ACC", "PPI", "rfu", "GYRO", "MAG",
    "rfu", "rfu", "SDK",
)
OPS = {"GET": 0x01, "START": 0x02, "STOP": 0x03}
SETTINGS = ("SAMPLE_RATE", "RESOLUTION", "RANGE", "rfu", "CHANNELS")

ERRORS = (
    "SUCCESS",
    "INVALID OP CODE",
    "INVALID MEASUREMENT TYPE",
    "NOT SUPPORTED",
    "INVALID LENGTH",
    "INVALID PARAMETER",
    "ALREADY IN STATE",
    "INVALID RESOLUTION",
    "INVALID SAMPLE RATE",
    "INVALID RANGE",
    "INVALID MTU",
    "INVALID NUMBER OF CHANNELS",
    "INVALID STATE",
    "DEVICE IN CHARGER",
)

# Frame types we know how to unpack.
PPG_FRAMES = (0x80, 0x00)
ACC_FRAMES = (0x00, 0x01, 0x02, 0x80, 0x81)


class PmdError(RuntimeError):
    """Raised when the sensor rejects a PMD request."""


PpgCallback = Callable[[list[tuple[int, int, int, int]], int, int], None]
AccCallback = Callable[[list[tuple[int, int, int]], int, int], None]


class PmdClient:
    """Speak PMD over an already-connected :class:`BleakClient`."""

    def __init__(
        self,
        client: BleakClient,
        ppg_callback: PpgCallback | None = None,
        raw_callback: Callable[[str, int, bytes], None] | None = None,
        acc_callback: AccCallback | None = None,
    ) -> None:
        self.client = client
        self.ppg_callback = ppg_callback
        self.raw_callback = raw_callback
        self.acc_callback = acc_callback
        self.acc_rate = 52
        self._lock = asyncio.Lock()
        self._response_ready = asyncio.Event()
        self._response: bytearray | None = None
        self._subscribed = False
        self._time_offset: int | None = None
        self.first_device_time_ns: int | None = None
        self.last_device_time_ns: int | None = None
        self.frames = 0
        self.samples = 0
        self.frame_types: dict[int, int] = {}
        self.acc_frames = 0
        self.acc_samples = 0
        self.acc_frame_types: dict[int, int] = {}

    # ------------------------------------------------------------- subscribe

    async def subscribe(self) -> None:
        if self._subscribed:
            return
        await self.client.start_notify(PMD_CONTROL, self._on_control)
        await self.client.start_notify(PMD_DATA, self._on_data)
        self._subscribed = True

    async def unsubscribe(self) -> None:
        if not self._subscribed:
            return
        try:
            await self.client.stop_notify(PMD_CONTROL)
            await self.client.stop_notify(PMD_DATA)
        finally:
            self._subscribed = False

    # ---------------------------------------------------------- control point

    async def _request(self, request: bytes, timeout: float = 10.0) -> bytearray:
        await self.subscribe()
        async with self._lock:
            self._response_ready.clear()
            await self.client.write_gatt_char(PMD_CONTROL, bytes(request))
            try:
                await asyncio.wait_for(self._response_ready.wait(), timeout)
            except TimeoutError as exc:
                raise PmdError("PMD control point timed out") from exc
            response = self._response
        if response is None or len(response) < 4 or response[0] != 0xF0:
            raise PmdError(f"Invalid PMD control response: {bytes(response or b'')!r}")
        return response

    def _on_control(
        self, _characteristic: BleakGATTCharacteristic, data: bytearray
    ) -> None:
        # Do not raise inside a notify callback: it would kill the bleak task.
        self._response = bytearray(data)
        self._response_ready.set()

    async def available_measurements(self) -> list[str]:
        data = await self.client.read_gatt_char(PMD_CONTROL)
        if not data or data[0] != 0x0F:
            raise PmdError(f"Invalid PMD capabilities response: {bytes(data)!r}")
        flags = data[1]
        return [
            name
            for index, name in enumerate(MEASUREMENTS)
            if flags & (1 << index)
        ]

    async def available_settings(self, measurement: str) -> dict[str, Any]:
        if measurement not in MEASUREMENTS:
            raise PmdError(f"Unknown measurement: {measurement}")
        mtype = MEASUREMENTS.index(measurement)
        response = await self._request(bytes((OPS["GET"], mtype)))
        if response[1] != OPS["GET"] or response[2] != mtype:
            raise PmdError("Unexpected PMD GET response")
        code = response[3]
        if code:
            raise PmdError(f"GET {measurement} failed: {error_name(code)}")

        result: dict[str, Any] = {"error_code": code, "error_msg": ERRORS[code]}
        # [0] response, [1] op, [2] type, [3] error, [4] frame count
        frame_count = response[4]
        if frame_count != 0x00:
            raise PmdError("Multiple PMD setting frames are not supported")
        offset = 5
        while offset + 2 <= len(response):
            setting = SETTINGS[response[offset]]
            count = response[offset + 1]
            offset += 2
            width = 1 if setting == "CHANNELS" else 2
            values = []
            for _ in range(count):
                values.append(
                    int.from_bytes(response[offset : offset + width], "little")
                )
                offset += width
            result[setting] = values
        return result

    @staticmethod
    def _settings_payload(settings: dict[str, int]) -> bytes:
        payload = bytearray()
        for name, value in settings.items():
            key = name.upper()
            if key not in SETTINGS:
                raise PmdError(f"Unknown setting: {name}")
            payload.extend((SETTINGS.index(key), 1))
            payload.extend(
                value.to_bytes(1 if key == "CHANNELS" else 2, "little")
            )
        return bytes(payload)

    async def start_streaming(
        self, measurement: str, **settings: int
    ) -> tuple[int, str]:
        if measurement not in MEASUREMENTS:
            raise PmdError(f"Unknown measurement: {measurement}")
        mtype = MEASUREMENTS.index(measurement)
        request = bytes((OPS["START"], mtype)) + self._settings_payload(settings)
        response = await self._request(request)
        if response[1] != OPS["START"] or response[2] != mtype:
            raise PmdError("Unexpected PMD START response")
        code = response[3]
        # "ALREADY IN STATE" means SDK mode is already enabled.
        if code not in (0, 6):
            raise PmdError(f"START {measurement} failed: {error_name(code)}")
        return code, ERRORS[code]

    async def stop_streaming(self, measurement: str) -> tuple[int, str]:
        if measurement not in MEASUREMENTS:
            raise PmdError(f"Unknown measurement: {measurement}")
        mtype = MEASUREMENTS.index(measurement)
        response = await self._request(bytes((OPS["STOP"], mtype)))
        if response[1] != OPS["STOP"] or response[2] != mtype:
            raise PmdError("Unexpected PMD STOP response")
        code = response[3]
        return code, ERRORS[code]

    # -------------------------------------------------------------- data feed

    def _on_data(
        self, _characteristic: BleakGATTCharacteristic, data: bytearray
    ) -> None:
        if len(data) < 10:
            return
        try:
            measurement = MEASUREMENTS[data[0]]
        except IndexError:
            return
        device_ns = int.from_bytes(data[1:9], "little")
        if self._time_offset is None:
            self._time_offset = time.time_ns() - device_ns
        device_ns += self._time_offset
        if self.first_device_time_ns is None:
            self.first_device_time_ns = device_ns
        self.last_device_time_ns = max(self.last_device_time_ns or 0, device_ns)
        frame_type = data[9]

        if measurement == "PPG" and frame_type in PPG_FRAMES:
            try:
                samples = self._decode_ppg(data, frame_type)
            except (ValueError, IndexError):
                return
            if not samples:
                return
            self.frames += 1
            self.samples += len(samples)
            self.frame_types[frame_type] = self.frame_types.get(frame_type, 0) + 1
            if self.ppg_callback is not None:
                self.ppg_callback(samples, device_ns, 176)
        elif measurement == "ACC" and frame_type in ACC_FRAMES:
            try:
                acc_samples = self._decode_acc(data, frame_type)
            except (ValueError, IndexError):
                return
            if not acc_samples:
                return
            self.acc_frames += 1
            self.acc_samples += len(acc_samples)
            self.acc_frame_types[frame_type] = (
                self.acc_frame_types.get(frame_type, 0) + 1
            )
            if self.acc_callback is not None:
                self.acc_callback(acc_samples, device_ns, self.acc_rate)
        elif self.raw_callback is not None:
            self.raw_callback(measurement, device_ns, bytes(data))

    @staticmethod
    def _lsb_bits(data: bytes) -> list[int]:
        """Wire order of a Polar delta block: LSB of each byte first.

        The official SDK (``BlePMDClient.parseDeltaFrame``) builds values the
        same way: bit 0 of the stream becomes bit 0 of the sample.
        """
        bits: list[int] = []
        for byte in data:
            for shift in range(8):
                bits.append((byte >> shift) & 1)
        return bits

    @staticmethod
    def _signed_lsb(bits: list[int]) -> int:
        value = 0
        for index, bit in enumerate(bits):
            value |= bit << index
        if bits and bits[-1]:
            value -= 1 << len(bits)
        return value

    @staticmethod
    def _decode_ppg(
        data: bytearray, frame_type: int
    ) -> list[tuple[int, int, int, int]]:
        """Return 4-channel samples: ppg0, ppg1, ppg2, ambient.

        PPG is 22 bit resolution packed into 3 bytes per channel.  Frames of
        type 0x80 carry one signed 24-bit reference sample per channel followed
        by delta packets: [bit width][sample count][bit-packed deltas].  Delta
        bits are packed LSB-first, matching Polar's SDK.
        """
        channels = 4
        bytes_per_channel = 3
        if frame_type == 0x00:  # uncompressed: every sample is 4 x 3 bytes
            samples = []
            offset = 10
            while offset + channels * bytes_per_channel <= len(data):
                sample = tuple(
                    int.from_bytes(
                        data[offset + i * 3 : offset + (i + 1) * 3],
                        "little",
                        signed=True,
                    )
                    for i in range(channels)
                )
                samples.append(sample)  # type: ignore[arg-type]
                offset += channels * bytes_per_channel
            return samples

        # frame_type == 0x80 (compressed delta)
        if len(data) < 10 + channels * bytes_per_channel + 2:
            return []
        values = [
            int.from_bytes(
                data[10 + i * 3 : 10 + (i + 1) * 3], "little", signed=True
            )
            for i in range(channels)
        ]
        samples: list[tuple[int, int, int, int]] = [tuple(values)]  # type: ignore[assignment]
        offset = 10 + channels * bytes_per_channel
        while offset + 2 <= len(data):
            width = data[offset]
            count = data[offset + 1]
            offset += 2
            if width == 0 or count == 0 or width > 32:
                break
            total_bits = width * channels * count
            total_bytes = math.ceil(total_bits / 8)
            if offset + total_bytes > len(data):
                break
            bits = PmdClient._lsb_bits(bytes(data[offset : offset + total_bytes]))
            offset += total_bytes
            for sample_index in range(count):
                sample = []
                for channel in range(channels):
                    start = (sample_index * channels + channel) * width
                    chunk = bits[start : start + width]
                    if len(chunk) < width:
                        return samples
                    values[channel] += PmdClient._signed_lsb(chunk)
                    sample.append(values[channel])
                samples.append(tuple(sample))  # type: ignore[arg-type]
        return samples

    @staticmethod
    def _decode_acc(
        data: bytearray, frame_type: int
    ) -> list[tuple[int, int, int]]:
        """Return (x, y, z) accelerometer samples in milli-G.

        Raw frames: 0x00 = 8-bit, 0x01 = 16-bit, 0x02 = 24-bit per channel.
        Compressed type 1 (0x81) uses a 16-bit reference sample followed by
        LSB-first delta blocks.  Compressed type 0 (0x80) is a legacy format
        that needs a device-specific scale factor, so it is not decoded here.
        """
        channels = 3
        if frame_type in (0x00, 0x01, 0x02):
            width = (1, 2, 3)[frame_type]
            sample_bytes = channels * width
            samples: list[tuple[int, int, int]] = []
            offset = 10
            while offset + sample_bytes <= len(data):
                samples.append(
                    tuple(
                        int.from_bytes(
                            data[offset + i * width : offset + (i + 1) * width],
                            "little",
                            signed=True,
                        )
                        for i in range(channels)
                    )
                )
                offset += sample_bytes
            return samples

        if frame_type != 0x81:
            return []

        width = 2  # 16-bit reference samples
        header = 10 + channels * width
        if len(data) < header + 2:
            return []
        values = [
            int.from_bytes(
                data[10 + i * width : 10 + (i + 1) * width],
                "little",
                signed=True,
            )
            for i in range(channels)
        ]
        acc_samples: list[tuple[int, int, int]] = [tuple(values)]  # type: ignore[assignment]
        offset = header
        while offset + 2 <= len(data):
            delta_width = data[offset]
            count = data[offset + 1]
            offset += 2
            if delta_width == 0 or count == 0 or delta_width > 32:
                break
            total_bits = delta_width * channels * count
            total_bytes = math.ceil(total_bits / 8)
            if offset + total_bytes > len(data):
                break
            bits = PmdClient._lsb_bits(bytes(data[offset : offset + total_bytes]))
            offset += total_bytes
            for sample_index in range(count):
                sample = []
                for channel in range(channels):
                    start = (sample_index * channels + channel) * delta_width
                    chunk = bits[start : start + delta_width]
                    if len(chunk) < delta_width:
                        return acc_samples
                    values[channel] += PmdClient._signed_lsb(chunk)
                    sample.append(values[channel])
                acc_samples.append(tuple(sample))  # type: ignore[arg-type]
        return acc_samples


def error_name(code: int) -> str:
    return ERRORS[code] if 0 <= code < len(ERRORS) else f"ERROR_{code}"


__all__ = [
    "PMD_SERVICE",
    "PMD_CONTROL",
    "PMD_DATA",
    "MEASUREMENTS",
    "ERRORS",
    "PmdClient",
    "PmdError",
    "error_name",
]
