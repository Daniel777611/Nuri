"""Synthetic-only coverage for the private reviewed pool retrieval seam."""

import asyncio
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace

from backend.nuri_core import knowledge, reviewed_content
from backend.nuri_core.contracts import FamilyState
from backend.nuri_core.ports import CorePorts
from backend.nuri_core.safety import SafetyVerdict


NOW = datetime(2026, 12, 18, tzinfo=timezone.utc)


def _row(**changes):
    row = dict(
        content_id="sleep-001", version_no=2, content_type="U2",
        topic_key="sleep", title_zh="孩子夜醒与睡眠倒退",
        summary_zh="夜醒时先观察孩子的作息。", why_fit_zh="适合睡眠困扰的家长。",
        scenario="半夜醒来", language_code="zh-CN", audio_language_code=None,
        subtitle_language_code=None, age_min_months=3, age_max_months=12,
        region_code=None, risk_level="low", valid_from=NOW - timedelta(days=1),
        valid_until=NOW + timedelta(days=1), activity_start_at=None,
        activity_end_at=None, registration_status=None, registration_closes_at=None,
        canonical_url="https://example.org/child-sleep", publisher_name="示例作者",
        verification_id=21, verified_at=NOW - timedelta(hours=2),
        review_id=32, reviewed_at=NOW - timedelta(hours=1),
    )
    row.update(changes)
    return row


def _enable(monkeypatch):
    monkeypatch.setenv("NURI_REVIEWED_CONTENT_ENABLED", "1")
    monkeypatch.setenv("SUPABASE_URL", f"https://{reviewed_content.TEST_REF}.supabase.co")
    monkeypatch.setenv("NURI_REVIEWED_CONTENT_DATABASE_URL",
                       f"postgresql://postgres:{'synthetic'}@db.{reviewed_content.TEST_REF}.supabase.co:5432/postgres")


def test_dsn_rejects_lookalikes_and_overrides(monkeypatch):
    _enable(monkeypatch)
    ref = reviewed_content.TEST_REF
    pool = f"postgresql://postgres.{ref}:synthetic@aws-0-us-west-2.pooler.supabase.com:6543/postgres"
    key = "NURI_REVIEWED_CONTENT_DATABASE_URL"
    monkeypatch.setenv(key, pool)
    assert reviewed_content.enabled()
    for invalid in [pool + "?host=other", pool.replace("supabase.com", "supabase.com.invalid"),
                    pool.replace(ref, "wrong" + ref), pool.replace("postgres.", "other."),
                    f"postgresql://postgres@db.{ref}.supabase.co.invalid/postgres"]:
        monkeypatch.setenv(key, invalid)
        assert not reviewed_content.enabled()


def test_feature_requires_explicit_test_target(monkeypatch):
    _enable(monkeypatch)
    assert reviewed_content.enabled()
    monkeypatch.setenv("SUPABASE_URL", "https://some-production-project.supabase.co")
    assert not reviewed_content.enabled()
    monkeypatch.setenv("SUPABASE_URL", f"https://{reviewed_content.TEST_REF}.supabase.co")
    monkeypatch.setenv("NURI_REVIEWED_CONTENT_DATABASE_URL", "postgresql://postgres@db.other.supabase.co/postgres")
    assert not reviewed_content.enabled()
    monkeypatch.delenv("NURI_REVIEWED_CONTENT_ENABLED")
    assert not reviewed_content.enabled()


def test_local_matching_excludes_wrong_age_language_region_and_expired(monkeypatch):
    _enable(monkeypatch)
    rows = [
        _row(),
        _row(content_id="old", valid_until=NOW),
        _row(content_id="young", age_min_months=24),
        _row(content_id="english", language_code="en"),
        _row(content_id="local", content_type="U6", region_code="US-CA",
             activity_end_at=NOW + timedelta(days=1), registration_status="open"),
        _row(content_id="unreviewed", review_id=None),
        _row(content_id="risky", risk_level="high"),
    ]
    selected = reviewed_content.select(rows, "四个月睡眠倒退", age_months=4,
                                       language="zh-CN", now=NOW)
    assert [row["content_id"] for row in selected] == ["sleep-001"]
    assert reviewed_content.select([_row()], "完全不同主题", age_months=4,
                                   language="zh-CN", now=NOW) == []
    assert reviewed_content.select([_row()], "睡眠倒退", age_months=None,
                                   language="zh-CN", now=NOW) == []


def test_local_activity_requires_confirmed_region_and_open_registration():
    activity = _row(content_id="local", content_type="U6", region_code="US-CA",
                    activity_city="Oakland", activity_timezone="America/Los_Angeles",
                    activity_start_at=NOW + timedelta(hours=4),
                    activity_end_at=NOW + timedelta(days=1), registration_status="open")
    select = lambda row, region: reviewed_content.select(
        [row], "睡眠倒退", age_months=4, language="zh-CN", region=region, now=NOW)
    assert select(activity, None) == []
    assert select(activity, "US-NY") == []
    assert len(select(activity, "US-CA")) == 1
    assert select({**activity, "region_code": None}, "US-CA") == []
    assert select({**activity, "registration_status": "closed"}, "US-CA") == []
    assert select({**activity, "activity_end_at": NOW}, "US-CA") == []


def test_view_read_is_role_limited_and_sends_no_family_data(monkeypatch):
    _enable(monkeypatch)
    statements = []

    class Cursor:
        def __enter__(self): return self
        def __exit__(self, *_args): return False
        def execute(self, sql, params=None): statements.append((sql, params))
        def fetchone(self): return {"role_name": "service_role"}
        def fetchall(self):
            return [_row(valid_until=datetime.now(timezone.utc) + timedelta(days=30))]

    class Connection:
        def __enter__(self): return self
        def __exit__(self, *_args): return False
        def cursor(self): return Cursor()

    result = reviewed_content.retrieve("private family detail 睡眠倒退", age_months=4,
                                       language="zh-CN", connect=lambda _dsn: Connection())
    assert "sleep-001" in result and "https://example.org/child-sleep" in result
    assert "private family detail" not in str(statements)
    assert "4" not in str(statements[-1][1])
    assert "from nuri_content_pool.available_contents" in statements[-1][0]
    assert ("set local role service_role", None) in statements


def test_view_read_stops_if_session_role_is_not_service_role(monkeypatch):
    _enable(monkeypatch)
    statements = []

    class Cursor:
        def __enter__(self): return self
        def __exit__(self, *_args): return False
        def execute(self, sql, params=None): statements.append(sql)
        def fetchone(self): return {"role_name": "postgres"}
        def fetchall(self): raise AssertionError("view must not be read")

    class Connection:
        def __enter__(self): return self
        def __exit__(self, *_args): return False
        def cursor(self): return Cursor()

    assert reviewed_content.fetch_available(connect=lambda _dsn: Connection()) == []
    assert not any("from nuri_content_pool" in sql for sql in statements)


def test_knowledge_decide_uses_reviewed_block_only_when_opted_in(monkeypatch):
    calls = []

    async def to_thread(fn, *_args):
        return fn()

    async def route_turn(_history, **_kw):
        return SimpleNamespace(needs_search=True, search_query="sleep regression",
                               search_query_zh="睡眠倒退", is_medical=False)

    def fake_retrieve(query, *, age_months, language):
        calls.append((query, age_months, language))
        return "审核内容：孩子夜醒"

    monkeypatch.setattr(reviewed_content, "retrieve", fake_retrieve)
    ports = CorePorts(to_thread=to_thread, internal_rules=lambda _q: "",
                      sources_prompt_block=lambda _r: "")
    family = FamilyState(age_months=4, locale="zh-CN")
    verdict = SafetyVerdict()

    async def decide():
        return await knowledge.decide([], "四个月孩子睡眠倒退怎么办", family, verdict,
                                      ports, route_turn=route_turn)

    monkeypatch.delenv("NURI_REVIEWED_CONTENT_ENABLED", raising=False)
    first, _ = asyncio.run(decide())
    assert first.sources_block == "" and calls == []

    _enable(monkeypatch)
    second, _ = asyncio.run(decide())
    assert second.sources_block == "审核内容：孩子夜醒"
    assert second.retrieved == ("reviewed",)
    assert len(calls) == 1 and calls[0][1:] == (4, "zh-CN")


def test_medical_route_does_not_insert_editorial_content(monkeypatch):
    _enable(monkeypatch)
    monkeypatch.setattr(reviewed_content, "retrieve", lambda *_a, **_kw:
                        (_ for _ in ()).throw(AssertionError("must not read pool")))

    async def route_turn(_history, **_kw):
        return SimpleNamespace(needs_search=True, search_query="发烧",
                               search_query_zh="发烧", is_medical=True)

    async def to_thread(fn, *_args):
        return fn()

    decision, verdict = asyncio.run(knowledge.decide(
        [], "孩子高烧应该怎么处理", FamilyState(age_months=4, locale="zh-CN"),
        SafetyVerdict(), CorePorts(to_thread=to_thread), route_turn=route_turn))
    assert verdict.require_sources
    assert "reviewed" not in decision.retrieved
