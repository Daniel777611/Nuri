"""Offline red tests for corrections outside the check-in dispatch read window."""

import asyncio
from unittest.mock import AsyncMock

import pytest

from backend.nuri_core import family_store
from backend.tests.test_brain_qa7_followups import FakeDB, FrozenDateTime, _time


CHILDREN = [{"id": "c1", "nickname": "小满"}, {"id": "c2", "nickname": "小乐"}]
TOPIC = "小满周末游泳"
NOTE = "问小满游泳安排"
CORRECTION = "小满不是游泳，是画画。"


@pytest.fixture
def pending(monkeypatch):
    db = FakeDB()
    db.rows[0].update(topic=TOPIC, note=NOTE)
    monkeypatch.setattr(family_store, "datetime", FrozenDateTime)
    monkeypatch.setattr(family_store, "now", lambda: _time())
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=CHILDREN))
    item = asyncio.run(family_store.take_due_follow_up("u1"))
    assert item and item.get("_claimed") and item["id"] == "f1"
    assert asyncio.run(family_store.follow_up_still_pending("u1", item)) is True
    return db, item


def _session(db, sid, created, *, user="u1"):
    db.sessions.append({"id": sid, "user_id": user, "created_at": _time(created)})


def _said(db, sid, text, at, *, user="u1"):
    db.messages.append({
        "id": f"m{len(db.messages) + 1}", "user_id": user,
        "session_id": sid, "role": "user", "text": text,
        "created_at": _time(at),
    })


def _still_pending(db, item):
    return asyncio.run(family_store.follow_up_still_pending(
        "u1", item, draft="小满周末游泳安排怎么样？",
    ))


@pytest.mark.parametrize("newer_count", [20, 55], ids=["twenty-later", "fifty-five-later"])
def test_earlier_explicit_correction_is_not_lost_to_message_limit(pending, newer_count):
    db, item = pending
    _session(db, "s1", -120)
    _said(db, "s1", CORRECTION, -80)  # After follow-up creation at -90.
    for index in range(newer_count):
        _said(db, "s1", f"另外聊一件无关的事 {index}。", -79 + index)
    recent = db.table("chat_messages").eq("session_id", "s1").order(
        "created_at", desc=True,
    ).limit(20).execute().data
    assert len(recent) == 20 and all(m["text"] != CORRECTION for m in recent)
    assert _still_pending(db, item) is False


@pytest.mark.parametrize("oldest_index", [2, 4], ids=["third-session", "fifth-session"])
def test_correction_in_older_session_is_not_lost_to_session_limit(pending, oldest_index):
    db, item = pending
    for index, created in enumerate((-120, -110, -80, -60, -40)):
        sid = f"s{index + 1}"
        _session(db, sid, created)
        if index == 4 - oldest_index:
            _said(db, sid, CORRECTION, -85 if index == 0 else created + 5)
        else:
            _said(db, sid, f"换到会话 {index + 1} 聊别的话题。", created + 5)
    correction_sid = f"s{5 - oldest_index}"
    assert correction_sid not in [
        s["id"] for s in db.table("chat_sessions").eq("user_id", "u1")
        .order("created_at", desc=True).limit(2).execute().data
    ]
    assert _still_pending(db, item) is False


def test_sibling_correction_does_not_cancel_this_child(pending):
    db, item = pending
    _session(db, "s1", -120)
    _said(db, "s1", "小乐不是游泳，是画画。", -80)
    assert _still_pending(db, item) is True


def test_recent_same_child_correction_is_seen_by_fixture(pending):
    db, item = pending
    _session(db, "s1", -120)
    _said(db, "s1", CORRECTION, -80)
    assert _still_pending(db, item) is False


def test_question_does_not_cancel_checkin(pending):
    db, item = pending
    _session(db, "s1", -120)
    _said(db, "s1", "小满不是游泳，是画画吗？", -80)
    assert _still_pending(db, item) is True


def test_other_account_correction_does_not_cancel_checkin(pending):
    db, item = pending
    _session(db, "own", -120)
    _session(db, "other", -70, user="u2")
    _said(db, "other", CORRECTION, -65, user="u2")
    assert _still_pending(db, item) is True


def test_newer_reversal_restores_original_checkin(pending):
    db, item = pending
    _session(db, "s1", -120)
    _said(db, "s1", CORRECTION, -80)
    _said(db, "s1", "小满不是画画，是游泳。", -70)
    assert _still_pending(db, item) is True


def test_explicit_resolution_still_blocks_checkin(pending):
    db, item = pending
    _session(db, "s1", -120)
    _said(db, "s1", "小满周末游泳已经好了。", -80)
    assert _still_pending(db, item) is False


@pytest.mark.parametrize("count,allowed", [(255, True), (256, True), (257, False), (500, False)])
def test_only_complete_reads_allow_an_unrelated_checkin(pending, count, allowed):
    db, item = pending
    _session(db, "s1", -120)
    for _ in range(count):
        _said(db, "s1", "其他安排。", -10)
    assert _still_pending(db, item) is allowed
    assert db.rows[0]["status"] == "dispatching"


def test_old_unrelated_history_does_not_use_dispatch_budget(pending):
    db, item = pending
    _session(db, "s1", -2000)
    for _ in range(300):
        _said(db, "s1", CORRECTION, -1900)
    assert _still_pending(db, item) is True
