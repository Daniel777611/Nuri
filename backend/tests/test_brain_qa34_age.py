"""Synthetic local-day, child disambiguation and transport checks for Alpha resources."""
from datetime import date, datetime, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from fastapi.testclient import TestClient

from backend import main, product_recommendations as products
from backend.alpha_milestones import child_age
from backend.tests.test_brain_qa9_reconnect import SID, post, answer
from backend.tests.test_brain_qa14_media import _offline
from backend.tests.test_brain_qa32_context import _pair
from backend.tests.test_single_session import _Supabase, _install_turn_dependencies

KNOWN = {"id": "c1", "nickname": "小橙", "birth_date": "2025-06-01"}
UNKNOWN = {"id": "c2", "nickname": "小橙子", "birth_date": ""}


@pytest.mark.parametrize("text,children", [
    ("给孩子推荐玩具", [KNOWN, UNKNOWN]),
    ("给小橙子推荐玩具", [UNKNOWN, KNOWN]),
    ("给朋友的孩子推荐玩具", [KNOWN]),
    ("不是小橙，推荐玩具", [KNOWN]),
    ("给两个孩子推荐玩具", [KNOWN, UNKNOWN]),
])
def test_no_sibling_or_outsider_guess(text, children):
    assert child_age(text, children, []) is None


@pytest.mark.parametrize("text,expected", [
    ("不是小橙子，是小橙，给我发育里程碑视频", 12),
    ("最近3个月小橙喜欢积木，推荐玩具", 12),
    ("這2個月常出門，想給小橙買玩具", 12),
    ("We moved 2 months ago. Find toys for an 8-month-old.", 8),
    ("过去2个月小橙爱玩球，给1岁2个月的宝宝推荐玩具", 14),
    ("不是8个月，是11个月，推荐玩具", 11),
    ("小橙已经8个月了，适合什么玩具？", 8),
    ("小橙接近14个月，想看看发育里程碑视频", 14),
    ("最近3个月大家都在出差，小橙喜欢球", 12),
    ("Find age appropriate toys for 8 months old.", 8),
])
def test_age_override_and_correction(text, expected):
    assert child_age(text, [KNOWN, UNKNOWN], [], on=date(2026, 6, 1)) == expected


@pytest.mark.parametrize("first,kids,expected", [
    ("给小橙推荐玩具", [KNOWN, UNKNOWN], 12),
    ("给朋友的孩子推荐玩具", [KNOWN], None),
    ("给8个月大的宝宝推荐玩具", [KNOWN], 8),
    ("给小橙子推荐玩具", [KNOWN, UNKNOWN], None),
])
def test_price_then_image_retry_keeps_parent_subject(first, kids, expected):
    history = _pair(first) + _pair("这些多少钱？")
    request = products.requested_recommendations("图片和链接呢？", history, children=kids, on=date(2026, 6, 1))
    assert request and request.age_months == expected


def test_assistant_can_supply_title_but_not_age():
    history = [{"role": "ai", "text": "给3个月的宝宝推荐玩具：假装电话。"}]
    request = products.requested_recommendations("图片和链接呢？", history)
    assert request and request.age_months is None and "假装电话" in request.previous_reply


@pytest.mark.parametrize("stream", [False, True])
@pytest.mark.parametrize("zone,birthday", [("America/Chicago", False), ("Asia/Shanghai", True)])
@pytest.mark.parametrize("video", [False, True])
def test_local_birthday_during_same_utc_hour_and_replay(monkeypatch, stream, zone, birthday, video):
    sb = _Supabase([{"id": SID, "user_id": "fixture", "title": "test",
                     "created_at": "2026-01-01T00:00:00+00:00"}])
    monkeypatch.setattr(main, "_get_supabase", lambda: sb)
    monkeypatch.setattr(main.runtime, "alpha_features_available", lambda: True)
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "fixture")
    _install_turn_dependencies(monkeypatch, [])
    monkeypatch.setattr(main.core_family_store, "load_profile", AsyncMock(return_value=({}, [KNOWN.copy()])))
    build = main.core_temporal.build_context
    instant = datetime(2026, 6, 1, 1, tzinfo=timezone.utc)
    monkeypatch.setattr(main.core_temporal, "build_context",
                        lambda timezone_name=None, **kw: build(timezone_name, now_utc=instant))
    for client_name in ("oai", "aoai"):
        monkeypatch.setattr(main, client_name, object())
    for obj, name in [(main, "_require_chat_allowance"), (main, "_after_turn"),
                      (main._TurnMetrics, "flush"), (main.core_family, "extract_and_upsert_memories"),
                      (main.core_dialogue_reply, "style_rules_fingerprint"), (main.alpha_usage, "record_attachment")]:
        monkeypatch.setattr(obj, name, AsyncMock(return_value=None))
    context = main._ReplyContext(evidence=SimpleNamespace(risk_tier="none"))
    monkeypatch.setattr(main, "_reply_context", AsyncMock(return_value=context))
    monkeypatch.setattr(main.stores, "get_privacy", AsyncMock(
        return_value={"allow_external_content_research": False}))
    search = _offline(monkeypatch)
    text = "给我小橙的发育里程碑视频，只要英文" if video else "最近3个月小橙很喜欢积木，推荐一些玩具，给我图片和链接"
    body = {"text": text, "client_message_id": "qa34-birthday",
            "include_media": True, "client_context": {"locale": "zh-CN", "timezone": zone}}
    with TestClient(main.app) as client:
        reply, = answer(post(client, body, stream), stream)["ai_messages"]
        cards = reply["transition"]
        if video:
            assert cards["items"][0]["video_id"] == ("GqV34gup6TQ" if birthday else "2zEEh4hM7dw")
        else:
            titles = [item["title"] for item in cards["offers"]]
            assert "IKEA UPPSTÅ Stack & Nest Cups" in titles
            assert ("IKEA UPPSTÅ Stacking Rings" in titles) == birthday
        replay, = answer(post(client, body, not stream), not stream)["ai_messages"]
        assert replay["id"] == reply["id"] and replay["transition"] == cards
    search.assert_not_awaited()
    assert [row["role"] for row in sb.message_inserts] == ["user", "ai"]
