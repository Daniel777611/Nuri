"""Private, bounded audio rendering for Alpha's article and podcast guides."""

from __future__ import annotations

import asyncio
import hashlib
import hmac
from collections import Counter, OrderedDict, deque
from time import monotonic

from backend import eleven_speech, reply_speech, runtime

MAX_TEXT_CHARS = 24_000
# Each nonempty part consumes at least one input character. Keep the request
# bound tied to the full-text limit; the route checks the actual part count.
MAX_PARTS = MAX_TEXT_CHARS
_CACHE_LIMIT = 24 * 1024 * 1024
_CACHE_TTL = 15 * 60
_ACCOUNT_WINDOW = 60
_ACCOUNT_LIMIT = 24
_ACCOUNT_CONCURRENT = 2

_cache: OrderedDict[bytes, tuple[float, bytes]] = OrderedDict()
_cache_size = 0
_starts: OrderedDict[bytes, deque[float]] = OrderedDict()
_active: Counter[bytes] = Counter()
_pending: dict[bytes, asyncio.Task[bytes]] = {}


def _cache_result(key: bytes, audio: bytes) -> None:
    global _cache_size
    _cache[key] = (monotonic() + _CACHE_TTL, audio)
    _cache_size += len(audio)
    while _cache_size > _CACHE_LIMIT or len(_cache) > 256:
        _, (_, old_audio) = _cache.popitem(last=False)
        _cache_size -= len(old_audio)


def _cached_audio(key: bytes, now: float) -> bytes | None:
    global _cache_size
    item = _cache.get(key)
    if not item:
        return None
    expiry, audio = item
    if expiry <= now:
        _cache_size -= len(audio)
        del _cache[key]
        return None
    _cache.move_to_end(key)
    return audio


def _admit(account: bytes, now: float) -> None:
    recent = _starts.get(account, deque())
    while recent and recent[0] <= now - _ACCOUNT_WINDOW:
        recent.popleft()
    if _active[account] >= _ACCOUNT_CONCURRENT or len(recent) >= _ACCOUNT_LIMIT:
        raise reply_speech.SpeechBusy()
    # Bound all new work before creating the task. The provider's shared
    # semaphore independently bounds outbound TTS across article and chat.
    if len(_pending) >= 6:
        raise reply_speech.SpeechBusy()
    recent.append(now)
    _starts[account] = recent
    _starts.move_to_end(account)
    if len(_starts) > 4096:
        _starts.popitem(last=False)


async def _generate(key: bytes, account: bytes, text: str, uid: str, locale: str, voice: reply_speech.Voice) -> bytes:
    try:
        audio = await reply_speech.synthesize_narration(text, uid, locale, voice)
        if not audio:
            raise reply_speech.SpeechUnavailable()
        _cache_result(key, audio)
        return audio
    finally:
        _active[account] -= 1
        if not _active[account]:
            del _active[account]
        del _pending[key]


def _observe(task: asyncio.Task[bytes]) -> None:
    # If all HTTP requests to a coalesced render disconnect, consume any error
    # without writing the input passage or upstream failure into server logs.
    if not task.cancelled():
        task.exception()


async def render_part(text: str, uid: str, locale: str, voice: reply_speech.Voice = reply_speech.VOICE) -> bytes:
    account = hmac.digest(runtime.JWT_SECRET.encode(), uid.encode(), "sha256")
    model = (eleven_speech.MODEL + ":" + eleven_speech.VOICE_ID
             if voice == "anna_su" else reply_speech.MODEL)
    key_input = "\0".join((model, voice,
                           reply_speech.NARRATION_STYLE_VERSION, locale, text))
    key = hashlib.sha256(account + key_input.encode()).digest()
    now = monotonic()
    if (audio := _cached_audio(key, now)) is not None:
        return audio
    task = _pending.get(key)
    if task is None:
        _admit(account, now)
        _active[account] += 1
        task = _pending[key] = asyncio.create_task(_generate(key, account, text, uid, locale, voice))
        task.add_done_callback(_observe)
    return await asyncio.shield(task)
