"""Bounded operational timelines. Never pass user text, prompts, URLs or exception messages."""
from __future__ import annotations

import asyncio
import contextlib
import hashlib
import hmac
import logging
import os
import re
import sys
import threading
import time
import uuid
from contextvars import ContextVar
from datetime import datetime, timezone, timedelta

from backend import runtime

log = logging.getLogger(__name__)
TABLE = "nuri_turn_traces"
PIPELINES = {"chat": "admin_chat_v1", "push": "admin_push_v1"}
OUTCOMES = {"ok", "error", "partial", "skipped", "running"}
STATES = {"ok", "error", "skip", "fallback", "timeout", "info", "start"}
_current = ContextVar("execution_trace", default=None)
_enabled = os.getenv("NURI_EXECUTION_TRACES", "1") != "0"
_test_process = "pytest" in sys.modules
_last_cleanup = 0.
_MAX_EVENTS = 160
_DAYS = 14
# Fields not explicitly designed as bounded labels cannot persist string values.
_TAGS = frozenset("""
model provider api call_site source route scope action mode decision type kind channel
event_type risk risk_tier search_scope search_provider pipeline strategy status code
outcome result platform phase component error error_type service role category transport
variant format stage template policy format_type language locale route_kind search route_mode
""".split())
_KEY = re.compile(r"[a-z][a-z0-9_]{0,35}")
_TAG = re.compile(r"[a-zA-Z0-9_.:-]{1,64}")
_LABEL = re.compile(r"[\u3400-\u9fffA-Za-z0-9 ·，。；：、→（）()/+_％%—：.:-]{1,96}")
_DENY = re.compile(r"password|authorization|secret|cookie|api_key|bearer|private|^sk-|^eyJ|https?:|[A-Za-z0-9]{28}", re.I)


def _label(value, default=""):
    if isinstance(value, str) and _LABEL.fullmatch(value) and not _DENY.search(value):
        return value
    return default


def details_for(data):
    out = {}
    for k, v in data.items():
        if not isinstance(k, str) or not _KEY.fullmatch(k) or _DENY.search(k):
            continue
        if type(v) in (int, float, bool) and abs(v) < 10**10:
            out[k] = v
        elif k in _TAGS and isinstance(v, str) and _TAG.fullmatch(v) and not _DENY.search(v):
            out[k] = v
        if len(out) >= 20:
            break
    return out


def _ref(prefix, value):
    if not value:
        return ""
    # Per-project key: no lookup of email/profile or public dictionary of identifiers.
    key = getattr(runtime, "SUPABASE_KEY", None) or getattr(runtime, "JWT_SECRET", "")
    if not key:
        return ""
    digest = hmac.new(str(key).encode(), f"trace:{prefix}:{value}".encode(), hashlib.sha256)
    return prefix + digest.hexdigest()[:12]


def actor(uid):
    t = _current.get()
    if t and uid:
        t.actor = _ref("u-", uid)


def link(item_id):
    t = _current.get()
    if t and item_id:
        t.link = _ref("r-", item_id)


def finish(status, summary=""):
    t = _current.get()
    if t and status in OUTCOMES and status != "running":
        t.outcome = status
        t.summary = _label(summary)


def emit(stage, status="info", *, reason="", elapsed_ms=None, **details):
    t = _current.get()
    if t is None:
        return
    try:
        t.append(_label(stage, "执行步骤"), status if status in STATES else "info",
                 _label(reason), elapsed_ms, details_for(details))
    except Exception:
        log.warning("execution_trace_event_failed")


def model_call(site, model, status, duration_ms, api, tool_calls):
    if _current.get():
        emit("AI 模型调用", "ok" if status in ("ok", "success") else "error",
             reason="模型调用完成" if status in ("ok", "success") else "模型调用异常",
             elapsed_ms=duration_ms, call_site=site, model=model, api=api, tool_calls=tool_calls)


class _Trace:
    def __init__(self, kind, operation):
        self.kind, self.operation = kind, _label(operation, "执行")
        self.id = str(uuid.uuid4())
        self.actor = self.link = self.outcome = self.summary = ""
        self.created = datetime.now(timezone.utc).isoformat()
        self.start = time.monotonic()
        self.lock = threading.Lock()
        self.events = []
        self.starts = {}
        self.pending = set()
        self.discard = False
        self.count = 0
        self.bad = False
        self.done = False
        self.revision = 0
        self.writer = threading.Lock()

    def append(self, stage, status, reason, duration, details):
        with self.lock:
            if self.done:
                return
            self.count += 1
            if status == "start":
                self.starts[stage] = time.monotonic()
            elif stage in self.starts:
                started = self.starts.pop(stage)
                if duration is None:
                    duration = int(1000 * (time.monotonic() - started))
            self.bad |= status in ("error", "timeout", "fallback")
            if len(self.events) == _MAX_EVENTS:
                self.events.pop(_MAX_EVENTS // 2)
            self.events.append({
                "seq": self.count, "at": datetime.now(timezone.utc).isoformat(),
                "stage": stage, "status": status, "reason": reason,
                "elapsed_ms": int(duration) if type(duration) in (int, float) and 0 <= duration < 2**31 else None,
                "details": details,
            })

    def snapshot(self, final):
        with self.lock:
            self.done = final
            self.revision += 1
            status = "running"
            if final:
                status = self.outcome or "ok"
                if (self.bad or self.count > _MAX_EVENTS) and status in {"ok", "skipped"}:
                    status = "partial"
            facts = {
                "actor": self.actor, "link": self.link, "operation": self.operation,
                "status": status, "event_count": self.count,
                "summary": self.summary if final and self.summary else {
                    "running": "执行中", "ok": "执行结束", "error": "执行失败",
                    "skipped": "已跳过", "partial": "存在异常、降级或省略步骤",
                }[status],
            }
            return self.revision, {
                "id": self.id, "pipeline": PIPELINES[self.kind], "pipeline_version": "execution_v1",
                "created_at": self.created, "facts": facts, "contributions": {"steps": self.events.copy()},
                "total_ms": min(int((time.monotonic()-self.start)*1000), 2**31-1),
            }

    def save(self, revision, row):
        global _last_cleanup
        if _test_process or not _enabled:
            return
        try:
            sb = runtime.get_supabase()
            if sb is None:
                return
            # Timed-out background checkpoints must never overwrite the final state.
            with self.writer:
                if revision != self.revision:
                    return
                sb.table(TABLE).upsert(row, on_conflict="id", returning="minimal").execute()
            now = time.monotonic()
            if not _last_cleanup or now - _last_cleanup > 86400:
                _last_cleanup = now
                cutoff = (datetime.now(timezone.utc)-timedelta(days=_DAYS)).isoformat()
                (sb.table(TABLE).delete(returning="minimal").in_("pipeline", list(PIPELINES.values()))
                 .eq("pipeline_version", "execution_v1").lt("created_at", cutoff).execute())
        except Exception as exc:
            log.warning("execution_trace_write_failed %s %s", self.id, type(exc).__name__)


async def _checkpoint(t):
    # Save a first checkpoint for long requests, then only on change.
    count = 0
    while True:
        await asyncio.sleep(1 if not count else 3)
        if t.done or t.discard:
            return
        if count != t.count:
            count = t.count
            await asyncio.to_thread(t.save, *t.snapshot(False))


@contextlib.asynccontextmanager
async def run(kind, operation, uid=None):
    if not _enabled:
        yield
        return
    parent = _current.get()
    t = _Trace(kind, operation)
    token = _current.set(t)
    actor(uid)
    emit(operation, "start", reason="开始执行")
    task = asyncio.create_task(_checkpoint(t))
    try:
        yield
    except BaseException as exc:
        reason = "请求中断" if isinstance(exc, asyncio.CancelledError) else "执行异常"
        emit("执行中断", "error", reason=reason, error=type(exc).__name__)
        finish("error", reason)
        raise
    finally:
        _current.reset(token)
        task.cancel()
        revision, row = t.snapshot(True)
        if parent:
            status = row["facts"]["status"]
            emit(operation, {"partial": "fallback", "error": "error", "skipped": "skip"}.get(status, "ok"),
                 reason=row["facts"]["summary"], elapsed_ms=row["total_ms"])
        async def write():
            try:
                await asyncio.wait_for(asyncio.to_thread(t.save, revision, row), timeout=1.5)
            except Exception:
                log.warning("execution_trace_write_incomplete %s", t.id)

        if t.pending:
            await asyncio.gather(*t.pending, return_exceptions=True)
        if not t.discard:
            if parent and parent.kind == "push" and len(parent.pending) < 4:
                child = asyncio.create_task(write())
                parent.pending.add(child)
                child.add_done_callback(parent.pending.discard)
            else:
                await write()


_FEEDS = {
    "/api/feed/daily-post": "请求每日图文", "/api/feed/daily-video": "请求每日视频",
    "/api/feed/personalized": "生成个性化推荐", "/api/feed/generate": "生成推荐卡片",
    "/api/feed/research/prepare": "准备推荐资料",
    "/api/internal/push/dispatch": "批量派发通知",
    "/api/internal/alpha-local-activities/tick": "定时任务执行",
    "/api/internal/care/generate": "批量生成通知",
    "/api/internal/push/test-accounts": "生成测试通知",
}
_CHAT = re.compile(r"/api/chat/(?:sessions|push-branches)/[^/]+/messages(?:/stream)?$")


class TraceMiddleware:
    """ASGI, outside BaseHTTPMiddleware: wait for SSE and response background tasks."""
    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        path = scope.get("path", "").rstrip("/")
        chat = scope.get("method") == "POST" and _CHAT.fullmatch(path)
        operation = _FEEDS.get(path)
        if scope["type"] != "http" or not (chat or operation) or not _enabled:
            return await self.app(scope, receive, send)
        if chat:
            operation = "推送追问" if "/push-branches/" in path else "对话回答"
            operation += " · SSE" if path.endswith("/stream") else " · HTTP"
        async with run("chat" if chat else "push", operation):
            async def observe(message):
                if message["type"] == "http.response.start":
                    code = message["status"]
                    if code >= 400:
                        if code in (401, 403, 405, 422) and not _current.get().actor:
                            _current.get().discard = True
                        finish("error", "HTTP 请求失败")
                    emit("HTTP 响应", "error" if code >= 400 else "ok", http_status=code)
                await send(message)
                if message["type"] == "http.response.body" and not message.get("more_body"):
                    emit("响应写出", "ok", reason="服务端完成响应")
            await self.app(scope, receive, observe)
