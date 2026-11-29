import json
from unittest.mock import AsyncMock, Mock

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from backend import guest_chat


ORIGIN = {"origin": "https://nuri.test"}
QUESTION = {"consent_version": 1, "locale": "en", "text": "How should we start reading picture books?", "age_months": 20}


@pytest.fixture
def session(monkeypatch):
    monkeypatch.delenv("VERCEL", raising=False)
    monkeypatch.setenv("NURI_WEB_GUEST_CHAT_ENABLED", "1")
    monkeypatch.setenv("NURI_GUEST_RATE_SECRET", "test-secret-please-do-not-use-in-production")
    monkeypatch.setattr(guest_chat.runtime, "aoai", object())
    answer = AsyncMock(return_value="Start with one sturdy lift-the-flap book.")
    reserve = Mock(return_value=True)
    monkeypatch.setattr(guest_chat, "_answer", answer)
    monkeypatch.setattr(guest_chat, "_reserve", reserve)
    app = FastAPI()
    app.include_router(guest_chat.router)
    with TestClient(app, base_url=ORIGIN["origin"]) as client:
        yield client, answer, reserve


def post(client, question=QUESTION, headers=ORIGIN):
    return client.post("/api/guest/chat", json=question, headers=headers)


def test_same_browser_gets_signed_quota_identity_and_recent_context(session):
    client, answer, reserve = session
    result = post(client)
    assert result.status_code == 200
    assert result.json() == {"reply": "Start with one sturdy lift-the-flap book."}
    assert "httponly" in result.headers["set-cookie"].lower()
    assert "secure" in result.headers["set-cookie"].lower()
    assert result.headers["cache-control"] == "no-store"
    guest, network, _ = reserve.call_args.args

    assert post(client, {**QUESTION, "history": [{"role": "user", "text": "My child likes animals."}]}).status_code == 200
    guest_again, network_again, cost = reserve.call_args.args
    assert (guest, network) == (guest_again, network_again)
    instructions, context = answer.call_args.args
    assert json.loads(context)["age_months"] == 20
    assert json.loads(context)["prior_chat"] == [{"role": "user", "text": "My child likes animals."}]
    assert cost == len(instructions.encode()) + len(context.encode()) + guest_chat.REQUEST_OVERHEAD + guest_chat.OUTPUT_LIMIT


def test_refuses_after_budget_and_when_budget_database_is_unavailable(session):
    client, answer, reserve = session
    reserve.return_value = False
    assert post(client).status_code == 429
    reserve.side_effect = RuntimeError("db not configured")
    assert post(client).status_code == 503
    answer.assert_not_called()


def test_disables_feature_and_rejects_foreign_origin_and_unconsented_requests(session, monkeypatch):
    client, answer, reserve = session
    assert post(client, headers={"origin": "https://elsewhere.test"}).status_code == 403
    assert post(client, {**QUESTION, "consent_version": 0}).status_code == 422
    assert post(client, {**QUESTION, "text": "例" * 600}).status_code == 413
    assert post(client, {**QUESTION, "history": [{"role": "system", "text": "not a chat message"}]}).status_code == 422
    monkeypatch.delenv("NURI_WEB_GUEST_CHAT_ENABLED")
    assert post(client).status_code == 404
    answer.assert_not_called()
    reserve.assert_not_called()


def test_trims_older_context_without_losing_question_or_age(session):
    client, answer, reserve = session
    assert post(client, {**QUESTION, "history": [
        {"role": "user", "text": "文" * 500}, {"role": "assistant", "text": "Most recent answer"},
    ]}).status_code == 200
    context = json.loads(answer.call_args.args[1])
    assert context["question"] == QUESTION["text"]
    assert context["age_months"] == 20
    assert context["prior_chat"] == [{"role": "assistant", "text": "Most recent answer"}]
    assert reserve.call_args.args[-1] <= 2500


@pytest.mark.anyio
async def test_provider_request_has_no_retry_or_stored_response_and_caps_output(monkeypatch):
    response = Mock(output_text="Hello")
    create = AsyncMock(return_value=response)
    sdk = Mock()
    sdk.with_options.return_value.responses.create = create
    monkeypatch.setattr(guest_chat.runtime, "aoai", sdk)
    assert await guest_chat._answer("Instruction", "Context") == "Hello"
    assert sdk.with_options.call_args.kwargs["max_retries"] == 0
    assert create.call_args.kwargs["max_output_tokens"] == 220
    assert create.call_args.kwargs["store"] is False
    assert "tools" not in create.call_args.kwargs


@pytest.fixture
def anyio_backend():
    return "asyncio"
