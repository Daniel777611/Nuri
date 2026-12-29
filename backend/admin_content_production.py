"""Read-only content production aggregates. No user, body, URL or free-text fields leave this module."""
from __future__ import annotations

from collections import Counter, defaultdict
from datetime import datetime, time, timezone, timedelta
from typing import Literal, Optional
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

import anyio
from fastapi import APIRouter, Depends, Header, HTTPException, Query, Request
from fastapi.responses import JSONResponse

_HEADERS = {"Cache-Control": "private, no-store", "Vary": "x-admin-key, X-Nuri-Dashboard-Source, X-Admin-Source"}
# PostgREST JSON paths keep notification payloads, actor hashes, card bodies and prompts out of the projection.
_SOURCES = {
    "post": ("daily_post_cards", "day,status", "day", 1000),
    "video": ("daily_video_cards", "day,status", "day", 1000),
    "trace": ("nuri_turn_traces", "created_at,event_count:facts->>event_count,steps:contributions->steps",
              "created_at", 800),
    "push": ("notification_events", "scheduled_at,status,type,kind:data->>kind,idea:data->idea,opened_at,system_push_opened_at",
             "scheduled_at", 1000),
}
_MAX_PAGES = 4
_TRACE_PAGES = 24
_OPERATIONS = ("每日五时段选材", "每日内容预备", "生成文章通知", "生成视频通知",
               "请求每日图文", "请求每日视频", "生成个性化推荐", "生成推荐卡片", "准备推荐资料")
_PUSH = {
    "daily_post": "图文", "daily_video": "视频", "care": "关怀", "local_activity": "附近活动",
    "nearby_activity": "附近活动", "community": "社区", "learning_card": "知识卡片",
    "reminder": "提醒", "chat": "对话", "task": "任务", "system": "系统", "follow_up": "跟进",
}
_QUALITY = {
    "draft_invalid": "未形成有效稿件", "insufficient_sources": "来源不足", "repeat_copy": "与历史稿重复",
    "repeat_paragraph": "段落重复", "repeat_sentence": "语句重复", "short_read_shape": "短文结构不合格",
    "long_read_shape": "长文结构不合格", "step_capacity": "步骤超过配图上限",
}
_CARD = ("total", "ready", "empty", "pending", "failed")
_PUSH_KEYS = ("events", "accepted", "partial", "opened", "failed", "cancelled", "pending")
_PREP = ("attempts", "ready", "empty", "pending", "skipped", "errors", "other")
_GROUPS = {
    "post": _CARD, "video": _CARD, "push": _PUSH_KEYS,
    "writing": ("attempts", "legacy", "legacy_errors", "slow_errors"),
    "results": ("observed", "ok", "timeout", "error", "skip"),
    "art": ("checks", "illustrated", "images"),
    "search": ("web", "cache", "stale", "budget", "miss", "web_empty", "offline_miss", "unknown_miss", "errors"),
    "prep_post": _PREP, "prep_video": _PREP,
}


def _local(value, zone):
    dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if dt.tzinfo is None:
        raise ValueError
    return dt.astimezone(zone).date().isoformat()


def _pages(name):
    return _TRACE_PAGES if name == "trace" else _MAX_PAGES


def _rows(db, name, first, end):
    table, fields, stamp, size = _SOURCES[name]
    for page in range(_pages(name)):
        q = db.table(table).select(fields)
        if name == "trace":
            q = (q.eq("pipeline", "admin_push_v1").eq("pipeline_version", "execution_v1")
                 .in_("facts->>operation", _OPERATIONS))
        # Within a card day/status tie all projected values are identical.
        q = q.gte(stamp, first).lte(stamp, end).order(stamp, desc=True)
        q = q.order("status") if stamp == "day" else q.order("id", desc=True)
        rows = q.range(page * size, (page + 1) * size - 1).execute().data
        if not isinstance(rows, list):
            raise ValueError
        yield from rows[:size]
        if len(rows) < size:
            return


def _push(row, dest, categories):
    kind, state = row.get("kind"), row.get("status")
    if state not in ("sent", "partial", "failed", "cancelled", "queued", "processing"):
        raise ValueError
    opened = row["opened_at"] or row["system_push_opened_at"]
    if opened:
        _local(opened, timezone.utc)
    label = "社区" if isinstance(kind, str) and kind.startswith("community_") else (
        _PUSH.get(kind) or _PUSH.get(row.get("type"), "其他"))
    if kind == "care":
        label = ("关怀来源未知" if "idea" not in row else
                 "预设话题提示" if row["idea"] else "AI关怀")
    # One scheduled event can have multiple devices, retries and both kinds of open.
    counts = dict(events=1, accepted=int(state in ("sent", "partial")), partial=int(state == "partial"),
                  opened=int(bool(opened)), failed=int(state == "failed"), cancelled=int(state == "cancelled"),
                  pending=int(state in ("queued", "processing")))
    dest["push"].update(counts)
    categories[label].update(counts)


def _trace(row, dest, issues):
    steps = row["steps"]
    if not isinstance(steps, list):
        raise ValueError
    incomplete = len(steps) != int(row["event_count"])
    starts = calls = errors = slow = results = 0
    for step in steps[:160]:
        if not isinstance(step, dict) or not isinstance(step.get("details", {}), dict):
            incomplete = True
            continue
        stage, status, info = step.get("stage"), step.get("status"), step.get("details", {})
        reason = step.get("reason")
        if stage == "启动图文写作" and status == "start":
            starts += 1
        elif stage == "AI 模型调用" and info.get("call_site") == "feed.editorial_writer":
            calls += 1
            if status == "error":
                errors += 1
                ms = step.get("elapsed_ms")
                slow += int(type(ms) is int and ms >= 35000)
        elif stage == "写作结果" and status in ("ok", "timeout", "error", "skip"):
            results += 1
            dest["results"]["observed"] += 1
            dest["results"][status] += 1
            if status != "ok":
                label = {"timeout": "写作超时", "error": "写作异常", "skip": "写作跳过"}[status]
                if reason == "invalid_structure":
                    label = "写作结构不合格"
                elif reason == "input_rejected":
                    label = "写作输入不合格"
                issues[label] += 1
        elif stage == "图文质量检查" and status in ("skip", "error"):
            issues[_QUALITY.get(reason, "其他质量检查未通过")] += 1
        elif stage == "核对必需配图" and status in ("skip", "error"):
            issues["缺少有效配图"] += 1
        elif stage == "核对图位和来源" and status == "ok":
            count = info.get("count")
            if type(count) is not int or not 0 <= count <= 100:
                incomplete = True
                continue
            dest["art"].update(checks=1, illustrated=int(count > 0), images=count)
        elif stage == "内容检索":
            mode = info.get("mode")
            if mode in ("web", "cache", "stale", "budget", "miss"):
                dest["search"][mode] += 1
                if mode == "miss":
                    if info.get("external") is True:
                        dest["search"].update(web=1, web_empty=1)
                    elif info.get("external") is False:
                        dest["search"]["offline_miss"] += 1
                    else:
                        dest["search"]["unknown_miss"] += 1
            else:
                incomplete = True
            if status == "error":
                dest["search"]["errors"] += 1
                issues["检索异常"] += 1
            elif mode in ("budget", "miss"):
                issues["检索预算不足" if mode == "budget" else "检索未命中"] += 1
        elif stage == "提前备稿":
            kind, state = info.get("kind"), info.get("status") or info.get("result")
            if kind not in ("post", "video") or status not in ("ok", "skip", "error"):
                incomplete = True
                continue
            if status == "error" or state == "failed":
                field = "errors"
                issues["图文备稿异常" if kind == "post" else "视频备稿异常"] += 1
            elif state in ("pending", "empty") or (status == "ok" and state == "ready"):
                field = state
            else:
                field = "skipped" if status == "skip" else "other"
            prep = dest["prep_" + kind]
            prep["attempts"] += 1
            prep[field] += 1
        elif stage in ("文章候选", "视频候选", "图文编排") and reason in ("source_unavailable", "no_candidate"):
            issues[stage + ("来源不可用" if reason == "source_unavailable" else "无候选")] += 1
        elif stage == "视频有效性复检" and status == "skip":
            issues["视频未确认可播放"] += 1
    # Three markers can refer to one attempt. A retry inside the same trace still counts.
    attempts = max(starts, calls, results)
    if attempts:
        dest["writing"].update(attempts=attempts, legacy=attempts-results)
        if not results:
            dest["writing"].update(legacy_errors=errors, slow_errors=slow)
            issues["旧版写作调用异常"] += errors
    return incomplete or len(steps) > 160


def _counts(values, keys):
    return {key: values[key] for key in keys}


def _report(db, days, zone, source, now):
    today = now.astimezone(zone).date()
    dates = [(today - timedelta(days=i)).isoformat() for i in range(days)]
    start = datetime.combine(today - timedelta(days=days-1), time.min, zone).astimezone(timezone.utc)
    daily = {day: defaultdict(Counter) for day in dates}
    coverage, issues, categories = {}, Counter(), defaultdict(Counter)
    for name, (_, _, stamp, size) in _SOURCES.items():
        first, end = ((dates[-1], dates[0]) if stamp == "day" else (start.isoformat(), now.isoformat()))
        count, state = 0, "complete"
        try:
            for row in _rows(db, name, first, end):
                count += 1
                try:
                    day = row[stamp] if stamp == "day" else _local(row[stamp], zone)
                    dest = daily[day]
                    if name == "trace":
                        if _trace(row, dest, issues):
                            state = "partial"
                    elif name == "push":
                        _push(row, dest, categories)
                    elif row["status"] in _CARD[1:]:
                        dest[name]["total"] += 1
                        dest[name][row["status"]] += 1
                    else:
                        state = "partial"
                except (KeyError, ValueError, AttributeError, TypeError, OverflowError):
                    state = "partial"
        except Exception:
            # No retry via the primary DB. Preserve only rows already read from this source.
            state = "partial" if count else "unavailable"
        if count >= size * _pages(name):
            state = "truncated"
        coverage[name] = {"state": state, "rows": count if state != "unavailable" else None}

    def metrics(bucket):
        # Empty complete card / event tables are observed zeroes. Missing trace markers are unknown.
        return {key: _counts(bucket[key], fields)
                if bucket.get(key) or coverage.get(key, {}).get("state") == "complete" else None
                for key, fields in _GROUPS.items()}

    total = defaultdict(Counter)
    for bucket in daily.values():
        for key, counts in bucket.items():
            total[key].update(counts)
    return {
        "days": days, "tz": zone.key, "source": source, "as_of": now.isoformat(), "today": dates[0],
        "coverage": coverage, "summary": metrics(total),
        "daily": [{"day": day, **metrics(bucket)} for day, bucket in daily.items()],
        "pushes": [{"label": label, **_counts(counts, _PUSH_KEYS)}
                   for label, counts in sorted(categories.items(), key=lambda p: -p[1]["events"])],
        "issues": [{"label": label, "count": count} for label, count in issues.most_common() if count],
    }


Source = Literal["user", "testing"]


def make_router(admin, resolve):
    router = APIRouter(prefix="/admin", dependencies=[Depends(admin)])

    @router.get("/content-production")
    async def production(request: Request, days: int = 7, tz: str = Query("America/Los_Angeles", min_length=1, max_length=128),
                         source: Optional[Source] = Header(None, alias="X-Nuri-Dashboard-Source"),
                         alternate: Optional[Source] = Header(None, alias="X-Admin-Source")):
        if days not in (1, 7, 14):
            raise HTTPException(422, "Invalid window")
        if ((alternate and source and alternate != source) or any(
                len(request.headers.getlist(h)) > 1 for h in ("X-Nuri-Dashboard-Source", "X-Admin-Source"))):
            raise HTTPException(400, "Ambiguous source")
        source = source or alternate
        try:
            zone = ZoneInfo(tz)
        except (ZoneInfoNotFoundError, ValueError):
            raise HTTPException(422, "Invalid timezone") from None
        try:
            db = resolve(source)
            if db is None:
                raise RuntimeError
            data = await anyio.to_thread.run_sync(_report, db, days, zone, source, datetime.now(timezone.utc))
            if all(c["state"] == "unavailable" for c in data["coverage"].values()):
                raise RuntimeError
        except HTTPException:
            raise
        except Exception:
            raise HTTPException(503, "Production metrics unavailable") from None
        return JSONResponse(data, headers=_HEADERS)

    return router
