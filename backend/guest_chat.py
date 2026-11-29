"""Web guest chat. No account, family store, conversation writes or tool access."""

import hashlib
import hmac
import ipaddress
import json
import logging
import os
import re
import secrets
import time
from urllib.parse import urlsplit

from fastapi import APIRouter, Depends, HTTPException, Request
from pydantic import BaseModel, ConfigDict, Field, ValidationError
from starlette.concurrency import run_in_threadpool
from starlette.responses import JSONResponse
from typing import Literal

from backend import runtime

router = APIRouter(prefix="/api/guest")
log = logging.getLogger(__name__)
MODEL = "gpt-4.1-mini"
COOKIE_NAME = "nuri_web_guest"
COOKIE_AGE = 30 * 86400
OUTPUT_LIMIT = 220
MAX_BODY = 20_000
MAX_CONTEXT_BYTES = 1_150
REQUEST_OVERHEAD = 160
POLICY_VERSION = 1
LANGUAGES = {"en": "English", "zh-CN": "Simplified Chinese", "zh-TW": "Traditional Chinese"}
INSTRUCTIONS = (
    "You are Nuri, a warm parenting companion for adult caregivers. Briefly acknowledge the caregiver's feelings, "
    "then give one or two practical, age-appropriate options. Use approximate age and facts the caregiver has shared "
    "in this conversation; do not claim to know or remember facts not provided. If age matters and is unknown, ask once "
    "for approximate age; otherwise help without it. Never request names, dates of birth, addresses, or other identifiers. "
    "Do not diagnose, prescribe, or invent citations. For possible medical issues advise a pediatric clinician, and for "
    "immediate danger advise local emergency services. Brief replies only. Respond in "
)


class Turn(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    role: Literal["user", "assistant"]
    text: str = Field(min_length=1, max_length=600)


class GuestTurn(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    consent_version: Literal[1]
    locale: Literal["en", "zh-CN", "zh-TW"]
    age_months: int | None = Field(default=None, ge=0, le=216)
    history: list[Turn] = Field(default_factory=list, max_length=8)
    text: str = Field(min_length=1, max_length=600)


class ArchiveMessage(Turn):
    text: str = Field(min_length=1, max_length=2_000)


class GuestArchive(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    consent_version: Literal[1]
    messages: list[ArchiveMessage] = Field(min_length=1, max_length=60)


def _digest(secret: str, key: str) -> str:
    return hmac.new(secret.encode(), key.encode(), hashlib.sha256).hexdigest()


def _bucket_for_guest(request: Request, secret: str) -> tuple[str, str | None]:
    signed = request.cookies.get(COOKIE_NAME, "")
    if re.fullmatch(r"[a-f0-9]{32}\.[0-9]{1,12}\.[a-f0-9]{64}", signed):
        guest, expires, signature = signed.split(".")
        if int(expires) > time.time() and hmac.compare_digest(signature, _digest(secret, f"cookie:{guest}.{expires}")):
            return _digest(secret, f"guest:{guest}"), None
    guest = secrets.token_hex(16)
    value = f"{guest}.{int(time.time()) + COOKIE_AGE}"
    return _digest(secret, f"guest:{guest}"), f"{value}.{_digest(secret, 'cookie:' + value)}"


def _network_bucket(request: Request, secret: str) -> str:
    # Vercel overwrites X-Forwarded-For at its public edge. Else use the socket address.
    addr = request.headers.get("x-forwarded-for", "") if os.getenv("VERCEL") == "1" else (
        request.client.host if request.client else ""
    )
    try:
        ip = ipaddress.ip_address(addr.strip())
        if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
            ip = ip.ipv4_mapped
        network = str(ipaddress.ip_network(f"{ip}/64", strict=False)) if ip.version == 6 else str(ip)
    except ValueError:
        network = "unknown"
    # Daily rotation keeps yesterday's network bucket from tracking today's visitor.
    return _digest(secret, f"network:{int(time.time()) // 86400}:{network}")


def _same_origin(request: Request) -> bool:
    # Same-origin JSON from the actual Nuri Web app only; the database budget also applies to non-browser clients.
    if request.headers.get("sec-fetch-site") in {"cross-site", "same-site"}:
        return False
    try:
        origin = urlsplit(request.headers.get("origin", ""))
        return origin.scheme == _scheme(request) and origin.netloc.lower() == request.url.netloc.lower()
    except ValueError:
        return False


def _scheme(request: Request) -> str:
    return "https" if os.getenv("VERCEL") == "1" else request.url.scheme


async def _read_json(request: Request, limit: int) -> bytearray:
    if request.headers.get("content-type", "").split(";", 1)[0].strip().lower() != "application/json":
        raise HTTPException(415, "json_required")
    raw = bytearray()
    async for chunk in request.stream():
        if len(raw) + len(chunk) > limit:
            raise HTTPException(413, "message_too_long")
        raw.extend(chunk)
    return raw


async def _read_turn(request: Request) -> GuestTurn:
    raw = await _read_json(request, MAX_BODY)
    try:
        turn = GuestTurn.model_validate_json(raw)
        if not turn.text.strip():
            raise ValueError("empty")
        return turn
    except (ValidationError, ValueError):
        raise HTTPException(422, "invalid_guest_message") from None


def _reserve(guest: str, network: str, cost: int) -> bool:
    db = runtime.get_supabase()
    if db is None:
        raise RuntimeError("Guest quota database unavailable")
    result = db.rpc("reserve_guest_chat_tokens", {
        "p_guest": guest, "p_network": network, "p_cost": cost,
    }).execute()
    return result.data is True


def _make_input(turn: GuestTurn) -> str:
    current = {"question": turn.text.strip(), "age_months": turn.age_months, "prior_chat": []}
    # Most recent context first; stop at the first turn that would exceed the cap.
    for item in reversed(turn.history):
        current["prior_chat"].insert(0, item.model_dump())
        if len(json.dumps(current, ensure_ascii=False).encode()) > MAX_CONTEXT_BYTES:
            current["prior_chat"].pop(0)
            break
    context = json.dumps(current, ensure_ascii=False)
    if len(context.encode()) > MAX_CONTEXT_BYTES:
        raise HTTPException(413, "message_too_long")
    return context


async def _answer(instructions: str, context: str) -> str:
    response = await runtime.aoai.with_options(max_retries=0, timeout=18.0).responses.create(
        model=MODEL, instructions=instructions, input=context, max_output_tokens=OUTPUT_LIMIT, store=False,
    )
    return response.output_text.strip()


@router.post("/chat")
async def guest_chat(request: Request) -> JSONResponse:
    if os.getenv("NURI_WEB_GUEST_CHAT_ENABLED") != "1":
        raise HTTPException(404, "guest_disabled")
    if not _same_origin(request):
        raise HTTPException(403, "guest_origin")
    turn = await _read_turn(request)
    secret = os.getenv("NURI_GUEST_RATE_SECRET", "")
    if len(secret) < 32 or runtime.aoai is None:
        raise HTTPException(503, "guest_unavailable")
    context = _make_input(turn)
    instructions = INSTRUCTIONS + LANGUAGES[turn.locale] + "."
    # UTF-8 bytes upper-bound the text's BPE token count. Reserve framing headroom and the complete output allowance.
    cost = len(instructions.encode()) + len(context.encode()) + REQUEST_OVERHEAD + OUTPUT_LIMIT
    guest, cookie = _bucket_for_guest(request, secret)
    try:
        allowed = await run_in_threadpool(_reserve, guest, _network_bucket(request, secret), cost)
    except Exception as exc:
        log.warning("guest quota unavailable: %s", type(exc).__name__)
        raise HTTPException(503, "guest_unavailable") from None
    if not allowed:
        return JSONResponse({"detail": "guest_quota"}, status_code=429, headers={"Cache-Control": "no-store"})
    try:
        reply = await _answer(instructions, context)
    except Exception as exc:
        log.warning("guest reply unavailable: %s", type(exc).__name__)
        reply = ""
    # Set the cookie even on provider failure: that attempt already consumed a reservation.
    result = JSONResponse({"reply": reply} if reply else {"detail": "guest_unavailable"},
                          status_code=200 if reply else 503, headers={"Cache-Control": "no-store"})
    if cookie:
        result.set_cookie(COOKIE_NAME, cookie, max_age=COOKIE_AGE, httponly=True,
                          secure=_scheme(request) == "https", samesite="strict", path="/api/guest")
    return result


def make_history_router(require_user):
    """Importer data is ordinary user-owned history, never an AI or profile write."""
    routes = APIRouter(prefix="/api/guest/history")

    def database():
        client = runtime.get_supabase()
        if not client:
            raise HTTPException(503, "guest_history_unavailable")
        return client

    @routes.get("")
    async def list_archives(uid: str = Depends(require_user)):
        try:
            result = await run_in_threadpool(
                lambda: database().table("guest_chat_imports").select("digest,created_at,messages")
                .eq("user_id", uid).order("created_at", desc=True).limit(5).execute()
            )
        except Exception as exc:
            log.warning("guest history unavailable: %s", type(exc).__name__)
            raise HTTPException(503, "guest_history_unavailable") from None
        return JSONResponse({"archives": result.data or []}, headers={"Cache-Control": "no-store"})

    @routes.post("")
    async def save_archive(request: Request, uid: str = Depends(require_user)):
        if os.getenv("NURI_WEB_GUEST_CHAT_ENABLED") != "1":
            raise HTTPException(404, "guest_disabled")
        if not _same_origin(request):
            raise HTTPException(403, "guest_origin")
        raw = await _read_json(request, 180_000)
        try:
            archive = GuestArchive.model_validate_json(raw)
            messages = [item.model_dump() for item in archive.messages]
            if any(not item["text"].strip() for item in messages):
                raise ValueError("blank message")
            canonical = json.dumps(messages, ensure_ascii=False, separators=(",", ":")).encode()
        except (ValidationError, ValueError):
            raise HTTPException(422, "invalid_guest_history") from None
        if len(canonical) > 156_000:
            raise HTTPException(413, "message_too_long")
        try:
            result = await run_in_threadpool(lambda: database().rpc("archive_guest_chat", {
                "p_user_id": uid, "p_digest": hashlib.sha256(canonical).hexdigest(), "p_messages": messages,
            }).execute())
        except Exception as exc:
            log.warning("guest history import unavailable: %s", type(exc).__name__)
            raise HTTPException(503, "guest_history_unavailable") from None
        status = result.data
        if status in ("saved", "exists"):
            return JSONResponse({"imported": True}, headers={"Cache-Control": "no-store"})
        if status == "full":
            raise HTTPException(409, "guest_history_full")
        if status == "invalid":
            raise HTTPException(422, "invalid_guest_history")
        raise HTTPException(503, "guest_history_unavailable")

    @routes.delete("/{digest}")
    async def delete_archive(digest: str, request: Request, uid: str = Depends(require_user)):
        if not _same_origin(request):
            raise HTTPException(403, "guest_origin")
        if not re.fullmatch(r"[a-f0-9]{64}", digest):
            raise HTTPException(404, "guest_history_missing")
        try:
            await run_in_threadpool(lambda: database().table("guest_chat_imports").delete()
                                    .eq("user_id", uid).eq("digest", digest).execute())
        except Exception as exc:
            log.warning("guest history delete unavailable: %s", type(exc).__name__)
            raise HTTPException(503, "guest_history_unavailable") from None
        return JSONResponse({"deleted": True}, headers={"Cache-Control": "no-store"})

    return routes
