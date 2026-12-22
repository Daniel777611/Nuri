"""Exercise the actual daily check-in route using only in-memory ports."""
import asyncio
from unittest.mock import AsyncMock, Mock

import pytest

from backend import main, stores
from backend.nuri_core import family_store
from backend.tests.test_brain_qa7_followups import FakeDB, FrozenDateTime, _time


@pytest.fixture
def delivery(monkeypatch):
    db = FakeDB()
    db.rows[0].update(topic="本周安排", note="询问进展")
    db.sessions = [
        {"id": "s1", "user_id": "u1", "created_at": _time(-150)},
        {"id": "s2", "user_id": "u1", "created_at": _time(-110)},
        {"id": "other", "user_id": "u2", "created_at": _time(-105)},
    ]
    children = [{"id": "c1", "nickname": "Milo"}, {"id": "c2", "nickname": "Mila"}]
    monkeypatch.setattr(family_store, "datetime", FrozenDateTime)
    monkeypatch.setattr(family_store, "now", lambda: _time())
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=children))
    monkeypatch.setattr(main, "_get_supabase", lambda: db)
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(main, "oai", object())
    monkeypatch.setattr(main.runtime, "DAILY_PUSH_ENABLED", True)
    monkeypatch.setattr(main, "SMTP_USER", "unused")
    monkeypatch.setattr(main, "SMTP_PASSWORD", "unused")
    monkeypatch.setattr(stores, "get_privacy", AsyncMock(return_value={"daily_push": True}))
    smtp = Mock()
    monkeypatch.setattr(main, "_send_email_smtp", smtp)
    generic = Mock(side_effect=AssertionError("no generic fallback for a stale follow-up"))
    monkeypatch.setattr(main, "_gen_feed_cards_sync", generic)

    def send(draft, messages, expected):
        async def compose(_nickname, item):
            assert item["_claimed"]
            db.messages.extend(messages)
            return draft

        compose_mock = AsyncMock(side_effect=compose)
        monkeypatch.setattr(main.core_dialogue_reply, "compose_follow_up_message", compose_mock)
        result = asyncio.run(main.admin_trigger_daily_push(None))
        compose_mock.assert_awaited_once()
        generic.assert_not_called()
        assert result["failed"] == 0
        assert result["sent"] == int(expected)
        assert db.rows[0]["status"] == ("asked" if expected else "pending")
        if expected:
            smtp.assert_called_once_with("parent@example.test", "NURI 想问问你", draft)
        else:
            smtp.assert_not_called()

    return db, send


def _turn(text, *, at=-10, sid="s1", role="user"):
    return {"session_id": sid, "text": text, "created_at": _time(at), "role": role}


@pytest.mark.parametrize("text,draft,allowed", [
    ("Milo不是游泳，是画画。", "游泳课怎么样了？", False),
    ("Milo不是游泳，是画画。", "画画课怎么样了？", True),
    ("Milo is not swimming but painting.", "How was swimming?", False),
    ("Milo不是因为接送太累，是因为上课。", "接送太累的问题缓解了吗？", False),
    ("Milo不是周三，是周日。", "周三安排得怎么样？", False),
    ("Mila不是周三，是周日。", "周三安排得怎么样？", True),
    ("Milo不是周三，是周日吗？", "周三安排得怎么样？", True),
])
def test_draft_itself_checked_even_if_queue_has_no_detail(delivery, text, draft, allowed):
    _, send = delivery
    send(draft, [_turn(text)], allowed)


@pytest.mark.parametrize("sid,role,at,allowed", [
    ("s1", "user", -1, False),
    ("s1", "assistant", -1, True),
    ("s1", "user", -91, True),
    ("other", "user", -1, True),
])
def test_note_checked_after_composition_but_only_for_owner(delivery, sid, role, at, allowed):
    db, send = delivery
    db.rows[0]["note"] = "周三安排"
    send("最近怎么样？", [_turn("Milo不是周三，是周日。", sid=sid, role=role, at=at)], allowed)


@pytest.mark.parametrize("first,second", [("s1", "s2"), ("s2", "s1")])
@pytest.mark.parametrize("last_child,allowed", [("Milo", True), ("Mila", False)])
def test_only_newer_same_child_reversal_can_restore_draft(delivery, first, second, last_child, allowed):
    db, send = delivery
    db.rows[0]["topic"] = "游泳安排"
    send("最近怎么样？", [
        _turn(f"{last_child}不是画画，是游泳。", at=-5, sid=second),
        _turn("Milo不是游泳，是画画。", at=-30, sid=first),
    ], allowed)


@pytest.mark.parametrize("sid,other", [("s1", "s2"), ("s2", "s1")])
def test_conflicting_simultaneous_updates_do_not_guess_by_session_order(delivery, sid, other):
    _, send = delivery
    send("游泳课怎么样？", [
        _turn("Milo不是游泳，是画画。", sid=sid),
        _turn("Milo不是画画，是游泳。", sid=other),
    ], False)


@pytest.mark.parametrize("child,allowed", [("Milo", False), ("Mila", True)])
def test_later_chatter_cannot_displace_correction_from_dispatch_window(delivery, child, allowed):
    _, send = delivery
    send("游泳课怎么样？", [
        _turn(f"{child}不是游泳，是画画。", at=-30),
        *[_turn("测试。" * 600, at=-20 + i) for i in range(10)],
    ], allowed)


def test_oversized_single_turn_suppresses_rather_than_guessing_from_suffix(delivery):
    _, send = delivery
    send("游泳课怎么样？", [_turn("Milo不是游泳，是画画。" + "测试。" * 5500)], False)
