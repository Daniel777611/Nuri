"""Offline cross-worker voice receipt and roster-continuity checks."""

import asyncio
import hashlib
import time
from types import SimpleNamespace
from uuid import UUID

import pytest

from backend import alpha_realtime, alpha_voice_context, alpha_voice_transcript, family_plans
from backend.nuri_core import turn_receipt
from backend.tests.test_brain_qa18_scope import CHILDREN


UID = "synthetic-owner"
SESSION = "f01caa79-8c50-4c4b-bf50-22c4012c889f"
CALL = "rtc_synthetic_qa20"


class _Query:
    def __init__(self, db, table):
        self.db, self.table = db, table
        self.filters = []
        self.ids = None
        self.pending = None

    def insert(self, row):
        assert self.table == "alpha_voice_receipts"
        self.pending = dict(row)
        return self

    def select(self, _columns):
        return self

    def eq(self, field, value):
        self.filters.append((field, value))
        return self

    def in_(self, field, values):
        assert field == "id"
        self.ids = set(values)
        return self

    def limit(self, _value):
        return self

    def upsert(self, incoming, *, on_conflict, ignore_duplicates):
        assert self.table == "chat_messages"
        assert on_conflict == "id" and ignore_duplicates
        for row in incoming:
            self.db.messages.setdefault(row["id"], dict(row))
        return self

    def execute(self):
        if self.pending is not None:
            # A second write cannot replace the scope established at call start.
            key = self.pending["permit_digest"]
            self.db.receipts.setdefault(key, self.pending)
            return SimpleNamespace(data=[])
        values = (self.db.receipts.values() if self.table == "alpha_voice_receipts"
                  else self.db.messages.values())
        rows = [dict(row) for row in values if all(row.get(k) == v for k, v in self.filters)]
        if self.ids is not None:
            rows = [row for row in rows if row["id"] in self.ids]
        return SimpleNamespace(data=rows)


class _DB:
    def __init__(self):
        self.receipts = {}
        self.messages = {}

    def table(self, name):
        assert name in {"alpha_voice_receipts", "chat_messages"}
        return _Query(self, name)


def _transcript(text):
    return alpha_voice_transcript.Transcript(
        session_id=UUID(SESSION), call_id=CALL, expires=int(time.time()) + 1200,
        proof="a" * 64,
        entries=[{"item_id": "user_1", "role": "user", "text": text, "order": 0}],
    )


def _history_rows(db):
    return [
        {**row, "transition_kind": row["transition"]["kind"]}
        for row in sorted(db.messages.values(), key=lambda item: item["created_at"])
    ]


def _isolate_history(monkeypatch, db, summary):
    async def recent(_sb, _session):
        return _history_rows(db)

    async def load_summary(_session):
        return summary, 0

    async def no_standing(_uid, _children):
        return ""

    async def no_recall(_uid, _query, _children):
        return "", ""

    monkeypatch.setattr(alpha_voice_context, "_recent_text", recent)
    monkeypatch.setattr(alpha_voice_context.state_store, "load", load_summary)
    monkeypatch.setattr(alpha_voice_context.family_store, "voice_standing_context", no_standing)
    monkeypatch.setattr(alpha_voice_context, "_recall", no_recall)


@pytest.mark.parametrize("text", ["小满最近晚睡。", "不是夜醒，是晚睡。"])
def test_durable_receipt_allows_user_only_voice_turn_on_another_worker(monkeypatch, text):
    async def scenario():
        db = _DB()
        children = [{**CHILDREN[0], "birth_date": "2025-12-15"}]
        roster = family_plans.roster_stamp(UID, children)
        transcript = _transcript(text)
        proof, expires = transcript.proof, transcript.expires
        assert await alpha_realtime._shared_roster(db, SESSION, proof, expires, write=roster) is None
        assert db.receipts[hashlib.sha256(proof.encode()).hexdigest()]["roster_context"] == roster

        # A different process has no local cache, and the client sends no roster.
        monkeypatch.setattr(alpha_realtime, "_call_rosters", alpha_realtime.OrderedDict())
        recovered = alpha_realtime._call_roster(proof, expires)
        assert recovered is None
        recovered = await alpha_realtime._shared_roster(db, SESSION, proof, expires)
        assert recovered == roster
        public_rows = await alpha_voice_transcript.save(db, transcript, roster=recovered)
        assert public_rows[0]["transition"] == {"kind": "realtime_voice"}
        assert db.messages[public_rows[0]["id"]]["transition"][turn_receipt.OWNER_KEY]["metadata"]["roster_context"] == roster

        if text.startswith("不是"):
            db.messages["earlier-user"] = {
                "id": "earlier-user", "session_id": SESSION, "role": "user",
                "text": "小满夜醒严重。", "transition": {"kind": "chat"},
                "created_at": "2025-12-20T00:00:00+00:00",
            }

        _isolate_history(monkeypatch, db, "当前孩子的合成摘要")
        same = await alpha_voice_context._history_context(db, UID, SESSION, children)
        assert any("晚睡" in row["text"] for row in same["recent_chat"])
        if text.startswith("不是"):
            assert all("夜醒严重" not in row["text"] for row in same["recent_chat"])
            assert same["chat_summary"] == ""
        else:
            assert same["chat_summary"] == "当前孩子的合成摘要"

        # Identical nickname and birth date do not prove identical child identity.
        replacement = [{**children[0], "id": "new-child-id"}]
        assert family_plans.roster_stamp(UID, replacement) != roster
        changed = await alpha_voice_context._history_context(db, UID, SESSION, replacement)
        assert changed["recent_chat"] == []
        assert changed["chat_summary"] == ""

    asyncio.run(scenario())


def test_missing_or_wrong_scope_receipt_never_reuses_voice_context(monkeypatch):
    async def scenario():
        db = _DB()
        children = [{**CHILDREN[0], "birth_date": "2025-12-15"}]
        transcript = _transcript("旧孩子的合成对话")
        assert await alpha_realtime._shared_roster(db, SESSION, transcript.proof, transcript.expires) is None
        assert await alpha_realtime._shared_roster(db, "other-session", transcript.proof,
                                                   transcript.expires, write=family_plans.roster_stamp(UID, children)) is None
        assert await alpha_realtime._shared_roster(db, SESSION, transcript.proof, transcript.expires) is None
        await alpha_voice_transcript.save(db, transcript, roster=None)
        assert all(turn_receipt.OWNER_KEY not in row["transition"] for row in db.messages.values())

        _isolate_history(monkeypatch, db, "不能沿用的旧摘要")
        result = await alpha_voice_context._history_context(db, UID, SESSION, children)
        assert result["recent_chat"] == []
        assert result["chat_summary"] == ""

    asyncio.run(scenario())
