"""Offline QA8-I. Read votes through the real privacy resolver and a bounded table fake."""
import asyncio
from collections import Counter
from unittest.mock import AsyncMock

import pytest

from backend import main, memstore, runtime, stores
from backend.tests.test_chat_message_feedback import Database, Query


class ReviewQuery(Query):
    def select(self, fields):
        self.fields = fields
        return self

    def in_(self, key, values):
        self.db.batches.append((self.table, len(values)))
        return super().in_(key, values)

    def execute(self):
        self.db.reads[self.table] += 1
        assert self.operation == "select"
        if self.table == "app_settings" and self.db.storage_error:
            raise RuntimeError("synthetic read failure")
        result = super().execute()
        result.data = result.data[:1000]  # PostgREST page cap
        if self.fields != "*":
            result.data = [{k: row.get(k) for k in self.fields.split(",")} for row in result.data]
        return result


class ReviewDB(Database):
    def __init__(self):
        super().__init__()
        self.reads = Counter()
        self.batches = []
        self.storage_error = False
        self.tables["users"][0].update(allow_history_training=True, daily_push=False)
        self.tables["app_settings"] = []
        self.tables["chat_message_feedback"] = [dict(
            id="v1", user_id="u1", session_id="s1", source_user_message_id="q1",
            message_id="a1", rating="dislike", training_eligible=True,
            review_status="pending", updated_at=main._now(),
        )]

    def table(self, name):
        return ReviewQuery(self, name)


@pytest.fixture
def db(monkeypatch):
    fake = ReviewDB()
    monkeypatch.setattr(runtime, "get_supabase", lambda: fake)
    monkeypatch.setattr(memstore, "privacy", {"u1": {"allow_history_training": True}})
    return fake


def review(**kwargs):
    return asyncio.run(main.admin_chat_feedback(_=None, **kwargs))


def only_vote(report):
    assert report["totals"] == {"all": 1, "like": 0, "dislike": 1, "training_eligible": 0}
    row, = report["rows"]
    assert row["training_eligible"] is False
    assert row["prompt"] is None and row["response"] == ""


@pytest.mark.parametrize("case", ["withdrawn", "unknown", "malformed", "storage_error", "old_no",
                                  "not_bool", "rejected", "missing_account"])
def test_current_and_original_permission_both_required(db, case):
    vote = db.tables["chat_message_feedback"][0]
    if case in ("withdrawn", "malformed"):
        value = {"allow_history_training": False if case == "withdrawn" else "true"}
        db.tables["app_settings"].append({"key": stores.privacy_storage_key("u1"), "value": value})
    elif case == "unknown":
        db.tables["users"][0].pop("daily_push")
    elif case == "storage_error":
        db.storage_error = True
    elif case == "missing_account":
        db.tables["users"].clear()
    elif case == "rejected":
        vote["review_status"] = "rejected"
    else:
        vote["training_eligible"] = False if case == "old_no" else "true"
    only_vote(review())
    assert not db.reads["chat_messages"]


def test_saved_choice_wins_but_never_survives_withdrawal(db):
    db.tables["users"][0]["allow_history_training"] = False
    setting = {"key": stores.privacy_storage_key("u1"), "value": '{"allow_history_training":true}'}
    db.tables["app_settings"].append(setting)
    assert review()["rows"][0]["response"] == "answer"
    setting["value"] = {"allow_history_training": False}
    only_vote(review())


def test_never_apply_another_clients_consent(db, monkeypatch):
    selected = ReviewDB()
    selected.tables["users"][0]["allow_history_training"] = False
    monkeypatch.setattr(main, "_get_supabase", lambda: selected)
    only_vote(review())
    assert not db.reads and not selected.reads["chat_messages"]


@pytest.mark.parametrize("case", ["missing_prompt", "missing_answer", "missing_session", "no_source",
                                  "different_owner", "prompt_session", "answer_session", "prompt_role",
                                  "answer_role", "blank_prompt", "blank_answer", "pending", "reversed",
                                  "different_turn", "legacy_tie"])
def test_invalid_pairs_never_contribute_either_text(db, case):
    vote = db.tables["chat_message_feedback"][0]
    session = db.tables["chat_sessions"][0]
    prompt, answer = db.tables["chat_messages"]
    if case == "missing_prompt":
        db.tables["chat_messages"].remove(prompt)
    elif case == "missing_answer":
        db.tables["chat_messages"].remove(answer)
    elif case == "missing_session":
        db.tables["chat_sessions"].clear()
    elif case == "no_source":
        vote["source_user_message_id"] = None
    elif case == "different_owner":
        session["user_id"] = "another"
    elif case == "pending":
        answer["transition"] = {"kind": main._GENERATION_CLAIM_KIND}
    elif case == "different_turn":
        vote["message_id"] = answer["id"] = main._ai_message_id("s1", "another-question")
    elif case == "legacy_tie":
        answer["created_at"] = prompt["created_at"]
    elif case == "reversed":
        prompt["created_at"], answer["created_at"] = answer["created_at"], prompt["created_at"]
    elif case.startswith("blank"):
        (prompt if case == "blank_prompt" else answer)["text"] = "  "
    elif case.endswith("_session"):
        (prompt if case == "prompt_session" else answer)["session_id"] = "s2"
    else:
        (prompt if case == "prompt_role" else answer)["role"] = "ai" if case == "prompt_role" else "user"
    only_vote(review())


def test_mixed_accounts_are_isolated_and_privacy_work_is_bounded(db, monkeypatch):
    vote = db.tables["chat_message_feedback"][0]
    prompt, answer = db.tables["chat_messages"]
    for i in range(2, 105):
        uid, sid, q = f"u{i}", f"s{i}", f"q{i}"
        a = main._ai_message_id(sid, q)
        db.tables["users"].append({"id": uid})
        db.tables["chat_sessions"].append({"id": sid, "user_id": uid})
        # Equal timestamps are unambiguous only for a matching deterministic reply.
        db.tables["chat_messages"].extend([
            dict(prompt, id=q, session_id=sid, text=q),
            dict(answer, id=a, session_id=sid, text=a, created_at=prompt["created_at"]),
        ])
        db.tables["chat_message_feedback"].append(dict(
            vote, id=f"v{i}", user_id=uid, session_id=sid, source_user_message_id=q, message_id=a,
        ))
    calls = Counter()
    active = peak = 0

    async def privacy(uid, *, fail_closed):
        nonlocal active, peak
        assert fail_closed is True
        calls[uid] += 1
        active += 1
        peak = max(peak, active)
        await asyncio.sleep(0)
        active -= 1
        if uid == "u1":
            raise RuntimeError("unavailable")
        if uid == "u2":
            return {stores.PRIVACY_STORAGE_UNAVAILABLE: True, "allow_history_training": True}
        if uid == "u3":
            return {"allow_history_training": "true"}
        return {"allow_history_training": uid != "u4"}

    monkeypatch.setattr(stores, "get_privacy", privacy)
    report = review(limit=200)
    assert report["totals"] == {"all": 104, "like": 0, "dislike": 104, "training_eligible": 100}
    assert calls == Counter(f"u{i}" for i in range(1, 105))
    assert 1 < peak <= 8
    for i, row in enumerate(report["rows"], 1):
        assert row["training_eligible"] is (i > 4)
        assert row["prompt"] == (f"q{i}" if i > 4 else None)
        assert row["response"] == (main._ai_message_id(f"s{i}", f"q{i}") if i > 4 else "")
    assert db.reads == {"users": 2, "chat_sessions": 2, "chat_messages": 2, "chat_message_feedback": 1}


def test_long_session_batch_cap_counts_and_filter(db, monkeypatch):
    prompt, answer = db.tables["chat_messages"]
    vote = db.tables["chat_message_feedback"][0]
    messages = [{"id": f"older-{i}", "session_id": "s1", "role": "user"} for i in range(1100)]
    votes = []
    for i in range(600):
        q = f"q-{i}"
        a = main._ai_message_id("s1", q)
        messages.extend([dict(prompt, id=q), dict(answer, id=a)])
        votes.append(dict(vote, id=f"v-{i}", source_user_message_id=q, message_id=a,
                          rating="like" if i % 2 else "dislike", training_eligible=i != 599))
    db.tables.update(chat_messages=messages, chat_message_feedback=votes)
    privacy = AsyncMock(wraps=stores.get_privacy)
    monkeypatch.setattr(stores, "get_privacy", privacy)
    result = review(limit=2)
    assert result["totals"] == {"all": 600, "like": 300, "dislike": 300, "training_eligible": 599}
    assert len(result["rows"]) == 2
    assert all(row["prompt"] == "help" and row["response"] == "answer" for row in result["rows"])
    privacy.assert_awaited_once_with("u1", fail_closed=True)
    assert max(n for _, n in db.batches) <= 100
    assert db.reads["chat_messages"] <= 26
    assert review(rating="like", limit=1)["totals"] == {
        "all": 300, "like": 300, "dislike": 0, "training_eligible": 299,
    }
