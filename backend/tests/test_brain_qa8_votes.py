"""Simulate two devices, long sessions and opt-out during a vote without any real storage."""

import asyncio
from datetime import datetime, timedelta, timezone
from unittest.mock import AsyncMock

import pytest
from fastapi import HTTPException

from backend import main, stores
from backend.tests.test_chat_message_feedback import Query, setup_feedback


def _when(index):
    return (datetime(2026, 12, 1, tzinfo=timezone.utc) + timedelta(seconds=index)).isoformat()


def _turn(key, index, role="user", session="s1"):
    return dict(id=key, session_id=session, role=role, text="synthetic", created_at=_when(index))


def _vote(mid="a1", vote="like"):
    return asyncio.run(main.set_chat_message_feedback(
        "s1", mid, main.ChatMessageFeedbackIn(rating=vote), "u1"))


def _rating(db):
    rows = db.tables["chat_message_feedback"]
    assert len(rows) == 1
    return rows[0]


@pytest.mark.parametrize("ties", [False, True])
def test_interleaved_devices_bind_rating_by_reply_identity(monkeypatch, ties):
    db = setup_feedback(monkeypatch)
    first, second = [main._user_message_id("s1", f"client-{n}") for n in [1, 2]]
    reply = main._ai_message_id("s1", first)
    db.tables["chat_messages"] = [
        _turn(first, 1), _turn(second, 1 if ties else 2), _turn(reply, 1 if ties else 3, "ai"),
        _turn(main._ai_message_id("s1", second), 4, "ai"),
    ]
    assert _vote(reply)["training_eligible"] is True
    assert _rating(db)["source_user_message_id"] == first


def test_feedback_for_recent_reply_is_not_paired_to_first_storage_page(monkeypatch):
    db = setup_feedback(monkeypatch)
    prompt = "recent"
    mid = main._ai_message_id("s1", prompt)
    db.tables["chat_messages"] = (
        [_turn(f"old-{i}", i, "ai" if i % 2 else "user") for i in range(1102)]
        + [_turn(prompt, 1102), _turn(mid, 1103, "ai"), _turn("later", 1110)])
    original = Query.execute

    def capped(query):
        result = original(query)
        if query.table == "chat_messages":
            result.data = result.data[:1000]
        return result

    monkeypatch.setattr(Query, "execute", capped)
    assert _vote(mid)["training_eligible"] is True
    assert _rating(db)["source_user_message_id"] == prompt


@pytest.mark.parametrize("case", ["missing", "foreign", "old_ambiguous", "old_tie", "ai_only"])
def test_unverified_prompt_keeps_vote_but_not_a_training_pair(monkeypatch, case):
    db = setup_feedback(monkeypatch)
    mid = main._ai_message_id("s1", "original") if case in {"missing", "foreign"} else "legacy"
    messages = [] if case == "ai_only" else [_turn("neighbor", 1)]
    if case == "foreign":
        messages.append(_turn("original", 2, session="s2"))
    if case == "old_ambiguous":
        messages.append(_turn("also", 2))
    messages.append(_turn(mid, 1 if case == "old_tie" else 3, "ai"))
    db.tables["chat_messages"] = messages
    result = _vote(mid)
    assert result["rating"] == "like" and result["training_eligible"] is False
    assert _rating(db)["source_user_message_id"] is None


@pytest.mark.parametrize("decision", ["approved", "rejected"])
def test_duplicate_vote_neither_reopens_editorial_review_nor_reenables_training(monkeypatch, decision):
    db = setup_feedback(monkeypatch, allow_training=False)
    _vote()
    row = _rating(db)
    row.update(review_status=decision, updated_at=_when(0))
    monkeypatch.setattr(stores, "get_privacy", AsyncMock(return_value={"allow_history_training": True}))
    result = _vote()
    assert result["review_status"] == decision and not result["training_eligible"]
    assert row["updated_at"] == _when(0)
    # A deliberate vote change goes back to review, not into training.
    assert _vote(vote="dislike")["review_status"] == "pending"
    assert row["rating"] == "dislike" and row["training_eligible"] is False


@pytest.mark.parametrize("after", [
    {"allow_history_training": False},
    {stores.PRIVACY_STORAGE_UNAVAILABLE: True, "allow_history_training": True},
])
def test_withdrawal_during_write_does_not_leave_a_candidate(monkeypatch, after):
    db = setup_feedback(monkeypatch)
    access = {"allow_history_training": True}

    async def privacy(uid, *, fail_closed):
        assert uid == "u1" and fail_closed
        return dict(access)

    original = Query.execute

    def race(query):
        if query.table == "chat_message_feedback" and query.operation == "upsert":
            access.update(after)
        return original(query)

    monkeypatch.setattr(stores, "get_privacy", privacy)
    monkeypatch.setattr(Query, "execute", race)
    result = _vote()
    assert not result["training_eligible"] and _rating(db)["training_eligible"] is False


def test_missing_write_receipt_is_not_a_saved_vote(monkeypatch):
    db = setup_feedback(monkeypatch)
    original = Query.execute

    def no_save(query):
        if query.table == "chat_message_feedback" and query.operation == "upsert":
            return type("Empty", (), {"data": []})()
        return original(query)

    monkeypatch.setattr(Query, "execute", no_save)
    with pytest.raises(HTTPException) as exc:
        _vote()
    assert exc.value.status_code == 503 and not db.tables["chat_message_feedback"]
