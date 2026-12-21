"""A short named correction should repair only its proven active child fact."""

import asyncio

import pytest
from unittest.mock import AsyncMock

from backend.nuri_core import family, family_store
from backend.tests.test_standing_memory import _DB


KIDS = [{"id": "a", "nickname": "小满"}, {"id": "b", "nickname": "小乐"}]
SESSION = "synthetic-session"
WHEN = "2026-12-21T00:00:00Z"


def _row(row_id, user, child, category, *, value="游泳", source=SESSION):
    return {
        "id": row_id, "user_id": user, "child_id": child, "status": "active",
        "category": category, "key": "activity", "value": value,
        "confidence": 0.95, "source_type": "chat", "source_id": source,
        "updated_at": WHEN, "last_confirmed_at": WHEN,
    }


def _run(monkeypatch, text, *, message_id="turn-1", target_source=SESSION, duplicate=False):
    rows = [
        _row("target", "owner", "b", "child_state", source=target_source),
        _row("sibling", "owner", "a", "child_state"),
        _row("other-account", "other", "b", "child_state"),
        _row("constraint", "owner", "b", "constraint"),
    ]
    if duplicate:
        rows.append(_row("duplicate", "owner", "b", "child_state"))
    before = [row.copy() for row in rows]
    db = _DB(rows)
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=KIDS))
    monkeypatch.setattr(family_store, "chat_source_current", AsyncMock(return_value=True))
    model = []
    monkeypatch.setattr(family_store, "extract_memories_sync", lambda *_: model.append(1))
    history = [{"id": message_id, "role": "user", "text": text}]
    asyncio.run(family.extract_and_upsert_memories(history, "owner", SESSION))
    assert model == []
    assert rows[1:] == before[1:]
    return rows[0], before[0]


def test_short_named_correction_replaces_only_matching_active_child_fact(monkeypatch):
    target, before = _run(monkeypatch, "小乐不是游泳，是画画")
    assert before["value"] == "游泳"
    assert target["value"] == "画画"
    assert target["source_id"] == SESSION
    assert target["last_confirmed_at"] != before["last_confirmed_at"]


@pytest.mark.parametrize("text,kwargs", [
    ("小乐不是游泳，是画画？", {}),
    ("不是游泳，是画画", {}),
    ("小乐不是游泳，是画画", {"message_id": ""}),
    ("小乐不是游泳，是画画", {"target_source": "another-session"}),
    ("小乐不是游泳，是画画", {"duplicate": True}),
])
def test_short_fix_requires_clear_question_source_and_unique_target(monkeypatch, text, kwargs):
    target, before = _run(monkeypatch, text, **kwargs)
    assert target == before
