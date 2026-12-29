"""Single-owner Alpha diagnostics. The existing authenticated five-minute tick is the only entry."""
import asyncio
import json
import logging
from datetime import datetime, timezone

from backend import execution_trace as xt, push_service as service, runtime
from backend.feed import daily_post, daily_video, five_daily as daily, push_policy
from backend.nuri_core import care_notifications as care

KEY = "nuri_alpha_trial_20261229"
VERSION = "alpha-trial-1229"
DAY = int(datetime(2026, 12, 29, tzinfo=timezone.utc).timestamp())
STEP, TOTAL = 300, 6
log = logging.getLogger(__name__)


def _setting(sb):
    rows = sb.table("app_settings").select("value").eq("key", KEY).limit(1).execute().data
    return rows[0]["value"] if rows else ""


def _cas(sb, raw, new):
    return sb.table("app_settings").update({"value": new, "updated_at": service._iso(service._now())}).eq(
        "key", KEY).eq("value", raw).execute().data


def _reserve(sb, now):
    raw = _setting(sb)
    if not raw:
        return
    cfg = json.loads(raw)
    start, last = cfg["start"], cfg["last"]
    if (cfg.get("expired") or type(start) is not int or type(last) is not int
            or not DAY + 15*3600 <= start <= DAY + 21*3600 or start % STEP):
        return
    index, lag = divmod(int(now.timestamp()) - start, STEP)
    if index >= TOTAL:
        _cas(sb, raw, json.dumps(dict(start=start, last=last, expired=True)))
        return
    if last < -1 or index <= last or lag > 75 or not cfg.get("uid") or not cfg.get("device"):
        return
    claim = json.dumps(dict(cfg, last=index))
    if _cas(sb, raw, claim):
        return cfg, index, claim


def _target(sb, cfg, claim):
    uid = cfg["uid"]
    if _setting(sb) != claim:
        return
    user = sb.table("users").select("id,email_verified_at,daily_push").eq("id", uid).eq(
        "email", service.DEFAULT_TEST_EMAILS.split(",")[0]).execute().data
    if len(user) != 1 or not user[0]["email_verified_at"] or user[0]["daily_push"] is not True:
        return
    prefs = sb.table("notification_preferences").select("*").eq("user_id", uid).execute().data
    if not prefs or not daily.eligible(prefs[0]) or prefs[0].get("max_per_day") != 5:
        return
    if service.in_quiet_hours(prefs[0], service._now()):
        return
    devices = sb.table("push_devices").select("id,apns_token,apns_environment,bundle_id").eq(
        "user_id", uid).eq("id", cfg["device"]).eq("platform", "ios").eq(
        "bundle_id", service.ALPHA_IOS_TOPIC).eq("apns_environment", "production").eq(
        "is_active", True).in_("permission_status", ["authorized", "provisional"]).execute().data
    if len(devices) == 1 and devices[0].get("apns_token"):
        return prefs[0], devices[0]


async def _primary(sb, uid, prefs, privacy, index, now):
    zone = prefs["time_zone"]
    day = now.astimezone(service._zone(prefs)).date().isoformat()
    if index % 3 == 2:
        return await service._generate_care_event_impl(sb, uid, now=now, scheduled_at=now, compose_only=True)
    post = index % 3 == 0
    get = daily_post.get_daily_post if post else daily_video.get_daily_video
    result = await get(uid, zone, now=now, retry_empty=True,
                       locale=daily.locales.normalize_preferred_locale(privacy.get("language")))
    card = result.get("card") or {}
    ready = (result.get("state") == "ready" and result.get("day") == day
             and card.get("id") and card.get("headline" if post else "video_id"))
    xt.emit("当日卡片回读", "ok" if ready else "skip", result=result.get("state"), same_day=result.get("day") == day)
    if not ready:
        return
    if post:
        return service._event_row(uid, care.KIND_DAILY_POST, *care.post_message(card), day, now,
                                  care.post_intro(card), {"daily_post_id": card["id"]})
    return service._event_row(uid, care.KIND_DAILY_VIDEO, *care.video_message(card), day, now,
                              card.get("intro") or "", {"daily_video_id": card["id"]})


async def _pick(sb, uid, prefs, privacy, index, now):
    rows = await asyncio.to_thread(daily.latest, sb, uid, now)
    xt.emit("读取近期推送", "ok", count=len(rows))
    kind = ("daily_post", "daily_video", "care")[index % 3]
    xt.emit("候选生产", "start", kind=kind)
    item = None
    try:
        item = await asyncio.wait_for(_primary(sb, uid, prefs, privacy, index, now), 180)
    except asyncio.TimeoutError:
        xt.emit("候选生产", "timeout", reason="deadline_exceeded")
    except Exception as exc:
        xt.emit("候选生产", "error", error=type(exc).__name__)
    else:
        xt.emit("候选生产", "ok" if item else "skip", kind=kind)
    if item and daily.content_conflict(item, rows, now):
        xt.emit("近期内容去重", "skip", reason="duplicate")
        item = None
    if not item:
        xt.emit("备选话题", "start")
        item = await daily.idea(uid, now.astimezone(service._zone(prefs)), now, privacy, daily.previous(rows, now), rows)
        xt.emit("备选话题", "fallback" if item else "skip", reason="preset" if item else "no_match")
    return item


async def _send(sb, event, cfg, claim, deadline):
    uid, eid, data = cfg["uid"], event["id"], event["data"]
    now = service._now()
    privacy = await daily.privacy_for(uid)
    rows = await asyncio.to_thread(daily.latest, sb, uid, now)
    day = data["local_day"]
    ok = privacy and not daily.content_conflict(event, rows, now)
    if ok:
        check = (daily.current_idea(uid, data, event, datetime.fromisoformat(day).date(), now, privacy)
                 if data.get("idea") else push_policy.queued_allowed(
                     sb, uid, data, event, datetime.fromisoformat(day).date(), now))
        ok = await check
    xt.emit("投递前授权与内容复核", "ok" if ok else "skip", kind=data["kind"])
    target = await asyncio.to_thread(_target, sb, cfg, claim) if ok else None
    now = service._now()
    if (not target or not runtime.alpha_features_available() or now.timestamp() >= deadline - 12
            or now.timestamp() < deadline - STEP or event["user_id"] != uid or event["status"] != "processing"
            or now.astimezone(service._zone(target[0])).date().isoformat() != day):
        await service._finish(sb, eid, "cancelled", "push_context_changed")
        return
    device = target[1]
    xt.emit("设备与时限复核", "ok", count=1, platform="ios")
    xt.emit("服务商请求", "start", provider="apns", attempt=1)
    try:
        result = await asyncio.wait_for(service._SENDERS["ios"].send_alert(
            device_token=device["apns_token"], environment=device["apns_environment"],
            title=event["title"], body=event["body"], notification_id=eid, notification_type=event["type"],
            route=care.route_for(eid), data={k: data[k] for k in ("kind", "daily_post_id", "daily_video_id") if k in data},
            thread_id=event["thread_id"], collapse_id=event["collapse_id"], topic=device["bundle_id"],
            expiration_epoch=0), 10)
    except Exception as exc:
        xt.emit("服务商请求", "error", reason="unknown_no_retry", error=type(exc).__name__)
        await service._finish(sb, eid, "failed", "unknown_no_retry")
        return
    xt.emit("服务商请求", "ok" if result.accepted else "error", http_status=result.http_status,
            elapsed_ms=result.latency_ms, reason="accepted" if result.accepted else "rejected")
    await asyncio.to_thread(lambda: sb.table("notification_deliveries").upsert({
        "event_id": eid, "device_id": device["id"], "attempt": 1, "latency_ms": result.latency_ms,
        "apns_id": result.apns_id or None if result.accepted else None, "http_status": result.http_status,
        "status": "accepted" if result.accepted else "rejected", "error_reason": result.reason,
        "sent_at": service._iso(service._now()) if result.accepted else None,
    }, on_conflict="event_id,device_id").execute())
    xt.emit("写入投递凭证", "ok")
    await service._finish(sb, eid, "sent" if result.accepted else "failed",
                          "" if result.accepted else "all_devices_rejected")


async def _round(sb, cfg, index, claim, now):
    uid = cfg["uid"]
    deadline = cfg["start"] + STEP * (index + 1)
    xt.emit("限时推送测试", "ok", round=index+1, total=TOTAL, interval_s=STEP)
    target = await asyncio.to_thread(_target, sb, cfg, claim)
    privacy = await daily.privacy_for(uid) if target else None
    if not privacy:
        xt.emit("账号设备与授权", "skip", reason="not_eligible")
        xt.finish("skipped", "账号设备或授权不符")
        return
    xt.emit("账号设备与授权", "ok", platform="ios", count=1)
    prefs = target[0]
    item = await _pick(sb, uid, prefs, privacy, index, now)
    if not item or item.get("user_id") != uid or service._now().timestamp() >= deadline - 20:
        xt.emit("选择内容", "skip", reason="no_eligible_content" if not item else "guard")
        xt.finish("skipped", "无可投递内容或已超时")
        return
    day = now.astimezone(service._zone(prefs)).date().isoformat()
    item.update(status="processing", collapse_id=f"{VERSION}-{index}",
                expires_at=service._iso(datetime.fromtimestamp(deadline, timezone.utc)),
                dedupe_key=care.dedupe_key(uid, VERSION, str(index)))
    item["data"].update(cadence=VERSION, slot=index, local_day=day)
    xt.emit("选择内容", "ok", kind=item["data"]["kind"], preset=bool(item["data"].get("idea")))
    event = await service._queue(sb, item)
    if event:
        await _send(sb, event, cfg, claim, deadline)


async def tick(sb, now):
    if not runtime.alpha_features_available() or not DAY <= now.timestamp() < DAY + 86400:
        return
    try:
        reservation = await asyncio.to_thread(_reserve, sb, now)
        if not reservation:
            return
        cfg, index, claim = reservation
        async with xt.run("push", "限时推送测试", uid=cfg["uid"]):
            await asyncio.wait_for(_round(sb, cfg, index, claim, now), 245)
    except Exception as exc:
        log.warning("alpha_diagnostic_no_retry %s", type(exc).__name__)
