"""Synthetic product follow-ups at the discovery and chat boundaries."""
import asyncio
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock

import httpx
import pytest

from backend import main, product_recommendations as products
from backend.tests.test_brain_qa17_direct import alpha
from backend.tests.test_single_session import _Supabase, _install_turn_dependencies


def _pair(text, answer="下方是商品卡。", **transition):
    return [{"role": "user", "text": text},
            {"role": "ai", "text": answer, "transition": {"kind": "product_comparison", **transition}}]


@pytest.mark.parametrize("text", ["这些多少钱？", "How much are these?", "图片和链接呢？", "Send the links for those."])
def test_price_followup_traces_adjacent_cards_only(text):
    history = (_pair("推荐玩具") + _pair("不要玩具了，改成绘本，给我图片和链接") +
               _pair("把刚才这些的图片和链接给我"))
    result = products.requested_recommendations(text, history + [{"role": "user", "text": text}])
    assert result and result.categories == ("books",)
    assert "玩具" not in result.previous_reply


@pytest.mark.parametrize("text", [
    "不想买玩具", "不要再推荐绘本了", "No more toy recommendations please",
    "这些多少钱？", "How much are these?",
])
def test_denial_or_unresolved_reference_never_becomes_sku_search(alpha, monkeypatch, text):
    lookup = AsyncMock(return_value=None)
    monkeypatch.setattr(main, "lookup_product_comparison", lookup)
    monkeypatch.setattr(main, "_product_research_permitted", AsyncMock(return_value=True))
    body = main.UserMessageIn(text=text, compare_products=True)
    assert not main._turn_product_recommendations(body, SimpleNamespace(context_hints={}, msgs=[]))
    asyncio.run(main._find_turn_products(body, "synthetic"))
    lookup.assert_not_awaited()


@pytest.mark.parametrize("barrier", [
    [{"role": "user", "text": "怎么收纳？"}, {"role": "ai", "text": "请把玩具放进抽屉。"}],
    [{"role": "user", "text": "不买绘本了"}, {"role": "ai", "text": "好的，不再推荐绘本。"}],
    [{"role": "user", "text": "聊作息"}, {"role": "ai", "text": "先聊作息。"}],
    [{"role": "user", "text": "换个话题"}],
    _pair("推荐绘本", status="no_results"),
    _pair("给我上面的视频链接"),
    _pair("不要再推荐玩具了"),
])
def test_unrelated_or_refused_turn_breaks_reference(barrier):
    text = "把刚才这些的图片和链接给我"
    history = _pair("推荐玩具") + barrier + [{"role": "user", "text": text}]
    assert products.requested_recommendations(text, history) is None


@pytest.mark.parametrize("text,expected", [
    ("换成绘本吧", ("books",)), ("Switch to books instead", ("books",)),
    ("玩具不要了，只要绘本", ("books",)), ("绘本，不要再推荐玩具", ("books",)),
    ("換成遊戲圍欄，別推薦安全門欄", ("playpens",)),
    ("Show me books instead of toys", ("books",)),
    ("只要绘本的图和链接，不要玩具", ("books",)),
    ("不要绘本，改玩具，再换成安全门栏", ("safety_gates",)),
    ("No toys or books, recommend baby gates", ("safety_gates",)),
    ("Don't recommend toys, show me strollers instead", ("strollers",)),
    ("推荐绘本和玩具，不要奶瓶", ("books", "toys")),
])
def test_new_selection_replaces_the_old_one(text, expected):
    result = products.requested_recommendations(text, _pair("推荐玩具"))
    assert result and result.categories == expected


def test_switch_without_a_shopping_turn_is_not_an_order():
    assert products.requested_recommendations("换成绘本吧", []) is None
    assert products.requested_recommendations("换成绘本吧", [
        {"role": "ai", "text": "睡前让孩子拿着玩具。"}]) is None


def test_new_subject_has_no_earlier_age_or_named_item():
    history = _pair("推荐适合 8 个月的玩具，叠叠杯")
    result = products.requested_recommendations("请给我绘本图片和链接", history)
    assert result and result.categories == ("books",)
    assert not result.previous_reply and result.age_months is None


@pytest.mark.parametrize("stream_first", [True, False])
def test_switch_and_references_survive_persistence_and_cross_transport_retry(alpha, monkeypatch, stream_first):
    uid, session = "synthetic-owner", "qa32-fixture"
    sb = _Supabase([{"id": session, "user_id": uid, "created_at": "2026-12-01T00:00:00+00:00"}])
    _install_turn_dependencies(monkeypatch, [])
    monkeypatch.setattr(main, "_get_supabase", lambda: sb)
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: uid)
    monkeypatch.setattr(main.stores, "get_privacy", AsyncMock(return_value={
        "allow_history_training": True, "allow_external_content_research": True,
    }))
    for target, name in ((main, "_require_chat_allowance"), (main, "_after_turn"),
                         (main._TurnMetrics, "flush"), (main.core_family, "extract_and_upsert_memories"),
                         (main.alpha_usage, "record_attachment"), (main, "lookup_product_comparison")):
        monkeypatch.setattr(target, name, AsyncMock(return_value=None))
    monkeypatch.setattr(main, "oai", object())
    monkeypatch.setattr(main, "aoai", object())
    rc = main._ReplyContext(evidence=SimpleNamespace(risk_tier="none"))
    monkeypatch.setattr(main, "_reply_context", AsyncMock(return_value=rc))

    async def reply_stream(*args, **kwargs):
        yield "delta", "offline"
        yield "done", {"text": "offline"}

    monkeypatch.setattr(main.core_dialogue_reply, "nuri_reply_sync", lambda *a, **kw: {"text": "offline"})
    monkeypatch.setattr(main.core_dialogue_reply, "nuri_reply_stream", reply_stream)
    calls = []
    real = products.recommendation_transition

    async def lookup(request, reply, **kwargs):
        calls.append(request.categories)
        return await real(request, reply, locale=kwargs["locale"], catalog_only=True)

    monkeypatch.setattr(products, "recommendation_transition", lookup)
    turns = [
        ("给我玩具图片和链接", "toys"),
        ("不要玩具了，改成绘本，给我图片和链接", "books"),
        ("把刚才这些的图片和链接给我", "books"),
        ("这些多少钱？", "books"),
        ("帮我把阅读安排到周末。", None),
        ("这些多少钱？", None),
        ("不要再推荐玩具了。", None),
        ("推荐绘本的图片和链接", "books"),
        ("只要第二本的图片和链接", "books"),
        ("这个多少钱？", "books"),
    ]

    async def scenario():
        base = f"/api/chat/sessions/{session}/messages"
        chosen = None
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=main.app), base_url="http://test") as http:
            for i, (text, category) in enumerate(turns):
                body = {"text": text, "compare_products": True, "include_media": False,
                        "client_message_id": f"qa32-synthetic-turn-{i}", "client_context": {"locale": "zh-CN"}}
                for retry, stream in enumerate((stream_first, not stream_first)):
                    result = await http.post(base + ("/stream" if stream else ""), json=body)
                    assert result.status_code == 200, result.text
                    if stream:
                        payload = [json.loads(s[6:]) for s in result.text.splitlines() if s.startswith("data: ")][-1]
                        assert payload["type"] == "done", payload
                    else:
                        payload = result.json()
                    msg, = payload["ai_messages"]
                    if retry:
                        assert payload["replayed"] and msg["id"] == original["id"]
                        assert msg.get("transition") == original.get("transition")
                    else:
                        original = msg
                    saved, = [row for row in sb.message_inserts if row["id"] == msg["id"]]
                    cards = msg.get("transition")
                    if category:
                        assert cards and saved["transition"]["offers"] == cards["offers"], (i, calls)
                        expected = {item.title for item in products._CATALOG if item.category == category}
                        assert cards["offers"]
                        if text == "推荐绘本的图片和链接":
                            chosen = cards["offers"][1]
                        if text in ("只要第二本的图片和链接", "这个多少钱？"):
                            assert cards["offers"] == [chosen]
                        for offer in cards["offers"]:
                            assert offer["title"] in expected
                            assert offer["image_url"].startswith("https://") and offer["url"].startswith("https://")
                    else:
                        assert not cards

    asyncio.run(scenario())
    assert calls == [(category,) for _, category in turns if category]
    main.lookup_product_comparison.assert_not_awaited()


@pytest.mark.parametrize("key", ["user_id", "session_id"])
def test_no_resolution_across_mixed_contexts(key):
    history = _pair("推荐玩具") + _pair("把刚才这些的图片和链接给我")
    for i, row in enumerate(history):
        row[key] = "old" if i < 2 else "new"
    assert not products.requested_recommendations("这些多少钱？", history)


@pytest.mark.parametrize("text", ["别再给我玩具图片和链接", "请不要再给我安全门栏链接", "No more baby gate links"])
def test_refusal_cannot_restart_as_generic_search(alpha, text):
    body = main.UserMessageIn(text=text, compare_products=True, include_media=True)
    turn = SimpleNamespace(msgs=_pair("推荐玩具"))
    assert main._is_product_turn(body, turn)
    assert not main._turn_media_kinds(body, turn)
    assert not products.requested_recommendations(text, turn.msgs)


def test_tidy_up_is_not_a_product_recommendation():
    history = [{"role": "user", "text": "怎么收纳？"}, {"role": "ai", "text": "建议把玩具放进抽屉。"}]
    assert not products.requested_recommendations("把这些图片和链接给我", history)


def test_no_prior_card_needed_for_explicit_positive_request():
    assert products.requested_recommendations("Show me books instead of toys", []).categories == ("books",)
    assert not products.block_exact_fallback("Just compare prices for IKEA ANTILOP")


@pytest.mark.parametrize("text", [
    "推荐绘本和玩具，算了，不要玩具", "推荐绘本和玩具，别再给我玩具了",
    "Show me books and toys, but skip toys", "推荐绘本和叠叠杯，不要玩具",
])
def test_last_exclusion_vetoes_earlier_positive_in_current_turn(text):
    assert products.requested_recommendations(text, []).categories == ("books",)
    assert products.requested_recommendations("这些多少钱？", _pair(text)).categories == ("books",)


def test_opt_out_cannot_be_undone_by_assistant_echo():
    history = _pair("推荐玩具") + [
        {"role": "user", "text": "不要玩具了"}, {"role": "ai", "text": "之前推荐的是玩具。"},
    ]
    assert not products.requested_recommendations("这些多少钱？", history)
