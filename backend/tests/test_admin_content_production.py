"""Offline only: exercise the real PostgREST query builder over a synthetic transport."""
from datetime import datetime, timezone
from zoneinfo import ZoneInfo

import httpx
import pytest
from fastapi import FastAPI, Header, HTTPException
from fastapi.testclient import TestClient
from postgrest import SyncPostgrestClient

from backend import admin_content_production as api

NOW = datetime(2026, 3, 10, 3, tzinfo=timezone.utc)
ZONE = ZoneInfo("America/Chicago")
PATH = "/admin/content-production"
AUTH = {"x-admin-key": "fixture"}
SECRET = "never-show-this@example.invalid"


def client(handler):
    db = SyncPostgrestClient("http://127.0.0.1")
    db.session = httpx.Client(transport=httpx.MockTransport(handler), base_url="http://127.0.0.1")
    return db


def app_for(resolve):
    def admin(x_admin_key: str = Header("")):
        if x_admin_key != AUTH["x-admin-key"]:
            raise HTTPException(403)
    app = FastAPI()
    app.include_router(api.make_router(admin, resolve))
    return app


def sample(*steps, at="2026-03-09T05:01:00Z"):
    return {"created_at": at, "event_count": str(len(steps)), "steps": list(steps)}


def event(stage, outcome="ok", reason="", **details):
    return dict(stage=stage, status=outcome, reason=reason, details=details)


def push(kind, status, opened=False):
    stamp = "2026-03-09T05:01:00Z"
    return dict(kind=kind, status=status, type="follow_up", scheduled_at=stamp,
                opened_at=stamp if opened else None, system_push_opened_at=stamp if opened else None)


def report(tables, seen=None, days=7):
    def fake(req):
        table = req.url.path.strip("/")
        if seen is not None:
            seen[table] = req.url.params
        value = tables.get(table, [])
        if value is None:
            return httpx.Response(503, text=SECRET)
        return httpx.Response(200, json=value)
    return api._report(client(fake), days, ZONE, "testing", NOW)


def test_projection_local_card_day_dst_window_and_notification_event_cohorts():
    seen = {}
    data = report({
        "daily_post_cards": [dict(day="2026-03-09", status="ready"), dict(day="2026-03-08", status="empty")],
        "daily_video_cards": [dict(day="2026-03-09", status="pending")],
        "notification_events": [push("daily_post", "partial", True), push("daily_post", "sent"),
                                push("daily_video", "failed"), push("care", "queued"),
                                push("community_comment", "sent"), push(SECRET, "cancelled")],
        "nuri_turn_traces": [sample(event("核对图位和来源", count=0), at="2026-03-09T04:59:59Z")],
    }, seen)
    assert data["today"] == "2026-03-09" and len(data["daily"]) == 7
    assert seen["daily_post_cards"].get_list("day") == ["gte.2026-03-03", "lte.2026-03-09"]
    assert seen["daily_video_cards"]["select"] == seen["daily_post_cards"]["select"] == "day,status"
    query = seen["nuri_turn_traces"]
    assert query["pipeline"] == "eq.admin_push_v1" and query["pipeline_version"] == "eq.execution_v1"
    assert query.get_list("created_at") == ["gte.2026-03-03T06:00:00+00:00", "lte." + NOW.isoformat()]
    assert query["select"] == "created_at,event_count:facts->>event_count,steps:contributions->steps"
    assert seen["notification_events"]["select"] == "scheduled_at,status,type,kind:data->>kind,idea:data->idea,opened_at,system_push_opened_at"
    assert query["limit"] == "800" and "每日内容预备" in query["facts->>operation"]
    assert seen["notification_events"].get_list("scheduled_at") == query.get_list("created_at")
    assert data["daily"][0]["art"] is None and data["daily"][1]["art"]["images"] == 0
    s = data["summary"]
    assert s["post"]["total"] == 2 and s["post"]["ready"] == s["post"]["empty"] == 1
    assert s["video"]["ready"] == 0 and s["video"]["pending"] == 1
    assert s["push"] == dict(events=6, accepted=3, opened=1, partial=1, cancelled=1, failed=1, pending=1)
    assert data["pushes"][0]["label"] == "图文" and data["pushes"][0]["accepted"] == 2
    assert SECRET not in str(data)


def test_new_and_legacy_writer_no_duplicate_attempts_and_no_inferred_timeout():
    writer = {**event("AI 模型调用", "error", call_site="feed.editorial_writer"), "elapsed_ms": 35008}
    start = event("启动图文写作", "start")
    old = sample(start, writer, event("图文质量检查", "skip", "draft_invalid"),
                 event("图文质量检查", "skip", "insufficient_sources"),
                 event("AI 模型调用", "error", call_site="feed.daily_post_standing_check"),
                 at="2026-03-08T16:00:00Z")
    recent = sample(start, writer, event("写作结果", "timeout"), start, event("写作结果"),
                    event("核对图位和来源", count=3), event("核对图位和来源", count=0),
                    event("提前备稿", kind="post", status="ready"),
                    event("提前备稿", "skip", kind="post", status="empty"),
                    event("提前备稿", "skip", kind="video", result="pending"),
                    event("提前备稿", "error", SECRET, kind="video"),
                    event("图文质量检查", "skip", SECRET), event("核对必需配图", "skip"),
                    *(event("内容检索", "error" if mode == "miss" else "ok", mode=mode)
                      for mode in ("web", "cache", "stale", "budget", "miss")))
    data = report({"nuri_turn_traces": [recent, old]})
    s = data["summary"]
    assert s["writing"] == dict(attempts=3, legacy=1, legacy_errors=1, slow_errors=1)
    assert data["daily"][1]["results"] is None
    assert s["results"] == dict(observed=2, ok=1, timeout=1, error=0, skip=0)
    assert s["art"] == dict(checks=2, images=3, illustrated=1)
    assert s["prep_post"]["ready"] == 1 and s["prep_video"]["errors"] == 1
    assert s["prep_post"]["empty"] == 1 and s["prep_video"]["pending"] == 1
    assert s["search"] == dict(web=1, cache=1, stale=1, budget=1, miss=1, errors=1,
                               web_empty=0, offline_miss=0, unknown_miss=1)
    assert SECRET not in str(data)
    labels = {item["label"] for item in data["issues"]}
    assert {"旧版写作调用异常", "未形成有效稿件", "来源不足", "写作超时", "缺少有效配图"} <= labels


def test_search_miss_evidence_and_idea_presence_never_exposes_topic():
    trace = sample(event("内容检索", "error", mode="web"), event("内容检索", "skip", mode="miss", external=True),
                   event("内容检索", "skip", mode="miss", external=False), event("内容检索", "skip", mode="miss"))
    care = push("care", "sent")
    data = report({"nuri_turn_traces": [trace], "notification_events": [
        care, {**care, "idea": None}, {**care, "idea": SECRET}]})
    q = data["summary"]["search"]
    assert q["web"] == 2 and q["miss"] == 3 and q["errors"] == 1
    assert q["unknown_miss"] == q["offline_miss"] == q["web_empty"] == 1
    assert {p["label"] for p in data["pushes"]} == {"关怀来源未知", "AI关怀", "预设话题提示"}
    assert SECRET not in str(data)


def test_filtered_push_paging_exceeds_four_days_and_stops_at_budget():
    offsets = []
    def handler(req):
        if req.url.path != "/nuri_turn_traces":
            return httpx.Response(200, json=[])
        offsets.append(int(req.url.params["offset"]))
        return httpx.Response(200, json=[sample()] * 800)
    result = api._report(client(handler), 14, ZONE, "testing", NOW)
    assert offsets == list(range(0, 19200, 800))
    assert result["coverage"]["trace"] == {"state": "truncated", "rows": 19200}


def test_missing_markers_unavailable_table_invalid_rows_and_trace_gaps_stay_unknown():
    broken = sample(event("核对图位和来源", count=True))
    broken["event_count"] = "40"
    data = report({"daily_video_cards": None, "notification_events": [{}], "nuri_turn_traces": [broken]})
    assert data["coverage"]["video"] == {"state": "unavailable", "rows": None}
    assert data["coverage"]["trace"]["state"] == data["coverage"]["push"]["state"] == "partial"
    assert data["summary"]["post"]["total"] == 0
    for key in ("video", "push", "results", "art", "search", "writing", "prep_video"):
        assert data["summary"][key] is None
    assert SECRET not in str(data)


def test_bounded_pages_report_truncation_without_prior_day_zeroes(monkeypatch):
    monkeypatch.setattr(api, "_MAX_PAGES", 2)
    offsets = []
    def fake(req):
        if req.url.path == "/daily_post_cards":
            offsets.append(int(req.url.params["offset"]))
            return httpx.Response(200, json=[dict(day="2026-03-09", status="ready")] * int(req.url.params["limit"]))
        return httpx.Response(200, json=[])
    data = api._report(client(fake), 14, ZONE, "user", NOW)
    assert offsets == [0, 1000]
    assert data["coverage"]["post"] == {"state": "truncated", "rows": 2000}
    assert data["daily"][1]["post"] is None and data["summary"]["post"]["ready"] == 2000


def test_auth_scope_and_headers_no_retry_or_raw_errors():
    called = []
    def resolve(source):
        called.append(source)
        if source == "testing":
            raise RuntimeError(SECRET)
        return client(lambda _: httpx.Response(200, json=[]))
    with TestClient(app_for(resolve)) as c:
        assert c.get(PATH).status_code == 403
        c.headers.update(AUTH)
        for query in ("days=2", "days=15", "tz=Bad/Zone", "tz=../UTC"):
            assert c.get(PATH + "?" + query).status_code == 422
        assert c.get(PATH, headers={"X-Nuri-Dashboard-Source": "unknown"}).status_code == 422
        assert c.get(PATH, headers={"X-Admin-Source": "user", "X-Nuri-Dashboard-Source": "testing"}).status_code == 400
        assert called == []
        for header in ("X-Nuri-Dashboard-Source", "X-Admin-Source"):
            denied = c.get(PATH, headers={header: "testing"})
            assert denied.status_code == 503 and SECRET not in denied.text
        assert called == ["testing", "testing"]
        response = c.get(PATH + "?days=1&tz=UTC", headers={"X-Nuri-Dashboard-Source": "user"})
        assert response.status_code == 200 and response.json()["source"] == "user"
        assert "no-store" in response.headers["cache-control"]
        assert len(response.json()["daily"]) == 1 and response.json()["summary"]["search"] is None
        assert c.get(PATH).json()["source"] is None and called[-2:] == ["user", None]


@pytest.mark.parametrize("status", [403, 503])
def test_scoped_store_rejection(status):
    def resolve(source):
        assert source == "testing"
        raise HTTPException(status)
    with TestClient(app_for(resolve)) as c:
        assert c.get(PATH, headers={**AUTH, "X-Nuri-Dashboard-Source": "testing"}).status_code == status
