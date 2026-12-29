"""Server-only Alpha voice. Never send the account, voice prompt or chat context."""

from __future__ import annotations

import json
import os

import httpx
from fastapi import HTTPException

from backend import runtime
from backend.eleven_wire import (
    FORMAT, MODEL, URL, VOICE_ID, ProviderUnavailable, _wav, request_body,
)

CONSENT = "elevenlabs-v1"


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


class ProviderBusy(Exception):
    pass


async def render(text: str) -> bytes:
    if not enabled() or not text.strip() or len(text) > 475:
        raise ProviderUnavailable()
    body = request_body(text)
    data = bytearray()
    async with httpx.AsyncClient(timeout=httpx.Timeout(20, connect=5), follow_redirects=False) as client:
        async with client.stream(
            "POST", URL, params={"output_format": FORMAT},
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
