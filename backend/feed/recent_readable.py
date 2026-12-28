"""Alpha cold start: read existing, currently accessible records only.

No generation/translation, open events, notifications, queue writes, or fallback
to a different owner. Clients request this *after* checking today's category.
"""
from __future__ import annotations

import asyncio
import logging
from datetime import date, timedelta

import anyio
from fastapi import HTTPException

from backend import runtime
from backend.feed import (alpha_shelf, daily_post as dp, daily_video as dv, local_activity_service as events,
                          push_content, push_policy as policy, shelf_history, signals)
from backend.feed.editorial_quality import work


def _item(kind, day, card, podcast=False):
    dto = push_content.enrich(kind, card)
    if (dto.get("source_status") != "available" or not dto.get("source_index")
            or not dto.get("content_version")):
        return None
    return dict(kind=kind, id=dto["id"], day=str(day), is_history=True,
                content_version=dto["content_version"], card=dto,
                playback_mode="podcast" if podcast else None)


async def _daily(sb, uid, day, kind, podcast, denied):
    video = kind == "daily_video"
    store = dv.VideoStore(sb) if video else dp.DailyPostStore(sb)
    rows = await anyio.to_thread.run_sync(lambda: sb.table(store.table).select("id,day")
        .eq("user_id", uid).eq("status", "ready").lt("day", day.isoformat())
        .order("day", desc=True).limit(32).execute().data)
    for row in rows:
        stamp, rid = row["day"], str(row["id"])
        if stamp >= day.isoformat() or (kind, rid) in denied:
            continue
        try:
            if video:
                raw = await dv._load_row(uid, rid)
                if not raw or str(raw.get("day")) != stamp or not await dv.row_available(raw):
                    continue
                card = dv.public_card(raw, nickname="")
            else:
                card = await dp.get_card(uid, rid)
                if not card or str(card.get("day")) != stamp:
                    continue
                if podcast and not (card.get("content_version") and str(card.get("podcast_script") or "").strip()):
                    continue
            result = _item(kind, stamp, card, podcast)
            if result:
                return result
        except (HTTPException, ValueError, KeyError):
            continue
    return None


async def _activities(sb, uid, day, now, locale):
    if not events.enabled():
        return
    area = await events.load_area(sb, uid)
    if not area.get("enabled"):
        return
    snapshot = area.get("snapshot") or {}
    stamps = {}
    for item in [*(snapshot.get("items") or []), *(snapshot.get("recent") or [])]:
        if not isinstance(item, dict) or not item.get("id"):
            continue
        # Legacy snapshots set valid_through to exactly local selection day + 2.
        until = events._date_value(item.get("_valid_through"))
        stamp = events._date_value(item.get("_selected_day")) or (until - timedelta(days=2) if until else None)
        if stamp and stamp < day and until and until >= day:
            stamps[item["id"]] = stamp
    if not stamps:
        return
    valid = await events.find_activities(sb, uid, list(stamps), now=now, day=day,
                                         revision=str(area["revision"]), allow_ended=False)
    allowed = await policy.activities_for(sb, uid, list(valid.values()), day, now)
    for item in sorted(allowed, key=lambda r: stamps[r["id"]], reverse=True):
        candidate = _item("local_activity", stamps[item["id"]], events.localized_labels(item, locale))
        if candidate:
            return candidate


async def _learning(uid, day, resolve, denied):
    days, _ = await shelf_history.load(uid)
    ctx = await signals.load_recent_main_chat(uid)
    if ctx.get("state") not in {"ready", "no_history"}:
        return
    for stamp, records in sorted(days.items(), reverse=True):
        if not 0 < (day - date.fromisoformat(stamp)).days <= 14:
            continue
        for pin in records:
            if ("learning_card", pin["id"]) in denied:
                continue
            try:
                card = await resolve(pin["id"], uid=uid, record_delivery=False,
                                     content_category=pin["category"], recommendation_id=pin["ref"],
                                     prepared_content_set_id=pin["prepared"])
                if (card.get("resource_readiness") != "ready" or alpha_shelf.receipt(card) != pin):
                    continue
                item = _item("learning_card", stamp, card)
                if item:
                    return item
            except (HTTPException, ValueError, KeyError):
                continue


async def load(uid, category, tz, locale, resolve):
    if not runtime.alpha_features_available():
        raise HTTPException(404, "Not found")
    sb, now = runtime.get_supabase(), dp._now()
    day = dp.local_day(tz, now)[0]
    try:
        denied = (await policy.history(sb, uid, day, now, learn=False)).rejected
    except Exception:
        raise HTTPException(503, "History unavailable") from None
    tasks = []
    if category in {"articles", "all", "podcasts"}:
        tasks.append(_daily(sb, uid, day, "daily_post", category == "podcasts", denied))
    if category in {"articles", "all"}:
        tasks.append(_learning(uid, day, resolve, denied))
    if category in {"videos", "all"}:
        tasks.append(_daily(sb, uid, day, "daily_video", False, denied))
    if category in {"activities", "all"}:
        tasks.append(_activities(sb, uid, day, now, locale))

    async def bounded(task):
        try:
            async with asyncio.timeout(6):
                return await task
        except Exception as exc:
            logging.getLogger(__name__).warning("Historical lookup failed: %s", type(exc).__name__)
            return False

    rows = await asyncio.gather(*(bounded(task) for task in tasks))
    seen, items = set(), []
    for row in sorted(filter(None, rows), key=lambda r: r["day"], reverse=True):
        keys = {work(s["url"]) for s in row["card"]["source_index"] if s.get("url")}
        keys.add((row["kind"], row["id"]))
        if not keys.intersection(seen):
            items.append(row)
            seen.update(keys)
    if category != "all":
        items = items[:1]
    return dict(day=day.isoformat(), category=category, items=items,
                state="partial" if False in rows else "ready" if items else "empty")
