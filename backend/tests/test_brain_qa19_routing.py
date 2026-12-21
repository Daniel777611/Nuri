"""Alpha product turns: the router wanting web must not bypass the owner gate."""
import asyncio
import json
from unittest.mock import AsyncMock

import httpx
import pytest

from backend import main, product_recommendations, runtime
from backend.nuri_core import reviewed_content
from backend.tests.test_brain_qa3_pool import _route
from backend.tests.test_nuri_core import _ports
from backend.tests.test_single_session import _Supabase, _install_turn_dependencies


@pytest.mark.parametrize("stream", [False, True])
@pytest.mark.parametrize("text", [
    "走廊需要 baby gates，能推荐一些产品吗？",
    "Where can I buy IKEA ANTILOP high chair?",
])
@pytest.mark.parametrize("choice", ["revoked", "history_off", "unavailable", "error"])
def test_stale_opt_in_cannot_fall_back_to_generic_web(monkeypatch, stream, text, choice):
    session, owner = "qa19-session", "qa19-owner"
    store = _Supabase([{"id": session, "user_id": owner, "created_at": "2026-12-01T00:00:00Z"}])
    _install_turn_dependencies(monkeypatch, [])
    monkeypatch.setattr(main, "_get_supabase", lambda: store)
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: owner)
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(main, "NURI_PIPELINE", "four_model")
    monkeypatch.setattr(reviewed_content, "enabled", lambda: False)
    monkeypatch.setattr(main, "oai", object())
    monkeypatch.setattr(main, "aoai", object())
    for obj, field in ((main, "_after_turn"), (main, "_require_chat_allowance"),
                       (main._TurnMetrics, "flush"), (main.core_family, "extract_and_upsert_memories"),
                       (main.alpha_usage, "record_attachment")):
        monkeypatch.setattr(obj, field, AsyncMock(return_value=None))
    web = AsyncMock(return_value=[])
    ports = _ports(search_sources=web)
    monkeypatch.setattr(main, "_core_ports", lambda: ports)
    router = AsyncMock(return_value=_route(english="shopping", chinese="商品"))
    monkeypatch.setattr(main, "route_turn", router)
    merchant, catalog = AsyncMock(return_value=None), AsyncMock(return_value=None)
    monkeypatch.setattr(main, "lookup_product_comparison", merchant)
    monkeypatch.setattr(product_recommendations, "recommendation_transition", catalog)
    settings = {"allow_history_training": choice != "history_off",
                "allow_external_content_research": choice != "revoked",
                main.stores.PRIVACY_STORAGE_UNAVAILABLE: choice == "unavailable"}
    permission = AsyncMock(return_value=settings, side_effect=RuntimeError() if choice == "error" else None)
    monkeypatch.setattr(main.stores, "get_privacy", permission)

    async def answer(*args, **kwargs):
        yield "delta", "offline"
        yield "done", {"text": "offline"}

    monkeypatch.setattr(main.core_dialogue_reply, "nuri_reply_stream", answer)
    monkeypatch.setattr(main.core_dialogue_reply, "nuri_reply_sync", lambda *a, **kw: {"text": "offline"})

    async def send():
        body = {"text": text, "client_message_id": "qa19-client-turn", "compare_products": True}
        url = f"/api/chat/sessions/{session}/messages"
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=main.app), base_url="http://test") as http:
            response = await http.post(url + ("/stream" if stream else ""), json=body)
            assert response.status_code == 200
            if stream:
                result = [json.loads(line[6:]) for line in response.text.splitlines() if line.startswith("data: ")][-1]
                assert result["type"] == "done"
            else:
                result = response.json()
            reply, = result["ai_messages"]
            assert reply["text"] == "offline" and not reply.get("transition")
            retry = (await http.post(url, json=body)).json()
            assert retry["replayed"] and retry["ai_messages"][0]["id"] == reply["id"]

    asyncio.run(send())
    permission.assert_awaited_once_with(owner, fail_closed=True)
    router.assert_awaited_once()
    for lookup in (web, merchant, catalog):
        lookup.assert_not_awaited()
    assert "product_turn" not in ports.settings


@pytest.mark.parametrize("text,mandatory,search", [
    ("Where can I buy IKEA ANTILOP high chair?", True, True),
    ("Where can I buy IKEA ANTILOP high chair?", False, False),
    ("推荐几个 baby gates 给我好吗？", False, False),
    ("请给我一段英文的亲子阅读示范视频。", False, True),
])
def test_generic_search_separation_does_not_suppress_mandatory_sources(monkeypatch, text, mandatory, search):
    web = AsyncMock(return_value=[])
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(reviewed_content, "enabled", lambda: False)
    monkeypatch.setattr(main, "_core_ports", lambda: _ports(search_sources=web))
    monkeypatch.setattr(main, "route_turn", AsyncMock(return_value=_route(is_medical=mandatory)))
    user = {"id": "question", "role": "user", "text": text}
    turn = main._Turn({"id": "s"}, "owner", user, [user], {}, None, main.core_temporal.build_context())
    rc = asyncio.run(main._reply_context_four_model(turn, main.UserMessageIn(text=text)))
    assert web.await_count == int(search)
    if not search:
        assert rc.evidence.skipped["web"] == "product_turn"


def test_exact_lookup_uses_current_owner_and_rechecks_new_requests(monkeypatch):
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    allowed = {"allow_history_training": True, "allow_external_content_research": True}
    privacy = AsyncMock(side_effect=[allowed, {}, {**allowed, "allow_history_training": 1}])
    lookup = AsyncMock(return_value=None)
    monkeypatch.setattr(main.stores, "get_privacy", privacy)
    monkeypatch.setattr(main, "lookup_product_comparison", lookup)
    body = main.UserMessageIn(text="Where can I buy IKEA ANTILOP high chair?", compare_products=True)
    for owner in ("first", "first", "other"):
        asyncio.run(main._find_turn_products(body, owner))
    assert [call.args[0] for call in privacy.await_args_list] == ["first", "first", "other"]
    assert all(call.kwargs.get("fail_closed") for call in privacy.await_args_list)
    lookup.assert_awaited_once()
