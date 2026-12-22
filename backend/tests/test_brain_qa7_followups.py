"""Offline follow-up dispatch checks; no model, SMTP, notification, or database ports."""

import asyncio
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest

from backend import main, stores
from backend.nuri_core import family_store
from backend.tests.test_brain_core_v2 import MessageQuery


FIXED = datetime(2026, 12, 20, 8, 0, tzinfo=timezone.utc)


class FrozenDateTime(datetime):
    @classmethod
    def now(cls, tz=None):
        return FIXED.astimezone(tz) if tz else FIXED.replace(tzinfo=None)


@pytest.fixture(autouse=True)
def fake_clock(monkeypatch):
    monkeypatch.setattr(family_store, "datetime", FrozenDateTime)
    monkeypatch.setattr(family_store, "now", lambda: FIXED.isoformat())


def _time(minutes=0):
    return (FIXED + timedelta(minutes=minutes)).isoformat()


class Query:
    def __init__(self, rows):
        self.rows = rows
        self.filters = []
        self.maximum = None
        self.single = False
        self.order_by = []
        self.patch = None

    def select(self, *_): return self
    def eq(self, key, value): self.filters.append(lambda row: row.get(key) == value); return self
    def in_(self, key, values): self.filters.append(lambda row: row.get(key) in values); return self
    def gte(self, key, value): self.filters.append(lambda row: str(row.get(key) or "") >= str(value)); return self
    def lt(self, key, value): self.filters.append(lambda row: str(row.get(key)) < str(value)); return self
    def lte(self, key, value): self.filters.append(lambda row: str(row.get(key)) <= str(value)); return self
    def order(self, key, **options): self.order_by.append((key, options.get("desc", False))); return self
    def limit(self, count): self.maximum = count; return self
    def maybe_single(self): self.maximum = 1; self.single = True; return self
    def update(self, patch): self.patch = patch; return self
    def insert(self, values): self.rows.append(dict(values)); return self

    def execute(self):
        rows = [row for row in self.rows if all(f(row) for f in self.filters)]
        for key, descending in reversed(self.order_by):
            rows.sort(key=lambda row: str(row.get(key) or ""), reverse=descending)
        if self.maximum is not None:
            rows = rows[:self.maximum]
        if self.patch is not None:
            for row in rows:
                row.update(self.patch)
        data = [dict(row) for row in rows]
        return SimpleNamespace(data=(data[0] if data else None) if self.single else data)


class FakeDB:
    def __init__(self, *, two=False):
        self.rows = [{
            "id": "f1", "user_id": "u1", "child_id": "c1", "topic": "sleep",
            "note": "check in", "due_at": _time(-60), "created_at": _time(-90),
            "status": "pending", "updated_at": _time(-90),
        }]
        if two:
            self.rows.append({**self.rows[0], "id": "f2", "topic": "food", "due_at": _time(-30)})
        self.users = [{"id": "u1", "email": "parent@example.test", "nickname": "Parent", "daily_push": True}]
        self.settings = []
        self.sessions = []
        self.messages = []

    def table(self, name):
        if name == "chat_messages":
            return MessageQuery(self)
        return Query({"follow_ups": self.rows, "users": self.users,
                      "app_settings": self.settings, "chat_sessions": self.sessions}[name])


def test_claim_blocks_second_same_day_scheduler_even_with_another_due_item(monkeypatch):
    db = FakeDB(two=True)
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    first = asyncio.run(family_store.take_due_follow_up("u1"))
    second = asyncio.run(family_store.take_due_follow_up("u1"))
    assert first and first["id"] == "f1"
    assert second == {"_suppressed": True}
    assert [row["status"] for row in db.rows] == ["dispatching", "pending"]


@pytest.mark.parametrize("withdraw_at", ["draft", "last_context_read"])
def test_withdrawn_after_draft_releases_claim_without_smtp(monkeypatch, withdraw_at):
    db = FakeDB()
    monkeypatch.setattr(main, "_get_supabase", lambda: db)
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(main, "oai", object())
    monkeypatch.setattr(main.runtime, "DAILY_PUSH_ENABLED", True)
    monkeypatch.setattr(main, "SMTP_USER", "fake")
    monkeypatch.setattr(main, "SMTP_PASSWORD", "fake")
    monkeypatch.setattr(stores, "get_privacy", AsyncMock(return_value={"daily_push": True}))
    async def compose(*_):
        if withdraw_at == "draft":
            db.users[0]["daily_push"] = False
        return "draft"

    async def loading(_):
        db.users[0]["daily_push"] = False
        return []

    monkeypatch.setattr(family_store, "load_children", loading)
    monkeypatch.setattr(main.core_dialogue_reply, "compose_follow_up_message", compose)
    smtp = Mock()
    monkeypatch.setattr(main, "_send_email_smtp", smtp)
    result = asyncio.run(main.admin_trigger_daily_push(None))
    assert result["sent"] == 0
    assert db.rows[0]["status"] == "pending"
    smtp.assert_not_called()


def test_claimed_follow_up_recheck_stops_resolved_item(monkeypatch):
    db = FakeDB()
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    item = asyncio.run(family_store.take_due_follow_up("u1"))
    assert item
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=[]))
    assert asyncio.run(family_store.follow_up_still_pending("u1", item)) is True
    db.rows[0]["status"] = "done"
    assert asyncio.run(family_store.follow_up_still_pending("u1", item)) is False


@pytest.mark.parametrize("phrase", ["小满睡眠问题已经好了", "小满睡眠好了"])
def test_resolution_while_claimed_closes_the_original_row(monkeypatch, phrase):
    db = FakeDB()
    db.rows[0]["topic"] = "睡眠问题"
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    item = asyncio.run(family_store.take_due_follow_up("u1"))
    assert item["_claimed"]
    assert asyncio.run(family_store.close_resolved_follow_ups(
        "u1", phrase, [{"id": "c1", "nickname": "小满"}],
    )) == 1
    asyncio.run(family_store.release_follow_up_claim(item["id"], user_id="u1"))
    assert db.rows[0]["status"] == "done"


@pytest.mark.parametrize("phrase", ["睡眠环境好了", "睡眠还没好", "睡眠好了吗", "睡眠好了点但还是很难"])
def test_short_topic_is_not_an_unrelated_or_partial_resolution(phrase):
    assert not family_store.resolved_topic(phrase, "睡眠问题")


@pytest.mark.parametrize("minutes", [60, -60])
def test_new_date_or_changed_note_invalidates_claimed_draft(monkeypatch, minutes):
    db = FakeDB()
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=[]))
    item = asyncio.run(family_store.take_due_follow_up("u1"))
    monkeypatch.setattr(family_store, "follow_up_due_at", lambda *_: (_time(minutes), "stated"))
    asyncio.run(family_store.upsert_follow_ups(
        [{"child_id": "c1", "topic": "sleep", "note": "revised"}],
        user_id="u1", source_id=None, children=[{"id": "c1"}],
    ))
    assert len(db.rows) == 1
    assert not asyncio.run(family_store.follow_up_still_pending("u1", item))
    asyncio.run(family_store.release_follow_up_claim(item["id"], user_id="u1"))
    assert db.rows[0]["status"] == "pending"
    assert db.rows[0]["due_at"] == _time(minutes)
    assert db.rows[0]["note"] == "revised"


def test_closed_during_last_context_read_suppresses_claimed_draft(monkeypatch):
    db = FakeDB()
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    item = asyncio.run(family_store.take_due_follow_up("u1"))

    async def loading(_):
        db.rows[0]["status"] = "done"
        return []

    monkeypatch.setattr(family_store, "load_children", loading)
    assert not asyncio.run(family_store.follow_up_still_pending("u1", item))


@pytest.mark.parametrize("minutes, blocked", [(-1439, True), (-1441, False)])
def test_rolling_cap_is_user_scoped_and_expires(monkeypatch, minutes, blocked):
    db = FakeDB()
    db.rows.extend([
        {"id": "other", "user_id": "u2", "status": "asked", "asked_at": _time(-1)},
        {"id": "last", "user_id": "u1", "status": "asked", "asked_at": _time(minutes)},
    ])
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    assert bool(asyncio.run(family_store.take_due_follow_up("u1")).get("_suppressed")) == blocked


def test_completed_delivery_cannot_pick_another_due_topic(monkeypatch):
    db = FakeDB(two=True)
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    first = asyncio.run(family_store.take_due_follow_up("u1"))
    assert first and first["id"] == "f1"
    asyncio.run(family_store.mark_follow_up_asked("f1", user_id="u1", claimed=True))
    assert db.rows[0]["status"] == "asked"
    assert asyncio.run(family_store.take_due_follow_up("u1")) == {"_suppressed": True}
    assert db.rows[1]["status"] == "pending"


def test_ambiguous_smtp_failure_keeps_claim_to_prevent_duplicate(monkeypatch):
    db = FakeDB()
    monkeypatch.setattr(main, "_get_supabase", lambda: db)
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(main, "oai", object())
    monkeypatch.setattr(main.runtime, "DAILY_PUSH_ENABLED", True)
    monkeypatch.setattr(main, "SMTP_USER", "fake")
    monkeypatch.setattr(main, "SMTP_PASSWORD", "fake")
    monkeypatch.setattr(stores, "get_privacy", AsyncMock(return_value={"daily_push": True}))
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=[]))
    monkeypatch.setattr(main.core_dialogue_reply, "compose_follow_up_message", AsyncMock(return_value="draft"))
    smtp = Mock(side_effect=RuntimeError("synthetic send failure"))
    monkeypatch.setattr(main, "_send_email_smtp", smtp)
    result = asyncio.run(main.admin_trigger_daily_push(None))
    assert result["sent"] == 0
    assert result["failed"] == 1
    assert db.rows[0]["status"] == "dispatching"
    assert asyncio.run(family_store.take_due_follow_up("u1")) == {"_suppressed": True}


def test_successful_delivery_marks_once_and_second_run_does_not_advance(monkeypatch):
    db = FakeDB(two=True)
    monkeypatch.setattr(main, "_get_supabase", lambda: db)
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(main, "oai", object())
    monkeypatch.setattr(main.runtime, "DAILY_PUSH_ENABLED", True)
    monkeypatch.setattr(main, "SMTP_USER", "fake")
    monkeypatch.setattr(main, "SMTP_PASSWORD", "fake")
    monkeypatch.setattr(stores, "get_privacy", AsyncMock(return_value={"daily_push": True}))
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=[]))
    monkeypatch.setattr(main.core_dialogue_reply, "compose_follow_up_message", AsyncMock(return_value="draft"))
    smtp = Mock()
    monkeypatch.setattr(main, "_send_email_smtp", smtp)
    generic = Mock(side_effect=AssertionError("must not create a generic card on repeated dispatch"))
    monkeypatch.setattr(main, "_gen_feed_cards_sync", generic)
    assert asyncio.run(main.admin_trigger_daily_push(None))["sent"] == 1
    assert db.rows[0]["status"] == "asked"
    assert asyncio.run(main.admin_trigger_daily_push(None))["sent"] == 0
    assert db.rows[1]["status"] == "pending"
    smtp.assert_called_once()
    generic.assert_not_called()


def test_resolved_or_postponed_during_composition_is_not_sent(monkeypatch):
    for change in ("done", "postponed"):
        db = FakeDB()
        monkeypatch.setattr(main, "_get_supabase", lambda: db)
        monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
        monkeypatch.setattr(main, "oai", object())
        monkeypatch.setattr(main.runtime, "DAILY_PUSH_ENABLED", True)
        monkeypatch.setattr(main, "SMTP_USER", "fake")
        monkeypatch.setattr(main, "SMTP_PASSWORD", "fake")
        monkeypatch.setattr(stores, "get_privacy", AsyncMock(return_value={"daily_push": True}))
        monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=[]))

        async def compose(*_):
            if change == "done":
                db.rows[0]["status"] = "done"
            else:
                db.rows[0]["due_at"] = _time(60)
            return "draft"

        monkeypatch.setattr(main.core_dialogue_reply, "compose_follow_up_message", compose)
        smtp = Mock()
        monkeypatch.setattr(main, "_send_email_smtp", smtp)
        assert asyncio.run(main.admin_trigger_daily_push(None))["sent"] == 0
        assert db.rows[0]["status"] == ("done" if change == "done" else "pending")
        smtp.assert_not_called()
