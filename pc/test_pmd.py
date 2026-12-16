"""Unit checks for the PMD PPG/ACC decoders (no hardware needed)."""

from __future__ import annotations

import unittest
from datetime import datetime, timezone

from pmd import PmdClient

from capture import iso_utc, pick_acc_settings


def pack_signed_24(value: int) -> bytes:
    return (value & 0xFFFFFF).to_bytes(3, "little")


def pack_bits(values: list[int], width: int) -> bytes:
    """Pack deltas the way the sensor does: LSB-first, one channel in turn."""
    bits: list[int] = []
    for value in values:
        masked = value & ((1 << width) - 1)
        bits.extend((masked >> shift) & 1 for shift in range(width))
    bits.extend([0] * ((-len(bits)) % 8))
    packed = bytearray(len(bits) // 8)
    for index, bit in enumerate(bits):
        if bit:
            packed[index // 8] |= 1 << (index % 8)
    return bytes(packed)


class PmdDecoderTest(unittest.TestCase):
    def test_compressed_delta(self) -> None:
        reference = (-517445, -484490, -476780, -646945)
        first_delta = (5, -3, 12, 0)
        second_delta = (-8, 20, -1, 7)
        deltas = [*first_delta, *second_delta]

        frame = bytearray()
        frame.append(1)  # PPG
        frame.extend((1_700_000_000_000_000_000).to_bytes(8, "little"))
        frame.append(0x80)  # compressed
        for value in reference:
            frame.extend(pack_signed_24(value))
        frame.extend((8, 2))  # width, sample count
        frame.extend(pack_bits(deltas, 8))

        samples = PmdClient._decode_ppg(frame, 0x80)
        self.assertEqual(len(samples), 3)
        self.assertEqual(samples[0], reference)
        self.assertEqual(
            samples[1], tuple(a + b for a, b in zip(reference, first_delta))
        )
        self.assertEqual(
            samples[2],
            tuple(
                a + b + c
                for a, b, c in zip(reference, first_delta, second_delta)
            ),
        )

    def test_uncompressed(self) -> None:
        frame = bytearray()
        frame.append(1)
        frame.extend((0).to_bytes(8, "little"))
        frame.append(0x00)
        frame.extend(pack_signed_24(-1))
        frame.extend(pack_signed_24(100))
        frame.extend(pack_signed_24(-200))
        frame.extend(pack_signed_24(0))
        self.assertEqual(
            PmdClient._decode_ppg(frame, 0x00), [(-1, 100, -200, 0)]
        )

    def test_iso_utc(self) -> None:
        value = datetime(2026, 12, 10, 1, 2, 3, 456789, tzinfo=timezone.utc)
        ns = int(value.timestamp() * 1e9) + 123
        self.assertTrue(iso_utc(ns).startswith("2026-12-10T01:02:03.456789"))
        self.assertTrue(iso_utc(ns).endswith("Z"))


# Official test vectors copied from polar-ble-sdk
# (PpgDataTest.kt "test compressed PPG frame type 0" and
# AccDataTest.kt "process acc compressed data type 1"). These lock the
# delta bit order to LSB-first; MSB-first decoding passes nearly all other
# checks but fails these two vectors.
OFFICIAL_PPG_DELTA_HEX = (
    "2C2D00C27700D3D2FF3D88FF0A29B2F0EE3411B2ECEE7411B1E8FEB411B1E8FE"
    "B411B1E0FE3412B0DC0E7512B0D80EB512AFD41EF512AFD01E3513AECC2E7513"
    "AEC82EB513ADC43EF513ADBC3E7514ADBC3E7514ACB84EB514ACB44EF514ABB0"
    "5E3515AAAC6E7515AAA86EB515AAA46EF515A9A07E3516A99C7E7516A8988EB5"
    "16A7949EF516A7909E3517A78C9E7517A688AEB517A588BEB517A580BE3518A4"
    "7CCE7518A478CEB518A378DEB518A270EE3519A26CEE7519A26CEE7519A168FE"
    "B519A0600E361A9F601E361A9F5C1E761A9F581EB61A9D543EF61A"
)


class OfficialVectorTest(unittest.TestCase):
    def test_ppg_compressed_vector(self) -> None:
        content = bytes.fromhex(OFFICIAL_PPG_DELTA_HEX)
        frame = bytearray(
            b"\x01" + (2_000_000_000).to_bytes(8, "little") + b"\x80" + content
        )
        samples = PmdClient._decode_ppg(frame, 0x80)
        self.assertEqual(len(samples), 42)
        self.assertEqual(samples[0], (11564, 30658, -11565, -30659))
        self.assertEqual(samples[1], (11742, 30590, -11743, -30591))
        self.assertEqual(samples[-1], (18480, 27058, -18481, -27059))

    def test_acc_compressed_vector(self) -> None:
        # F1 FF 14 00 F0 03 = reference sample (-15, 20, 1008) mG
        # 06 01 = 6-bit deltas, one sample; 7B 0F 08 = (-5, -3, 0) LSB-first
        content = bytes.fromhex("F1FF1400F00306017B0F08")
        frame = bytearray(
            b"\x02" + (101).to_bytes(8, "little") + b"\x81" + content
        )
        self.assertEqual(
            PmdClient._decode_acc(frame, 0x81),
            [(-15, 20, 1008), (-20, 17, 1008)],
        )


class AccSettingsTest(unittest.TestCase):
    def test_prefers_52hz_16bit_8g_3ch(self) -> None:
        available = {
            "SAMPLE_RATE": [200, 100, 52, 25],
            "RESOLUTION": [16],
            "RANGE": [2, 4, 8],
            "CHANNELS": [3],
        }
        self.assertEqual(
            pick_acc_settings(available, 52),
            {"SAMPLE_RATE": 52, "RESOLUTION": 16, "RANGE": 8, "CHANNELS": 3},
        )

    def test_falls_back_when_preferred_missing(self) -> None:
        available = {
            "SAMPLE_RATE": [200, 100],
            "RESOLUTION": [16, 8],
            "RANGE": [2, 4],
            "CHANNELS": [3],
        }
        self.assertEqual(
            pick_acc_settings(available, 52),
            {"SAMPLE_RATE": 200, "RESOLUTION": 16, "RANGE": 4, "CHANNELS": 3},
        )


if __name__ == "__main__":
    unittest.main()
