"""Offline synthetic bilingual corrections and link retries."""
import asyncio
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from fastapi.testclient import TestClient

from backend import alpha_chat_media as media, main
from backend.nuri_core import reviewed_content
from backend.tests.test_alpha_chat_media import _lookup
from backend.tests.test_brain_qa3_pool import _decide, _ports, _route
from backend.tests.test_brain_qa9_reconnect import SID, post, answer
from backend.tests.test_brain_qa12_resources import HISTORY
from backend.tests.test_single_session import _Supabase, _install_turn_dependencies


def _offline(monkeypatch, results=()):
    search = AsyncMock(return_value=list(results))
    monkeypatch.setattr(media, "get_provider", lambda: SimpleNamespace(name="fake", search=search))

    async def covers(rows):
        return rows

    monkeypatch.setattr(media, "_with_article_covers", covers)
    return search


@pytest.mark.parametrize("text,expected", [
    ("不要 videos，请给我一篇亲子共读的文章。", ("article",)),
    ("No more 视频, please find an article on shared reading.", ("article",)),
    ("No more 文章，帮我找个亲子共读视频。", ("video",)),
    ("不要英文视频，换成中文文章。", ("article",)),
    ("別再推薦文章了，改成親子共讀的影片。", ("video",)),
    ("不要视频了，改成英文文章。", ("article",)),
    ("我不要视频，只要英文文章。", ("article",)),
    ("No more videos, just articles on toddler play.", ("article",)),
    ("不要视频，给我一篇亲子共读的article。", ("article",)),
    ("我不想要 videos，只要 articles。", ("article",)),
    ("Please don't 搜索, just give me the video.", ()),
    ("别 search for videos, please send me an article.", ()),
    ("别推荐视频了，之前的文章很好。", ()),
    ("I was just reading an article about toddler play.", ()),
    ("他只要看视频就笑。", ()),
    ("不要帮我搜视频", ()),
    ("不用帮我找文章", ()),
    ("请别帮我推荐视频。", ()),
    ("不要videos，请给我article", ("article",)),
    ("no more视频，请给我文章", ("article",)),
    ("不要视频只要文章", ("article",)),
    ("请不要search for videos。", ()),
    ("不要 videos 只要 articles", ("article",)),
    ("我不要视频 只要文章", ("article",)),
    ("No more videos please find an article about picky eating.", ("article",)),
    ("No more clips, send me an article.", ("article",)),
    ("不要视频，他只要看文章就笑。", ()),
    ("不要视频，改成图片", ("image",)),
])
def test_accept_only_the_positive_kind(text, expected):
    assert media.requested_media(text, HISTORY) == expected


@pytest.mark.parametrize("allow", [False, True])
@pytest.mark.parametrize("earlier,locale,lang,marker", [
    ("Please show me an English video about shared reading.", "zh-CN", "en", "77arbp2TjXQ"),
    ("给我英文的亲子共读视频。", "zh-CN", "en", "77arbp2TjXQ"),
    ("给我亲子共读的中文视频。", "en", "zh", "djmsFyGswxw"),
    ("不要读绘本的视频，给我一篇关于幼儿挑食的英文文章。", "zh-CN", "en", "cdc.gov"),
    ("不要绘本视频，改成幼儿挑食的繁體中文文章。", "en", "zh", "/tc_chi/"),
])
def test_bare_link_preserves_last_accepted_language(monkeypatch, earlier, locale, lang, marker, allow):
    search = _offline(monkeypatch)
    history = HISTORY + [{"role": "user", "text": earlier}, {"role": "ai", "text": "好的。"}]
    result = _lookup("链接呢？", locale=locale, history=history, allow_history=allow)
    assert result and marker in result["items"][0]["url"]
    if allow:
        search.assert_awaited_once()
        assert search.await_args.args[0].lang == lang
    else:
        search.assert_not_awaited()


@pytest.mark.parametrize("text", [
    "别给我发亲子共读视频了，请给我幼儿挑食的英文文章。",
    "No more 绘本视频，please find an English article about picky eating.",
    "不要影片請給我幼兒挑食的英文文章",
    "不要绘本视频请给我幼儿挑食的英文文章",
])
def test_rejected_subject_is_absent_even_on_next_link(monkeypatch, text):
    search = _offline(monkeypatch)
    stale = SimpleNamespace(ok=True, is_medical=False, topic="绘本", search_query="shared reading",
                            search_query_zh="绘本")
    history = HISTORY + [{"role": "user", "text": text}, {"role": "ai", "text": "不再推荐绘本视频。"}]
    for current, h in [(text, HISTORY), ("链接呢？", history)]:
        search.reset_mock()
        assert media.requested_media(current, h) == ("article",)
        result = _lookup(current, history=h, route=stale, locale="zh-CN", allow_history=True)
        assert result and "cdc.gov" in result["items"][0]["url"]
        search.assert_awaited_once()
        request = search.await_args.args[0]
        assert request.lang == "en" and "picky" in request.query
        assert "reading" not in request.query and "绘本" not in request.query


@pytest.mark.parametrize("text", ["Please don't 搜索，给我说明一下", "别 search for videos, please explain."])
@pytest.mark.parametrize("medical", [False, True])
def test_cross_language_opt_out_and_required_source(monkeypatch, text, medical):
    web, pool = [], []
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    monkeypatch.setattr(reviewed_content, "retrieve", lambda *a, **kw: pool.append(1) or "pool")
    decision, verdict = asyncio.run(_decide(text, route=_route(is_medical=medical), ports=_ports(web)))
    assert not pool and bool(web) is medical
    assert bool(decision.sources_block) is medical and verdict.require_sources is medical
    assert not media.requested_media(text, HISTORY)


def test_explicit_new_language_and_subject_do_not_inherit_previous(monkeypatch):
    search = _offline(monkeypatch)
    history = [{"role": "user", "text": "给我绘本朗读的英文视频。"}]
    result = _lookup("请给我关于幼儿挑食的中文文章", locale="en", history=history, allow_history=True)
    assert result and "/sc_chi/" in result["items"][0]["url"]
    assert search.await_args.args[0].lang == "zh"
    assert "挑食" in search.await_args.args[0].query


@pytest.mark.parametrize("text", [
    "不要亲子共读的视频，请给我关于幼儿挑食的文章",
    "No more videos about reading. Please find an article about picky eating.",
])
def test_mixed_request_cannot_search_stale_route_or_match_declined_pool_topic(monkeypatch, text):
    web, pool = [], []
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    monkeypatch.setattr(reviewed_content, "retrieve", lambda q, **kw: pool.append(q) or "ok")
    decision, _ = asyncio.run(_decide(
        text, route=_route(english="shared reading", chinese="亲子共读"), ports=_ports(web)))
    assert not web and not decision.search_results
    assert len(pool) == 1 and ("挑食" in pool[0] or "picky" in pool[0])
    assert "共读" not in pool[0] and "reading" not in pool[0]


@pytest.mark.parametrize("text", ["请不要search for videos。", "不要帮我搜视频", "不用帮我找文章"])
def test_negative_helper_or_missing_whitespace_cannot_open_web_search(text):
    assert reviewed_content.skip_optional_search(text)


def test_declined_video_and_a_conditional_are_not_an_article_request():
    assert reviewed_content.resource_refused("不要视频，他只要看文章就笑。")
    assert reviewed_content.resource_selection("不要视频，改成图片") == "改成图片"
    assert not reviewed_content.skip_optional_search("No more videos please find an article about picky eating.")


@pytest.mark.parametrize("stream", [False, True])
def test_format_switch_then_link_and_cross_transport_replay(monkeypatch, stream):
    sb = _Supabase([{"id": SID, "user_id": "fixture", "title": "test",
                     "created_at": "2026-01-01T00:00:00+00:00"}])
    monkeypatch.setattr(main, "_get_supabase", lambda: sb)
    monkeypatch.setattr(main.runtime, "alpha_features_available", lambda: True)
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "fixture")
    _install_turn_dependencies(monkeypatch, [])
    for client_name in ("oai", "aoai"):
        monkeypatch.setattr(main, client_name, object())
    for obj, name in [(main, "_require_chat_allowance"), (main, "_after_turn"),
                      (main._TurnMetrics, "flush"), (main.core_family, "extract_and_upsert_memories"),
                      (main.core_dialogue_reply, "style_rules_fingerprint")]:
        monkeypatch.setattr(obj, name, AsyncMock(return_value=None))
    context = main._ReplyContext(evidence=SimpleNamespace(risk_tier="none"))
    monkeypatch.setattr(main, "_reply_context", AsyncMock(return_value=context))
    monkeypatch.setattr(main.stores, "get_privacy", AsyncMock(
        return_value={"allow_external_content_research": False}))
    search = _offline(monkeypatch)
    with TestClient(main.app) as client:
        for i, text in enumerate(["No more 绘本视频，please find an English article about picky eating.", "链接呢？"]):
            body = {"text": text, "client_message_id": f"qa14-retry-{i}",
                    "include_media": True, "client_context": {"locale": "zh-CN"}}
            reply, = answer(post(client, body, stream), stream)["ai_messages"]
            assert "cdc.gov" in reply["transition"]["items"][0]["url"]
            replay, = answer(post(client, body, not stream), not stream)["ai_messages"]
            assert replay["id"] == reply["id"] and replay["transition"] == reply["transition"]
    search.assert_awaited_once()
    assert "picky" in search.await_args.args[0].query and "绘本" not in search.await_args.args[0].query
    assert [row["role"] for row in sb.message_inserts] == ["user", "ai"] * 2
