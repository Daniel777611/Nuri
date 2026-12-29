"""Offline daily refresh, bounded fallback, and Alpha test catalog modes."""

import asyncio
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace

import pytest

from backend import runtime
from backend.feed import push_policy, search_budget, search_pool, supply_catalog
from backend.nuri_core import reviewed_content
from backend.websearch import SearchResult

NOW = datetime(2026, 12, 29, 12, tzinfo=timezone.utc)


class Query:
    def __init__(self, db):
        self.db, self.filters, self.operation, self.patch = db, {}, "select", None

    def select(self, *args, **kwargs): return self
    def eq(self, name, value): self.filters[name] = value; return self
    def limit(self, *args, **kwargs): return self
    def update(self, patch): self.operation, self.patch = "update", patch; return self
    def upsert(self, patch, **kwargs): self.operation, self.patch = "upsert", patch; return self

    def execute(self):
        if self.operation == "upsert":
            self.db.row = dict(self.patch)
            return SimpleNamespace(data=[self.db.row])
        if not self.db.row or any(self.db.row.get(k) != v for k, v in self.filters.items()):
            return SimpleNamespace(data=[])
        if self.operation == "update":
            self.db.row.update(self.patch)
        return SimpleNamespace(data=[dict(self.db.row)])


class Db:
    def __init__(self):
        self.row = None

    def table(self, name):
        assert name == "content_search_pool"
        return Query(self)


@pytest.fixture
def anyio_backend():
    return "asyncio"


@pytest.fixture
def pool(monkeypatch):
    db, calls, modes = Db(), [], []
    monkeypatch.setattr(runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(search_pool.xt, "emit", lambda *args, **kw: modes.append((args, kw)))
    monkeypatch.delenv("CONTENT_POOL_TTL_DAYS", raising=False)

    async def spend(kind):
        calls.append(kind)

    monkeypatch.setattr(search_budget, "spend", spend)
    return db, calls, modes


def result(number):
    return SearchResult(title=f"Public {number}", url=f"https://example.org/{number}")


@pytest.mark.anyio
async def test_same_public_topic_shared_today_but_refreshed_tomorrow(pool):
    db, spent, modes = pool
    fetched = []

    async def fetch():
        fetched.append(1)
        return [result(len(fetched))]

    first = await search_pool.search("post", "  Tummy   Time ", "en", fetch, now=NOW)
    same_day = await search_pool.search("post", "tummy time", "en", fetch,
                                        now=NOW + timedelta(hours=1))
    next_day = await search_pool.search("post", "tummy time", "en", fetch,
                                        now=NOW + timedelta(days=1))
    assert first == same_day and next_day != first
    assert len(fetched) == len(spent) == 2
    assert [kw["mode"] for _, kw in modes] == ["web", "cache", "web"]


@pytest.mark.anyio
async def test_same_day_concurrency_uses_one_fetch(pool):
    db, spent, modes = pool
    fetched = []

    async def fetch():
        fetched.append(1)
        await asyncio.sleep(0.01)
        return [result(1)]

    answers = await asyncio.gather(*[
        search_pool.search("video", "public topic", "zh", fetch, now=NOW)
        for _ in range(5)
    ])
    assert all(answer == answers[0] for answer in answers)
    assert len(fetched) == len(spent) == 1
    assert [kw["mode"] for _, kw in modes].count("cache") == 4


@pytest.mark.anyio
async def test_budget_and_cache_only_fallback_expires(pool, monkeypatch):
    db, spent, modes = pool

    async def first():
        return [result(1)]

    await search_pool.search("post", "public topic", "en", first, now=NOW)

    async def no_budget(kind):
        raise search_budget.SearchBudgetSpent()

    monkeypatch.setattr(search_budget, "spend", no_budget)
    stale = await search_pool.search("post", "public topic", "en", first,
                                     now=NOW + timedelta(days=1))
    assert stale == [result(1)]
    assert await search_pool.search("post", "public topic", "en", first,
                                    now=NOW + timedelta(days=2), cache_only=True) == stale
    assert await search_pool.search("post", "public topic", "en", first,
                                    now=NOW + timedelta(days=8), cache_only=True) == []
    with pytest.raises(search_budget.SearchBudgetSpent):
        await search_pool.search("post", "public topic", "en", first,
                                 now=NOW + timedelta(days=8))
    assert "stale" in [kw["mode"] for _, kw in modes]
    assert "budget" in [kw["mode"] for _, kw in modes]
    assert "miss" in [kw["mode"] for _, kw in modes]


@pytest.mark.anyio
async def test_auto_dual_reads_only_reviewed_projection_and_preserves_explicit_modes(monkeypatch):
    monkeypatch.setattr(push_policy, "enabled", lambda: True)
    monkeypatch.setattr(supply_catalog, "enabled", lambda: True)
    monkeypatch.setattr(reviewed_content, "enabled", lambda: False)
    monkeypatch.delenv("NURI_PUSH_CATALOG", raising=False)
    monkeypatch.delenv("NURI_REVIEWED_CONTENT_ENABLED", raising=False)
    monkeypatch.setattr(supply_catalog, "fetch", lambda: [{"content_id": "synthetic-reviewed"}])
    assert push_policy.catalog_mode() == "dual"
    assert await push_policy.catalog() == [{"content_id": "synthetic-reviewed"}]
    monkeypatch.setattr(supply_catalog, "fetch", lambda: (_ for _ in ()).throw(PermissionError()))
    assert await push_policy.catalog() == []
    assert push_policy.catalog_mode() == "dual"  # The separate web branch remains available.

    monkeypatch.setenv("NURI_PUSH_CATALOG", "reviewed")
    monkeypatch.setattr(supply_catalog, "enabled", lambda: False)
    assert push_policy.catalog_mode() == "unavailable"
    assert await push_policy.catalog() == []
    monkeypatch.setenv("NURI_PUSH_CATALOG", "search")
    assert push_policy.catalog_mode() == "search"
    assert await push_policy.catalog() is None


def test_auto_dual_requires_exact_testing_project_and_no_explicit_override(monkeypatch):
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(reviewed_content, "enabled", lambda: False)
    monkeypatch.delenv("NURI_PUSH_CATALOG", raising=False)
    monkeypatch.delenv("NURI_REVIEWED_CONTENT_ENABLED", raising=False)
    monkeypatch.delenv("NURI_ALPHA_SUPPLY", raising=False)
    monkeypatch.setattr(runtime, "SUPABASE_URL", "https://kyxnnrmyzmdutqylsxpw.supabase.co")
    assert push_policy.catalog_mode() == "dual"
    monkeypatch.setattr(runtime, "SUPABASE_URL", "https://other-project.supabase.co")
    assert push_policy.catalog_mode() == "search"
    monkeypatch.setattr(runtime, "SUPABASE_URL", "https://kyxnnrmyzmdutqylsxpw.supabase.co")
    monkeypatch.setenv("NURI_ALPHA_SUPPLY", "0")
    assert push_policy.catalog_mode() == "search"
    monkeypatch.delenv("NURI_ALPHA_SUPPLY")
    monkeypatch.setenv("NURI_REVIEWED_CONTENT_ENABLED", "1")
    assert push_policy.catalog_mode() == "unavailable"
