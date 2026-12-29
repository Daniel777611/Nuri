"""International Alpha: five distinct, local-day opportunities, never a catch-up burst.

No new client payload type. The two extra messages are local, age-appropriate
conversation starters. They share the same family policy as the article/video.
"""
from __future__ import annotations

import asyncio
import re
import unicodedata
from datetime import datetime, timedelta, timezone
from functools import lru_cache

import anyio

from backend import locales, stores
from backend.feed import push_policy as policy, signals
from backend.feed.push_clock import local_slots
from backend.nuri_core import care_notifications as care, family_store

VERSION = "family-five-v1"
COUNT = 5
WINDOW = timedelta(minutes=45)
GAP = timedelta(minutes=90)
# Public vocabulary only. No inferred problems, names or quotes on the lock screen.
IDEAS = {
    "play": ("把两件熟悉的玩具放在一起，看看孩子先选哪一件，再跟着玩一会儿。",
             "把兩件熟悉的玩具放在一起，看看孩子先選哪一件，再跟著玩一會兒。",
             "Offer two familiar toys. See which one draws their attention and join their game."),
    "walking": ("陪孩子在熟悉的地方探索，停下来看看什么最吸引他。",
                "陪孩子在熟悉的地方探索，停下來看看什麼最吸引他。",
                "Explore a familiar space together. Pause and notice what catches their eye."),
    "first_words": ("今天试试把孩子指着的东西说出来，等一等，听听他的回应。",
                    "今天試試把孩子指著的東西說出來，等一等，聽聽他的回應。",
                    "Name what your child points to, then pause for their reply."),
    "travel": ("下次出门前，和家人一起选一件孩子熟悉的小物。你们会选什么？",
               "下次出門前，和家人一起選一件孩子熟悉的小物。你們會選什麼？",
               "Pick a familiar item to bring on your next outing. What would you choose?"),
    "babyproofing": ("今天从孩子的视角看一眼常玩的角落，有什么新变化？",
                     "今天從孩子的視角看一眼常玩的角落，有什麼新變化？",
                     "Look at a favorite play corner from your child’s height. What has changed?"),
    "dad_bonding": ("今天留几分钟让孩子带着你玩，看看他最想和你分享什么。",
                    "今天留幾分鐘讓孩子帶著你玩，看看他最想和你分享什麼。",
                    "Let your child lead a few minutes of play. What do they want to share?"),
    "meals": ("下一餐想省点时间？告诉我家里有哪些食材，我们一起整理菜单。",
              "下一餐想省點時間？告訴我家裡有哪些食材，我們一起整理菜單。",
              "Want a simpler meal plan? Tell me what’s on hand and we can plan together."),
}
TITLE = ("今天试一试", "今天試一試", "A moment together")


@lru_cache(maxsize=512)
def _slots(zone, start, end, day):
    return tuple(local_slots(dict(time_zone=zone, quiet_hours_start=start, quiet_hours_end=end), day))


def schedule(prefs, day):
    return _slots(prefs.get("time_zone"), prefs.get("quiet_hours_start"), prefs.get("quiet_hours_end"), day)


def due(prefs, now):
    from backend import push_service as service
    day = now.astimezone(service._zone(prefs)).date()
    for index, slot in enumerate(schedule(prefs, day)):
        if timedelta() <= now.astimezone(timezone.utc) - slot.astimezone(timezone.utc) < WINDOW:
            return index, slot
    return None


def key(uid, day, index):
    return care.dedupe_key(uid, day.isoformat(), f"daily-five-{index}")


def stamp(row, uid, index, slot):
    from backend import push_service as service
    start = slot.astimezone(timezone.utc)
    day = slot.date()
    row.update(dedupe_key=key(uid, day, index), collapse_id=f"daily-{day}-{index}",
               scheduled_at=service._iso(start), expires_at=service._iso(start + WINDOW))
    row["data"].update(cadence=VERSION, local_day=day.isoformat(), slot=index)
    return row


def cap(prefs):
    limit = int(prefs.get("max_per_day", COUNT) or 0)
    # Previously 0 meant unlimited. The proactive schedule itself never exceeds five.
    return min(limit, COUNT) if limit else COUNT


def eligible(prefs):
    return prefs.get("enabled", True) and prefs.get("care_enabled", True)


async def privacy_for(uid):
    privacy = await stores.get_privacy(uid, fail_closed=True)
    if privacy.get(stores.PRIVACY_STORAGE_UNAVAILABLE):
        raise ValueError("push privacy unavailable")
    return privacy if privacy.get("daily_push") is True else None

async def idea_plans(uid, day, now, locale):
    from backend.feed import daily_post as dp
    profile, kids = await family_store.load_profile(uid, include_child_ids=True)
    ctx = await signals.load_recent_main_chat(uid)
    standing = await dp.recommendation_standing(uid, kids, ctx)
    plans = await policy.plan_options(uid, kids, profile, day, now, ctx, locale, standing)
    return [p for p in plans if p.need_id in IDEAS]


async def idea(uid, slot, now, privacy, previous, rows=()):
    from backend import push_service as service, execution_trace as xt
    locale = locales.normalize_preferred_locale(privacy.get("language"))
    lang = {"zh-CN": 0, "zh-TW": 1, "en": 2}[locale]
    plans = await idea_plans(uid, slot.date(), now, locale)
    xt.emit("备选话题规划", "ok" if plans else "skip", count=len(plans))
    for plan in plans:
        topic = plan.need_id
        body = IDEAS[topic][lang]
        if topic in previous:
            xt.emit("备选话题筛选", "skip", reason="近期已用话题")
            continue
        issue = policy.eligibility_issue(plan, body)
        if issue:
            xt.emit("备选话题筛选", "skip", reason=issue)
            continue
        candidate = service._event_row(uid, care.KIND_CARE, TITLE[lang], body, slot.date().isoformat(),
                                       slot, body, {"idea": topic, "context": plan.decision["context"],
                                                    "personal": plan.decision["personal"], "locale": locale})
        if not content_conflict(candidate, rows, now):
            xt.emit("备选话题筛选", "ok")
            return candidate
        xt.emit("备选话题筛选", "skip", reason="近期内容重复")
    return None


async def current_idea(uid, data, event, day, now, privacy):
    locale = locales.normalize_preferred_locale(privacy.get("language"))
    if data.get("locale") != locale:
        return False
    for plan in await idea_plans(uid, day, now, locale):
        if (plan.need_id == data["idea"] and plan.decision["context"] == data.get("context")
                and plan.decision["personal"] == data.get("personal")
                and policy.eligible_text(plan, event["body"])):
            return True
    return False


def latest(sb, uid, now):
    rows = sb.table("notification_events").select(
        "id,data,dedupe_key,status,updated_at,scheduled_at,body,full_content"
    ).eq("user_id", uid).eq("type", "follow_up").gte(
        "scheduled_at", (now - timedelta(days=3)).isoformat()
    ).order("scheduled_at", desc=True).limit(256).execute().data
    if not isinstance(rows, list):
        raise ValueError("push history unavailable")
    return rows


def previous(rows, now):
    return {(row.get("data") or {}).get("idea") for row in rows
            if row.get("status") in {"queued", "processing", "sent", "partial"}
            and policy.moment(row.get("scheduled_at")) >= now - timedelta(hours=44)}


def _content_text(value):
    return re.sub(r"\W+", "", unicodedata.normalize("NFKC", str(value or "")).casefold())


def content_conflict(item, rows, now):
    """Check recent active material by target or visible text, not its slot title."""
    data = item.get("data") or {}
    text = {_content_text(item.get(field)) for field in ("body", "full_content")}
    text.discard("")
    for row in rows:
        if row.get("status") not in {"queued", "processing", "sent", "partial"}:
            continue
        if item.get("id") and row.get("id") == item["id"]:
            continue
        scheduled = policy.moment(row.get("scheduled_at"))
        if scheduled is None or scheduled < now - timedelta(hours=44):
            continue
        old = row.get("data") or {}
        if any(data.get(field) and data.get(field) == old.get(field)
               for field in ("daily_post_id", "daily_video_id", "idea")):
            return True
        if any(_content_text(row.get(field)) in text for field in ("body", "full_content")):
            return True
    return False


def too_close(rows, now):
    return any((row.get("data") or {}).get("cadence") != "alpha-trial-1229" and
               row["status"] in {"sent", "partial"} and
               (policy.moment(row.get("updated_at")) or now) > now - GAP for row in rows)


def overlaps(rows, slot):
    # A zone change can open yesterday's or an earlier slot while a different
    # event is still in flight. Do not fill both sides of that clock change.
    start = slot.astimezone(timezone.utc)
    return any(abs((policy.moment(row.get("scheduled_at")) or start) - start) < GAP
               for row in rows if row.get("data", {}).get("cadence") == VERSION)


async def prepare(sb, uid, prefs, now):
    """Build only the currently open slot; the existing unique key owns all races."""
    from backend import push_service as service
    from backend import execution_trace as xt
    opportunity = due(prefs, now)
    if not opportunity or not eligible(prefs) or service.in_quiet_hours(prefs, now):
        xt.emit("时段与偏好", "skip", reason="未到时段、偏好关闭或静默")
        return False
    index, slot = opportunity
    xt.emit("时段与偏好", "ok", slot=index+1)
    day = slot.date()
    rows = await anyio.to_thread.run_sync(latest, sb, uid, now)
    xt.emit("读取近期推送", "ok", count=len(rows))
    if (any(r["dedupe_key"] == key(uid, day, index) for r in rows)
            or overlaps(rows, slot) or too_close(rows, now)):
        xt.emit("时段去重", "skip", reason="时段已有记录或间隔过短")
        return False
    if await anyio.to_thread.run_sync(lambda: service._sent_today(sb, uid, prefs, now, strict=True)) >= cap(prefs):
        xt.emit("频次检查", "skip", reason="已达每日上限")
        return False
    privacy = await privacy_for(uid)
    if not privacy:
        xt.emit("推送授权", "skip", reason="未获每日推送授权")
        return False
    xt.emit("推送授权与频控", "ok")

    from backend.feed import supply_worker
    phase = await supply_worker.at_slot(sb, uid, index, slot, now) if index < cap(prefs) else "fallback"
    if phase == "defer":
        xt.emit("等候备稿", "skip", slot=index + 1)
        return False
    item = None
    if index == 0 and phase == "normal":
        post = await service._featured_post(sb, uid)
        if post:
            title, body = care.post_message(post)
            item = service._event_row(uid, care.KIND_DAILY_POST, title, body, day.isoformat(),
                                      slot, care.post_intro(post), {"daily_post_id": post["id"]})
    elif index == 2 and phase == "normal":
        video = await service._daily_video(sb, uid)
        if video:
            title, body = care.video_message(video)
            item = service._event_row(uid, care.KIND_DAILY_VIDEO, title, body, day.isoformat(),
                                      slot, video.get("intro") or "", {"daily_video_id": video["id"]})
    elif index == 4:
        item = await service.generate_care_event(sb, uid, now=now, scheduled_at=slot, compose_only=True)
    if item and content_conflict(item, rows, now):
        xt.emit("内容去重", "skip", reason="候选与近期内容重复")
        item = None
    if not item:
        xt.emit("查找其他主题", "start")
        item = await idea(uid, slot, now, privacy, previous(rows, now), rows)
    if not item:
        xt.emit("选择内容", "skip", reason="没有符合条件且不重复的候选")
        return False
    xt.emit("选择内容", "ok", kind=(item.get("data") or {}).get("kind"))
    return bool(await service._queue(sb, stamp(item, uid, index, slot)))


def candidates(sb):
    from backend import push_service as service
    # Only the international Alpha app, not a different build on a shared account.
    accounts = {}
    for offset in range(0, 10000, 500):
        devices = sb.table("push_devices").select("user_id,last_seen_at").eq(
            "is_active", True).eq("platform", "ios").eq("bundle_id", service.ALPHA_IOS_TOPIC).eq(
            "apns_environment", "production").in_(
            "permission_status", ["authorized", "provisional"]).order("id").range(
            offset, offset + 499).execute().data
        ids = list(dict.fromkeys(r["user_id"] for r in devices if r["user_id"] not in accounts))
        if ids:
            prefs = sb.table("notification_preferences").select("*").in_("user_id", ids).execute().data
            if not isinstance(prefs, list):
                raise ValueError("notification prefs unavailable")
            accounts.update(dict.fromkeys(ids, {}))
            accounts.update({row["user_id"]: row for row in prefs})
        for device in devices:
            uid = device["user_id"]
            if from_registration(accounts[uid], device.get("last_seen_at")):
                accounts[uid] = {**accounts[uid], "max_per_day": COUNT}
        if len(devices) < 500:
            break
    return accounts

def claim(sb, now, limit):
    """Compare-and-set only our own due rows; never claim community or other apps."""
    instant = now.astimezone(timezone.utc).isoformat()
    rows = sb.table("notification_events").select("id,attempt_count").eq(
        "status", "queued").eq("type", "follow_up").eq("data->>cadence", VERSION).neq(
        "data->>kind", "local_activity").lte("scheduled_at", instant).gt(
        "expires_at", instant).order("scheduled_at").limit(limit).execute().data
    events = []
    for row in rows:
        update = {"status": "processing", "attempt_count": row["attempt_count"] + 1,
                  "updated_at": instant}
        events.extend(sb.table("notification_events").update(update).eq("id", row["id"]).eq(
            "status", "queued").eq("attempt_count", row["attempt_count"]).execute().data or [])
    return events


async def tick(sb, now, *, limit=50):
    from backend import push_service as service
    if not policy.enabled():
        return {"ok": True, "state": "disabled"}
    accounts = await anyio.to_thread.run_sync(candidates, sb)
    uids = [uid for uid, prefs in accounts.items() if eligible(prefs) and due(prefs, now)]
    # Rotate every tick so a slow family never blocks the head of a fixed list.
    uids = service.fair_order(uids, now, shift=int(now.timestamp() // 300) * limit)
    parallel = asyncio.Semaphore(4)

    async def one(uid):
        from backend import execution_trace as xt
        async with parallel:
            try:
                async with xt.run("push", "每日五时段选材", uid=uid):
                    result = await prepare(sb, uid, accounts[uid], now)
                    xt.finish("ok" if result else "skipped", "本时段已入队" if result else "本时段未入队")
                    return result
            except Exception as exc:
                service.log.warning("daily slot deferred: %s", type(exc).__name__)
                return False

    prepared = await asyncio.gather(*(one(uid) for uid in uids[:limit]))
    return {"ok": True, "due": len(uids), "queued": sum(prepared)}


async def delivery_allowed(sb, uid, prefs, event, now):
    from backend import push_service as service
    data = event["data"]
    current = due(prefs, now)
    if not eligible(prefs) or not current:
        return False
    index, slot = current
    day = slot.date()
    if (index != data.get("slot") or data.get("local_day") != day.isoformat()
            or event.get("dedupe_key") != key(uid, day, index)):
        return False
    privacy = await privacy_for(uid)
    if not privacy:
        return False
    sent = await anyio.to_thread.run_sync(lambda: service._sent_today(sb, uid, prefs, now, strict=True))
    rows = await anyio.to_thread.run_sync(latest, sb, uid, now)
    if sent >= cap(prefs) or too_close(rows, now) or content_conflict(event, rows, now):
        return False
    if data.get("idea"):
        return await current_idea(uid, data, event, day, now, privacy)
    return True


def from_registration(row, last_seen):
    """Old iOS registrations auto-created a 4 with the device's exact timestamp.
    A manually saved preference has a different update timestamp. No proof => keep it.
    """
    changed = policy.moment(row.get("updated_at"))
    return (row.get("max_per_day") == 4 and changed is not None
            and changed < datetime(2026, 12, 20, 18, 3, tzinfo=timezone.utc)
            and changed == policy.moment(last_seen)
            and all(row.get(flag) is True for flag in
                    ("enabled", "care_enabled", "chat_enabled", "reminders_enabled"))
            and row.get("show_preview") is False
            and row.get("quiet_hours_start") == "21:00:00"
            and row.get("quiet_hours_end") == "08:00:00")


def effective(sb, row):
    from backend import push_service as service
    if row.get("max_per_day") != 4 or not row.get("updated_at") or not row.get("user_id"):
        return row
    devices = sb.table("push_devices").select("last_seen_at").eq(
        "user_id", row["user_id"]).eq("bundle_id", service.ALPHA_IOS_TOPIC).eq(
        "is_active", True).eq("last_seen_at", row["updated_at"]).limit(1).execute().data or []
    if any(from_registration(row, device.get("last_seen_at")) for device in devices):
        return {**row, "max_per_day": COUNT}
    return row


def seed_default(sb, uid):
    """Insert-only: neither registration nor a partial PATCH resets a saved lower cap."""
    sb.table("notification_preferences").upsert(
        {"user_id": uid, "max_per_day": COUNT},
        on_conflict="user_id", ignore_duplicates=True,
    ).execute()


def prepare_registration(sb, uid):
    """Retain the old timestamp proof before refreshing the installation."""
    seed_default(sb, uid)
    rows = sb.table("notification_preferences").select("*").eq("user_id", uid).limit(1).execute().data
    if rows and rows[0].get("max_per_day") == 4 and effective(sb, rows[0])["max_per_day"] == COUNT:
        sb.table("notification_preferences").update({"max_per_day": COUNT}).eq(
            "user_id", uid).eq("max_per_day", 4).eq("updated_at", rows[0]["updated_at"]).execute()
