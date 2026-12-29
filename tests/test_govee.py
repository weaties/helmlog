"""Tests for the Govee H5075 cabin climate reader (no Bluetooth needed)."""

from __future__ import annotations

import asyncio
from datetime import UTC, datetime
from typing import TYPE_CHECKING, Any
from unittest.mock import MagicMock, patch

import pytest

from helmlog import govee
from helmlog.govee import CabinClimateReading, decode_h5075, parse_sensors
from helmlog.influx import write_cabin_climate, write_weather

if TYPE_CHECKING:
    from collections.abc import Callable

MAC = "AA:BB:CC:DD:EE:FF"


class TestDecode:
    def test_captured_broadcast(self) -> None:
        # Captured from a real H5075: 22.4 °C, 40.7 %, battery 99 %.
        assert decode_h5075(bytes.fromhex("00036c976300")) == (22.4, 40.7, 99)

    def test_below_freezing(self) -> None:
        # Sign bit set: -5.1 °C, 62.3 %.
        packed = (51_623 | 0x800000).to_bytes(3, "big")
        assert decode_h5075(b"\x00" + packed + b"\x50\x00") == (-5.1, 62.3, 80)

    @pytest.mark.parametrize("raw", ["", "00036c97", "00ffffff6300", "00036c97e300"])
    def test_rejects_short_out_of_range_and_error_flag(self, raw: str) -> None:
        assert decode_h5075(bytes.fromhex(raw)) is None


class TestParseSensors:
    def test_multiple(self) -> None:
        assert parse_sensors("aa:bb:cc:dd:ee:ff=cabin, 11:22:33:44:55:66=forepeak") == {
            MAC: "cabin",
            "11:22:33:44:55:66": "forepeak",
        }

    def test_name_defaults_to_cabin(self) -> None:
        assert parse_sensors(MAC) == {MAC: "cabin"}

    def test_empty_and_invalid(self) -> None:
        assert parse_sensors("") == {}
        assert parse_sensors("not-a-mac=cabin") == {}


class FakeScanner:
    """Stands in for BleakScanner and delivers canned advertisements on start."""

    adverts: list[tuple[str, dict[int, bytes]]] = []

    def __init__(self, detection_callback: Callable[[Any, Any], None]) -> None:
        self._cb = detection_callback

    async def __aenter__(self) -> FakeScanner:
        for address, data in self.adverts:
            self._cb(MagicMock(address=address), MagicMock(manufacturer_data=data, rssi=-44))
        return self

    async def __aexit__(self, *_: object) -> None:
        return None


class TestScan:
    async def test_returns_only_configured_sensors(self, monkeypatch: pytest.MonkeyPatch) -> None:
        payload = {0xEC88: bytes.fromhex("00036c976300")}
        monkeypatch.setattr(
            FakeScanner, "adverts", [("11:22:33:44:55:66", payload), (MAC, payload)]
        )
        with patch("bleak.BleakScanner", FakeScanner):
            readings = await govee.scan_once({MAC: "cabin"}, timeout_s=0.05)
        assert [(r.sensor, r.temp_c, r.humidity_pct, r.battery_pct, r.rssi_dbm) for r in readings]
        assert [r.sensor for r in readings] == ["cabin"]
        assert readings[0].temp_c == 22.4

    async def test_silent_sensor_yields_nothing(self, monkeypatch: pytest.MonkeyPatch) -> None:
        # A missing sensor must produce a gap, never a repeated old value.
        monkeypatch.setattr(FakeScanner, "adverts", [])
        with patch("bleak.BleakScanner", FakeScanner):
            assert await govee.scan_once({MAC: "cabin"}, timeout_s=0.01) == []


class TestLoop:
    async def test_disabled_without_config(self, monkeypatch: pytest.MonkeyPatch) -> None:
        monkeypatch.delenv("GOVEE_SENSORS", raising=False)
        await asyncio.wait_for(govee.govee_loop(MagicMock()), timeout=1)

    async def test_bluetooth_error_does_not_stop_loop(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        monkeypatch.setenv("GOVEE_SENSORS", f"{MAC}=cabin")
        monkeypatch.setattr(govee, "_INTERVAL_S", 0.0)
        reading = CabinClimateReading(datetime.now(UTC), "cabin", 22.4, 40.7, 99, -44)
        results: list[Any] = [OSError("adapter off"), [reading]]
        got: asyncio.Event = asyncio.Event()
        loop = asyncio.get_running_loop()

        async def fake_scan(*_: object, **__: object) -> list[CabinClimateReading]:
            item = results.pop(0) if results else []
            if isinstance(item, Exception):
                raise item
            return item  # type: ignore[no-any-return]

        monkeypatch.setattr(govee, "scan_once", fake_scan)
        task = asyncio.create_task(
            govee.govee_loop(lambda _r: loop.call_soon_threadsafe(got.set) and None)
        )
        await asyncio.wait_for(got.wait(), timeout=2)
        task.cancel()


class TestInfluxPoints:
    def test_cabin_climate_point(self) -> None:
        api = MagicMock()
        r = CabinClimateReading(datetime(2026, 1, 1, tzinfo=UTC), "cabin", 22.4, 40.7, 99, -44)
        with patch("helmlog.influx._client", return_value=(MagicMock(), api)):
            write_cabin_climate(r)
        line = api.write.call_args.kwargs["record"].to_line_protocol()
        assert line.startswith("cabin_climate,sensor=cabin ")
        assert "temp_c=22.4" in line
        assert "humidity_pct=40.7" in line

    def test_weather_points_omit_missing_fields(self) -> None:
        from helmlog.external import WeatherReading

        api = MagicMock()
        ts = datetime(2026, 1, 1, tzinfo=UTC)
        old = WeatherReading(ts, 47.0, -122.0, 6.8, 114.0, 8.1, 985.1)
        new = WeatherReading(ts, 47.0, -122.0, 6.8, 114.0, 8.1, 985.1, 81.0, 0.2)
        with patch("helmlog.influx._client", return_value=(MagicMock(), api)):
            write_weather([old, new])
        lines = [p.to_line_protocol() for p in api.write.call_args.kwargs["record"]]
        assert "humidity_pct" not in lines[0]
        assert "humidity_pct=81" in lines[1]
        assert "precipitation_mm=0.2" in lines[1]
        # Location stays in SQLite.
        assert not any("lat" in line for line in lines)

    def test_influx_failure_is_not_fatal(self) -> None:
        api = MagicMock()
        api.write.side_effect = RuntimeError("down")
        r = CabinClimateReading(datetime(2026, 1, 1, tzinfo=UTC), "cabin", 22.4, 40.7, 99, -44)
        with patch("helmlog.influx._client", return_value=(MagicMock(), api)):
            write_cabin_climate(r)
