"""Non-medical opt-outs across knowledge, attachments and direct replies (offline)."""
import asyncio
import json
from unittest.mock import AsyncMock

import pytest
from fastapi.testclient import TestClient

from backend import alpha_chat_media as media, main
from backend.nuri_core import reviewed_content
from backend.nuri_core.orchestrator import run_turn_context
from backend.tests.test_brain_qa3_pool import _decide, _ports, _route
from backend.tests.test_nuri_core import _ports as core_ports

HISTORY = [
    {"role": role, "text": value}
    for role, value in (
        ("user", "我想判断要不要换班。"),
        ("ai", "是什么让你考虑换班？"),
        ("user", "不是因为费用。只有我能接送，下午四点前赶不到。"),
        ("ai", "那就先看接送时段。"),
        ("user", "Can you share an English video on toddler play?"),
        ("ai", "Here are some videos."),
    )
]


@pytest.mark.parametrize("text", [
    "请不要给我推荐视频了。我只想说说。",
    "只想說說，不用給我找影片。",
    "No more videos or articles. Just listen.",
    "Please don’t search for articles, just listen.",
    "I don’t need any videos. Can you just listen?",
    "Please just listen.",
])
def test_listening_wins_even_if_router_repeats_prior_request(monkeypatch, text):
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    pool = []
    monkeypatch.setattr(reviewed_content, "retrieve", lambda *_a, **kw: pool.append(1) or "old pool")
    web = AsyncMock(return_value=["old web"])
    route = AsyncMock(return_value=_route(english="toddler play", chinese="亲子互动"))
    history = [*HISTORY, {"role": "user", "text": text}]
    result = asyncio.run(run_turn_context(
        history=history, user_text=text, uid="qa12", context_hints={},
        ports=core_ports(search_sources=web), route_turn=route,
    ))
    assert result.plan.reply_mode == "listen"
    assert not result.plan.proactive
    web.assert_not_awaited()
    assert not pool and not result.evidence.sources_block
    assert result.evidence.skipped["web"] == "user_declined"
    assert not media.requested_media(text, history)


@pytest.mark.parametrize("text", [
    "别再给我发资料，也别再搜了。",
    "不用搜，先给我解释一下视频里的意思。",
    "不要推薦影片了，也別搜尋。",
    "Please don’t search for articles about switching schools.",
    "Stop looking up videos for me.",
    "No more searches, please. Can you explain the article?",
])
def test_stop_search_is_not_a_media_request(monkeypatch, text):
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    pool, web = [], []
    monkeypatch.setattr(reviewed_content, "retrieve", lambda *_a, **kw: pool.append(1) or "pool")
    decision, _ = asyncio.run(_decide(text, route=_route(), ports=_ports(web)))
    assert not pool and not web and not decision.sources_block
    assert not media.requested_media(text, HISTORY)


@pytest.mark.parametrize("text,expected", [
    ("No more videos, please find an article about toddler play instead.", ("article",)),
    ("不要视频，请给我一篇关于亲子共读的文章。", ("article",)),
    ("I don't want articles. Can you show me a video on shared reading?", ("video",)),
    ("请给我一个绘本朗读的视频，不要文章。", ("video",)),
    ("不要给建议只给我一篇文章", ("article",)),
    ("Don't give me advice just find an article", ("article",)),
    ("Don't search just find an article", ()),
    ("别搜索只给我一篇文章", ()),
    ("I don't want advice just show me a video about shared reading", ("video",)),
    ("How do I stop tantrums? Please find a video.", ("video",)),
    ("别给我发链接，直接说怎么做就行。", ()),
    ("Don't send me any articles, please.", ()),
    ("I don't need any images or videos.", ()),
    ("不用给我视频和文章。", ()),
    ("不用推薦影片，請給我親子共讀的文章。", ("article",)),
    ("I can't find the video. Can you send the link?", ("video",)),
    ("我不想换班，请给我一篇文章。", ("article",)),
    ("Please show me an English video about shared reading.", ("video",)),
])
def test_keep_only_current_positive_request_after_long_history(text, expected):
    assert media.requested_media(text, HISTORY) == expected


@pytest.mark.parametrize("is_medical", [True, False])
def test_router_safety_still_precedes_listening(monkeypatch, is_medical):
    web = []
    monkeypatch.setattr(reviewed_content, "enabled", lambda: False)
    decision, verdict = asyncio.run(_decide(
        "I just need to vent. Please don’t search.", route=_route(is_medical=is_medical), ports=_ports(web),
    ))
    assert verdict.require_sources is is_medical
    assert bool(web) is is_medical
    assert bool(decision.sources_block) is is_medical


@pytest.mark.parametrize("text,expected", [
    ("孩子不听我说话怎么办？", ()),
    ("宝宝会听我说话吗？", ()),
    ("I don’t want advice. Could you share a specific article on reading?", ("article",)),
    ("I don’t want advice, but I need a video about shared reading", ("video",)),
    ("我不需要建议，请给我一篇关于幼儿亲子共读的文章。", ("article",)),
    ("请先不要建议，告诉我今天是星期几。", ()),
])
def test_listening_must_not_suppress_a_different_current_task(text, expected):
    from backend.nuri_core import brain_v2

    assert brain_v2.conversation_mode(text, HISTORY) != "listen"
    assert media.requested_media(text, HISTORY) == expected


def test_link_after_correction_uses_only_the_accepted_format_and_topic(monkeypatch):
    corrected = "不要给我发亲子共读的视频了，请给我一篇关于幼儿挑食的文章。"
    history = HISTORY + [{"role": "user", "text": corrected}, {"role": "ai", "text": "好的。"}]
    assert media.requested_media("链接呢？", history) == ("article",)
    provider = AsyncMock(return_value=[])
    monkeypatch.setattr(media, "get_provider", lambda: type("Fake", (), {"name": "offline", "search": provider})())
    async def no_network(rows):
        return rows
    monkeypatch.setattr(media, "_with_article_covers", no_network)
    asyncio.run(media.find_chat_media(
        "链接呢？", ("article",), route=None, locale="zh-CN", allow_history=True,
        existing=[], children=[], history=history,
    ))
    provider.assert_awaited_once()
    query = provider.await_args.args[0].query
    assert "挑食" in query and "共读" not in query


def test_vague_link_cannot_reopen_a_declined_topic_but_new_subject_can():
    stopped = HISTORY + [
        {"role": "user", "text": "No more videos. Just listen."},
        {"role": "ai", "text": "I'm listening."},
    ]
    assert not media.requested_media("Where is the link?", stopped)
    assert media.requested_media("Find me a video about shared reading.", stopped) == ("video",)


@pytest.mark.parametrize("stream", [False, True])
def test_chat_switch_from_refusal_to_resource_then_no_verified_hit(monkeypatch, stream):
    from backend.tests.test_single_session import _Supabase, _install_turn_dependencies
    from backend.tests.test_brain_qa2_failure import FakeProvider

    model = FakeProvider()
    model.failure = None
    db = _Supabase([dict(id="qa12", user_id="owner", title="test", created_at="2026-12-20T00:00:00Z")])
    for i, row in enumerate(HISTORY):
        db.message_inserts.append(dict(row, id=f"prior-{i}", session_id="qa12",
                                       created_at=f"2026-12-20T00:00:0{i}Z"))
    _install_turn_dependencies(monkeypatch, [])
    monkeypatch.setattr(main.runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(main, "_get_supabase", lambda: db)
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "owner")
    monkeypatch.setattr(main, "oai", model.sync)
    monkeypatch.setattr(main, "aoai", model.async_client)
    reply = main.core_dialogue_reply
    monkeypatch.setattr(reply, "oai", model.sync)
    monkeypatch.setattr(reply, "aoai", model.async_client)
    monkeypatch.setattr(reply.llm_usage, "record", lambda *a, **kw: None)
    monkeypatch.setattr(reply.llm_usage, "arecord", AsyncMock(return_value=None))
    monkeypatch.setattr(reply, "style_rules_fingerprint", AsyncMock(return_value=None))
    monkeypatch.setattr(main.stores, "get_privacy", AsyncMock(return_value={"allow_external_content_research": False}))
    monkeypatch.setattr(main, "_reply_context", AsyncMock(return_value=main._ReplyContext()))
    monkeypatch.setattr(main._TurnMetrics, "flush", AsyncMock(return_value=None))
    for fn in ("_after_turn", "_require_chat_allowance"):
        monkeypatch.setattr(main, fn, AsyncMock(return_value=None))
    monkeypatch.setattr(main.alpha_usage, "record_attachment", AsyncMock(return_value=None))
    monkeypatch.setattr(main.core_family, "extract_and_upsert_memories", AsyncMock(return_value=None))
    lookup = AsyncMock(return_value=None)
    monkeypatch.setattr(main, "lookup_product_comparison", lookup)
    provider = AsyncMock(return_value=[])
    monkeypatch.setattr(media, "get_provider", lambda: type("Offline", (), {"name": "fixture", "search": provider})())

    url = "/api/chat/sessions/qa12/messages" + ("/stream" if stream else "")
    with TestClient(main.app) as client:
        def send(key, text):
            res = client.post(url, json={"text": text, "client_message_id": key, "include_media": True,
                                       "compare_products": True, "client_context": {"locale": "en"}})
            assert res.status_code == 200
            if stream:
                events = [json.loads(s[6:]) for s in res.text.splitlines() if s.startswith("data: ")]
                assert events[-1]["type"] == "done"
                reply, = events[-1]["ai_messages"]
                assert "".join(e["text"] for e in events if e["type"] == "delta") == reply["text"]
            else:
                reply, = res.json()["ai_messages"]
            return reply

        denied = "I don't need any videos or shopping links, please just listen."
        first = send("qa12-denied", denied)
        assert first["text"] == "真实回答" and not first.get("transition")
        assert send("qa12-denied", denied)["id"] == first["id"]
        lookup.assert_not_awaited()
        provider.assert_not_awaited()
        request = "Find an English video about stroller wheel replacement."
        second = send("qa12-reopened", request)
        assert not second.get("transition") and "couldn’t verify" in second["text"]
        assert "http" not in second["text"]
        assert send("qa12-reopened", request)["id"] == second["id"]
        assert model.calls == 1 and provider.await_count == 1
        assert len([r for r in db.message_inserts if r["role"] == "ai"]) == len(HISTORY) // 2 + 2
