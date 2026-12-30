"""Exercise the actual wire format using an offline transport, never a real key."""
import asyncio
import base64
import io
import json
import wave

import httpx
import pytest

from backend import eleven_speech as anna, reply_speech


@pytest.fixture
def configured(monkeypatch):
    monkeypatch.setenv("NURI_ALPHA_VOICE", "anna_su")
    monkeypatch.setenv("ELEVENLABS_API_KEY", "fixture")
    monkeypatch.setattr(anna.runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(anna.runtime, "OPENAI_API_KEY", None)
    client = httpx.AsyncClient

    def install(handler):
        monkeypatch.setattr(httpx, "AsyncClient", lambda **kw: client(
            transport=httpx.MockTransport(handler), **kw))

    return install


def test_disabled_outside_alpha_or_without_explicit_config(configured, monkeypatch):
    assert anna.enabled()
    monkeypatch.delenv("NURI_ALPHA_VOICE")
    assert not anna.enabled()
    monkeypatch.setenv("NURI_ALPHA_VOICE", "anna_su")
    monkeypatch.setattr(anna.runtime, "alpha_features_available", lambda: False)
    assert not anna.enabled()


def test_exact_voice_minimal_body_and_audio_compatibility(configured):
    text = "你好，Nuri。我们试试 1–2 次。"
    pcm = b"\x01\x00" * 600

    def handler(request):
        assert str(request.url) == ("https://api.elevenlabs.io/v1/text-to-speech/"
                                    "r6qgCCGI7RWKXCagm158/with-timestamps?output_format=pcm_24000")
        assert request.method == "POST" and request.headers["xi-api-key"] == "fixture"
        assert json.loads(request.content) == {
            "text": text, "model_id": "eleven_multilingual_v2",
            "voice_settings": {"stability": 0.5, "similarity_boost": 0.75}}
        return httpx.Response(200, json={"audio_base64": base64.b64encode(pcm).decode(),
                                         "alignment": {"characters": list(text)}})

    configured(handler)
    data = asyncio.run(reply_speech.synthesize_narration(text, "synthetic", "zh-CN", "anna_su"))
    with wave.open(io.BytesIO(data)) as wav:
        assert (wav.getnchannels(), wav.getframerate(), wav.getsampwidth()) == (1, 24000, 2)
        assert wav.readframes(600) == pcm


@pytest.mark.parametrize("status", [401, 402, 429, 503, 307])
def test_does_not_retry_redirect_or_substitute_another_voice(configured, status):
    seen = []
    def handler(request):
        seen.append(request.url.host)
        return httpx.Response(status, headers={"location": "https://other.invalid"}, text="private detail")

    configured(handler)
    error = reply_speech.SpeechBusy if status == 429 else reply_speech.SpeechUnavailable
    with pytest.raises(error) as exc:
        asyncio.run(reply_speech.synthesize_narration("test", "synthetic", "en", "anna_su"))
    assert not str(exc.value)
    assert seen == ["api.elevenlabs.io"]


@pytest.mark.parametrize("pcm,aligned", [
    (b"", "1–2"), (b"\0", "1–2"), (b"\0\0", "12"), (bytes(48000), "1–2"),
])
def test_rejects_invalid_audio_or_changed_numbers(pcm, aligned):
    with pytest.raises(anna.ProviderUnavailable):
        anna._wav({"audio_base64": base64.b64encode(pcm).decode(),
                   "alignment": {"characters": list(aligned)}}, "1–2")
