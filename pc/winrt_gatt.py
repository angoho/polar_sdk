"""Minimal WinRT GATT client used on Windows.

blake's WinRT backend creates its GATT session with
``BluetoothLEDevice.from_bluetooth_address_async``.  On Windows 11 with a
bonded Polar sensor that session is closed by the OS ("RO_E_CLOSED") for every
subsequent GATT operation, while the same operations through
``BluetoothLEDevice.from_id_async`` on the paired ``DeviceInformation`` work
fine.  This module implements just enough GATT for PMD:

* ``read_gatt_char(uuid)``
* ``write_gatt_char(uuid, data, response=True)``
* ``start_notify(uuid, callback)`` / ``stop_notify(uuid)``
* usable as an async context manager
"""

from __future__ import annotations

import asyncio
import sys
import uuid as uuid_module
from collections.abc import Callable
from typing import Any

if sys.platform != "win32":  # pragma: no cover - import guard
    raise ImportError("winrt_gatt is Windows-only")

from winrt.windows.devices.bluetooth import (  # noqa: E402
    BluetoothCacheMode,
    BluetoothLEDevice,
)
from winrt.windows.devices.bluetooth.genericattributeprofile import (  # noqa: E402
    GattCharacteristicProperties,
    GattClientCharacteristicConfigurationDescriptorValue,
    GattWriteOption,
)
from winrt.windows.devices.enumeration import DeviceInformation  # noqa: E402
from winrt.windows.storage.streams import Buffer  # noqa: E402

SUCCESS = 0


def address_to_colons(value: int) -> str:
    return ":".join(f"{(value >> shift) & 0xFF:02x}" for shift in range(40, -8, -8))


class WinRtGattClient:
    """Connects through the paired DeviceInformation entry when available."""

    def __init__(self, address_or_name: str, timeout: float = 20.0) -> None:
        self.address_or_name = address_or_name.lower()
        self.timeout = timeout
        self.device: BluetoothLEDevice | None = None
        self.device_id: str | None = None
        self.name: str | None = None
        self._services: dict[str, Any] = {}
        self._tokens: dict[str, Any] = {}
        self._callbacks: dict[str, Callable[..., None]] = {}

    # ------------------------------------------------------------- discovery

    @staticmethod
    async def _paired_device_infos() -> list[Any]:
        selector = BluetoothLEDevice.get_device_selector()
        result = await DeviceInformation.find_all_async(selector, [])
        return list(result)

    async def _find_info(self) -> Any | None:
        needle = self.address_or_name
        for info in await self._paired_device_infos():
            device_id = (info.id or "").lower()
            name = (info.name or "").lower()
            if (
                device_id.endswith(f"-{needle}")
                or needle in device_id
                or needle in name
            ):
                return info
        return None

    # ------------------------------------------------------------ connection

    async def connect(self) -> None:
        info = await self._find_info()
        if info is not None:
            device = await asyncio.wait_for(
                BluetoothLEDevice.from_id_async(info.id), self.timeout
            )
            if device is None:
                raise OSError(f"from_id_async returned None for {info.id}")
            self.device_id = info.id
            self.name = info.name or None
        else:
            hex_digits = self.address_or_name.replace(":", "")
            try:
                numeric = int(hex_digits, 16)
            except ValueError as exc:
                raise ValueError(
                    "Windows needs a paired device; run pair_windows.py first"
                ) from exc
            device = await asyncio.wait_for(
                BluetoothLEDevice.from_bluetooth_address_async(numeric), self.timeout
            )
            if device is None:
                raise OSError(f"Device {self.address_or_name} not visible")
            self.device_id = device.device_information.id
            self.name = device.name or None
        self.device = device

        # Discover services; PMD only appears in the UNCACHED list.
        result = await asyncio.wait_for(
            device.get_gatt_services_async(BluetoothCacheMode.UNCACHED), self.timeout
        )
        if int(result.status) != SUCCESS:
            raise OSError(f"GATT service discovery failed: {int(result.status)}")
        for service in result.services:
            chars = (
                await asyncio.wait_for(service.get_characteristics_async(), self.timeout)
            ).characteristics
            for char in chars:
                self._services[str(char.uuid).lower()] = char

    @property
    def is_connected(self) -> bool:
        if self.device is None:
            return False
        try:
            return int(self.device.connection_status) == 0  # 0 = Connected
        except Exception:  # noqa: BLE001
            return False

    async def disconnect(self) -> None:
        for uuid, token in list(self._tokens.items()):
            char = self._services.get(uuid)
            if char is not None:
                try:
                    await char.write_client_characteristic_configuration_descriptor_with_result_async(
                        GattClientCharacteristicConfigurationDescriptorValue.NONE
                    )
                except Exception:  # noqa: BLE001
                    pass
                try:
                    char.remove_value_changed(token)
                except Exception:  # noqa: BLE001
                    pass
        self._tokens.clear()
        self._callbacks.clear()
        if self.device is not None:
            try:
                self.device.close()
            except Exception:  # noqa: BLE001
                pass
            self.device = None

    async def __aenter__(self) -> "WinRtGattClient":
        await self.connect()
        return self

    async def __aexit__(self, *_exc: object) -> None:
        await self.disconnect()

    # ------------------------------------------------------------- GATT I/O

    def _char(self, characteristic: str) -> Any:
        char = self._services.get(characteristic.lower())
        if char is None:
            raise KeyError(f"Characteristic {characteristic} not discovered")
        return char

    async def read_gatt_char(self, characteristic: str) -> bytes:
        char = self._char(characteristic)
        result = await asyncio.wait_for(char.read_value_async(), self.timeout)
        if int(result.status) != SUCCESS:
            raise OSError(f"Read failed ({int(result.status)}) on {characteristic}")
        return bytes(result.value)

    async def write_gatt_char(
        self, characteristic: str, data: bytes | bytearray, response: bool = True
    ) -> None:
        char = self._char(characteristic)
        payload = bytes(data)
        buf = Buffer(len(payload))
        buf.length = buf.capacity
        with memoryview(buf) as view:
            view[:] = payload
        option = (
            GattWriteOption.WRITE_WITH_RESPONSE
            if response
            else GattWriteOption.WRITE_WITHOUT_RESPONSE
        )
        result = await asyncio.wait_for(
            char.write_value_with_result_and_option_async(buf, option), self.timeout
        )
        if int(result.status) != SUCCESS:
            raise OSError(f"Write failed ({int(result.status)}) on {characteristic}")

    async def start_notify(
        self, characteristic: str, callback: Callable[..., None]
    ) -> None:
        char = self._char(characteristic)
        key = characteristic.lower()
        properties = int(char.characteristic_properties)
        if properties & int(GattCharacteristicProperties.NOTIFY):
            cccd = GattClientCharacteristicConfigurationDescriptorValue.NOTIFY
        elif properties & int(GattCharacteristicProperties.INDICATE):
            cccd = GattClientCharacteristicConfigurationDescriptorValue.INDICATE
        else:
            raise OSError(f"{characteristic} supports neither notify nor indicate")

        def on_value_changed(_sender: object, args: Any) -> None:
            callback(characteristic, bytearray(args.characteristic_value))

        token = char.add_value_changed(on_value_changed)
        self._tokens[key] = token
        self._callbacks[key] = on_value_changed
        result = await asyncio.wait_for(
            char.write_client_characteristic_configuration_descriptor_with_result_async(
                cccd
            ),
            self.timeout,
        )
        if int(result.status) != SUCCESS:
            raise OSError(f"Subscribing failed ({int(result.status)})")

    async def stop_notify(self, characteristic: str) -> None:
        key = characteristic.lower()
        token = self._tokens.pop(key, None)
        if token is None:
            return
        char = self._services.get(key)
        if char is None:
            return
        try:
            await char.write_client_characteristic_configuration_descriptor_with_result_async(
                GattClientCharacteristicConfigurationDescriptorValue.NONE
            )
        except Exception:  # noqa: BLE001
            pass
        try:
            char.remove_value_changed(token)
        except Exception:  # noqa: BLE001
            pass

    async def battery_level(self) -> int | None:
        try:
            char = self._char("00002a19-0000-1000-8000-00805f9b34fb")
            try:
                result = await asyncio.wait_for(
                    char.read_value_async(BluetoothCacheMode.UNCACHED), self.timeout
                )
            except TypeError:  # older winrt bindings: no cache-mode argument
                result = await asyncio.wait_for(
                    char.read_value_async(), self.timeout
                )
            if int(result.status) != SUCCESS:
                return None
            value = bytes(result.value)
            return value[0] if value else None
        except Exception:  # noqa: BLE001 - battery is optional
            return None


def normalize_uuid(value: str | uuid_module.UUID) -> str:
    return str(value).lower()


__all__ = ["WinRtGattClient"]
