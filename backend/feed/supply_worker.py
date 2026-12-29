"""International Alpha supply queue. The durable key is (account, local day, kind).

Only the authenticated scheduler runs the worker. It shares daily rows/leases
with Home; the worker has no code path to notification insertion or delivery.
"""
from __future__ import annotations

import asyncio
import os
import time
from datetime import timedelta, timezone

import anyio

from backend import execution_trace as xt, locales, runtime
from backend.feed import daily_post as dp, daily_video as dv, five_daily as slots

LEAD = timedelta(minutes=90)
HANDOFF = timedelta(minutes=30)
KINDS = {0: ("post", dp.TABLE), 2: ("video", dv.TABLE)}


def enabled():
    return (os.getenv("NURI_ALPHA_SUPPLY", "1") == "1"
            and runtime.alpha_features_available() and runtime._alpha_database_configured())


def opportunity(prefs, now):
    from backend import push_service as service
    if not slots.eligible(prefs):
        return None
    day = now.astimezone(service._zone(prefs)).date()
    for index, slot in enumerate(slots.schedule(prefs, day)):
        if index not in KINDS or index >= slots.cap(prefs):
            continue
        delta = slot.astimezone(timezone.utc) - now
        if -HANDOFF < delta <= LEAD:
            return index, day
    return None


def _state(sb, uid, day, index):
    rows = (sb.table(KINDS[index][1]).select("status,updated_at,created_at")
            .eq("user_id", uid).eq("day", day.isoformat()).limit(1).execute().data)
    if not isinstance(rows, list):
        raise ValueError("supply_state_unavailable")
    return rows[0] if rows else None


async def at_slot(sb, uid, index, slot, now):
    """Don't hold the dispatch batch while a generator runs or discard a late draft."""
    if index not in KINDS or not enabled():
        return "normal"
    row = await anyio.to_thread.run_sync(_state, sb, uid, slot.date(), index)
    if row and row["status"] == "ready":
        return "normal"
    if now - slot.astimezone(timezone.utc) >= HANDOFF or (
            row and row["status"] == "empty" and dp._retry_after(row, now) is not None):
        return "fallback"
    return "defer"


def _jobs(sb, now):
    from backend import push_service as service
    accounts = slots.candidates(sb)
    due = {uid: opportunity(p, now) for uid, p in accounts.items()}
    order = service.fair_order([u for u in due if due[u]], now, shift=int(now.timestamp() // 300))
    result = []
    for uid in order[:40]:
        index, day = due[uid]
        row = _state(sb, uid, day, index)
        if row:
            if row["status"] not in ("pending", "empty", "failed") or dp._retry_after(row, now) is not None:
                continue
            # At most one repair per advance window; a crashed lease may also be reclaimed.
            created, updated = dp._parse(row.get("created_at")), dp._parse(row.get("updated_at"))
            if created and updated and updated > created and updated >= now - LEAD - HANDOFF:
                continue
        result.append((uid, accounts[uid], index, day))
    return result


async def _build(sb, uid, prefs, index, day, now):
    from backend import push_service as service
    kind = KINDS[index][0]
    async with xt.run("push", "每日内容预备", uid=uid):
        privacy = await slots.privacy_for(uid)
        if not privacy or privacy.get("daily_push") is not True:
            xt.emit("提前备稿", "skip", kind=kind, result="no_permission", reason="未获每日推送授权")
            xt.finish("skipped", "未获每日推送授权")
            return False
        if await anyio.to_thread.run_sync(lambda: service._sent_today(
                sb, uid, prefs, now, strict=True)) >= slots.cap(prefs):
            xt.emit("提前备稿", "skip", kind=kind, result="daily_cap", reason="已达每日推送上限")
            xt.finish("skipped", "已达每日推送上限")
            return False
        locale = locales.normalize_preferred_locale(privacy.get("language"))
        zone = str(service._zone(prefs))
        if dp.local_day(zone, now)[0] != day:
            return False
        generate = dp.get_daily_post if index == 0 else dv.get_daily_video
        try:
            result = await generate(uid, zone, now=now, locale=locale)
        except (Exception, asyncio.CancelledError) as exc:
            xt.emit("提前备稿", "error", kind=kind, result="failed", error=type(exc).__name__)
            raise
        state = result.get("state")
        ok = state == "ready"
        xt.emit("提前备稿", "ok" if ok else "skip", kind=kind, result=state)
        xt.finish("ok" if ok else "skipped", "当日内容已备好" if ok else "本次未生成")
        return ok


async def prebuild(sb, now, *, started):
    """After dispatch, not on the HTTP request serving a reader. Bound all work."""
    if not enabled() or time.monotonic() - started > 40:
        return
    try:
        async with asyncio.timeout_at(asyncio.get_running_loop().time() + 260 - (time.monotonic() - started)):
            jobs = await anyio.to_thread.run_sync(_jobs, sb, now)
            if time.monotonic() - started > 40:
                return
            async def run(job):
                try:
                    await _build(sb, *job, now)
                except Exception as exc:
                    xt.emit("预备任务异常", "error", error=type(exc).__name__)
            await asyncio.gather(*(run(j) for j in jobs[:4]))
    except Exception as exc:
        xt.emit("预备批次异常", "error", error=type(exc).__name__)
