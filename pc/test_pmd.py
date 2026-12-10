"""Unit checks for the PMD PPG decoder (no hardware needed)."""

from __future__ import annotations

import unittest
from datetime import datetime, timezone

from pmd import PmdClient

from capture import iso_utc


def pack_signed_24(value: int) -> bytes:
    return (value & 0xFFFFFF).to_bytes(3, "little")


def pack_bits(values: list[int], width: int) -> bytes:
    bits = "".join(f"{value & ((1 << width) - 1):0{width}b}" for value in values)
    bits += "0" * ((-len(bits)) % 8)
    return bytes(int(bits[i : i + 8], 2) for i in range(0, len(bits), 8))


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


if __name__ == "__main__":
    unittest.main()
