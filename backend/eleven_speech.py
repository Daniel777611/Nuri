"""Server-only Alpha voice. Never send the account, voice prompt or chat context."""

from __future__ import annotations

import base64
import io
import json
import os
import wave

import httpx
from fastapi import HTTPException

from backend import runtime


VOICE_ID = "r6qgCCGI7RWKXCagm158"  # Anna Su - Trustworthy, Clear and Natural
MODEL = "eleven_multilingual_v2"
CONSENT = "elevenlabs-v1"
PCM_RATE = 24000
MAX_PCM = 55 * PCM_RATE * 2
_URL = f"https://api.elevenlabs.io/v1/text-to-speech/{VOICE_ID}/with-timestamps"


def enabled() -> bool:
    return (runtime.alpha_features_available()
            and os.getenv("NURI_ALPHA_VOICE") == "anna_su"
            and bool(os.getenv("ELEVENLABS_API_KEY", "").strip()))


def select(requested: str, consent: str | None) -> str:
    # Old clients only disclosed OpenAI. Never opt them into a new processor.
    if consent is None and requested != "anna_su":
        return requested
    if consent != CONSENT:
        raise HTTPException(403, "Current speech consent is required")
    if not enabled():
        raise HTTPException(503, "Selected voice is unavailable")
    return "anna_su"


class ProviderUnavailable(Exception):
    pass


class ProviderBusy(Exception):
    pass


def _wav(payload: dict, text: str) -> bytes:
    # Use original character alignment, not number-expanded normalized text.
    alignment = payload.get("alignment") or {}
    if "".join(alignment.get("characters") or []) != text:
        raise ProviderUnavailable()
    pcm = base64.b64decode(payload["audio_base64"], validate=True)
    if not pcm or len(pcm) % 2 or len(pcm) > MAX_PCM:
        raise ProviderUnavailable()
    out = io.BytesIO()
    with wave.open(out, "wb") as wav:
        wav.setparams((1, 2, PCM_RATE, 0, "NONE", "not compressed"))
        wav.writeframes(pcm)
    return out.getvalue()


async def render(text: str) -> bytes:
    if not enabled() or not text.strip() or len(text) > 475:
        raise ProviderUnavailable()
    body = {"text": text, "model_id": MODEL,
            "voice_settings": {"stability": 0.5, "similarity_boost": 0.75}}
    data = bytearray()
    async with httpx.AsyncClient(timeout=httpx.Timeout(20, connect=5), follow_redirects=False) as client:
        async with client.stream(
            "POST", _URL, params={"output_format": "pcm_24000"},
            headers={"xi-api-key": os.environ["ELEVENLABS_API_KEY"].strip()}, json=body,
        ) as response:
            if response.status_code == 429:
                raise ProviderBusy()
            if response.status_code != 200:
                raise ProviderUnavailable()
            async for chunk in response.aiter_bytes():
                if len(data) + len(chunk) > 4_000_000:
                    raise ProviderUnavailable()
                data.extend(chunk)
    return _wav(json.loads(data), text)
