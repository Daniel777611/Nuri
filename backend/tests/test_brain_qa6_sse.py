"""Faults after visible text must never commit a half answer as a real turn."""

import json
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from backend import main
from backend.nuri_core import dialogue_reply
from backend.tests.test_brain_qa2_failure import env, _visible_rows
from backend.tests.test_push_branches import env as branch_env, open_branch, BODY as BRANCH_BODY


URL = "/api/chat/sessions/session-a/messages/stream"
BODY = {"text": "继续聊聊", "client_message_id": "same-id-on-recovery"}
PARTIAL = '{"text":"话还没说完'
COMPLETE = '{"text":"回答完整","quick_replies":[]}'


def _events(response):
    return [json.loads(s[6:]) for s in response.text.splitlines() if s.startswith("data: ")]


def _simulate(env, monkeypatch, content, reason, disconnect=False):
    provider, _, _ = env
    provider.failure = None
    api = provider.async_client.chat.completions
    original = api.create
    usage = []

    async def record(*args, **kw):
        usage.append(kw)

    async def create(**params):
        async def chunks():
            for text, finish in ((content, None), (None, reason)):
                choice = SimpleNamespace(delta=SimpleNamespace(content=text), finish_reason=finish)
                yield SimpleNamespace(choices=[choice], usage=None)
                if disconnect:
                    raise OSError("sensitive-wire-detail")
            yield SimpleNamespace(choices=[], usage=SimpleNamespace(total_tokens=14))
        return chunks()

    monkeypatch.setattr(dialogue_reply.llm_usage, "arecord", record)
    monkeypatch.setattr(api, "create", create)
    return api, original, usage


@pytest.mark.parametrize("content,reason,disconnect", [
    (PARTIAL, None, True),
    (PARTIAL, None, False),
    (PARTIAL, "stop", False),
    (PARTIAL, "content_filter", False),
    (COMPLETE, "length", False),
    (COMPLETE, None, False),
    ('{"text":"   ","quick_replies":[]}', "stop", False),
    ('{"text":"甲","text":"乙","quick_replies":[]}', "stop", False),
    ("", "stop", False),
])
def test_interruption_keeps_only_user_then_same_id_can_finish(env, monkeypatch, content, reason, disconnect):
    _, sb, effects = env
    api, original, usage = _simulate(env, monkeypatch, content, reason, disconnect)
    with TestClient(main.app) as client:
        response = client.post(URL, json=BODY)
        events = _events(response)
        assert events[-1]["type"] == "error"
        assert events[-1]["code"] == "generation_failed"
        assert events[-1]["retryable"] is True
        assert all(e["type"] == "delta" for e in events[:-1])
        if content == PARTIAL:
            assert events[0]["text"] == "话还没说完"
        assert [r["role"] for r in _visible_rows(sb)] == ["user"]
        assert not any(main._is_pending_generation_claim(r) for r in sb.message_inserts)
        assert not any(effects[k] for k in ("memory", "input", "after_turn", "attachment"))
        assert len(usage) == 1 and usage[0]["status"] == "error"
        assert "sensitive-wire-detail" not in response.text + str(usage) + str(effects["metrics"])
        assert effects["metrics"][0]["status"] == "error"
        monkeypatch.setattr(api, "create", original)
        assert [e["type"] for e in _events(client.post(URL, json=BODY))] == ["delta", "done"]
        assert [r["role"] for r in _visible_rows(sb)] == ["user", "ai"]
        assert _visible_rows(sb)[1]["text"] == "真实回答"


def test_separate_stop_and_usage_chunk_commit_one_reply(env, monkeypatch):
    _, sb, _ = env
    _, _, usage = _simulate(env, monkeypatch, COMPLETE, "stop")
    with TestClient(main.app) as client:
        events = _events(client.post(URL, json=BODY))
    assert [e["type"] for e in events] == ["delta", "done"]
    assert [r["role"] for r in _visible_rows(sb)] == ["user", "ai"]
    assert _visible_rows(sb)[1]["text"] == "回答完整"
    assert len(usage) == 1 and usage[0]["usage"].total_tokens == 14


@pytest.mark.parametrize("stream", [True, False])
def test_provider_disconnect_before_first_token_is_not_an_answer(env, stream):
    provider, sb, effects = env
    provider.failure = OSError("sensitive-wire-detail")
    url = URL if stream else URL.removesuffix("/stream")
    with TestClient(main.app) as client:
        first = client.post(url, json=BODY)
        if stream:
            assert [e["type"] for e in _events(first)] == ["error"]
        else:
            assert first.status_code == 503
        assert [r["role"] for r in _visible_rows(sb)] == ["user"]
        assert not effects["memory"]
        assert "sensitive-wire-detail" not in first.text + str(effects["metrics"])
        provider.failure = None
        assert client.post(url, json=BODY).status_code == 200
        assert [r["role"] for r in _visible_rows(sb)] == ["user", "ai"]


@pytest.mark.parametrize("content,reason", [(COMPLETE, "length"), (PARTIAL, "stop")])
def test_non_stream_fallback_must_also_reject_incomplete_turns(env, monkeypatch, content, reason):
    provider, sb, _ = env
    provider.failure = None
    api = provider.sync.chat.completions
    original = api.create
    choice = SimpleNamespace(message=SimpleNamespace(content=content), finish_reason=reason)
    monkeypatch.setattr(api, "create", lambda **kw: SimpleNamespace(choices=[choice], usage=None))
    with TestClient(main.app) as client:
        url = URL.removesuffix("/stream")
        first = client.post(url, json=BODY)
        assert first.status_code == 503
        assert first.json()["detail"]["code"] == "generation_failed"
        assert first.json()["detail"]["retryable"] is True
        assert [r["role"] for r in _visible_rows(sb)] == ["user"]
        monkeypatch.setattr(api, "create", original)
        assert client.post(url, json=BODY).status_code == 200
        assert [r["role"] for r in _visible_rows(sb)] == ["user", "ai"]


@pytest.mark.parametrize("stream", [True, False])
def test_interrupted_push_discussion_keeps_original_question(branch_env, monkeypatch, stream):
    async def interrupted(*a, **kw):
        yield "delta", "还没说完"
        raise dialogue_reply.ReplyProviderUnavailable("generation_failed")

    monkeypatch.setattr(dialogue_reply, "nuri_reply_stream", interrupted)
    url = open_branch(branch_env)
    response = branch_env.client.post(url + "/messages" + ("/stream" if stream else ""), json=BRANCH_BODY)
    if stream:
        assert [e["type"] for e in _events(response)] == ["delta", "error"]
    else:
        assert response.status_code == 503
    rows = branch_env.client.get(url).json()["messages"]
    assert len(rows) == 1 and rows[0]["state"] == "failed"
