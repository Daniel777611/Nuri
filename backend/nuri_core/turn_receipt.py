"""Shared, private turn identities used by text and live voice. Never sent to a model."""
import asyncio
import uuid

import anyio

from backend import family_plans

OWNER_KEY = "_nuri_generation_owner"
RECEIPT_PATH = f"transition->{OWNER_KEY}->metadata"


async def summary_scope_matches(sb, uid, session_id, children) -> bool:
    """When only the tail is loaded, look for conflicting evidence across this chat.

    Never read the missing transcript on the reply path. A legacy plan stamp
    for one child/group does not establish the scope of a whole summary.
    """
    if not sb or not uid or not session_id:
        return False
    current = family_plans.roster_stamp(uid, children)
    roster = f"{RECEIPT_PATH}->>roster_context"
    plan = f"{RECEIPT_PATH}->>plan_context"
    # Only a server-computed family:<hex> stamp enters the PostgREST expression.
    # SQL NULL does not match neq. Older voice messages can be parent-only.
    conflicts = (
        f'{roster}.neq."{current}",'
        f'and({roster}.is.null,transition->>kind.eq.realtime_voice),'
        f'and({roster}.is.null,role.eq.ai,{plan}.neq."{current}")'
    )
    try:
        async with asyncio.timeout(0.8):
            result = await anyio.to_thread.run_sync(
                lambda: sb.table("chat_messages").select("id", count="exact", head=True)
                .eq("session_id", session_id).or_(conflicts).limit(1).execute(),
                abandon_on_cancel=True,
            )
            # The client also decodes a blank 200 as []. Require a positive
            # zero-count acknowledgement, not just the absence of rows.
            return result.count == 0
    except Exception:
        # A failed probe costs one summary, never the current user message.
        return False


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
