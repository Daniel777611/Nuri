"""Dependency-free ElevenLabs voice contract, shared with the opt-in Alpha check."""

from __future__ import annotations

import base64
import io
import wave


VOICE_ID = "r6qgCCGI7RWKXCagm158"  # Anna Su - Trustworthy, Clear and Natural
MODEL = "eleven_multilingual_v2"
PCM_RATE = 24000
MAX_PCM = 55 * PCM_RATE * 2
URL = f"https://api.elevenlabs.io/v1/text-to-speech/{VOICE_ID}/with-timestamps"
FORMAT = "pcm_24000"


def request_body(text: str) -> dict:
    return {"text": text, "model_id": MODEL,
            "voice_settings": {"stability": 0.5, "similarity_boost": 0.75}}


class ProviderUnavailable(Exception):
    pass


def _wav(payload: dict, text: str) -> bytes:
    # Use original character alignment, not number-expanded normalized text.
    alignment = payload.get("alignment") or {}
    if "".join(alignment.get("characters") or []) != text:
        raise ProviderUnavailable()
    pcm = base64.b64decode(payload["audio_base64"], validate=True)
    if not pcm or len(pcm) % 2 or len(pcm) > MAX_PCM or not any(pcm):
        raise ProviderUnavailable()
    out = io.BytesIO()
    with wave.open(out, "wb") as wav:
        wav.setparams((1, 2, PCM_RATE, 0, "NONE", "not compressed"))
        wav.writeframes(pcm)
    return out.getvalue()
