"""Read-only verification of training candidates in the admin feedback queue."""
from __future__ import annotations

import asyncio
import uuid
from collections.abc import Callable, Iterable

import anyio

from backend import stores
from backend.nuri_core.temporal import parse_created_at


async def _by_id(sb, table: str, fields: str, ids: Iterable[str]) -> dict[str, dict]:
    """Bound both PostgREST URL size and result count, independent of session length."""
    keys = sorted(set(ids))

    def read():
        found = {}
        for start in range(0, len(keys), 100):
            batch = keys[start:start + 100]
            result = sb.table(table).select(fields).in_("id", batch).execute()
            requested = set(batch)
            found.update((row["id"], row) for row in result.data or [] if row.get("id") in requested)
        return found

    return await anyio.to_thread.run_sync(read) if keys else {}


async def _consenting_accounts(sb, accounts: set[str]) -> set[str]:
    # get_privacy resolves the runtime client itself. Never consult a different
    # project's preferences. An unconfigured store fails closed in get_privacy.
    if not accounts:
        return set()
    client = stores.runtime.get_supabase()
    if client is not None and client is not sb:
        return set()

    async def allowed(uid):
        try:
            settings = await stores.get_privacy(uid, fail_closed=True)
            return (isinstance(settings, dict)
                    and settings.get("allow_history_training") is True
                    and not settings.get(stores.PRIVACY_STORAGE_UNAVAILABLE))
        except Exception:
            return False

    # Once per distinct account per request. Do not cache across reviews or
    # launch a task for every row in the 1,000-vote window at once.
    granted = set()
    ids = sorted(accounts)
    for start in range(0, len(ids), 8):
        group = ids[start:start + 8]
        choices = await asyncio.gather(*(allowed(uid) for uid in group))
        granted.update(uid for uid, choice in zip(group, choices) if choice)
    return granted


def _valid_pair(sid, prompt, answer, reply_id, is_pending):
    if not prompt or not answer:
        return False
    for message, role in ((prompt, "user"), (answer, "ai")):
        if message.get("session_id") != sid or message.get("role") != role:
            return False
        text = message.get("text")
        if not isinstance(text, str) or not text.strip():
            return False
    if answer.get("transition") is not None and not isinstance(answer["transition"], dict):
        return False
    if is_pending(answer):
        return False
    question_time = parse_created_at(prompt.get("created_at"))
    answer_time = parse_created_at(answer.get("created_at"))
    if question_time is None or answer_time is None or question_time > answer_time:
        return False
    # Modern replies are keyed to one exact user message. Old, non-v5 replies
    # retain their recorded source only, never a guessed neighbour in history.
    try:
        version = uuid.UUID(answer["id"]).version
    except ValueError:
        version = None
    if version == 5:
        return answer["id"] == reply_id(sid, prompt["id"])
    return question_time < answer_time


async def review_candidates(sb, votes: list[dict], *, reply_id: Callable, is_pending: Callable):
    """Return display users and verified pairs keyed by vote position, not by account."""
    users = await _by_id(sb, "users", "id,email,nickname",
                         (v["user_id"] for v in votes if isinstance(v.get("user_id"), str) and v["user_id"].strip()))
    candidates = [
        (index, vote) for index, vote in enumerate(votes)
        if vote.get("training_eligible") is True
        and vote.get("review_status", "pending") in ("pending", "approved")
        and all(isinstance(vote.get(key), str) and vote[key].strip()
                for key in ("user_id", "session_id", "source_user_message_id", "message_id"))
        and vote["user_id"] in users
    ]
    sessions = await _by_id(sb, "chat_sessions", "id,user_id", (v["session_id"] for _, v in candidates))
    owned = [(i, v) for i, v in candidates
             if sessions.get(v["session_id"], {}).get("user_id") == v["user_id"]]
    allowed = await _consenting_accounts(sb, {v["user_id"] for _, v in owned})
    authorized = [(i, v) for i, v in owned if v["user_id"] in allowed]
    messages = await _by_id(
        sb, "chat_messages", "id,session_id,role,text,created_at,transition",
        (key for _, v in authorized for key in (v["source_user_message_id"], v["message_id"])),
    )
    pairs = {}
    for index, vote in authorized:
        prompt = messages.get(vote["source_user_message_id"])
        answer = messages.get(vote["message_id"])
        if _valid_pair(vote["session_id"], prompt, answer, reply_id, is_pending):
            pairs[index] = (prompt["text"], answer["text"])
    return users, pairs
