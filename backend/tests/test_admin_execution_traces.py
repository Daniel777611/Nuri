import asyncio
import json

import httpx
import pytest
from fastapi import FastAPI, Header, HTTPException
from fastapi.testclient import TestClient
from postgrest import SyncPostgrestClient

from backend import admin_execution_traces as admin, execution_trace as xt, llm_usage


@pytest.fixture
def capture(monkeypatch):
    rows = {}
    monkeypatch.setattr(xt, "_enabled", True)
    monkeypatch.setattr(xt.runtime, "SUPABASE_KEY", "test-key")
    def save(self, rev, row):
        rows[row["id"]] = row
    monkeypatch.setattr(xt._Trace, "save", save)
    return rows


def test_concurrent_chat_model_and_delivery_are_scoped(capture):
    async def one(uid):
        async with xt.run("chat", "问答", uid):
            xt.emit("家庭资料", "ok", count=4, text="private raw data", token="SECRET",
                    prompt="secret", source="https://invalid.test")
            await asyncio.sleep(0)
            llm_usage.record("chat.reply", "gpt-5-mini", duration_ms=123, error="raw prompt")
            async with xt.run("push", "派发", uid):
                xt.link("synthetic-id")
                xt.emit("发送", "skip", reason="quiet_hours")
                xt.finish("skipped", "已跳过")
            xt.emit("记忆更新", "timeout", error="TimeoutError")
            xt.finish("ok", "回答完成")
    async def run_all():
        await asyncio.gather(one("user-A"), one("user-B"))
    asyncio.run(run_all())
    assert len(capture) == 4
    assert len({r["facts"]["actor"] for r in capture.values()}) == 2
    assert not any(s in json.dumps(capture) for s in ("private", "SECRET", "invalid.test", "prompt", "user-A", "synthetic-id"))
    for row in capture.values():
        kind = "chat" if row["pipeline"] == xt.PIPELINES["chat"] else "push"
        detail = admin._format(row, kind, True)
        if kind == "chat":
            assert detail["status"] == "partial"
            assert detail["events"][2]["details"]["model"] == "gpt-5-mini"
            assert detail["events"][2]["elapsed_ms"] == 123
            assert detail["events"][-1]["status"] == "timeout"
        else:
            assert detail["status"] == "skipped" and detail["link"].startswith("r-")
    assert xt._current.get() is None


def test_sse_after_body_and_exception(capture):
    async def app(scope, receive, send):
        xt.actor("test")
        await send({"type":"http.response.start", "status":200})
        await send({"type":"http.response.body", "body":b"done"})
        xt.emit("记忆写回", "ok")
        if scope["path"].endswith("stream"):
            raise RuntimeError("hidden text")
    async def sink(msg):
        pass
    async def call(path):
        await xt.TraceMiddleware(app)({"type":"http", "method":"POST", "path":path}, None, sink)
    with pytest.raises(RuntimeError):
        asyncio.run(call("/api/chat/sessions/id/messages/stream"))
    asyncio.run(call("/api/chat/sessions/id/messages"))
    asyncio.run(call("/api/chat/push-branches/abc/messages/stream/ignore"))
    assert len(capture) == 2
    a, b = capture.values()
    assert "hidden text" not in str(a)
    assert a["facts"]["status"] == "error"
    assert b["contributions"]["steps"][-1]["stage"] == "记忆写回"


def test_admin_roles_filters_cursor_and_projection():
    app = FastAPI()
    seen = []
    def auth(x_admin_key: str = Header("")):
        if x_admin_key != "fixture":
            raise HTTPException(403)
    def resolve(source):
        if source != "testing":
            raise HTTPException(503)
        return db
    def fake(req):
        p = req.url.params
        seen.append(p)
        assert p["pipeline_version"] == "eq.execution_v1"
        rows = [] if p["pipeline"] != "eq.admin_chat_v1" else [
            xt._Trace("chat", "对话").snapshot(True)[1] for _ in range(2)]
        if "id" in p and rows:
            rows[0]["id"] = p["id"][3:]
            rows[0]["facts"]["email"] = "hidden"
        return httpx.Response(200, json=rows)
    db = SyncPostgrestClient("http://127.0.0.1")
    db.session = httpx.Client(transport=httpx.MockTransport(fake), base_url="http://127.0.0.1")
    app.include_router(admin.make_router(auth, resolve))
    with TestClient(app) as c:
        url = "/admin/execution-traces"
        assert c.get(url+"?kind=chat").status_code == 403
        c.headers["x-admin-key"] = "fixture"
        assert c.get(url+"?kind=chat").status_code == 503
        c.headers["X-Nuri-Dashboard-Source"] = "testing"
        assert c.get(url+"?kind=oops").status_code == 422
        assert c.get(url+"?kind=chat&cursor=malformed").status_code == 400
        assert c.get(url+"?kind=chat&q=not-a-uuid").json()["items"] == []
        assert not seen
        listing = c.get(url+"?kind=chat&limit=1&status=ok&q=u-123456789abc")
        assert listing.headers["cache-control"] == "private, no-store"
        data = listing.json()
        assert len(data["items"]) == 1
        assert "events" not in data["items"][0] and "contributions" not in seen[-1]["select"]
        assert seen[-1]["facts->>actor"] == "eq.u-123456789abc"
        assert seen[-1]["facts->>status"] == "eq.ok"
        assert c.get(url, params={"kind":"chat","cursor":data["next_cursor"]}).status_code == 200
        assert "id.lt." in seen[-1]["or"]
        detail = url + "/" + data["items"][0]["id"]
        assert c.get(detail+"?kind=push").status_code == 404
        res = c.get(detail+"?kind=chat")
        assert res.status_code == 200 and "hidden" not in res.text
        assert "events" in res.json()


def test_real_writer_projections_and_fail_open(monkeypatch, caplog):
    # Exercise production serialization on a loopback-only mock transport, not a live database.
    captured = []
    def handler(req):
        captured.append(req)
        if len(captured) > 2:
            raise RuntimeError("no raw text please")
        return httpx.Response(201, json=[])
    db = SyncPostgrestClient("http://127.0.0.1")
    db.session = httpx.Client(transport=httpx.MockTransport(handler), base_url="http://127.0.0.1")
    monkeypatch.setattr(xt, "_last_cleanup", 0.)
    monkeypatch.setattr(xt, "_enabled", True)
    monkeypatch.setattr(xt, "_test_process", False)
    monkeypatch.setattr(xt.runtime, "get_supabase", lambda: db)
    t = xt._Trace("chat", "主聊天")
    old = t.snapshot(False)
    final = t.snapshot(True)
    t.save(*final)
    t.save(*old)
    assert [r.method for r in captured] == ["POST", "DELETE"]
    assert captured[0].url.params["on_conflict"] == "id"
    assert "merge-duplicates" in captured[0].headers["Prefer"]
    assert json.loads(captured[0].content)["facts"]["status"] == "ok"
    assert captured[1].url.params["pipeline_version"] == "eq.execution_v1"
    assert "lt." in captured[1].url.params["created_at"]
    async def test_failure():
        async with xt.run("push", "测试"):
            xt.emit("模拟派发", "ok")
            return "unaffected"
    assert asyncio.run(test_failure()) == "unaffected"
    assert "execution_trace_write_failed" in caplog.text
    assert "no raw text please" not in caplog.text


def test_long_trace_and_inflight_checkpoint(capture):
    async def work():
        async with xt.run("chat", "主聊天"):
            xt.emit("会话校验", "start")
            await asyncio.sleep(1.15)
            assert next(iter(capture.values()))["facts"]["status"] == "running"
            for _ in range(170):
                xt.emit("测试")
            xt.emit("模型调用", "timeout")
    asyncio.run(work())
    assert len(capture) == 1
    detail = admin._format(next(iter(capture.values())), "chat", True)
    assert detail["status"] == "partial"
    assert detail["events"][-1]["status"] == "timeout"
    assert any(e["stage"] == "日志长度限制" for e in detail["events"])


def test_admin_trace_real_app_denial_is_private(monkeypatch):
    from backend import main
    monkeypatch.setattr(main, "ADMIN_KEY", "synthetic-admin-only")
    client = TestClient(main.app)
    for suffix in ("?kind=chat", "/00000000-0000-4000-8000-000000000000?kind=push"):
        res = client.get("/admin/execution-traces" + suffix)
        assert res.status_code == 403
        assert res.headers["cache-control"] == "private, no-store"
        assert "x-admin-key" in res.headers["vary"].lower()
