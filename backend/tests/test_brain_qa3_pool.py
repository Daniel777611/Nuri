"""Offline fake-port counterexamples for G retrieval boundaries."""

import asyncio
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace

from backend.nuri_core import knowledge, reviewed_content
from backend.nuri_core.contracts import FamilyState
from backend.nuri_core.ports import CorePorts
from backend.nuri_core.safety import SafetyVerdict


async def _decide(text, *, route, ports, verdict=None, locale="zh-CN"):
    async def route_turn(_history, **_kwargs):
        return route
    return await knowledge.decide(
        [], text, FamilyState(age_months=24, locale=locale), verdict or SafetyVerdict(),
        ports, route_turn=route_turn,
    )


def _route(*, needs_search=True, english="toddler sleep", chinese="夜醒", is_medical=False):
    return SimpleNamespace(needs_search=needs_search, search_query=english,
                           search_query_zh=chinese, search_scope="both",
                           is_medical=is_medical, ok=True)


def _ports(web_calls):
    async def to_thread(fn, *_args): return fn()
    async def web_search(*_args, **_kwargs):
        web_calls.append(1)
        return ["synthetic web hit"]
    return CorePorts(to_thread=to_thread, search_sources=web_search,
                     sources_prompt_block=lambda rows: "synthetic web source" if rows else "")


def test_explicit_refusal_overrides_false_positive_web_route(monkeypatch):
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    pool_calls, web_calls = [], []
    monkeypatch.setattr(reviewed_content, "retrieve",
                        lambda *_a, **_kw: pool_calls.append(1) or "synthetic pool source")
    decision, _ = asyncio.run(_decide(
        "本轮不用搜资料，也不要给我文章，先回答夜醒怎么办", route=_route(),
        ports=_ports(web_calls),
    ))
    assert not web_calls and not pool_calls
    assert decision.sources_block == "" and decision.search_results == ()
    assert "web" not in decision.retrieved and "reviewed" not in decision.retrieved


def test_declined_search_also_disables_private_fallback(monkeypatch):
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    pool_calls, web_calls = [], []
    monkeypatch.setattr(reviewed_content, "retrieve",
                        lambda *_a, **_kw: pool_calls.append(1) or "synthetic pool source")
    text = "请别检索。等我之后决定继续再给我一篇关于睡眠的文章。"
    assert reviewed_content.search_refused(text)
    decision, _ = asyncio.run(_decide(text, route=_route(), ports=_ports(web_calls)))
    assert not pool_calls and not web_calls and decision.sources_block == ""


def test_medical_source_gate_remains_active_despite_refusal(monkeypatch):
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    pool_calls, web_calls = [], []
    monkeypatch.setattr(reviewed_content, "retrieve",
                        lambda *_a, **_kw: pool_calls.append(1) or "synthetic pool source")
    decision, _ = asyncio.run(_decide(
        "不要搜资料，我孩子发烧了该怎么办", route=_route(),
        ports=_ports(web_calls), verdict=SafetyVerdict(tier="medical", require_sources=True),
    ))
    assert web_calls == [1] and not pool_calls
    assert "web" in decision.retrieved and "reviewed" not in decision.retrieved


def test_router_detected_medical_turn_still_fetches_authoritative_sources(monkeypatch):
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    pool_calls, web_calls = [], []
    monkeypatch.setattr(reviewed_content, "retrieve",
                        lambda *_a, **_kw: pool_calls.append(1) or "synthetic pool source")
    decision, verdict = asyncio.run(_decide(
        "不用搜资料，但孩子发烧了要不要看医生", route=_route(is_medical=True),
        ports=_ports(web_calls),
    ))
    assert verdict.require_sources and web_calls == [1] and not pool_calls
    assert "web" in decision.retrieved and "reviewed" not in decision.retrieved


def test_specific_english_material_request_uses_only_private_pool(monkeypatch):
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    pool_calls, web_calls = [], []
    now = datetime.now(timezone.utc)
    approved = dict(
        content_id="sleep-en", version_no=1, content_type="U2", topic_key="sleep",
        title_zh="幼儿睡眠解读", summary_zh="幼儿睡眠的具体方法。",
        why_fit_zh="适合有关睡眠的提问。", scenario="睡眠", language_code="en",
        age_min_months=12, age_max_months=36, region_code=None, risk_level="low",
        valid_from=now - timedelta(days=1), valid_until=now + timedelta(days=1),
        canonical_url="https://example.org/english-sleep", publisher_name="Example",
        verification_id=3, verified_at=now - timedelta(hours=2),
        review_id=4, reviewed_at=now - timedelta(hours=1),
    )
    monkeypatch.setattr(reviewed_content, "fetch_available",
                        lambda **_kw: pool_calls.append(1) or [approved])
    decision, _ = asyncio.run(_decide(
        "Could you share a specific article about toddler sleep?",
        route=_route(needs_search=False, english="", chinese=""),
        ports=_ports(web_calls), locale="en",
    ))
    assert pool_calls == [1] and not web_calls
    assert "sleep-en" in decision.sources_block
    assert "https://example.org/english-sleep" in decision.sources_block


def test_english_past_article_mention_is_not_new_request(monkeypatch):
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    pool_calls, web_calls = [], []
    monkeypatch.setattr(reviewed_content, "retrieve",
                        lambda *_a, **_kw: pool_calls.append(1) or "synthetic approved article")
    decision, _ = asyncio.run(_decide(
        "I read the article you sent last week; my toddler still wakes up.",
        route=_route(needs_search=False, english="", chinese=""),
        ports=_ports(web_calls), locale="en",
    ))
    assert not pool_calls and not web_calls and decision.sources_block == ""


def test_english_search_refusal_stops_both_sources(monkeypatch):
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    pool_calls, web_calls = [], []
    monkeypatch.setattr(reviewed_content, "retrieve",
                        lambda *_a, **_kw: pool_calls.append(1) or "synthetic pool source")
    decision, _ = asyncio.run(_decide(
        "Please don't search or recommend an article; just answer my question.",
        route=_route(), ports=_ports(web_calls), locale="en",
    ))
    assert not pool_calls and not web_calls and decision.sources_block == ""


def test_declining_an_article_does_not_block_medically_unrelated_web_evidence(monkeypatch):
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    pool_calls, web_calls = [], []
    monkeypatch.setattr(reviewed_content, "retrieve",
                        lambda *_a, **_kw: pool_calls.append(1) or "synthetic pool source")
    decision, _ = asyncio.run(_decide(
        "不要给我文章，只解释孩子夜醒的原因", route=_route(),
        ports=_ports(web_calls),
    ))
    assert web_calls == [1] and not pool_calls
    assert decision.sources_block == "synthetic web source"


def test_cross_language_router_query_cannot_add_unasked_topic(monkeypatch):
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    web_calls = []
    now = datetime.now(timezone.utc)
    unrelated = dict(
        content_id="sleep-article", version_no=1, content_type="U2",
        topic_key="sleep", title_zh="孩子夜醒与睡眠", summary_zh="夜醒的日常处理。",
        why_fit_zh="适合夜醒问题。", scenario="夜醒", language_code="zh-CN",
        age_min_months=12, age_max_months=36, region_code=None, risk_level="low",
        valid_from=now - timedelta(days=1), valid_until=now + timedelta(days=1),
        canonical_url="https://example.org/sleep", publisher_name="示例",
        verification_id=3, verified_at=now - timedelta(hours=2),
        review_id=4, reviewed_at=now - timedelta(hours=1),
    )
    monkeypatch.setattr(reviewed_content, "fetch_available", lambda **_kw: [unrelated])
    decision, _ = asyncio.run(_decide(
        "请给我关于语言发展的文章", route=_route(english="sleep", chinese="语言发展"),
        ports=_ports(web_calls),
    ))
    assert web_calls == [1]
    assert "sleep-article" not in decision.sources_block


def test_short_cross_language_query_does_not_expand_private_pool(monkeypatch):
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    pool_calls, web_calls = [], []
    monkeypatch.setattr(reviewed_content, "retrieve",
                        lambda *_a, **_kw: pool_calls.append(1) or "synthetic pool source")
    decision, _ = asyncio.run(_decide(
        "睡眠?", route=_route(english="toddler sleep", chinese="睡眠"),
        ports=_ports(web_calls),
    ))
    assert not pool_calls and "reviewed" not in decision.retrieved
