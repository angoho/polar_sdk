r"""Pair a Polar sensor with Windows so PMD characteristics become readable.

Windows only: Polar's PMD / SDK-mode GATT characteristics require a bonded
link. The normal "Add a device" wizard does not list BLE sensors, so this
script uses the WinRT pairing API directly.

    python pc\pair_windows.py --address 24:AC:AC:25:BE:EF

If Windows is stuck in "pairing already in progress", restart Bluetooth or
reboot the PC first.  PowerShell (as Administrator) can also reset the stack:

    Restart-Service DeviceAssociationService -Force
    Restart-Service bthserv -Force
"""

from __future__ import annotations

import argparse
import asyncio
import sys

if sys.platform != "win32":
    print("This helper only applies to Windows.", file=sys.stderr)
    raise SystemExit(2)

from winrt.windows.devices.bluetooth import BluetoothLEDevice  # noqa: E402
from winrt.windows.devices.enumeration import (  # noqa: E402
    DevicePairingKinds,
    DevicePairingProtectionLevel,
    DevicePairingResultStatus,
)


def parse_address(text: str) -> int:
    return int(text.replace(":", "").replace("-", ""), 16)


def status_name(status: object) -> str:
    try:
        value = int(status)  # type: ignore[arg-type]
    except (TypeError, ValueError):
        return str(status)
    for name in dir(DevicePairingResultStatus):
        if name.isupper() and int(getattr(DevicePairingResultStatus, name)) == value:
            return name
    return f"STATUS_{value}"


async def pairing_status(address: str) -> tuple[bool, str]:
    """Return (is_paired, device_name) without changing the bond."""
    try:
        device = await BluetoothLEDevice.from_bluetooth_address_async(
            parse_address(address)
        )
        if device is None:
            return False, ""
        return bool(device.device_information.pairing.is_paired), device.name or ""
    except Exception as exc:  # noqa: BLE001
        return False, f"{type(exc).__name__}: {exc}"


async def ensure_paired(address: str) -> tuple[bool, str]:
    """Pair with Windows if needed. Returns (ok, status message)."""
    try:
        device = await BluetoothLEDevice.from_bluetooth_address_async(
            parse_address(address)
        )
        if device is None:
            return False, "Windows 看不到此裝置，請確認已開機並靠近電腦"
        pairing = device.device_information.pairing
        if pairing.is_paired:
            return True, "已配對"

        custom = pairing.custom

        def on_request(_sender: object, args: object) -> None:
            args.accept()  # type: ignore[attr-defined] - Just-Works pairing

        token = custom.add_pairing_requested(on_request)
        try:
            result = await custom.pair_async(
                DevicePairingKinds.CONFIRM_ONLY,
                DevicePairingProtectionLevel.ENCRYPTION_AND_AUTHENTICATION,
            )
        finally:
            custom.remove_pairing_requested(token)
        name = status_name(result.status)
        return int(result.status) == int(DevicePairingResultStatus.PAIRED), name
    except Exception as exc:  # noqa: BLE001
        return False, f"{type(exc).__name__}: {exc}"


async def pair(address: str, unpair_first: bool = False) -> int:
    device = await BluetoothLEDevice.from_bluetooth_address_async(
        parse_address(address)
    )
    if device is None:
        print(f"Device {address} is not visible to Windows. Turn it on and retry.")
        return 2
    print(f"Device: {device.name}")

    pairing = device.device_information.pairing
    print(f"Currently paired: {pairing.is_paired}, can pair: {pairing.can_pair}")
    if unpair_first or pairing.is_paired:
        try:
            await pairing.unpair_async()
            print("Removed old pairing.")
        except Exception as exc:  # noqa: BLE001
            print(f"Unpair note: {exc}")
        await asyncio.sleep(2)

    custom = pairing.custom

    def on_request(_sender: object, args: object) -> None:
        # Just-Works pairing: accept automatically.
        print("Pairing request:", args.pairing_kind)  # type: ignore[attr-defined]
        args.accept()  # type: ignore[attr-defined]

    token = custom.add_pairing_requested(on_request)
    try:
        result = await custom.pair_async(
            DevicePairingKinds.CONFIRM_ONLY,
            DevicePairingProtectionLevel.ENCRYPTION_AND_AUTHENTICATION,
        )
        name = status_name(result.status)
        print(f"Pairing result: {name}")
        return 0 if int(result.status) == int(DevicePairingResultStatus.PAIRED) else 1
    except Exception as exc:  # noqa: BLE001
        print(f"Pairing error: {exc}")
        return 1
    finally:
        custom.remove_pairing_requested(token)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--address", required=True, help="e.g. 24:AC:AC:25:BE:EF")
    parser.add_argument(
        "--unpair-first",
        action="store_true",
        help="remove the existing bond before pairing again",
    )
    args = parser.parse_args()
    return asyncio.run(pair(args.address, args.unpair_first))


if __name__ == "__main__":
    raise SystemExit(main())
