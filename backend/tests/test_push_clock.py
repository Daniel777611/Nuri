"""Pure synthetic checks of five local daily push slots."""

from datetime import date, datetime, timedelta, timezone
from zoneinfo import ZoneInfo

from backend.feed.push_clock import local_slots


DEFAULT = [(8, 30), (11, 0), (13, 30), (16, 0), (18, 30)]


def _check(slots, day, zone, quiet=None):
    assert slots == sorted(slots)
    assert len(slots) <= 5
    assert all(slot.tzinfo is not None and slot.date() == day for slot in slots)
    assert all(slot.tzinfo.key == zone for slot in slots)
    assert all(8 <= slot.hour < 21 for slot in slots)
    assert all(b.astimezone(timezone.utc) - a.astimezone(timezone.utc) >= timedelta(minutes=90)
               for a, b in zip(slots, slots[1:]))
    if quiet:
        start, end = quiet
        assert all(not (start <= slot.time().replace(tzinfo=None) < end) for slot in slots)


def test_defaults_and_same_point_quiet_disabled():
    day = date(2026, 12, 21)
    slots = local_slots({}, day)
    _check(slots, day, "UTC")
    assert [(s.hour, s.minute) for s in slots] == DEFAULT
    assert local_slots({"quiet_hours_start": "12:00", "quiet_hours_end": "12:00"}, day) == slots


def test_invalid_zone_falls_back_to_utc_and_seconds_are_respected():
    day = date(2026, 12, 21)
    slots = local_slots({"time_zone": "Mars/Olympus", "quiet_hours_start": "08:30:00",
                         "quiet_hours_end": "09:30:30"}, day)
    _check(slots, day, "UTC", (datetime.min.replace(hour=8, minute=30).time(),
                               datetime.min.replace(hour=9, minute=30, second=30).time()))
    assert len(slots) == 5


def test_rearranges_earlier_and_later_to_keep_five_when_possible():
    day = date(2026, 12, 21)
    slots = local_slots({"time_zone": "America/Chicago", "quiet_hours_start": "13:00",
                         "quiet_hours_end": "19:00"}, day)
    _check(slots, day, "America/Chicago", (datetime.min.replace(hour=13).time(),
                                            datetime.min.replace(hour=19).time()))
    assert len(slots) == 5
    assert sum(slot.hour < 13 for slot in slots) >= 3


def test_infeasible_window_returns_fewer_without_compression():
    day = date(2026, 12, 21)
    slots = local_slots({"quiet_hours_start": "09:00", "quiet_hours_end": "20:00"}, day)
    _check(slots, day, "UTC", (datetime.min.replace(hour=9).time(),
                               datetime.min.replace(hour=20).time()))
    assert len(slots) == 2
    assert local_slots({"quiet_hours_start": "08:00", "quiet_hours_end": "21:00"}, day) == []


def test_wraparound_and_dst_days_have_real_elapsed_spacing():
    zone = ZoneInfo("America/Los_Angeles")
    for day in (date(2026, 3, 8), date(2026, 11, 1)):
        slots = local_slots({"time_zone": zone.key, "quiet_hours_start": "21:00:00",
                             "quiet_hours_end": "08:00:00"}, day)
        _check(slots, day, zone.key)
        assert [(s.hour, s.minute) for s in slots] == DEFAULT
        assert all(s.utcoffset() == datetime.combine(day, s.time(), zone).utcoffset() for s in slots)
