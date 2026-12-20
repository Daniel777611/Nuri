"""Associate one vote with its own answer, without guessing a training pair."""

from __future__ import annotations

import uuid

import anyio

from backend import stores
from backend.nuri_core.temporal import parse_created_at


def _source_message_id(sb, reply, reply_id):
    session, target = reply["session_id"], str(reply["id"])
    created = parse_created_at(reply.get("created_at"))
    if created is None:
        return None
    # Read a bounded window *ending at this answer*. A long session can far
    # exceed the server's first page. Do not read message text or attachments.
    window = (sb.table("chat_messages").select("id,role,created_at")
              .eq("session_id", session).lte("created_at", reply["created_at"])
              .order("created_at", desc=True).order("id", desc=True).limit(128).execute())
    rows = list(window.data or [])
    for candidate in rows:
        key = candidate.get("id")
        if key and candidate.get("role") == "user" and reply_id(session, key) == target:
            return key

    # Modern replies have a deterministic v5 id. When its exact source is
    # missing or outside the window, never substitute another parent's turn.
    try:
        if uuid.UUID(target).version == 5:
            return None
    except ValueError:
        pass
    # Older clients used arbitrary reply keys. Only accept an unambiguous
    # adjacent question; ties, double sends, or consecutive answers abstain.
    if len(rows) < 2 or rows[0].get("id") != target or rows[1].get("role") != "user":
        return None
    stamp = parse_created_at(rows[1].get("created_at"))
    if not stamp or stamp >= created:
        return None
    if len(rows) > 2:
        previous = parse_created_at(rows[2].get("created_at"))
        if rows[2].get("role") != "ai" or not previous or previous >= stamp:
            return None
    return rows[1].get("id")


async def _opted_in(uid):
    settings = await stores.get_privacy(uid, fail_closed=True)
    return not settings.get(stores.PRIVACY_STORAGE_UNAVAILABLE) and settings.get("allow_history_training") is True


async def save_vote(sb, uid, reply, rating, *, reply_id, now):
    target, session = reply["id"], reply["session_id"]

    def lookup():
        result = (sb.table("chat_message_feedback").select("*")
                  .eq("user_id", uid).eq("message_id", target).limit(1).execute())
        return (result.data or [None])[0]

    def checked(row):
        if (not row or row.get("user_id") != uid or row.get("message_id") != target
                or row.get("session_id") != session or row.get("rating") != rating):
            raise ValueError("Unconfirmed feedback")
        return row

    previous = await anyio.to_thread.run_sync(lookup)
    if previous and previous.get("session_id") != session:
        raise ValueError("Mismatched feedback session")
    source = await anyio.to_thread.run_sync(_source_message_id, sb, reply, reply_id)
    # Enabling training later does not retroactively enroll a revoked sample,
    # even if another device retries the original vote or changes its rating.
    eligible = bool(source and (not previous or previous.get("training_eligible") is True)
                    and await _opted_in(uid))
    if (previous and previous.get("rating") == rating
            and previous.get("source_user_message_id") == source
            and previous.get("training_eligible") is eligible):
        return checked(previous)

    row = {
        "id": str(uuid.uuid5(uuid.NAMESPACE_URL, f"nuri:chat-feedback:{uid}:{target}")),
        "user_id": uid, "session_id": session, "message_id": target,
        "source_user_message_id": source, "rating": rating, "training_eligible": eligible,
        "review_status": "pending", "updated_at": now(),
    }
    if previous and previous.get("rating") == rating and previous.get("source_user_message_id") == source:
        row["review_status"] = previous.get("review_status", "pending")
    result = await anyio.to_thread.run_sync(
        lambda: sb.table("chat_message_feedback").upsert(row, on_conflict="user_id,message_id").execute()
    )
    stored = (result.data or [None])[0]
    if not stored:
        stored = await anyio.to_thread.run_sync(lookup)
    if eligible and not await _opted_in(uid):
        # A privacy change can finish while the insert is waiting. Only lower
        # eligibility here; never overwrite another device's newer rating.
        result = await anyio.to_thread.run_sync(
            lambda: sb.table("chat_message_feedback").update({"training_eligible": False})
            .eq("user_id", uid).eq("session_id", session).eq("message_id", target).execute()
        )
        stored = (result.data or [None])[0]
        eligible = False
    stored = checked(stored)
    if (stored.get("source_user_message_id") != source
            or stored.get("training_eligible") is not eligible):
        raise ValueError("Unconfirmed feedback association")
    return stored
