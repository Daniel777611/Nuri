"""Reconnect at the HTTP boundary, with synthetic rows and a stub provider."""
import asyncio
import json
from types import SimpleNamespace

import anyio
import pytest
from fastapi.testclient import TestClient
from starlette.requests import ClientDisconnect

from backend import main
from backend.tests.test_brain_qa2_failure import env, _visible_rows
from backend.tests.test_brain_qa8_long_turn import history, no_model, _prepare


SID = "session-a"
URL = f"/api/chat/sessions/{SID}/messages"
QUESTION = {"text": "之前说的是哥哥", "client_message_id": "first-offline"}
NEWER = {"text": "不是哥哥，我说的是妹妹", "client_message_id": "correction-next"}


def post(client, body, stream):
    return client.post(URL + ("/stream" if stream else ""), json=body)


def answer(response, stream):
    assert response.status_code == 200
    if stream:
        parts = [json.loads(s[6:]) for s in response.text.splitlines() if s.startswith("data: ")]
        assert parts[-1]["type"] == "done"
        return parts[-1]
    return response.json()


@pytest.mark.parametrize("stream", [False, True])
def test_interrupted_then_corrected_does_not_regenerate_in_wrong_context(env, stream):
    provider, sb, effects = env
    with TestClient(main.app) as client:
        first = post(client, QUESTION, True)
        assert '"type": "error"' in first.text
        provider.failure = None
        answer(post(client, NEWER, False), False)
        old = post(client, QUESTION, stream)
        assert old.status_code == 409
        assert old.json()["detail"]["code"] == "turn_superseded"
        assert old.json()["detail"]["retryable"] is False
        assert not any(m["text"] in old.text for m in (QUESTION, NEWER))
        assert provider.calls == 2
        assert [m["role"] for m in _visible_rows(sb)] == ["user", "user", "ai"]
        assert not any(main._is_pending_generation_claim(r) for r in sb.message_inserts)
        assert effects["memory"] == 1


def test_unanswered_outside_window_is_not_appended_as_a_fresh_turn(history):
    sb, normalized = history
    body = main.UserMessageIn(**QUESTION)
    sb.message_inserts[0].update(id=main._user_message_id("long", body.client_message_id), text=body.text)
    with pytest.raises(main.HTTPException) as exc:
        _prepare("long", body)
    assert exc.value.status_code == 409 and exc.value.detail["code"] == "turn_superseded"
    assert not normalized
    assert sum(main._is_pending_generation_claim(r) for r in sb.message_inserts) == 1  # fixture only


@pytest.mark.parametrize("stream", [False, True])
@pytest.mark.parametrize("first_stream", [False, True])
def test_same_answer_keeps_safety_evidence_and_original_build(env, monkeypatch, first_stream, stream):
    provider, sb, effects = env
    provider.failure = None
    original_rc = main._reply_context

    async def reply_context(*args, **kwargs):
        rc = await original_rc(*args, **kwargs)
        rc.evidence = SimpleNamespace(
            risk_tier="emergency", directives=[SimpleNamespace(id="safety.emergency.airway")],
        )
        return rc

    monkeypatch.setattr(main, "_reply_context", reply_context)
    monkeypatch.setattr(main, "_BACKEND_BUILD", "older-build")
    with TestClient(main.app) as client:
        first = answer(post(client, QUESTION, first_stream), first_stream)
        assert first["events"]["escalation_level"] == "urgent"
        monkeypatch.setattr(main, "_BACKEND_BUILD", "newer-build")
        answer(post(client, NEWER, False), False)
        again = answer(post(client, QUESTION, stream), stream)
    assert again["ai_messages"] == first["ai_messages"]
    assert again["events"] == first["events"]
    assert again["version"] == first["version"]
    assert again["replayed"] is True and again["original_metadata_available"] is True
    assert "_nuri_" not in json.dumps(again)
    assert "_nuri_" not in json.dumps(main._visible_chat_messages(sb.message_inserts))
    assert provider.calls == effects["memory"] == effects["after_turn"] == 2


def test_legacy_replay_does_not_invent_original_evidence(env):
    provider, sb, _ = env
    qid = main._user_message_id(SID, QUESTION["client_message_id"])
    sb.message_inserts.extend([
        dict(session_id=SID, role="user", text=QUESTION["text"], id=qid),
        dict(session_id=SID, role="ai", text="原答复", id=main._ai_message_id(SID, qid)),
    ])
    with TestClient(main.app) as client:
        replay = answer(post(client, QUESTION, True), True)
    assert replay["ai_messages"][0]["text"] == "原答复"
    assert replay["replayed"] is True and replay["original_metadata_available"] is False
    assert provider.calls == 0


@pytest.mark.parametrize("where", ["headers", "delta", "done"])
def test_disconnected_socket_releases_claim_or_finishes_committed_work(env, where):
    provider, sb, effects = env
    provider.failure = None

    async def simulate():
        response = await main.post_message_stream(SID, main.UserMessageIn(**QUESTION), uid="parent-1")

        async def send(event):
            body = event.get("body", b"")
            if where == "headers" and event["type"] == "http.response.start":
                raise OSError("offline")
            if body and json.loads(body[6:])["type"] == where:
                raise OSError("offline")

        with pytest.raises(ClientDisconnect):
            await response({"type": "http", "asgi": {"spec_version": "2.4"}}, None, send)
        assert not any(main._is_pending_generation_claim(r) for r in sb.message_inserts)
        assert len(_visible_rows(sb)) == (2 if where == "done" else 1)
        assert effects["memory"] == effects["after_turn"] == int(where == "done")

    asyncio.run(simulate())
    with TestClient(main.app) as client:
        answer(post(client, QUESTION, False), False)
    assert provider.calls == (2 if where == "delta" else 1)
    assert effects["memory"] == effects["after_turn"] == 1
    assert len(_visible_rows(sb)) == 2


def test_cancel_while_reading_profile_releases_lease(env, monkeypatch):
    _, sb, effects = env

    async def interrupted(*args, **kwargs):
        raise asyncio.CancelledError

    monkeypatch.setattr(main.core_family_store, "load_profile", interrupted)
    with pytest.raises(asyncio.CancelledError):
        asyncio.run(main._prepare_turn(SID, main.UserMessageIn(**QUESTION), "parent-1"))
    assert len(sb.message_inserts) == 1 and sb.message_inserts[0]["role"] == "user"
    assert not effects["memory"]


def test_failure_reading_current_question_never_invokes_provider_again(env, monkeypatch):
    from backend.tests.test_single_session import _MessageTable

    provider, sb, effects = env
    original = _MessageTable.execute

    def fail_check(query):
        if query._filters.get("role") == "user" and query._limit == 1:
            raise RuntimeError("test-private-failure")
        return original(query)

    with TestClient(main.app) as client:
        post(client, QUESTION, True)
        provider.failure = None
        monkeypatch.setattr(_MessageTable, "execute", fail_check)
        failed = post(client, QUESTION, False)
        assert failed.status_code == 503 and "test-private-failure" not in failed.text
        assert provider.calls == 1 and not effects["memory"]
        assert len(sb.message_inserts) == 1
        monkeypatch.setattr(_MessageTable, "execute", original)
        answer(post(client, QUESTION, True), True)
        assert effects["memory"] == 1


def test_cancel_scope_while_reading_provider_releases_lease(env, monkeypatch):
    provider, sb, effects = env
    provider.failure = None

    async def simulate():
        with anyio.CancelScope() as scope:
            async def cancelled(*args, **kwargs):
                scope.cancel()
                await anyio.sleep(0)
                yield "delta", "unreachable"

            monkeypatch.setattr(main.core_dialogue_reply, "nuri_reply_stream", cancelled)
            response = await main.post_message_stream(SID, main.UserMessageIn(**QUESTION), uid="parent-1")
            await anext(response.body_iterator)
        assert scope.cancelled_caught
        assert not any(main._is_pending_generation_claim(r) for r in sb.message_inserts)
        assert not effects["memory"] and len(_visible_rows(sb)) == 1

    asyncio.run(simulate())
