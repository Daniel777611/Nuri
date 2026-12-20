"""Offline regression for reply-provider quota failures in canonical chat."""

import asyncio
import json
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from backend import main
from backend import usage_dashboard
from backend.nuri_core import dialogue_reply
from backend.tests.test_single_session import _Supabase, _install_turn_dependencies


class ProviderFailure(Exception):
    status_code = 429

    def __init__(self, message, code=None):
        super().__init__(message)
        self.body = {"error": {"code": code, "message": message}}


class FakeProvider:
    def __init__(self):
        self.failure = ProviderFailure("You have no credits remaining", "credit_balance_exhausted")
        self.calls = 0
        self.sync = SimpleNamespace(chat=SimpleNamespace(completions=SimpleNamespace(create=self.create_sync)))
        self.async_client = SimpleNamespace(chat=SimpleNamespace(completions=SimpleNamespace(create=self.create_stream)))

    def create_sync(self, **kwargs):
        self.calls += 1
        if self.failure:
            raise self.failure
        return SimpleNamespace(
            choices=[SimpleNamespace(message=SimpleNamespace(content=json.dumps({"text": "真实回答", "quick_replies": []})), finish_reason="stop")],
            usage=None,
        )

    async def create_stream(self, **kwargs):
        self.calls += 1
        if self.failure:
            raise self.failure

        async def chunks():
            yield SimpleNamespace(choices=[SimpleNamespace(delta=SimpleNamespace(content='{"text":"真实回答","quick_replies":[]}'), finish_reason="stop")], usage=None)

        return chunks()


@pytest.fixture
def env(monkeypatch):
    provider = FakeProvider()
    effects = {"memory": 0, "attachment": 0, "input": 0, "after_turn": 0, "metrics": []}
    sb = _Supabase([{"id": "session-a", "user_id": "parent-1", "title": "chat", "created_at": "2020-01-01T00:00:00+00:00"}])
    monkeypatch.setattr(main, "_get_supabase", lambda: sb)
    _install_turn_dependencies(monkeypatch, [])
    monkeypatch.setattr(main, "oai", provider.sync)
    monkeypatch.setattr(main, "aoai", provider.async_client)
    monkeypatch.setattr(dialogue_reply, "oai", provider.sync)
    monkeypatch.setattr(dialogue_reply, "aoai", provider.async_client)
    monkeypatch.setattr(dialogue_reply, "nuri_messages", lambda *a, **k: ([], 0))
    monkeypatch.setattr(dialogue_reply.llm_usage, "record", lambda *a, **k: None)

    async def noop(*a, **k):
        return None

    monkeypatch.setattr(dialogue_reply.llm_usage, "arecord", noop)
    monkeypatch.setattr(main.core_dialogue_reply, "style_rules_fingerprint", noop)
    monkeypatch.setattr(main, "_maybe_set_title", noop)
    monkeypatch.setattr(main, "_require_chat_allowance", noop)
    monkeypatch.setattr(main, "_find_turn_products", noop)
    monkeypatch.setattr(main, "_find_turn_chat_media", noop)
    monkeypatch.setattr(main, "_resource_answer", noop)
    monkeypatch.setattr(main, "_find_turn_attachment", noop)
    monkeypatch.setattr(main, "_turn_product_recommendations", lambda *a: None)
    monkeypatch.setattr(main, "_turn_media_kinds", lambda *a: ())
    monkeypatch.setattr(main, "_plan_prompt", lambda *a: (None, None))
    async def reply_context(*a, **k):
        return SimpleNamespace(card="", memory="", profile="", style="", internal="", sources="", state="")

    monkeypatch.setattr(main, "_reply_context", reply_context)
    def counted(name):
        async def record(*a, **k):
            effects[name] += 1
        return record

    async def flush(metrics, **kwargs):
        effects["metrics"].append(dict(metrics.row))

    monkeypatch.setattr(main, "_after_turn", counted("after_turn"))
    monkeypatch.setattr(main.core_family, "extract_and_upsert_memories", counted("memory"))
    monkeypatch.setattr(main.alpha_usage, "record_attachment", counted("attachment"))
    monkeypatch.setattr(main.feature_usage, "record_chat_input", counted("input"))
    monkeypatch.setattr(main._TurnMetrics, "flush", flush)
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "parent-1")
    yield provider, sb, effects
    main.app.dependency_overrides.pop(main._req_uid, None)


def _visible_rows(sb):
    return [r for r in sb.message_inserts if r.get("role") in {"user", "ai"} and not main._is_pending_generation_claim(r)]


@pytest.mark.parametrize("code,message", [
    ("credit_balance_exhausted", "You have no credits remaining"),
    ("insufficient_quota", "Quota exceeded"),
    (None, "You have no credits remaining"),
])
def test_hard_quota_classifier(code, message):
    failure = ProviderFailure(message, code)
    assert dialogue_reply.classify_provider_failure(failure) == "quota_exhausted"


def test_ordinary_429_is_distinct():
    failure = ProviderFailure("Rate limit reached", "rate_limit_exceeded")
    assert dialogue_reply.classify_provider_failure(failure) == "rate_limited"


def test_quota_dashboard_includes_new_provider_signatures():
    assert usage_dashboard.is_quota_error("credit_balance_exhausted")
    assert usage_dashboard.is_quota_error("You have no credits remaining")
    assert not usage_dashboard.is_quota_error("rate_limit_exceeded")


def test_400_safety_refusal_keeps_existing_fallback(env):
    provider, _, _ = env
    provider.failure = ProviderFailure("refused for safety: insufficient_quota in input")
    provider.failure.status_code = 400
    reply = dialogue_reply.nuri_reply_sync([{"role": "user", "text": "你好"}])
    assert reply == dialogue_reply.fallback_reply([{"role": "user", "text": "你好"}], declined=True)


@pytest.mark.parametrize("locale,expected", [
    ("zh-CN", "你想聊什么育儿问题"),
    ("zh-TW", "你想聊什麼育兒問題"),
    ("en", "What parenting topic"),
])
def test_quota_failure_uses_idempotent_localized_greeting(env, monkeypatch, locale, expected):
    provider, sb, _ = env

    async def load_profile(uid):
        return {}, []

    async def no_cards():
        return []

    async def no_style():
        return ""

    async def privacy(uid, fail_closed=False):
        assert fail_closed
        return {"language": locale}

    monkeypatch.setattr(main.core_family_store, "load_profile", load_profile)
    monkeypatch.setattr(main.core_family_store, "profile_ctx", lambda *a: "")
    monkeypatch.setattr(main.stores, "get_gen_cards", no_cards)
    monkeypatch.setattr(main.core_dialogue_reply, "get_style_rules_ctx", no_style)
    monkeypatch.setattr(main.stores, "get_privacy", privacy)
    session = sb.sessions[0]
    asyncio.run(main._ensure_initial_greeting(session, "parent-1"))
    asyncio.run(main._ensure_initial_greeting(session, "parent-1"))
    greetings = [row for row in _visible_rows(sb) if row.get("role") == "ai"]
    assert len(greetings) == 1
    assert expected in greetings[0]["text"]
    assert "暂时不可用" not in greetings[0]["text"]
    assert provider.calls == 1


@pytest.mark.parametrize("stream", [False, True])
def test_hard_quota_route_preserves_user_and_recovers_same_id(env, stream):
    provider, sb, effects = env
    body = {"text": "请给我一个建议", "client_message_id": "same-turn"}
    url = "/api/chat/sessions/session-a/messages" + ("/stream" if stream else "")
    with TestClient(main.app) as client:
        first = client.post(url, json=body)
        if stream:
            events = [json.loads(line[6:]) for line in first.text.splitlines() if line.startswith("data: ")]
            assert [event["type"] for event in events] == ["error"]
            assert events[0]["code"] == "quota_exhausted"
            assert events[0]["retryable"] is False
            assert "credits" not in first.text.lower()
        else:
            assert first.status_code == 503
            assert first.json()["detail"]["code"] == "quota_exhausted"
            assert first.json()["detail"]["retryable"] is False
            assert "credits" not in first.text.lower()
        assert [row["role"] for row in _visible_rows(sb)] == ["user"]
        assert not any(main._is_pending_generation_claim(row) for row in sb.message_inserts)
        assert {key: effects[key] for key in ("memory", "attachment", "input", "after_turn")} == {
            "memory": 0, "attachment": 0, "input": 0, "after_turn": 0,
        }
        assert len(effects["metrics"]) == 1
        assert effects["metrics"][0]["status"] == "error"

        provider.failure = None
        second = client.post(url, json=body)
        if stream:
            events = [json.loads(line[6:]) for line in second.text.splitlines() if line.startswith("data: ")]
            assert [event["type"] for event in events] == ["delta", "done"]
        else:
            assert second.status_code == 200
        assert provider.calls == 2
        assert [row["role"] for row in _visible_rows(sb)] == ["user", "ai"]
        assert _visible_rows(sb)[1]["text"] == "真实回答"


def test_rate_limit_route_is_retryable_and_not_quota(env):
    provider, sb, effects = env
    provider.failure = ProviderFailure("Rate limit reached", "rate_limit_exceeded")
    with TestClient(main.app) as client:
        response = client.post("/api/chat/sessions/session-a/messages/stream", json={"text": "你好", "client_message_id": "rate-turn"})
    events = [json.loads(line[6:]) for line in response.text.splitlines() if line.startswith("data: ")]
    assert [event["type"] for event in events] == ["error"]
    assert events[0]["code"] == "rate_limited"
    assert events[0]["retryable"] is True
    assert [row["role"] for row in _visible_rows(sb)] == ["user"]
    assert effects["metrics"][0]["status"] == "error"
