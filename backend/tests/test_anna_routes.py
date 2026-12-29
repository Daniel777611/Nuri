"""Offline Anna Su route contract. No provider, database or user record is read."""

from __future__ import annotations

import base64
from collections import Counter, OrderedDict

import pytest
from fastapi.testclient import TestClient

from backend import eleven_speech, main, push_narration, reply_speech


CONSENT = main.community.NURI_AI_CONSENT_VERSION
BRANCH = "11111111-1111-4111-8111-111111111111"
MESSAGE = "22222222-2222-4222-8222-222222222222"
ARTICLE = "A unique synthetic article to read aloud."
PODCAST = "A separate synthetic podcast script to read aloud."


@pytest.fixture
def routes(monkeypatch):
    calls = []
    monkeypatch.setattr(eleven_speech, "enabled", lambda: True)

    async def render(text: str) -> bytes:
        calls.append(text)
        return f"anna-wave-{len(calls)}".encode()

    monkeypatch.setattr(eleven_speech, "render", render)
    monkeypatch.setattr(reply_speech, "_requests", OrderedDict())
    monkeypatch.setattr(main.runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(reply_speech, "connect", lambda *_a, **_k: (_ for _ in ()).throw(
        AssertionError("old provider network path was entered")))
    monkeypatch.setattr(push_narration, "_cache", OrderedDict())
    monkeypatch.setattr(push_narration, "_cache_size", 0)
    monkeypatch.setattr(push_narration, "_starts", OrderedDict())
    monkeypatch.setattr(push_narration, "_active", Counter())
    monkeypatch.setattr(push_narration, "_pending", {})
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "synthetic-a")
    return TestClient(main.app, headers={"X-Nuri-Voice-Consent": "elevenlabs-v1"}), calls


def _audio(response):
    assert response.status_code == 200, response.text
    assert response.headers["x-nuri-voice"] == "anna_su"
    assert response.headers["cache-control"] == "private, no-store"
    assert response.headers["content-type"].startswith("application/json")
    assert response.json()["voice"] == "anna_su"
    return base64.b64decode(response.json()["audio_base64"])


@pytest.mark.parametrize("requested", ["marin", "coral", "cedar", "echo", "anna_su"])
def test_main_chat_reply_accepts_old_and_new_voice_but_returns_anna(routes, monkeypatch, requested):
    client, calls = routes

    async def owned(*_args):
        return {"id": "session-a", "user_id": "synthetic-a"}

    async def message(*_args):
        return {"id": "reply-a", "role": "ai", "text": "A short synthetic reply."}

    monkeypatch.setattr(main, "_require_chat_storage", lambda: object())
    monkeypatch.setattr(main, "_load_owned_session", owned)
    monkeypatch.setattr(main, "_load_finished_ai_reply", message)
    response = client.post(f"/api/chat/sessions/session-a/messages/reply-a/audio?voice={requested}&part=0")
    assert _audio(response).startswith(b"anna-wave-")
    assert calls == ["A short synthetic reply."]


def test_push_branch_chat_reply_uses_the_same_anna_route(routes, monkeypatch):
    client, calls = routes

    async def branch_text(*_args, **_kwargs):
        return "A separate synthetic branch reply."

    monkeypatch.setattr(main, "_push_chat_storage", lambda: object())
    monkeypatch.setattr(main.push_branches, "load_media", branch_text)
    response = client.post(f"/api/chat/push-branches/{BRANCH}/messages/{MESSAGE}/audio?voice=anna_su")
    assert _audio(response).startswith(b"anna-wave-")
    assert calls == ["A separate synthetic branch reply."]


@pytest.mark.parametrize("requested", ["marin", "echo", "anna_su"])
def test_preview_uses_fixed_copy_and_reports_actual_anna_voice(routes, requested):
    client, calls = routes
    response = client.post("/api/voice/preview", json={
        "voice": requested, "locale": "zh-CN", "ai_consent_version": CONSENT,
        "text": "Never speak client supplied preview text",
    })
    assert response.status_code == 200, response.text
    assert response.headers["x-nuri-voice"] == "anna_su"
    assert response.headers["content-type"].startswith("audio/wav")
    assert response.content.startswith(b"anna-wave-")
    assert calls == [main._VOICE_PREVIEW_TEXT["zh-CN"]]


def test_unversioned_article_and_versioned_article_and_podcast(routes, monkeypatch):
    client, calls = routes

    async def card(uid, row_id):
        assert uid == "synthetic-a" and row_id == "card-a"
        return {"content_version": "v2", "locale": "en", "read_aloud_text": ARTICLE,
                "podcast_script": PODCAST}

    monkeypatch.setattr(main.feed_daily_post, "get_card", card)
    base = {"locale": "en", "part": 0, "ai_consent_version": CONSENT, "voice": "coral"}
    for body in [
        {**base, "text": ARTICLE},  # older client, no edition ID
        {**base, "text": ARTICLE, "daily_post_id": "card-a", "content_version": "v2"},
        {**base, "text": PODCAST, "daily_post_id": "card-a", "content_version": "v2",
         "narration_mode": "podcast", "voice": "anna_su"},
    ]:
        response = client.post("/api/push/narration", json=body)
        assert response.status_code == 200, response.text
        assert response.headers["x-nuri-voice"] == "anna_su"
        assert response.headers["x-nuri-narration-part-count"] == "1"
        assert response.content.startswith(b"anna-wave-")
    assert calls == [ARTICLE, ARTICLE, PODCAST] or calls == [ARTICLE, PODCAST]


def test_revoked_wrong_version_and_old_consent_never_render(routes, monkeypatch):
    client, calls = routes

    async def missing(*_args):
        return None

    monkeypatch.setattr(main.feed_daily_post, "get_card", missing)
    body = {"text": ARTICLE, "locale": "en", "part": 0, "voice": "anna_su",
            "daily_post_id": "card-a", "content_version": "v2", "ai_consent_version": CONSENT}
    assert client.post("/api/push/narration", json=body).status_code == 404
    assert client.post("/api/push/narration", json={**body, "ai_consent_version": "old"}).status_code == 403

    async def changed(*_args):
        return {"content_version": "v3", "locale": "en", "read_aloud_text": ARTICLE}

    monkeypatch.setattr(main.feed_daily_post, "get_card", changed)
    assert client.post("/api/push/narration", json=body).status_code == 409
    assert calls == []


def test_same_narration_text_never_reuses_another_accounts_cached_audio(routes, monkeypatch):
    client, calls = routes

    async def card(*_args):
        return {"content_version": "v2", "locale": "en", "read_aloud_text": ARTICLE}

    monkeypatch.setattr(main.feed_daily_post, "get_card", card)
    body = {"text": ARTICLE, "locale": "en", "part": 0, "voice": "anna_su",
            "daily_post_id": "card-a", "content_version": "v2", "ai_consent_version": CONSENT}
    first = client.post("/api/push/narration", json=body)
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "synthetic-b")
    second = client.post("/api/push/narration", json=body)
    assert first.status_code == second.status_code == 200
    assert first.content != second.content
    assert calls == [ARTICLE, ARTICLE]


def test_disabled_anna_keeps_legacy_voice_routes_offline(routes, monkeypatch):
    client, calls = routes
    monkeypatch.setattr(eleven_speech, "enabled", lambda: False)
    del client.headers["X-Nuri-Voice-Consent"]
    assert client.get("/api/voice/config").json()["provider"] == "openai"

    async def owned(*_args):
        return {"id": "session-a", "user_id": "synthetic-a"}

    async def message(*_args):
        return {"id": "reply-a", "role": "ai", "text": "Legacy synthetic reply."}

    async def old_reply(*_args):
        return b"legacy-wav"

    async def old_narration(*_args):
        return b"legacy-preview"

    monkeypatch.setattr(main, "_require_chat_storage", lambda: object())
    monkeypatch.setattr(main, "_load_owned_session", owned)
    monkeypatch.setattr(main, "_load_finished_ai_reply", message)
    monkeypatch.setattr(reply_speech, "synthesize_reply", old_reply)
    monkeypatch.setattr(push_narration, "render_part", old_narration)
    response = client.post("/api/chat/sessions/session-a/messages/reply-a/audio?voice=coral")
    assert response.status_code == 200
    assert response.json()["voice"] == "coral"
    assert base64.b64decode(response.json()["audio_base64"]) == b"legacy-wav"
    preview = client.post("/api/voice/preview", json={
        "voice": "cedar", "locale": "en", "ai_consent_version": CONSENT,
    })
    assert preview.status_code == 200 and preview.content == b"legacy-preview"
    assert preview.headers["x-nuri-voice"] == "cedar"
    assert calls == []


def test_anna_consent_checked_before_cached_audio_and_no_legacy_auto_opt_in(routes, monkeypatch):
    client, calls = routes
    assert client.get("/api/voice/config").json() == {
        "voice": "anna_su", "provider": "elevenlabs", "consent_version": "elevenlabs-v1"}
    body = {"locale": "zh-CN", "part": 0, "voice": "anna_su",
            "ai_consent_version": CONSENT, "text": ARTICLE}
    assert client.post("/api/push/narration", json=body).status_code == 200
    del client.headers["X-Nuri-Voice-Consent"]
    assert client.post("/api/push/narration", json=body).status_code == 403
    assert eleven_speech.select("marin", None) == "marin"
    monkeypatch.setattr(eleven_speech, "enabled", lambda: False)
    assert client.post("/api/push/narration", json=body,
                       headers={"X-Nuri-Voice-Consent": "elevenlabs-v1"}).status_code == 503
    assert calls == [ARTICLE]
