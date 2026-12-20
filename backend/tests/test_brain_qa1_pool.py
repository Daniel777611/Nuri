"""Offline counterexamples for reviewed content retrieval in Brain V2 Alpha."""

import asyncio
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace

from backend.nuri_core import knowledge, reviewed_content
from backend.nuri_core.contracts import FamilyState
from backend.nuri_core.ports import CorePorts
from backend.nuri_core.safety import SafetyVerdict


NOW = datetime(2026, 12, 20, tzinfo=timezone.utc)


def item(**changes):
    value = dict(
        content_id="article-001", version_no=1, content_type="U2",
        topic_key="sleep", title_zh="幼儿夜醒与睡眠", summary_zh="夜醒时先看作息。",
        why_fit_zh="给家长参考的育儿方法。", scenario="半夜醒来",
        language_code="zh-CN", audio_language_code=None, subtitle_language_code=None,
        age_min_months=12, age_max_months=36, region_code=None, risk_level="low",
        valid_from=NOW - timedelta(days=1), valid_until=NOW + timedelta(days=30),
        activity_start_at=None, activity_end_at=None, registration_status=None,
        registration_closes_at=None, canonical_url="https://example.org/sleep",
        publisher_name="示例发布者", verification_id=4,
        verified_at=NOW - timedelta(hours=2), review_id=7,
        reviewed_at=NOW - timedelta(hours=1),
    )
    value.update(changes)
    return value


def enable(monkeypatch):
    ref = reviewed_content.TEST_REF
    monkeypatch.setenv("NURI_REVIEWED_CONTENT_ENABLED", "1")
    monkeypatch.setenv("SUPABASE_URL", f"https://{ref}.supabase.co")
    monkeypatch.setenv("NURI_REVIEWED_CONTENT_DATABASE_URL",
                       f"postgresql://postgres:synthetic@db.{ref}.supabase.co:5432/postgres")


def choose(rows, query, **kwargs):
    return reviewed_content.select(rows, query, age_months=24, language="zh-CN",
                                   now=NOW, **kwargs)


def test_article_cannot_inherit_video_subtitle_language():
    english_article = item(language_code="en", subtitle_language_code="zh-CN")
    assert choose([english_article], "幼儿夜醒") == []
    chinese_subtitled_video = item(content_type="U4", language_code="en",
                                   subtitle_language_code="zh-CN")
    assert len(choose([chinese_subtitled_video], "幼儿夜醒")) == 1


def test_generic_parenting_words_do_not_surface_unrelated_article():
    assert choose([item()], "请推荐家长育儿文章，关于发烧护理") == []
    assert [x["content_id"] for x in choose([item()], "孩子夜醒有什么方法")] == ["article-001"]


def test_expired_and_unreviewed_rows_fail_closed():
    rows = [item(valid_until=NOW), item(content_id="pending", review_id=None)]
    assert choose(rows, "幼儿夜醒") == []


def test_age_language_and_region_boundaries():
    row = item(age_min_months=24, age_max_months=24, region_code="US-CA")
    assert choose([row], "幼儿夜醒", region="US-CA")
    assert choose([row], "幼儿夜醒") == []
    assert reviewed_content.select([row], "幼儿夜醒", age_months=23,
                                   language="zh-CN", region="US-CA", now=NOW) == []
    assert reviewed_content.select([row], "幼儿夜醒", age_months=24,
                                   language="zh-TW", region="US-CA", now=NOW) == []


def test_unconfigured_or_empty_pool_preserves_empty_result(monkeypatch):
    monkeypatch.delenv("NURI_REVIEWED_CONTENT_ENABLED", raising=False)
    assert reviewed_content.retrieve("幼儿夜醒", age_months=24, language="zh-CN") == ""
    enable(monkeypatch)
    monkeypatch.setattr(reviewed_content, "fetch_available", lambda **_kw: [])
    assert reviewed_content.retrieve("幼儿夜醒", age_months=24, language="zh-CN") == ""


def test_fixed_view_read_reaches_older_approved_row_without_family_sql(monkeypatch):
    enable(monkeypatch)
    rows = [item(content_id=f"irrelevant-{i:03d}", title_zh="喝水习惯",
                 summary_zh="杯子与喝水。", why_fit_zh="日常饮水。", scenario="喝水")
            for i in range(300)] + [item(content_id="needed-301")]
    queries = []

    class Cursor:
        def __enter__(self): return self
        def __exit__(self, *_args): return False
        def execute(self, sql, params=None):
            queries.append((sql, params))
            self.params = params
        def fetchone(self): return {"role_name": "service_role"}
        def fetchall(self):
            return rows[:self.params[0]]

    class Connection:
        def __enter__(self): return self
        def __exit__(self, *_args): return False
        def cursor(self): return Cursor()

    available = reviewed_content.fetch_available(connect=lambda _dsn: Connection())
    assert [x["content_id"] for x in choose(available, "幼儿夜醒")] == ["needed-301"]
    assert ("set transaction read only", None) in queries
    assert all("幼儿夜醒" not in sql and "幼儿夜醒" not in str(params)
               for sql, params in queries)
    rows.extend(item(content_id=f"extra-{i:04d}") for i in range(301, 3001))
    assert reviewed_content.fetch_available(connect=lambda _dsn: Connection()) == []


def test_empty_pool_keeps_existing_web_search_result(monkeypatch):
    enable(monkeypatch)
    monkeypatch.setattr(reviewed_content, "retrieve", lambda *_a, **_kw: "")

    async def route_turn(_history, **_kw):
        return SimpleNamespace(needs_search=True, search_query="child sleep",
                               search_query_zh="幼儿夜醒", search_scope="both",
                               is_medical=False)

    async def to_thread(fn, *_args): return fn()
    async def web_search(*_args, **_kwargs): return ["web-hit"]

    ports = CorePorts(to_thread=to_thread, search_sources=web_search,
                      sources_prompt_block=lambda rows: f"网页来源 {len(rows)} 条")
    decision, _ = asyncio.run(knowledge.decide(
        [], "请给我幼儿夜醒的文章", FamilyState(age_months=24, locale="zh-CN"),
        SafetyVerdict(), ports, route_turn=route_turn))
    assert decision.sources_block == "网页来源 1 条"
    assert decision.retrieved == ("web",)


def test_explicit_resource_request_when_router_declines_search(monkeypatch):
    enable(monkeypatch)
    calls = []
    monkeypatch.setattr(reviewed_content, "retrieve",
                        lambda *_a, **_kw: calls.append(1) or "审核内容")

    async def route_turn(_history, **_kw):
        return SimpleNamespace(needs_search=False, is_medical=False, ok=True)

    async def to_thread(fn, *_args): return fn()
    async def web_search(*_args, **_kwargs):
        raise AssertionError("router declined public search")

    decision, _ = asyncio.run(knowledge.decide(
        [], "请给我一篇关于幼儿夜醒的文章", FamilyState(age_months=24, locale="zh-CN"),
        SafetyVerdict(), CorePorts(to_thread=to_thread, search_sources=web_search),
        route_turn=route_turn))
    assert calls and "审核内容" in decision.sources_block
    assert decision.skipped["web"] == "route_said_no"


def test_explicit_request_recognition_is_conservative():
    assert reviewed_content.explicit_resource_request("请给我一篇关于幼儿夜醒的文章")
    assert reviewed_content.explicit_resource_request("我想看关于夜醒的视频")
    assert reviewed_content.explicit_resource_request("夜醒的文章可以推荐吗")
    assert not reviewed_content.explicit_resource_request("你上次推荐的文章我看了")
    assert not reviewed_content.explicit_resource_request("我想问你上次推荐的文章为什么错了")
    assert not reviewed_content.explicit_resource_request("我不需要资料，只想聊聊")


def test_explicit_request_with_empty_reviewed_pool_does_not_claim_a_source(monkeypatch):
    enable(monkeypatch)
    monkeypatch.setattr(reviewed_content, "retrieve", lambda *_a, **_kw: "")

    async def route_turn(_history, **_kw):
        return SimpleNamespace(needs_search=False, is_medical=False, ok=True)

    async def to_thread(fn, *_args): return fn()
    result, _ = asyncio.run(knowledge.decide(
        [], "请给我一篇关于幼儿夜醒的文章", FamilyState(age_months=24, locale="zh-CN"),
        SafetyVerdict(), CorePorts(to_thread=to_thread), route_turn=route_turn))
    assert result.sources_block == ""
    assert "reviewed" not in result.retrieved
    assert result.skipped["reviewed"] == "no_eligible_match"


def test_refusal_plain_question_failed_route_and_medical_do_not_force_pool(monkeypatch):
    enable(monkeypatch)
    calls = []
    monkeypatch.setattr(reviewed_content, "retrieve",
                        lambda *_a, **_kw: calls.append(1) or "审核内容")

    async def to_thread(fn, *_args): return fn()
    ports = CorePorts(to_thread=to_thread)

    async def decide(text, *, ok=True, verdict=None):
        async def route_turn(_history, **_kw):
            return SimpleNamespace(needs_search=False, is_medical=False, ok=ok)
        return await knowledge.decide([], text, FamilyState(age_months=24, locale="zh-CN"),
                                      verdict or SafetyVerdict(), ports, route_turn=route_turn)

    for text in ("不要搜索，也不要给我育儿文章", "孩子夜醒怎么办，先说说看",
                 "你上次推荐的文章我看了，孩子还是夜醒",
                 "我想问你上次推荐的文章为什么不合适"):
        result, _ = asyncio.run(decide(text))
        assert result.sources_block == ""
    result, _ = asyncio.run(decide("请给我一篇关于夜醒的文章", ok=False))
    assert result.sources_block == ""
    result, _ = asyncio.run(decide("请给我一篇关于发烧的文章",
                                   verdict=SafetyVerdict(tier="medical", require_sources=True)))
    assert result.sources_block == ""
    result, _ = asyncio.run(decide("请给我一篇文章，孩子现在不呼吸了",
                                   verdict=SafetyVerdict(tier="emergency", minimal_context=True)))
    assert result.sources_block == ""
    assert calls == []


def test_refusal_blocks_private_pool_even_if_router_requests_web(monkeypatch):
    enable(monkeypatch)
    monkeypatch.setattr(reviewed_content, "retrieve", lambda *_a, **_kw:
                        (_ for _ in ()).throw(AssertionError("private pool must not run")))

    async def route_turn(_history, **_kw):
        return SimpleNamespace(needs_search=True, search_query="sleep",
                               search_query_zh="夜醒", search_scope="both",
                               is_medical=False, ok=True)

    async def to_thread(fn, *_args): return fn()
    result, _ = asyncio.run(knowledge.decide(
        [], "不要给我推荐文章，只回答夜醒的问题", FamilyState(age_months=24, locale="zh-CN"),
        SafetyVerdict(), CorePorts(to_thread=to_thread), route_turn=route_turn))
    assert "reviewed" not in result.retrieved
