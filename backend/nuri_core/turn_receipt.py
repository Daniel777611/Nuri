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
