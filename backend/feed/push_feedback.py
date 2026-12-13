"""Authenticated, per-account feedback. History and state never use a device cache."""
from __future__ import annotations

from typing import Annotated, Literal
from uuid import UUID

import anyio
from fastapi import HTTPException
from pydantic import BaseModel, ConfigDict, Field, model_validator

from backend import memstore, runtime, stores
from backend.feed import daily_post, daily_video, push_content
from backend.nuri_core import outcome_store

Identifier = Annotated[str, Field(pattern=r"^[A-Za-z0-9_-]{1,128}$")]
Reason = Literal[
    "uninterested", "concern", "irrelevant", "format_mismatch", "topic_mismatch",
    "already_seen", "repetitive", "wrong_language", "source_not_useful", "not_now",
    "too_long", "too_commercial",
]


class PushReference(BaseModel):
    model_config = ConfigDict(extra="forbid")
    kind: Literal["daily_post", "daily_video", "learning_card", "local_activity"]
    item_id: Identifier
    recommendation_id: Annotated[str, Field(pattern=r"^rec_[a-f0-9]{24}$")] | None = None
    content_category: Literal["authority", "featured", "case"] | None = None
    prepared_content_set_id: Annotated[str, Field(pattern=r"^pcs_[a-f0-9]{24}$")] | None = None
    locale: Literal["en", "zh-CN", "zh-TW"] | None = None

    @model_validator(mode="after")
    def check_context(self):
        if self.kind != "learning_card" and (
            self.recommendation_id or self.prepared_content_set_id or self.content_category
        ):
            raise ValueError("Unexpected recommendation context")
        if self.prepared_content_set_id and not self.recommendation_id:
            raise ValueError("Recommendation required for prepared content")
        return self

    def identity(self):
        return push_content.content_id(self.kind, self.item_id, self.recommendation_id, self.content_category)


class FeedbackIn(PushReference):
    action: Literal["save", "unsave", "dislike", "undo_dislike", "set_reasons"]
    client_event_id: UUID
    feed_request_id: UUID | None = None
    expected_revision: int | None = Field(default=None, ge=0, le=2**63 - 1, strict=True)
    reason: Reason | None = None
    reason_ids: list[Reason] | None = Field(default=None, max_length=12)

    @model_validator(mode="after")
    def check_reasons(self):
        if self.action not in ("dislike", "set_reasons") and (self.reason or self.reason_ids):
            raise ValueError("Only dislike accepts reasons")
        if self.reason and self.reason_ids is not None:
            raise ValueError("Send reason_ids only")
        if self.action == "set_reasons" and not self.reason and self.reason_ids is None:
            raise ValueError("Send an empty list to clear reasons")
        return self


def _require_alpha():
    if not runtime.alpha_features_available():
        raise HTTPException(404, "Not found")


async def resolve_reference(uid: str, reference: PushReference) -> dict:
    """Reuse owner/snapshot validation. Resolving context never counts as an open."""
    from backend import main

    _require_alpha()
    item_id, kind = reference.item_id, reference.kind
    if kind == "daily_post":
        card = await daily_post.get_card(uid, item_id, locale=reference.locale)
    elif kind == "daily_video":
        card = await daily_video.get_card(uid, item_id, locale=reference.locale)
    elif kind == "local_activity":
        card = await main._read_local_activity(item_id, uid)
    else:
        if not reference.recommendation_id and item_id not in main.LEARNING_CONTENT_BY_ID:
            raise HTTPException(404, "Content not found")
        card = await main._resolve_card_detail(
            item_id, uid=uid, content_category=reference.content_category,
            recommendation_id=reference.recommendation_id,
            prepared_content_set_id=reference.prepared_content_set_id,
            preferred_locale=reference.locale, record_delivery=False,
        )
        if card.get("recommendation_id") != reference.recommendation_id:
            raise HTTPException(404, "Content not found")
    if (not card or card.get("id") != item_id or card.get("isMock") or card.get("is_mock")
            or card.get("withdrawn") or card.get("retracted") or card.get("status") in
            ("withdrawn", "retracted", "blocked", "expired", "removed", "permission_denied")):
        raise HTTPException(404, "Content not found")
    result = push_content.enrich(kind, card)
    if result["content_id"] != reference.identity():
        raise HTTPException(404, "Content not found")
    if result["source_status"] != "available":
        raise HTTPException(409, "PUSH_CONTENT_UNAVAILABLE")
    return result


def _storage():
    _require_alpha()
    sb = runtime.get_supabase()
    if not sb:
        raise HTTPException(503, "Push feedback storage unavailable")
    return sb


_COLUMNS = ("kind", "item_id", "recommendation_id", "content_category", "prepared_content_set_id",
            "content_id", "content_version", "template", "title", "saved", "disliked", "reason_ids",
            "revision", "updated_at")


def _item(row):
    if not row:
        return None
    result = {key: row.get(key) for key in _COLUMNS}
    result["reason"] = next(iter(result["reason_ids"] or []), None)
    return result


async def list_states(uid: str, limit: int, offset: int, include_cleared: bool):
    sb = _storage()

    def read():
        query = sb.table("push_content_states").select(",".join(_COLUMNS)).eq("user_id", uid)
        if not include_cleared:
            query = query.eq("active", True)
        return query.order("updated_at", desc=True).order("content_id").range(offset, offset + limit).execute()

    try:
        rows = (await anyio.to_thread.run_sync(read)).data
        if isinstance(rows, list):
            return {"items": [_item(row) for row in rows[:limit]], "has_more": len(rows) > limit}
    except Exception:
        pass
    raise HTTPException(503, "Push feedback storage unavailable")


async def update(uid: str, body: FeedbackIn):
    sb = _storage()
    ref = {"content_id": body.identity()}
    if body.feed_request_id:
        ref["feed_request_id"] = str(body.feed_request_id)
    if body.action in ("save", "dislike"):
        card = await resolve_reference(uid, body)
        ref.update(
            kind=body.kind, item_id=body.item_id, content_version=card["content_version"],
            recommendation_id=card.get("recommendation_id"), content_category=card.get("content_category"),
            prepared_content_set_id=card.get("prepared_content_set_id"), template=card["push_template"],
            title=next((card[k].strip()[:360] for k in ("display_title", "title", "headline")
                        if isinstance(card.get(k), str) and card[k].strip()), None),
        )
    # Removal / reason changes stay possible if an activity or snapshot expires.
    # The RPC uses the user's existing row, ignoring any client-supplied title.
    privacy = await stores.get_privacy(uid, fail_closed=True)
    params = {
        "p_uid": uid, "p_event_id": str(body.client_event_id), "p_reference": ref,
        "p_action": body.action, "p_revision": body.expected_revision,
        "p_reasons": sorted(set(body.reason_ids or ([body.reason] if body.reason else []))),
        "p_learn": privacy.get("allow_history_training") is True,
        "p_privacy_key": stores.privacy_storage_key(uid),
    }
    try:
        result = (await anyio.to_thread.run_sync(lambda: sb.rpc("nuri_push_feedback", params).execute())).data
        if isinstance(result, dict):
            if result.get("status") == "missing":
                raise HTTPException(404, "Content not found")
            if result.get("status") in ("conflict", "event_collision"):
                raise HTTPException(409, {"code": result["status"], "item": _item(result.get("item"))})
            if result.get("status") == "ok" and result.get("item"):
                memstore.recommendation_events.pop(uid, None)
                # This RPC writes the migrated table even if a warm worker
                # cached its absence before rollout.
                outcome_store._table_available = True
                return {"item": _item(result["item"]), "persisted": True,
                        "signal_recorded": bool(result.get("signal_recorded"))}
    except HTTPException:
        raise
    except Exception:
        pass
    raise HTTPException(503, "Push feedback storage unavailable")
