"""Alpha reply-mode isolation and product delivery. Synthetic data, no provider calls."""
import asyncio
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock

import httpx
import pytest

from backend import alpha_realtime, main, product_recommendations, runtime
from backend.nuri_core import dialogue, dialogue_reply as reply, exemplars, knowledge_store, safety
from backend.tests.test_brain_qa3_focus import _plan
from backend.tests.test_single_session import _Supabase, _install_turn_dependencies


@pytest.fixture
def alpha(monkeypatch):
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    monkeypatch.delenv("NURI_ALPHA_REPLY_MODE", raising=False)


def test_only_testing_has_direct_default(monkeypatch):
    monkeypatch.setenv("NURI_ALPHA_REPLY_MODE", "direct")
    monkeypatch.setenv("NURI_ALPHA_FEATURES", "1")
    monkeypatch.setattr(runtime, "SUPABASE_URL", "https://non-testing.invalid")
    assert not runtime.direct_replies()
    assert "reply_mode" not in main._version_info()


def test_direct_mode_skips_warm_rules_old_prompts_and_shots_with_reversible_switch(alpha, monkeypatch):
    def unexpected(*args, **kwargs):
        raise AssertionError("Old rule lookup or exemplar selection in direct mode")

    monkeypatch.setattr(runtime, "get_supabase", unexpected)
    monkeypatch.setattr(exemplars, "select", unexpected)
    monkeypatch.setattr(dialogue, "_cache", (["old-rule"], float("inf")))
    assert asyncio.run(dialogue.load_directives(None)) == []
    assert asyncio.run(reply.get_style_rules_ctx()) == ""
    assert knowledge_store.internal_rules_ctx("synthetic") == ""
    version = asyncio.run(main.version_info())
    assert version["reply_mode"] == "direct"
    assert version["prompt_version"] == main._prompt_version("stale")

    history = [{"role": "user", "text": "我在考虑要不要换幼儿园。"}]
    plan = _plan(history[0]["text"])
    prompt, window = main._plan_prompt(SimpleNamespace(plan=plan))
    compiled, shots = reply.nuri_messages(history, system_prompt=prompt, history_window=window)
    assert not shots and compiled[0]["content"].startswith(reply.DIRECT_CHAT)
    assert not any(p in prompt for p in [reply.NURI_PERSONA, reply.NURI_JSON_SUFFIX, *reply.CONVERSATION_PROMPTS.values()])
    assert "old-rule" not in prompt and safety.CONTACT_LOCATION_RULE in prompt
    assert plan.reply_mode == "decision" and "动因" in prompt
    linear, count = reply.nuri_messages(history, style_ctx="old-rule", internal_ctx="old-RAG",
                                        profile_ctx="confirmed-test-profile", memory_ctx="test-memory")
    assert not count and "old-rule" not in str(linear) and "old-RAG" not in str(linear)
    assert "confirmed-test-profile" in str(linear) and "test-memory" in str(linear)
    assert asyncio.run(alpha_realtime._load_voice_style(object())) == ""
    voice = alpha_realtime._session("zh-CN", "ctx", save_transcript=False, style="old-rule")["instructions"]
    assert "old-rule" not in voice and reply.NURI_PERSONA not in voice and reply.DIRECT_BASE in voice

    monkeypatch.setenv("NURI_ALPHA_REPLY_MODE", "legacy")
    assert asyncio.run(dialogue.load_directives(None)) == ["old-rule"]
    restored, _ = main._plan_prompt(SimpleNamespace(plan=plan))
    assert reply.CONVERSATION_PROMPTS["decision"] in restored
    assert main._prompt_version("stale") != version["prompt_version"]
    monkeypatch.setenv("NURI_ALPHA_REPLY_MODE", "direct")
    assert main._plan_prompt(SimpleNamespace(plan=plan))[0] == prompt


def test_cannot_open_cards_by_crossing_a_safety_or_privacy_gate(alpha, monkeypatch):
    turn = SimpleNamespace(msgs=[], context_hints={})
    for body in (main.UserMessageIn(text="推荐一些 baby gates", compare_products=False),
                 main.UserMessageIn(text="不要搜索，推荐一些 baby gates", compare_products=True)):
        assert main._turn_product_recommendations(body, turn) is None
    body = main.UserMessageIn(text="推荐一些 baby gates", compare_products=True)
    query = main._turn_product_recommendations(body, turn)
    assert query
    lookup = AsyncMock()
    monkeypatch.setattr(product_recommendations, "recommendation_transition", lookup)
    for tier in ("emergency", "crisis", "medical", "caregiver_harm", "referral", "urgent"):
        rc = main._ReplyContext(evidence=SimpleNamespace(risk_tier=tier))
        assert asyncio.run(main._chat_resources(body, turn, rc, (), query)) is None
        assert asyncio.run(main._resource_answer(body, rc, (), None, query)) is None
    lookup.assert_not_called()


def test_two_locations_get_grounded_explanation_not_just_a_shopping_receipt(alpha):
    body = main.UserMessageIn(text="客厅和走廊都需要一些 baby gates，你可以推荐一些产品吗？")
    query = main._turn_product_recommendations(body, SimpleNamespace(context_hints={}, msgs=[]))
    rc = main._ReplyContext(evidence=SimpleNamespace(risk_tier="none"), plan=_plan(body.text))
    cards = asyncio.run(main._chat_resources(body, None, rc, (), query))
    assert len(cards["offers"]) >= 2
    assert asyncio.run(main._resource_answer(body, rc, (), cards, query)) is None
    system, _ = main._plan_prompt(rc)
    grounded = main._resource_prompt(system, cards, True)
    assert all(o["title"] in grounded and o["url"] not in grounded for o in cards["offers"])
    assert "没有核实" in main._resource_prompt(system, None, True)


@pytest.mark.parametrize("stream", [False, True])
@pytest.mark.parametrize("native", [False, True])
def test_product_links_and_images_are_durable_and_no_second_lookup(alpha, monkeypatch, stream, native):
    session, uid = "fixture-session", "fixture-owner"
    monkeypatch.setattr(main.stores, "get_privacy", AsyncMock(return_value={
        "allow_history_training": True, "allow_external_content_research": True,
    }))
    sb = _Supabase([{"id": session, "user_id": uid, "created_at": "2026-11-01T00:00:00+00:00"}])
    _install_turn_dependencies(monkeypatch, [])
    monkeypatch.setattr(main, "_get_supabase", lambda: sb)
    monkeypatch.setattr(main, "oai", object())
    monkeypatch.setattr(main, "aoai", object())
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: uid)
    rc = main._ReplyContext(evidence=SimpleNamespace(risk_tier="none"))
    monkeypatch.setattr(main, "_reply_context", AsyncMock(return_value=rc))
    for target, name in ((main, "_require_chat_allowance"), (main, "_after_turn"),
                         (main._TurnMetrics, "flush"), (main.core_family, "extract_and_upsert_memories")):
        monkeypatch.setattr(target, name, AsyncMock(return_value=None))

    calls = []
    real = product_recommendations.recommendation_transition

    async def lookup(request, reply, **kwargs):
        calls.append(kwargs.get("catalog_only", False))
        async with httpx.AsyncClient(transport=httpx.MockTransport(
            lambda req: httpx.Response(429) if native else pytest.fail("External lookup without opt-in")
        )) as client:
            return await real(request, reply, client=client, **kwargs)
    monkeypatch.setattr(product_recommendations, "recommendation_transition", lookup)

    async def scenario():
        base = f"/api/chat/sessions/{session}/messages"
        body = {"text": "需要一些 baby gates，你可以推荐一些产品给我吗？", "client_message_id": "fixture-rec-00001",
                "client_context": {"locale": "zh-CN"}}
        if native:
            body["compare_products"] = True
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=main.app), base_url="http://test") as http:
            result = await http.post(base + ("/stream" if stream else ""), json=body)
            assert result.status_code == 200, result.text
            if stream:
                events = [json.loads(line[6:]) for line in result.text.splitlines() if line.startswith("data: ")]
                payload = events[-1]
                assert payload["type"] == "done"
            else:
                payload = result.json()
            msg, = payload["ai_messages"]
            assert payload["version"]["reply_mode"] == "direct"
            retry = (await http.post(base, json=body)).json()
            assert retry["replayed"] and retry["ai_messages"][0]["transition"] == msg["transition"]
            assert retry["version"] == payload["version"]
            return msg

    msg = asyncio.run(scenario())
    assert calls == [not native]
    saved, = [row for row in sb.message_inserts if row["id"] == msg["id"]]
    cards = msg["transition"]
    assert saved["transition"]["offers"] == cards["offers"]
    assert cards["kind"] == "product_comparison" and cards["offers"]
    for offer in cards["offers"]:
        assert offer["image_url"].startswith("https://") and offer["url"].startswith("https://")
        assert (offer["url"] in msg["text"]) is not native
        assert (offer["image_url"] in msg["text"]) is not native
