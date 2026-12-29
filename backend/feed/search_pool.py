"""Share public-topic search results within one UTC day.

The next UTC day actively searches again. The bounded cache survives only as
an offline/budget fallback; it never becomes an indefinitely old source.
Personal selection remains outside this shared search pool.
"""

from __future__ import annotations

import asyncio
import math
import os
import re
import threading
from contextvars import ContextVar
from dataclasses import asdict
from datetime import datetime, timedelta, timezone
from typing import Awaitable, Callable, Optional

import anyio

from backend import execution_trace as xt, runtime
from backend.feed import search_budget

TABLE = "content_search_pool"
DEFAULT_TTL_DAYS = 7
_locks_guard = threading.Lock()
_locks: dict[tuple[int, str, str, str], tuple[asyncio.Lock, int]] = {}


def ttl_days() -> float:
    """Maximum fallback age, capped at seven days; zero disables sharing."""
    try:
        value = float(os.getenv("CONTENT_POOL_TTL_DAYS", ""))
    except ValueError:
        return float(DEFAULT_TTL_DAYS)
    return max(0.0, min(float(DEFAULT_TTL_DAYS), value)) if math.isfinite(value) else float(DEFAULT_TTL_DAYS)


def query_key(query: str) -> str:
    return re.sub(r"\s+", " ", query or "").strip().lower()


# ── Counting real searches ───────────────────────────────────────────────────

#: Requests actually sent to Tavily by the card being built, so its row can
#: say what it cost (the admin page's per-account table reads it). A list so
#: the searches gathered in child tasks add to the same count.
_spent: ContextVar[Optional[list]] = ContextVar("content_pool_spent", default=None)


def start_counting() -> list:
    counter = [0]
    _spent.set(counter)
    return counter


def _count_one() -> None:
    counter = _spent.get()
    if counter is not None:
        counter[0] += 1


# ── Storage ──────────────────────────────────────────────────────────────────

def _parse(ts) -> Optional[datetime]:
    try:
        value = datetime.fromisoformat(str(ts).replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    return value if value.tzinfo else value.replace(tzinfo=timezone.utc)


def to_json(results) -> list[dict]:
    out = []
    for r in results or []:
        item = asdict(r)
        item["images"] = [dict(i) for i in item.get("images") or []]
        out.append(item)
    return out


def from_json(items) -> list:
    from backend.websearch import SearchImage, SearchResult

    out = []
    for item in items or []:
        if not isinstance(item, dict) or not item.get("url"):
            continue
        images = tuple(
            SearchImage(url=str(i.get("url") or ""), description=str(i.get("description") or ""))
            for i in item.get("images") or [] if isinstance(i, dict) and i.get("url")
        )
        out.append(SearchResult(
            title=str(item.get("title") or ""), url=str(item["url"]),
            snippet=str(item.get("snippet") or ""), lang=item.get("lang") or "en",
            published_at=str(item.get("published_at") or ""),
            site_name=str(item.get("site_name") or ""), tier=item.get("tier") or "neutral",
            images=images,
        ))
    return out


def _load(sb, kind: str, lang: str, key: str) -> Optional[dict]:
    rows = sb.table(TABLE).select("results,fetched_at,uses").eq("kind", kind).eq("lang", lang) \
        .eq("query", key).limit(1).execute().data or []
    return rows[0] if rows else None


def _save(sb, kind: str, lang: str, key: str, results: list[dict], now: datetime) -> None:
    sb.table(TABLE).upsert({
        "kind": kind, "lang": lang, "query": key, "results": results,
        "fetched_at": now.isoformat(), "uses": 1,
    }, on_conflict="kind,lang,query").execute()


def _bump(sb, kind: str, lang: str, key: str, uses: int) -> None:
    sb.table(TABLE).update({"uses": uses + 1}).eq("kind", kind).eq("lang", lang) \
        .eq("query", key).execute()


async def _quietly(fn, what: str):
    """Pool storage never decides whether a card gets made: unreachable or
    missing, the search simply goes to the provider as before."""
    try:
        return await anyio.to_thread.run_sync(fn)
    except Exception as exc:  # noqa: BLE001
        print(f"[warn] content pool {what} failed: {type(exc).__name__}")
        return None


def _hold_lock(kind: str, lang: str, key: str) -> tuple[tuple[int, str, str, str], asyncio.Lock]:
    identity = (id(asyncio.get_running_loop()), kind, lang, key)
    with _locks_guard:
        lock, users = _locks.get(identity, (asyncio.Lock(), 0))
        _locks[identity] = (lock, users + 1)
    return identity, lock


def _release_lock(identity: tuple[int, str, str, str], lock: asyncio.Lock) -> None:
    with _locks_guard:
        current, users = _locks[identity]
        if current is lock:
            if users == 1:
                del _locks[identity]
            else:
                _locks[identity] = (lock, users - 1)


def _cached(row: Optional[dict], now: datetime, ttl: float) -> tuple[list, bool]:
    fetched = _parse((row or {}).get("fetched_at"))
    if not fetched or fetched > now or not ttl or now - fetched >= timedelta(days=ttl):
        return [], False
    results = from_json(row.get("results"))
    return results, bool(results)


async def _search_once(kind, lang, key, fetch, now, sb, ttl, cache_only):
    row = await _quietly(lambda: _load(sb, kind, lang, key), "read") if sb and key and ttl else None
    cached, usable = _cached(row, now, ttl)
    fetched = _parse((row or {}).get("fetched_at"))
    same_day = bool(usable and fetched and fetched.astimezone(timezone.utc).date()
                    == now.astimezone(timezone.utc).date())
    if same_day:
        await _quietly(lambda: _bump(sb, kind, lang, key, int(row.get("uses") or 0)), "count")
        xt.emit("内容检索", "ok", mode="cache", kind=kind, count=len(cached))
        return cached
    if cache_only:
        xt.emit("内容检索", "ok" if usable else "skip", mode="stale" if usable else "miss",
                kind=kind, count=len(cached), external=False)
        return cached
    try:
        await search_budget.spend(kind)
        _count_one()
        results = await fetch()
    except Exception as exc:
        budget = isinstance(exc, search_budget.SearchBudgetSpent)
        xt.emit("内容检索", "skip" if budget else "error", mode="budget" if budget else "web",
                kind=kind, count=0)
        if usable:
            xt.emit("内容检索", "ok", mode="stale", kind=kind, count=len(cached))
            return cached
        raise
    xt.emit("内容检索", "ok" if results else "skip", mode="web" if results else "miss",
            kind=kind, count=len(results), external=True)
    # Empty searches are not retained; a later attempt should be able to find new work.
    if sb and key and ttl and results:
        await _quietly(lambda: _save(sb, kind, lang, key, to_json(results), now), "write")
    return results


# ── Entry point ──────────────────────────────────────────────────────────────

async def search(
    kind: str, query: str, lang: str, fetch: Callable[[], Awaitable[list]],
    *, now: Optional[datetime] = None, shared: bool = True, cache_only: bool = False,
) -> list:
    """Search once per public topic and UTC day, with a bounded stale fallback."""
    now = now or datetime.now(timezone.utc)
    key = query_key(query)
    sb = runtime.get_supabase() if shared else None
    ttl = ttl_days()
    if not (sb and key and ttl):
        return await _search_once(kind, lang, key, fetch, now, sb, ttl, cache_only)
    identity, lock = _hold_lock(kind, lang, key)
    try:
        async with lock:
            return await _search_once(kind, lang, key, fetch, now, sb, ttl, cache_only)
    finally:
        _release_lock(identity, lock)
