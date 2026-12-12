import asyncio
import base64
import io
import json
import wave

import pytest
from fastapi.testclient import TestClient

from backend import main, push_narration, reply_speech


class RealtimeConnection:
    def __init__(self, transcript):
        self.sent = []
        self.events = iter([
            {"type": "session.created"},
            {"type": "session.updated"},
            {"type": "response.output_audio.delta", "delta": base64.b64encode(b"\x03\x01" * 20).decode()},
            {"type": "response.output_audio_transcript.done", "transcript": transcript},
            {"type": "response.done", "response": {"status": "completed"}},
        ])

    async def send(self, event):
        self.sent.append(json.loads(event))

    async def recv(self):
        return json.dumps(next(self.events))


def test_natural_voice_reads_unchanged_content_as_playable_wave():
    socket = RealtimeConnection("圖書館活動在上午 10:30。")
    wav_bytes = asyncio.run(reply_speech._read_events(socket, "圖書館活動在上午 10:30!"))
    with wave.open(io.BytesIO(wav_bytes), "rb") as wav:
        assert (wav.getnchannels(), wav.getsampwidth(), wav.getframerate(), wav.getnframes()) == (1, 2, 24000, 20)
    assert socket.sent[0]["session"]["audio"]["output"]["voice"] == "marin"
    assert socket.sent[1]["response"]["conversation"] == "none"
    assert socket.sent[1]["response"]["input"][0]["content"][0]["text"] == "圖書館活動在上午 10:30!"


def test_narration_that_alters_a_numeric_range_is_never_played():
    socket = RealtimeConnection("Choose 12 options.")
    with pytest.raises(reply_speech.SpeechUnavailable):
        asyncio.run(reply_speech._read_events(socket, "Choose 1–2 options."))


def test_podcast_voice_configures_locale_and_keeps_passage_separate():
    passage = "圖書館活動在上午 10:30。別忘了帶水。"
    socket = RealtimeConnection(passage)
    asyncio.run(reply_speech._read_events(socket, passage, locale="zh-TW", voice="cedar"))
    session, request = socket.sent
    assert session["session"]["audio"]["output"]["speed"] == 0.95
    assert session["session"]["audio"]["output"]["voice"] == "cedar"
    assert "Traditional Chinese" in session["session"]["instructions"]
    assert passage not in session["session"]["instructions"]
    assert request["response"]["input"][0]["content"][0]["text"] == passage


def test_narration_route_requires_authentication_alpha_and_current_consent(monkeypatch):
    monkeypatch.setattr(main.runtime, "alpha_features_available", lambda: False)
    client = TestClient(main.app)
    body = {"text": "A gentle pause.", "locale": "en", "part": 0, "ai_consent_version": "old"}
    assert client.post("/api/push/narration", json=body).status_code == 401
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "parent-test")
    assert client.post("/api/push/narration", json=body).status_code == 404
    monkeypatch.setattr(main.runtime, "alpha_features_available", lambda: True)
    response = client.post("/api/push/narration", json=body)
    assert response.status_code == 403
    assert response.headers["cache-control"] == "private, no-store"


def test_narration_route_returns_all_parts_and_does_not_echo_large_text(monkeypatch):
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "parent-test")
    monkeypatch.setattr(main.runtime, "alpha_features_available", lambda: True)
    seen = []

    async def audio(part, uid, locale, voice):
        seen.append((part, uid, locale, voice))
        return b"wav"

    monkeypatch.setattr(push_narration, "render_part", audio)
    text = ("Pause here briefly before going on. " * 14 + "\n" + "Closing words.").strip()
    client = TestClient(main.app)
    body = {"text": text, "locale": "en", "part": 0, "ai_consent_version": main.community.NURI_AI_CONSENT_VERSION}
    first = client.post("/api/push/narration", json=body)
    assert first.status_code == 200
    assert first.headers["content-type"] == "audio/wav"
    assert first.headers["x-nuri-voice"] == "marin"
    assert first.headers["x-nuri-narration-part-count"] == "2"
    assert first.headers["x-nuri-narration-has-more"] == "true"
    last = client.post("/api/push/narration", json={**body, "part": 1, "voice": "coral"})
    assert last.headers["x-nuri-narration-has-more"] == "false"
    assert last.headers["x-nuri-voice"] == "coral"
    assert " ".join(part for part, _, _, _ in seen).split() == text.split()
    assert {(uid, locale, voice) for _, uid, locale, voice in seen} == {
        ("parent-test", "en", "marin"), ("parent-test", "en", "coral"),
    }
    too_long = client.post("/api/push/narration", json={**body, "text": "private " * 5000})
    assert too_long.status_code == 422
    assert "private private private" not in too_long.text


def test_narration_cache_separates_accounts_and_voices(monkeypatch):
    rendered = []

    async def provider(text, uid, locale, voice):
        await asyncio.sleep(0)
        rendered.append((uid, voice))
        return f"wav-{uid}-{voice}".encode()

    monkeypatch.setattr(reply_speech, "synthesize_narration", provider)

    async def operation():
        first, repeated, other = await asyncio.gather(
            push_narration.render_part("Test coalesced.", "cache-a", "en"),
            push_narration.render_part("Test coalesced.", "cache-a", "en"),
            push_narration.render_part("Test coalesced.", "cache-b", "en"),
        )
        assert first == repeated == await push_narration.render_part("Test coalesced.", "cache-a", "en")
        assert first != other
        echo = await push_narration.render_part("Test coalesced.", "cache-a", "en", "echo")
        assert echo != first
        assert echo == await push_narration.render_part("Test coalesced.", "cache-a", "en", "echo")

    asyncio.run(operation())
    assert rendered == [("cache-a", "marin"), ("cache-b", "marin"), ("cache-a", "echo")]


def test_voice_preview_is_gated_and_only_renders_the_fixed_sample(monkeypatch):
    monkeypatch.setattr(main.runtime, "alpha_features_available", lambda: True)
    calls = []

    async def audio(text, uid, locale, voice):
        calls.append((text, uid, locale, voice))
        return b"preview"

    monkeypatch.setattr(push_narration, "render_part", audio)
    client = TestClient(main.app)
    endpoint = "/api/voice/preview"
    body = {"voice": "echo", "locale": "zh-TW", "ai_consent_version": main.community.NURI_AI_CONSENT_VERSION}
    assert client.post(endpoint, json=body).status_code == 401
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "preview-test")
    assert client.post(endpoint, json={**body, "ai_consent_version": "old"}).status_code == 403
    assert client.post(endpoint, json={**body, "voice": "custom"}).status_code == 422
    response = client.post(endpoint, json={**body, "text": "Do not render supplied text"})
    assert response.status_code == 200 and response.content == b"preview"
    assert response.headers["x-nuri-voice"] == "echo"
    assert response.headers["cache-control"] == "private, no-store"
    assert calls == [(main._VOICE_PREVIEW_TEXT["zh-TW"], "preview-test", "zh-TW", "echo")]
