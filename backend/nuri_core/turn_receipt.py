"""Shared, private turn identities used by text and live voice. Never sent to a model."""
import uuid

from backend import family_plans

OWNER_KEY = "_nuri_generation_owner"


def ai_message_id(session_id: str, user_message_id: str) -> str:
    return str(uuid.uuid5(
        uuid.NAMESPACE_URL,
        f"nuri:ai-reply:{session_id}:{user_message_id}",
    ))


def roster_boundary(uid, children, rows, session_id):
    end = family_plans.roster_boundary(uid, children, rows, OWNER_KEY)
    # Voice entries can arrive singly, including a parent-only transcript.
    # Old or unverified calls remain visible but cannot establish whose
    # profile was in use. Never infer that from the profile at save time.
    current = family_plans.roster_stamp(uid, children)
    for i in range(len(rows) - 1, end - 1, -1):
        transition = rows[i].get("transition") or {}
        if (transition.get("kind") or rows[i].get("transition_kind")) != "realtime_voice":
            continue
        owner = transition.get(OWNER_KEY)
        metadata = owner.get("metadata") if isinstance(owner, dict) else None
        if not isinstance(metadata, dict) or metadata.get("roster_context") != current:
            return i + 1
    if end:
        # Timestamp ties may put the question after its answer. Pair them
        # by the durable turn key, never by the next row or its text.
        reply_id = rows[end - 1].get("id")
        if not reply_id:
            return len(rows)
        for i in range(end, len(rows)):
            row = rows[i]
            if row.get("role") == "user" and ai_message_id(session_id, row.get("id")) == reply_id:
                return i + 1
    return end
