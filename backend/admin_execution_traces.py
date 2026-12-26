"""Read only the operational format; do not return other provenance, user IDs or storage errors."""
from __future__ import annotations

import re
from datetime import datetime, timezone, timedelta
from typing import Literal, Optional
from uuid import UUID

import anyio
from fastapi import APIRouter, Depends, Header, HTTPException, Query
from fastapi.responses import JSONResponse

from backend import execution_trace as trace

Kind = Literal["chat", "push"]
Status = Literal["ok", "skipped", "partial", "error", "running"]
_FIELDS = "id,created_at,total_ms,facts"
_REF = re.compile(r"[ur]-[a-f0-9]{12}")
_HEADERS = {"Cache-Control": "private, no-store", "Vary": "x-admin-key, X-Nuri-Dashboard-Source"}


def _time(value):
    dt = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    if dt.tzinfo is None:
        raise ValueError
    return dt.astimezone(timezone.utc)


def _ref(v):
    return v if isinstance(v, str) and _REF.fullmatch(v) else ""


def _number(v):
    return v if type(v) is int and 0 <= v <= 2**31-1 else None


def _format(row, kind, detail=False):
    f = row["facts"]
    status = f["status"]
    if status not in trace.OUTCOMES:
        raise ValueError
    started = _time(row["created_at"])
    summary = trace._label(f.get("summary"), "无摘要")
    if status == "running" and datetime.now(timezone.utc)-started > timedelta(minutes=10):
        summary = "长时间未更新，未收到最终状态"
    result = {
        "id": str(UUID(row["id"])), "kind": kind, "started_at": started.isoformat(),
        "status": status, "actor": _ref(f.get("actor")), "link": _ref(f.get("link")),
        "operation": trace._label(f.get("operation"), "执行"),
        "elapsed_ms": _number(row.get("total_ms")),
        "event_count": _number(f.get("event_count")) or 0, "summary": summary,
    }
    if detail:
        steps = row["contributions"]["steps"]
        events = []
        last = 0
        for step in steps[:trace._MAX_EVENTS]:
            seq = _number(step["seq"])
            if not seq or seq <= last or step["status"] not in trace.STATES:
                raise ValueError
            if seq > last+1:
                events.append({"seq": last+1, "at": _time(step["at"]).isoformat(),
                               "stage": "日志长度限制", "status": "info", "elapsed_ms": None,
                               "reason": "省略中间步骤", "details": {"count": seq-last-1}})
            last = seq
            events.append({
                "seq": seq, "at": _time(step["at"]).isoformat(), "status": step["status"],
                "stage": trace._label(step.get("stage"), "步骤"),
                "elapsed_ms": _number(step.get("elapsed_ms")),
                "reason": trace._label(step.get("reason")),
                "details": trace.details_for(step.get("details") or {}),
            })
        if events and result["link"]:
            events[0]["details"]["关联号"] = result["link"]
        result["events"] = events
    return result


def _read(db, kind, *, item_id=None, status=None, search="", cursor=None, limit=20):
    projection = _FIELDS + (",contributions" if item_id else "")
    query = (db.table(trace.TABLE).select(projection)
             .eq("pipeline", trace.PIPELINES[kind]).eq("pipeline_version", "execution_v1"))
    if item_id:
        rows = query.eq("id", str(item_id)).limit(1).execute().data
        if not rows:
            raise HTTPException(404, "Trace not found")
        return _format(rows[0], kind, True)
    if status:
        query = query.eq("facts->>status", status)
    if search:
        if _ref(search):
            column = "actor" if search.startswith("u-") else "link"
            query = query.eq(f"facts->>{column}", search)
        else:
            try:
                query = query.eq("id", str(UUID(search)))
            except ValueError:
                return {"items": [], "next_cursor": None}
    if cursor:
        try:
            moment, previous_id = cursor.split("|")
            timestamp = _time(moment).isoformat()
            uid = str(UUID(previous_id))
        except (ValueError, OverflowError):
            raise HTTPException(400, "Invalid trace cursor") from None
        query = query.or_(f"created_at.lt.{timestamp},and(created_at.eq.{timestamp},id.lt.{uid})")
    rows = (query.order("created_at", desc=True).order("id", desc=True)
            .limit(limit + 1).execute().data)
    items = [_format(row, kind) for row in rows[:limit]]
    return {"items": items, "next_cursor": (
        items[-1]["started_at"] + "|" + items[-1]["id"] if len(rows) > limit else None
    )}


def make_router(admin, resolve, reply_id=None):
    router = APIRouter(prefix="/admin/execution-traces", dependencies=[Depends(admin)])

    async def read(source, kind, **kw):
        try:
            data = await anyio.to_thread.run_sync(lambda: _read(resolve(source), kind, **kw))
        except HTTPException:
            raise
        except Exception:
            raise HTTPException(503, "Trace store unavailable") from None
        return JSONResponse(data, headers=_HEADERS)

    @router.get("")
    async def listing(kind: Kind, status: Optional[Status] = None, q: str = Query("", max_length=64),
                      limit: int = Query(20, ge=1, le=50), cursor: Optional[str] = Query(None, max_length=100),
                      source: Optional[Literal["user", "testing"]] = Header(None, alias="X-Nuri-Dashboard-Source")):
        return await read(source, kind, status=status, search=q.strip().lower(), limit=limit, cursor=cursor)

    @router.get("/record")
    async def record(kind: Kind, user_id: str = Query(..., min_length=1, max_length=128),
                     record_id: str = Query(..., min_length=1, max_length=128),
                     session_id: Optional[str] = Query(None, min_length=1, max_length=128),
                     source: Optional[Literal["user", "testing"]] = Header(None, alias="X-Nuri-Dashboard-Source")):
        from backend import admin_record_trace
        try:
            db = resolve(source)
            secondary = source is not None and source != trace.runtime.admin_dashboard_sources()[0]
            data = await anyio.to_thread.run_sync(
                admin_record_trace.lookup, db, kind, user_id, record_id, session_id,
                secondary, reply_id, _format,
            )
        except HTTPException:
            raise
        except Exception:
            raise HTTPException(503, "Trace store unavailable") from None
        return JSONResponse(data, headers=_HEADERS)

    @router.get("/{item_id}")
    async def detail(item_id: UUID, kind: Kind,
                     source: Optional[Literal["user", "testing"]] = Header(None, alias="X-Nuri-Dashboard-Source")):
        return await read(source, kind, item_id=item_id)

    return router
