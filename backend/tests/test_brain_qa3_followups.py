"""Offline F checks: generic resolution may bind only to a recent unique topic."""

import asyncio
from datetime import datetime, timedelta, timezone

import pytest

from backend.nuri_core import family, family_store
from backend.tests.test_brain_core_v2 import CHILDREN, _DB, _Query


def _when(minutes=0):
    return (datetime.now(timezone.utc) + timedelta(minutes=minutes)).isoformat()


def _rows():
    old = _when(-60)
    return [
        {"id": "older-sleep", "user_id": "parent", "child_id": "older", "topic": "睡眠问题", "status": "pending", "due_at": old, "created_at": old},
        {"id": "younger-sleep", "user_id": "parent", "child_id": "younger", "topic": "睡眠问题", "status": "pending", "due_at": old, "created_at": old},
        {"id": "older-food", "user_id": "parent", "child_id": "older", "topic": "吃饭问题", "status": "pending", "due_at": old, "created_at": old},
    ]


def _messages(prior="小满的睡眠问题还没好", current="已经好了", *, gap_minutes=1):
    return [
        {"role": "user", "session_id": "s1", "text": prior, "created_at": _when(-30)},
        {"role": "user", "session_id": "s1", "text": current, "created_at": _when(-30 + gap_minutes)},
    ]


@pytest.mark.parametrize("current", ["已经好了", "现在好了", "好了"])
def test_close_only_unique_recent_child_topic(monkeypatch, current):
    db = _DB(_rows())
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    messages = _messages(current=current)
    closed = asyncio.run(family_store.close_resolved_follow_ups(
        "parent", current, CHILDREN, history=messages,
    ))
    assert closed == 1
    assert {r["id"]: r["status"] for r in db.rows} == {
        "older-sleep": "done", "younger-sleep": "pending", "older-food": "pending",
    }


@pytest.mark.parametrize("prior,current,gap", [
    ("小满和小乐的睡眠问题", "已经好了", 1),
    ("小满的睡眠问题和吃饭问题", "已经好了", 1),
    ("小满的睡眠问题，吃饭也不好", "已经好了", 1),
    ("小满最近心情不好", "已经好了", 1),
    ("小满的睡眠问题", "是不是已经好了？", 1),
    ("小满的睡眠问题", "还没好", 1),
    ("小满的睡眠问题", "如果好了", 1),
    ("小满的睡眠问题", "已经好了", 1500),
])
def test_close_does_not_guess_from_ambiguous_or_uncertain_context(monkeypatch, prior, current, gap):
    db = _DB(_rows())
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    assert asyncio.run(family_store.close_resolved_follow_ups(
        "parent", current, CHILDREN, history=_messages(prior, current, gap_minutes=gap),
    )) == 0
    assert all(r["status"] == "pending" for r in db.rows)


def test_close_without_recent_context_does_not_guess_single_pending(monkeypatch):
    db = _DB([_rows()[0]])
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    assert asyncio.run(family_store.close_resolved_follow_ups(
        "parent", "已经好了", CHILDREN,
    )) == 0


@pytest.mark.parametrize("prior,current,expected_pending", [
    ("小满的睡眠问题还没好", "已经好了", False),
    ("小满和小乐的睡眠问题", "已经好了", True),
    ("小满的睡眠问题和吃饭问题", "已经好了", True),
    ("小满的睡眠问题，吃饭也不好", "已经好了", True),
    ("小满的睡眠问题", "是不是已经好了？", True),
    ("小满的睡眠问题", "如果好了", True),
])
def test_send_recheck_matches_close_boundary(monkeypatch, prior, current, expected_pending):
    rows = _rows()
    for row in rows:
        row["created_at"] = _when(-29.5)  # reminder was created after the context turn
    db = _DB(rows, sessions=[{"id": "s1", "user_id": "parent"}], messages=_messages(prior, current))
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)

    async def children(_uid):
        return CHILDREN

    monkeypatch.setattr(family_store, "load_children", children)
    assert asyncio.run(family_store.follow_up_still_pending("parent", rows[0])) is expected_pending
    assert asyncio.run(family_store.follow_up_still_pending("parent", rows[1])) is True
    assert asyncio.run(family_store.follow_up_still_pending("parent", rows[2])) is True


def test_send_recheck_will_not_guess_only_pending_row(monkeypatch):
    row = _rows()[0]
    row["created_at"] = _when(-29.5)
    db = _DB([row], sessions=[{"id": "s1", "user_id": "parent"}],
             messages=_messages("小满的睡眠问题和吃饭问题", "已经好了"))
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)

    async def children(_uid):
        return CHILDREN

    monkeypatch.setattr(family_store, "load_children", children)
    assert asyncio.run(family_store.follow_up_still_pending("parent", row)) is True


def test_memory_task_passes_recent_context_to_closure(monkeypatch):
    db = _DB(_rows())
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)

    async def children(_uid):
        return CHILDREN

    monkeypatch.setattr(family_store, "load_children", children)
    monkeypatch.setattr(family_store, "worth_extracting", lambda history: False)
    asyncio.run(family.extract_and_upsert_memories(
        _messages(), "parent", "message-2",
    ))
    assert {r["id"]: r["status"] for r in db.rows} == {
        "older-sleep": "done", "younger-sleep": "pending", "older-food": "pending",
    }


@pytest.mark.parametrize("text", ["睡眠问题已经好了", "小满和小乐的睡眠问题好了"])
def test_ambiguous_named_topic_pauses_send_without_marking_done(monkeypatch, text):
    rows = _rows()
    rows.append({**rows[0], "id": "legacy-unbound", "child_id": None})
    db = _DB(rows, sessions=[{"id": "s1", "user_id": "parent"}], messages=[
        {"role": "user", "session_id": "s1", "text": text, "created_at": _when(-1)},
    ])
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)

    async def children(_uid):
        return CHILDREN

    monkeypatch.setattr(family_store, "load_children", children)
    assert asyncio.run(family_store.close_resolved_follow_ups(
        "parent", text, CHILDREN,
    )) == 0
    for row in (rows[0], rows[1], rows[3]):
        assert asyncio.run(family_store.follow_up_still_pending("parent", row)) is False
    assert asyncio.run(family_store.follow_up_still_pending("parent", rows[2])) is True
    assert all(row["status"] == "pending" for row in rows)


def test_second_pending_read_missing_item_pauses_send(monkeypatch):
    row = _rows()[0]

    class VanishingDB(_DB):
        reads = 0

        def table(self, name):
            if name == "follow_ups":
                self.reads += 1
                return _Query(self.rows if self.reads == 1 else [])
            return super().table(name)

    db = VanishingDB([row])
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    assert asyncio.run(family_store.follow_up_still_pending("parent", row)) is False
    assert db.reads == 2


@pytest.mark.parametrize("invalid", ["row", "message"])
def test_invalid_timestamp_pauses_send(monkeypatch, invalid):
    row = _rows()[0]
    messages = _messages()
    if invalid == "row":
        row["created_at"] = "invalid"
    else:
        messages[-1]["created_at"] = "invalid"
    db = _DB([row], sessions=[{"id": "s1", "user_id": "parent"}], messages=messages)
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)

    async def children(_uid):
        return CHILDREN

    monkeypatch.setattr(family_store, "load_children", children)
    assert asyncio.run(family_store.follow_up_still_pending("parent", row)) is False
