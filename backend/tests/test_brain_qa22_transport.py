"""Synthetic HTTP/SSE requests, inspecting the assembled model inputs."""

import json

import pytest
from fastapi.testclient import TestClient

from backend import main
from backend.nuri_core import dialogue_reply, family
from backend.tests.test_brain_qa2_failure import env
from backend.tests.test_nuri_core import _async, _ports, _route_turn


# Restore only the real context/prompt assembly that QA2's provider fixture stubs.
_CONTEXT = main._reply_context
_PROMPT = main._plan_prompt
_MESSAGES = dialogue_reply.nuri_messages


@pytest.mark.parametrize("stream", [False, True])
@pytest.mark.parametrize("corrected", [False, True])
@pytest.mark.parametrize("subject", ["", "Milo", "Luna"])
def test_later_turn_model_input_and_retry(env, monkeypatch, stream, corrected, subject):
    provider, db, _ = env
    provider.failure = None
    sent = []
    monkeypatch.setattr(main, "_reply_context", _CONTEXT)
    monkeypatch.setattr(main, "_plan_prompt", _PROMPT)
    monkeypatch.setattr(dialogue_reply, "nuri_messages", _MESSAGES)
    monkeypatch.setattr(main, "NURI_PIPELINE", "four_model")
    monkeypatch.setattr(main, "route_turn", _route_turn)
    if subject:
        siblings = [{"id": "qa23-a", "nickname": "Milo"}, {"id": "qa23-b", "nickname": "Luna"}]
        monkeypatch.setattr(main.core_family_store, "load_profile", _async(({}, siblings)))
    ports = _ports(conversation_state=_async(("摘要甲：周三出门", 77)),
                   standing_context=_async("必须带上防护用品"),
                   memory_context=_async("记忆乙：周三出门\n喜欢绘本"),
                   follow_up_context=_async("跟进丙：周三出门"))
    monkeypatch.setattr(main, "_core_ports", lambda: ports)
    prefix = "Milo" if subject else ""
    for i, text in enumerate([prefix + "不是周三，是周五。" if corrected else "下午出发。",
                              "带上书。", "先吃饭。"]):
        db.message_inserts.append(dict(id=f"msg-{i}", role="user", text=text,
                                       session_id="session-a", created_at=f"2026-01-01T12:0{i}:00Z"))

    def sync(**kwargs):
        sent.append(kwargs["messages"])
        return provider.create_sync(**kwargs)

    async def streaming(**kwargs):
        sent.append(kwargs["messages"])
        return await provider.create_stream(**kwargs)

    monkeypatch.setattr(provider.sync.chat.completions, "create", sync)
    monkeypatch.setattr(provider.async_client.chat.completions, "create", streaming)
    url = "/api/chat/sessions/session-a/messages"
    body = {"text": subject + "还要带什么？", "client_message_id": "qa22-original-request"}
    family.clear_cache()
    try:
        with TestClient(main.app) as client:
            response = client.post(url + ("/stream" if stream else ""), json=body)
            assert response.status_code == 200
            if stream:
                events = [json.loads(x[6:]) for x in response.text.splitlines() if x.startswith("data: ")]
                assert events[-1]["type"] == "done"
            assert client.post(url, json=body).json()["replayed"]
    finally:
        family.clear_cache()
    messages, = sent
    encoded = json.dumps(messages, ensure_ascii=False)
    assert "还要带什么" in encoded and "喜欢绘本" in encoded and "防护用品" in encoded
    assert ("摘要甲" in encoded) == (not subject and not corrected)
    for tag in ("记忆乙", "跟进丙"):
        assert (tag in encoded) == (not corrected or subject == "Luna")
    assert "qa23-a" not in encoded and "qa23-b" not in encoded
    if corrected:
        assert "不是周三，是周五" in encoded
