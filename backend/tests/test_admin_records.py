"""No live services: exercise the production generation key and REST projections."""
from uuid import uuid5, NAMESPACE_URL

import httpx
import pytest
from fastapi import FastAPI, Header, HTTPException
from fastapi.testclient import TestClient
from postgrest import SyncPostgrestClient

from backend import admin_execution_traces as admin, execution_trace as xt, main
from backend.admin_push_reader import read_content

STAMP = "2026-12-26T02:00:00+00:00"
UID = "user-a"
SID = "session-a"


def answer(sid, mid):
    result = main._ai_message_id(sid, mid)
    assert result == str(uuid5(NAMESPACE_URL, f"nuri:ai-reply:{sid}:{mid}"))
    return result


def event(**more):
    return dict(id="n1", user_id=UID, scheduled_at=STAMP, status="sent", opened_at=STAMP,
                open_source="system_push", system_push_opened_at=STAMP, **more)


def rest(fn):
    def read(req):
        assert req.method == "GET"
        return httpx.Response(200, json=fn(req.url.path[1:], req.url.params))
    db = SyncPostgrestClient("http://127.0.0.1")
    db.session = httpx.Client(transport=httpx.MockTransport(read), base_url="http://127.0.0.1")
    return db


@pytest.fixture
def traces(monkeypatch):
    monkeypatch.setattr(xt.runtime, "SUPABASE_KEY", "fixture")
    monkeypatch.setattr(xt.runtime, "admin_dashboard_sources", lambda: ("user", ["user", "testing"]))
    calls = []
    rows = []
    def history(table, p):
        calls.append((table, p))
        if table == "chat_sessions":
            return [{"id": SID, "user_id": UID}]
        if table == "chat_messages":
            assert p["session_id"] == "eq." + SID and "text" not in p["select"]
            if "role" in p:
                assert p["role"] == "eq.user"
                start = 250 if p.get("id") == "lt.q249" else 0
                return [{"id": f"q{i}", "session_id": SID, "role": "user"} for i in range(start, min(251, start+250))]
            return [{"id": p["id"][3:], "session_id": SID, "role": "user" if p["id"][3:].startswith("q") else "ai",
                     "created_at": STAMP}]
        if table == "notification_events":
            return [event()]
        if table == "notification_deliveries":
            assert p["event_id"] == "eq.n1"
            return [{"event_id": "n1", "status": "accepted", "sent_at": STAMP}]
        assert table == "nuri_turn_traces" and p["pipeline_version"] == "eq.execution_v1"
        assert p["limit"] == "21" and p["order"] == "created_at.desc,id.desc"
        return rows

    def auth(x_admin_key: str = Header("")):
        if x_admin_key != "local":
            raise HTTPException(403)
    db = rest(history)
    app = FastAPI()
    app.include_router(admin.make_router(auth, lambda source: db, answer))
    with TestClient(app, headers={"x-admin-key": "local"}) as client:
        yield client, calls, rows


def run(kind, rid):
    tr = xt._Trace(kind, "测试")
    tr.actor, tr.link = xt._ref("u-", UID), xt._ref("r-", rid)
    row = tr.snapshot(True)[1]
    row["facts"]["secret"] = "not-public"
    return row


def test_individual_reply_across_pages(traces):
    client, calls, rows = traces
    url = "/admin/execution-traces/record"
    params = dict(kind="chat", user_id=UID, record_id=answer(SID, "q250"), session_id=SID)
    assert client.get(url, params=params, headers={"x-admin-key": "bad"}).status_code == 403
    assert client.get(url, params={**params, "session_id": "wrong"}).status_code == 404
    assert client.get(url, params={**params, "user_id": "other"}).status_code == 404
    assert not any(t == xt.TABLE for t, _ in calls)
    rows.append(run("chat", "q250"))
    res = client.get(url, params=params)
    assert res.status_code == 200 and "no-store" in res.headers["cache-control"]
    assert "not-public" not in res.text
    assert res.json()["items"][0]["id"] == rows[0]["id"]
    assert calls[-1][1]["facts->>link"] == "eq." + xt._ref("r-", "q250")
    assert calls[-1][1]["facts->>actor"] == "eq." + xt._ref("u-", UID)
    # Even if a storage adapter were to ignore a filter, never return another answer.
    assert client.get(url, params={**params, "record_id": answer(SID,"q0")}).status_code == 503
    old = client.get(url, params={**params, "record_id": "legacy"}).json()
    assert not old["items"] and old["history_events"][0]["label"] == "回复已保存"
    assert calls[-1][0] == "chat_messages"
    res = client.get(url, params={**params, "record_id": "q250"}, headers={"X-Nuri-Dashboard-Source":"testing"})
    assert res.status_code == 200 and calls[-1][1]["facts->>actor"] == "eq.uid:" + UID
    assert calls[-1][1]["facts->>link"] == "eq.rid:q250"


def test_notification_attempts(traces):
    client, calls, rows = traces
    url = "/admin/execution-traces/record?kind=push&record_id=n1&user_id="
    assert client.get(url + "other").status_code == 404
    rows.extend([run("push","n1"), run("push","n1")])
    data = client.get(url + UID).json()
    assert len(data["items"]) == 2
    assert calls[-1][1]["pipeline"] == "eq.admin_push_v1"
    assert [e["label"] for e in data["history_events"]] == ["计划发送","服务商受理","系统通知"]
    rows.clear()
    assert client.get(url + UID).json()["items"] == []


@pytest.mark.parametrize("video", [False, True])
def test_only_the_saved_card(video):
    url = "https://www.youtube.com/watch?v=abc12345678" if video else "https://www.example.org/post"
    raw = {"source_url": url, "video_id": "abc12345678", "title": "Original", "summary":"Guide",
           "content_version": "v1", "description":"hidden", "query":"hidden", "concern":"hidden"}
    item = {"id":"c1", "user_id":UID, "status":"ready", "card":raw, "source_url":url,
            "created_at": STAMP, "updated_at":STAMP}
    data = {"daily_video_id" if video else "daily_post_id":"c1", "content_version":"v1"}
    def history(table,p):
        assert p["user_id"] == "eq.user-a" and p["limit"] == "1"
        if table == "notification_events":
            assert p["id"] == "eq.n1"
            return [event(data=data, title="Notice", body="Short", full_content="Full")]
        assert table == ("daily_video_cards" if video else "daily_post_cards")
        assert p["id"] == "eq.c1"
        return [item]
    def get():
        return read_content(rest(history), UID, "n1")
    view = get()
    assert view["view"] == "linked_card" and view["card"]["title"] == "Original" and "hidden" not in str(view)
    item["user_id"] = "user-b"
    assert get()["view"] == "notice_only"
    item["user_id"] = UID
    raw["content_version"] = "v2"
    assert get()["card"] is None
    data.pop("content_version")
    item["updated_at"] = "2026-12-28T03:00:00Z"
    assert get()["card"] is None
    item["updated_at"] = STAMP
    raw["source_status"] = "removed"
    assert get()["card"] is None
    data.clear()
    data["kind"] = "care"
    assert get()["content"] == "Full" and get()["view"] == "notification"


@pytest.mark.parametrize("source", ["user", "testing"])
def test_real_routes(monkeypatch, source):
    def history(table, p):
        assert table == "notification_events"
        assert p["id"] == "eq.n1" and p["user_id"] == "eq.user-a"
        return [event(data={"kind":"care"}, title="Notice", full_content="Saved", body="Body")]
    db = rest(history)
    monkeypatch.setattr(main, "ADMIN_KEY", "fixture")
    monkeypatch.setattr(xt.runtime, "admin_dashboard_sources", lambda: ("user", ["user", "testing"]))
    monkeypatch.setattr(xt.runtime, "get_supabase", lambda: db if source == "user" else None)
    monkeypatch.setattr(xt.runtime, "get_admin_testing_supabase", lambda: db if source == "testing" else None)
    with TestClient(main.app) as client:
        p = dict(user_id=UID,record_id="n1")
        url = "/admin/usage/push-content"
        for path in [url, "/admin/execution-traces/record?kind=push"]:
            denied = client.get(path, params=p)
            assert denied.status_code == 403 and "no-store" in denied.headers["cache-control"]
        res = client.get(url, params=p, headers={"x-admin-key":"fixture", "X-Nuri-Dashboard-Source":source})
        assert res.status_code == 200 and res.json()["content"] == "Saved"
        assert "no-store" in res.headers["cache-control"]
