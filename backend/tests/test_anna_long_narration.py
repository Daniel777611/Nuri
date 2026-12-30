"""Offline HTTP contract for a complete, versioned long narration."""

from __future__ import annotations

import asyncio

import pytest
from fastapi.testclient import TestClient

from backend import eleven_speech, main, push_narration, reply_speech


def _text(count: int) -> str:
    # One natural pause per 150 characters, within the 24,000-character limit.
    text = "".join(f"{i:03d}" + "测" * 146 + "。" for i in range(count))
    assert len(reply_speech.reply_parts(text)) == count
    return text


@pytest.fixture
def narration(monkeypatch):
    article, podcast = _text(123), _text(150)
    calls = []
    monkeypatch.setattr(main.runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(eleven_speech, "enabled", lambda: False)
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "synthetic-a")

    async def card(uid, card_id):
        if uid != "synthetic-a" or card_id != "card-a":
            return None
        return {"content_version": "v2", "locale": "zh-CN", "read_aloud_text": article,
                "podcast_script": podcast}

    async def render(text, uid, locale, voice):
        calls.append((text, uid, locale, voice))
        return b"synthetic-wav"

    monkeypatch.setattr(main.feed_daily_post, "get_card", card)
    monkeypatch.setattr(push_narration, "render_part", render)
    client = TestClient(main.app)

    def body(text, part=0, mode="article", **changes):
        return {"text": text, "part": part, "narration_mode": mode,
                "locale": "zh-CN", "voice": "marin",
                "ai_consent_version": main.community.NURI_AI_CONSENT_VERSION,
                "daily_post_id": "card-a", "content_version": "v2", **changes}

    return client, article, podcast, body, calls


@pytest.mark.parametrize("mode,count,index", [
    ("article", 123, 0), ("article", 123, 121), ("article", 123, 122),
    ("podcast", 150, 122), ("podcast", 150, 149),
])
def test_versioned_article_and_podcast_keep_all_legal_parts(narration, mode, count, index):
    client, article, podcast, body, calls = narration
    text = article if mode == "article" else podcast
    response = client.post("/api/push/narration", json=body(text, index, mode))
    assert response.status_code == 200, response.text
    assert response.content == b"synthetic-wav"
    assert response.headers["x-nuri-narration-part-count"] == str(count)
    assert response.headers["x-nuri-narration-has-more"] == str(index + 1 < count).lower()
    assert response.headers["x-nuri-voice"] == "marin"
    assert response.headers["cache-control"] == "private, no-store"
    assert "Authorization" in response.headers["vary"].split(", ")
    assert calls == [(reply_speech.reply_parts(text)[index], "synthetic-a", "zh-CN", "marin")]


@pytest.mark.parametrize("mode,expected", [("article", 123), ("podcast", 150)])
def test_anna_roundtrip_each_part_in_order(narration, monkeypatch, mode, expected):
    client, article, podcast, body, calls = narration
    text = article if mode == "article" else podcast
    monkeypatch.setattr(eleven_speech, "enabled", lambda: True)
    with client:
        for i in range(expected):
            response = client.post("/api/push/narration", json=body(text, i, mode, voice="anna_su"),
                                   headers={"X-Nuri-Voice-Consent": eleven_speech.CONSENT})
            assert response.status_code == 200
            assert response.headers["x-nuri-voice"] == "anna_su"
            assert response.headers["x-nuri-narration-part-count"] == str(expected)
            assert response.headers["x-nuri-narration-has-more"] == str(i + 1 < expected).lower()
    assert [row[0] for row in calls] == reply_speech.reply_parts(text)
    assert "".join(row[0] for row in calls) == text


def test_entire_24k_text_and_old_unversioned_client(narration):
    client, _article, _podcast, body, calls = narration
    text = _text(160)
    legacy = body(text, 159)
    del legacy["daily_post_id"]
    del legacy["content_version"]
    response = client.post("/api/push/narration", json=legacy)
    assert response.status_code == 200, response.text
    assert response.headers["x-nuri-narration-part-count"] == "160"
    assert response.headers["x-nuri-narration-has-more"] == "false"
    assert calls[0][0] == reply_speech.reply_parts(text)[159]


def test_old_121_part_boundary_is_still_valid(narration):
    client, _article, _podcast, body, calls = narration
    text = _text(121)
    legacy = body(text, 120)
    del legacy["daily_post_id"]
    del legacy["content_version"]
    response = client.post("/api/push/narration", json=legacy)
    assert response.status_code == 200
    assert response.headers["x-nuri-narration-part-count"] == "121"
    assert calls[0][0] == reply_speech.reply_parts(text)[120]


@pytest.mark.parametrize("requested", ["marin", "coral", "cedar", "echo", "anna_su"])
def test_long_edition_with_voice_consent_reports_selected_anna(narration, monkeypatch, requested):
    client, article, _podcast, body, calls = narration
    monkeypatch.setattr(eleven_speech, "enabled", lambda: True)
    response = client.post("/api/push/narration", json=body(article, 122, voice=requested),
                           headers={"X-Nuri-Voice-Consent": eleven_speech.CONSENT})
    assert response.status_code == 200, response.text
    assert response.headers["x-nuri-voice"] == "anna_su"
    assert calls[0][-1] == "anna_su"


def test_invalid_index_and_truncated_or_wrong_edition_never_render(narration):
    client, article, podcast, body, calls = narration
    for payload, expected in [
        (body(article, 123), 404),
        (body(article, 24_000), 422),
        (body(article[:-1], 0), 409),
        (body(article, 0, content_version="v3"), 409),
        (body(article, 0, locale="en"), 409),
        (body(article, 0, "podcast"), 409),
        (body(podcast, 0, "podcast", ai_consent_version="old"), 403),
    ]:
        assert client.post("/api/push/narration", json=payload).status_code == expected
    assert calls == []


def test_revoked_and_cross_account_cards_do_not_render(narration, monkeypatch):
    client, article, _podcast, body, calls = narration
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "synthetic-b")
    assert client.post("/api/push/narration", json=body(article)).status_code == 404

    async def revoked(*_args):
        return None

    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "synthetic-a")
    monkeypatch.setattr(main.feed_daily_post, "get_card", revoked)
    assert client.post("/api/push/narration", json=body(article)).status_code == 404
    assert calls == []


def test_empty_audio_is_an_unavailable_response(narration, monkeypatch):
    client, article, _podcast, body, _calls = narration

    async def silence(*_args):
        return b""

    monkeypatch.setattr(push_narration, "render_part", silence)
    response = client.post("/api/push/narration", json=body(article, 122))
    assert response.status_code == 503
    assert response.content != b""


def test_silent_render_is_not_cached(monkeypatch):
    calls = []

    async def silence(*_args):
        calls.append(1)
        return b""

    monkeypatch.setattr(reply_speech, "synthesize_narration", silence)
    monkeypatch.setattr(push_narration, "_cache", type(push_narration._cache)())
    monkeypatch.setattr(push_narration, "_cache_size", 0)
    monkeypatch.setattr(push_narration, "_starts", type(push_narration._starts)())
    monkeypatch.setattr(push_narration, "_active", type(push_narration._active)())
    monkeypatch.setattr(push_narration, "_pending", {})

    async def exercise():
        for _ in range(2):
            with pytest.raises(reply_speech.SpeechUnavailable):
                await push_narration.render_part("Synthetic sentence.", "synthetic-a", "en")
            await asyncio.sleep(0)

    asyncio.run(exercise())
    assert len(calls) == 2
    assert not push_narration._cache
