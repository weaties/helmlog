"""Govee H5075 Bluetooth thermometer reader (cabin temperature + humidity).

The H5075 broadcasts its readings unencrypted, so there is no pairing and no
Govee account involved. Each minute we listen until every configured sensor has
been heard or the scan times out. A sensor that isn't heard yields no reading,
so a dead battery shows up as a gap rather than a stale value.

Configuration:
  GOVEE_SENSORS  comma-separated ``MAC=name`` pairs; unset disables the reader

Needs ``bluetooth.service`` running on the Pi. Hardware module: import only
from ``main.py``.
"""

from __future__ import annotations

import asyncio
import os
import re
from dataclasses import dataclass
from datetime import UTC, datetime
from typing import TYPE_CHECKING

from loguru import logger

if TYPE_CHECKING:
    from collections.abc import Callable

    from bleak.backends.device import BLEDevice
    from bleak.backends.scanner import AdvertisementData

_GOVEE_COMPANY_ID = 0xEC88
_INTERVAL_S = 60.0
_SCAN_TIMEOUT_S = 20.0
_MAC_RE = re.compile(r"^([0-9A-F]{2}:){5}[0-9A-F]{2}$")


@dataclass(frozen=True)
class CabinClimateReading:
    """One temperature/humidity reading from a named sensor."""

    timestamp: datetime  # UTC
    sensor: str
    temp_c: float
    humidity_pct: float
    battery_pct: int
    rssi_dbm: int


def decode_h5075(data: bytes) -> tuple[float, float, int] | None:
    """Decode manufacturer data to (temp °C, humidity %, battery %), or None.

    Bytes 1-3 are a big-endian integer: ``temp*10*1000 + humidity*10``, with
    the top bit as the temperature sign. Byte 4 is battery % with an error
    flag in the top bit.
    """
    if len(data) < 5 or data[4] & 0x80:
        return None
    packed = int.from_bytes(data[1:4], "big")
    negative = bool(packed & 0x800000)
    tenths_c, tenths_rh = divmod(packed & 0x7FFFFF, 1000)
    temp_c = (-tenths_c if negative else tenths_c) / 10
    if not -40.0 <= temp_c <= 85.0:
        return None
    return temp_c, tenths_rh / 10, data[4]


def parse_sensors(raw: str) -> dict[str, str]:
    """Parse ``GOVEE_SENSORS`` into {MAC: name}, skipping invalid entries."""
    sensors: dict[str, str] = {}
    for entry in filter(None, (part.strip() for part in raw.split(","))):
        mac, _, name = entry.partition("=")
        mac = mac.strip().upper()
        if not _MAC_RE.match(mac):
            logger.warning("Ignoring invalid GOVEE_SENSORS entry: {!r}", entry)
            continue
        sensors[mac] = name.strip() or "cabin"
    return sensors


async def scan_once(
    sensors: dict[str, str], *, timeout_s: float = _SCAN_TIMEOUT_S
) -> list[CabinClimateReading]:
    """Listen until every sensor is heard or *timeout_s* passes."""
    from bleak import BleakScanner

    found: dict[str, CabinClimateReading] = {}
    all_heard = asyncio.Event()

    def on_advert(device: BLEDevice, advert: AdvertisementData) -> None:
        mac = device.address.upper()
        data = advert.manufacturer_data.get(_GOVEE_COMPANY_ID)
        if mac not in sensors or data is None:
            return
        decoded = decode_h5075(data)
        if decoded is None:
            return
        temp_c, humidity_pct, battery_pct = decoded
        found[mac] = CabinClimateReading(
            timestamp=datetime.now(UTC),
            sensor=sensors[mac],
            temp_c=temp_c,
            humidity_pct=humidity_pct,
            battery_pct=battery_pct,
            rssi_dbm=advert.rssi,
        )
        if len(found) == len(sensors):
            all_heard.set()

    async with BleakScanner(detection_callback=on_advert):
        try:
            await asyncio.wait_for(all_heard.wait(), timeout=timeout_s)
        except TimeoutError:
            missing = [name for mac, name in sensors.items() if mac not in found]
            logger.debug("Govee sensors not heard this scan: {}", missing)
    return list(found.values())


async def govee_loop(on_reading: Callable[[CabinClimateReading], None]) -> None:
    """Background task: pass each reading to *on_reading* (run in a thread)."""
    sensors = parse_sensors(os.environ.get("GOVEE_SENSORS", ""))
    if not sensors:
        logger.debug("GOVEE_SENSORS not set; cabin climate reader disabled")
        return

    logger.info("Cabin climate reader started for: {}", sorted(sensors.values()))
    healthy = True
    while True:
        try:
            for reading in await scan_once(sensors):
                await asyncio.to_thread(on_reading, reading)
            if not healthy:
                logger.info("Cabin climate reader recovered")
            healthy = True
        except Exception as exc:  # noqa: BLE001
            # Warn once per outage; Bluetooth being off must not flood the log.
            logger.log("WARNING" if healthy else "DEBUG", "Govee scan failed: {!r}", exc)
            healthy = False
        await asyncio.sleep(_INTERVAL_S)
