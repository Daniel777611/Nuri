"""Offline check-in recheck: later parent corrections invalidate stale drafts."""

import asyncio
from unittest.mock import AsyncMock

import pytest

from backend.nuri_core import family_store
from backend.tests.test_brain_qa7_followups import FakeDB, FrozenDateTime, _time


CHILDREN = [
    {"id": "c1", "nickname": "小满"},
    {"id": "c2", "nickname": "小乐"},
]


@pytest.fixture
def pending(monkeypatch):
    db = FakeDB()
    monkeypatch.setattr(family_store, "datetime", FrozenDateTime)
    monkeypatch.setattr(family_store, "now", lambda: _time())
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=CHILDREN))
    db.sessions.append({"id": "s1", "user_id": "u1", "created_at": _time(-120)})
    return db


def _claimed(db, *, topic, note):
    db.rows[0].update(topic=topic, note=note)
    item = asyncio.run(family_store.take_due_follow_up("u1"))
    assert item and item.get("_claimed") and item["id"] == "f1"
    assert asyncio.run(family_store.follow_up_still_pending("u1", item)) is True
    return item


def _parent_said(db, text, *, at=-20):
    db.messages.append({
        "id": f"m{len(db.messages) + 1}", "session_id": "s1",
        "role": "user", "text": text, "created_at": _time(at),
    })


@pytest.mark.parametrize(
    "topic,note,correction",
    [
        ("小满周末游泳", "问小满游泳安排", "小满不是游泳，是画画。"),
        ("小满周六游泳", "问小满周六是否去游泳", "小满不是周六，是周日去游泳。"),
        ("小满周末活动", "小满因为想见朋友才去游泳", "小满不是因为想见朋友，是因为喜欢水。"),
        ("小满周末活动", "问小满周六游泳准备", "小满不是周六游泳，是周日画画。"),
    ],
    ids=["activity-in-topic", "weekday-in-topic", "reason-in-note", "activity-in-note"],
)
def test_later_correction_of_same_child_blocks_stale_checkin(
    pending, topic, note, correction,
):
    item = _claimed(pending, topic=topic, note=note)
    _parent_said(pending, correction)
    assert asyncio.run(family_store.follow_up_still_pending("u1", item)) is False


@pytest.mark.parametrize(
    "topic,note,correction,at",
    [
        ("小满周末游泳", "问小满游泳安排", "小乐不是游泳，是画画。", -20),
        ("小满周末练琴", "问小满练琴安排", "小满不是游泳，是画画。", -20),
        ("小满周末游泳", "问小满游泳安排", "小满不是游泳，是画画。", -100),
        ("小满周末游泳", "问小满游泳安排", "小满不是游泳，是画画吗？", -20),
    ],
    ids=["sibling", "unrelated-topic", "earlier-correction", "question"],
)
def test_other_or_unconfirmed_correction_keeps_checkin(
    pending, topic, note, correction, at,
):
    item = _claimed(pending, topic=topic, note=note)
    _parent_said(pending, correction, at=at)
    assert asyncio.run(family_store.follow_up_still_pending("u1", item)) is True
