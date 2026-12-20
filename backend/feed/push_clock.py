"""Pure local-time candidates for a day's five push opportunities.

This module schedules no work and reads no account state. The caller remains
responsible for consent, daily limits, idempotency and delivery.
"""

from __future__ import annotations

import re
from bisect import bisect_right
from datetime import date, datetime, time, timedelta, timezone
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError


_DEFAULT = ((8, 30), (11, 0), (13, 30), (16, 0), (18, 30))
_EARLIEST = time(8, 0)
_LATEST = time(21, 0)  # exclusive
_GAP = timedelta(minutes=90)
_CLOCK = re.compile(r"^(\d{2}):(\d{2})(?::(\d{2}))?$")


def _zone(prefs: dict) -> ZoneInfo:
    try:
        return ZoneInfo(str(prefs.get("time_zone") or "UTC"))
    except (ZoneInfoNotFoundError, ValueError, TypeError):
        return ZoneInfo("UTC")


def _clock(value: object, default: time) -> time:
    match = _CLOCK.fullmatch(str(value or ""))
    if match:
        try:
            return time(int(match[1]), int(match[2]), int(match[3] or 0))
        except ValueError:
            pass
    return default


def _quiet(clock: time, start: time, end: time) -> bool:
    if start == end:  # existing notification semantics: equal means disabled
        return False
    if start < end:
        return start <= clock < end
    return clock >= start or clock < end


def _candidates(day: date, zone: ZoneInfo, start: time, end: time) -> list[datetime]:
    """Enumerate valid wall minutes plus exact quiet boundaries.

    Round-tripping via UTC drops nonexistent spring-forward times and retains
    both real instants of a fall-back fold. UTC keys remove ordinary duplicates.
    """
    walls = [time(8 + minute // 60, minute % 60) for minute in range(13 * 60)]
    walls.extend((end, (datetime.combine(day, start) - timedelta(seconds=1)).time(),
                  time(20, 59, 59)))
    instants: dict[datetime, datetime] = {}
    for wall in walls:
        if not _EARLIEST <= wall < _LATEST or _quiet(wall, start, end):
            continue
        for fold in (0, 1):
            local = datetime.combine(day, wall, zone).replace(fold=fold)
            utc = local.astimezone(timezone.utc)
            actual = utc.astimezone(zone)
            if actual.date() == day and actual.time().replace(tzinfo=None) == wall:
                instants[utc] = actual
    return [instants[utc] for utc in sorted(instants)]


def local_slots(prefs: dict, day: date) -> list[datetime]:
    """Up to five ordered, aware datetimes on ``day`` in the user's zone.

    Prefer the five normal wall times. If quiet hours conflict, maximize the
    number of slots before minimizing their total distance from those times.
    Every pair is at least 90 real elapsed minutes apart. If five do not fit
    inside 08:00–21:00, return fewer instead of compressing them.
    """
    zone = _zone(prefs)
    start = _clock(prefs.get("quiet_hours_start"), time(21, 0))
    end = _clock(prefs.get("quiet_hours_end"), time(8, 0))
    candidates = _candidates(day, zone, start, end)
    if not candidates:
        return []
    utc = [slot.astimezone(timezone.utc) for slot in candidates]
    # dp[k][i]: cheapest selection of k slots from the first i candidates.
    dp: list[list[tuple[int, tuple[int, ...]] | None]] = [
        [(0, ()) for _ in range(len(candidates) + 1)]
    ] + [[None] * (len(candidates) + 1) for _ in _DEFAULT]
    targets = [datetime.combine(day, time(hour, minute)) for hour, minute in _DEFAULT]
    for i, slot in enumerate(candidates, 1):
        previous_count = bisect_right(utc, utc[i - 1] - _GAP, 0, i - 1)
        wall = slot.replace(tzinfo=None)
        for k in range(1, len(_DEFAULT) + 1):
            skip = dp[k][i - 1]
            before = dp[k - 1][previous_count]
            take = None
            if before is not None:
                cost = int(abs((wall - targets[k - 1]).total_seconds()))
                take = (before[0] + cost, (*before[1], i - 1))
            dp[k][i] = min((choice for choice in (skip, take) if choice is not None), default=None)
    for k in range(len(_DEFAULT), 0, -1):
        result = dp[k][-1]
        if result is not None:
            return [candidates[i] for i in result[1]]
    return []
