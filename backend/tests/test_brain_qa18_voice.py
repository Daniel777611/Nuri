"""Offline Alpha live voice checks. No microphone, model, user or network access."""
import asyncio
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from backend import alpha_voice_context as voice, family_plans
from backend.nuri_core import turn_receipt

UID = "qa-owner"
SESSION = "qa-session"
BEFORE = [{"id": "old-key", "nickname": "TestKid", "birth_date": "2024-01-01"}]
NOW = [{**BEFORE[0], "id": "new-key"}]


class ChatStore:
    """Simulate narrow REST projections and the single-ID out-of-window check."""
    def __init__(self, rows, mismatch=None):
        self.rows = rows
        self.mismatch = mismatch
        self.checks = 0

    def table(self, name):
        assert name == "chat_messages"
        self.filters = {}
        return self

    def select(self, columns, *, count=None, head=False):
        if columns == "id":
            assert count == "exact" and head
        self.columns = columns
        return self

    def eq(self, key, value):
        self.filters[key] = value
        return self

    def in_(self, key, values):
        assert key == "role" and values == ["user", "ai"]
        return self

    def order(self, key, *, desc):
        assert key in ("created_at", "id") and desc
        return self

    def limit(self, n):
        self.n = n
        return self

    def or_(self, expression):
        roster = f"{voice._RECEIPT}->>roster_context"
        stamp = family_plans.roster_stamp(UID, NOW)
        assert f'{roster}.neq."{stamp}"' in expression
        assert f'and({roster}.is.null,transition->>kind.eq.realtime_voice)' in expression
        assert f'and({roster}.is.null,role.eq.ai,{voice._RECEIPT}->>plan_context.neq."{stamp}")' in expression
        self.filters["or"] = expression
        return self

    def execute(self):
        assert self.filters["session_id"] == SESSION
        if self.columns == "id":
            assert self.n == 1 and "or" in self.filters
            self.checks += 1
            if self.mismatch == "legacy":
                return SimpleNamespace(data=[], count=1)
            if self.mismatch == "error":
                raise RuntimeError("offline")
            return SimpleNamespace(data=[], count=len(self.mismatch) if self.mismatch is not None else None)
        assert self.n == 17
        assert "transition" not in self.columns.split(",")
        assert "roster_context:" in self.columns and "plan_context:" in self.columns
        return SimpleNamespace(data=self.rows[-self.n:][::-1])


def context(monkeypatch, store, children=NOW, share=False):
    def use(module, field, value):
        monkeypatch.setattr(module, field, AsyncMock(return_value=value))

    use(voice.stores, "get_privacy", {"allow_history_training": True})
    use(voice.family_store, "load_profile", ({}, children))
    use(voice.family_store, "load_children", children)
    use(voice.family_store, "load_known_memories", [
        {"value": "REMOVED_MEMORY", "child_id": "old-key", "category": "fact"},
        {"value": "CURRENT_MEMORY", "child_id": "new-key", "category": "fact"},
        {"value": "HOUSEHOLD", "category": "preference"},
    ])
    use(voice.family_store, "voice_standing_context", "ACTIVE_CONSTRAINT")
    use(voice.state_store, "load", ("SUMMARY_MARKER", 22))
    receipt = {}
    result = asyncio.run(voice.load_context(store, UID, SESSION, AsyncMock(), share_profile=share, receipt=receipt))
    assert receipt == {"roster_context": family_plans.roster_stamp(UID, children)}
    for private in ("old-key", "new-key", "REMOVED_MEMORY", "family:", turn_receipt.OWNER_KEY):
        assert private not in result
    assert "ACTIVE_CONSTRAINT" in result
    return json.loads(result)


@pytest.mark.parametrize("share", [True, False])
@pytest.mark.parametrize("tied", [True, False])
@pytest.mark.parametrize("children", [NOW, []])
def test_replacement_even_with_same_name_and_birthday_or_removal(monkeypatch, share, tied, children):
    old = [
        {"role": "user", "id": "q", "text": "OLD_QUESTION"},
        {"role": "ai", "id": turn_receipt.ai_message_id(SESSION, "q"), "text": "OLD_ANSWER",
         "roster_context": family_plans.roster_stamp(UID, BEFORE)},
    ]
    if tied:
        old.reverse()
    store = ChatStore(old + [{"role": "user", "id": "new", "text": "CURRENT_QUESTION"}])
    out = context(monkeypatch, store, children, share)
    assert out["recent_chat"] == [{"speaker": "Caregiver", "text": "CURRENT_QUESTION"}]
    assert not out["chat_summary"]
    assert "HOUSEHOLD" in out["saved_memories"]
    assert ("CURRENT_MEMORY" in out["saved_memories"]) == bool(children)
    voice.state_store.load.assert_not_awaited()


@pytest.mark.parametrize("older", [[], [{"id": "prior"}], None, "error", "legacy"])
def test_long_session_probes_only_for_an_older_change_or_withholds_summary(monkeypatch, older):
    rows = [{"role": "ai", "id": str(i), "text": f"note {i}",
             "roster_context": family_plans.roster_stamp(UID, NOW)} for i in range(20)]
    store = ChatStore(rows, older)
    out = context(monkeypatch, store)
    assert store.checks == 1
    assert len(out["recent_chat"]) == 16 and out["recent_chat"][0]["text"] == "note 4"
    assert out["chat_summary"] == ("SUMMARY_MARKER" if older == [] else "")


@pytest.mark.parametrize("correction", ["不是午睡，是换衣服。", "I meant changing clothes."])
@pytest.mark.parametrize("follow_up", [True, False])
def test_immediate_correction_keeps_constraints_and_skips_stale_prose(monkeypatch, correction, follow_up):
    rows = [
        {"role": "user", "text": "OLD_CLAIM"},
        {"role": "ai", "text": "OLD_ASSUMPTION"},
        {"role": "user", "text": correction},
        {"role": "ai", "text": "OK"},
        {"role": "ai", "text": "INTERNAL", "transition_kind": "_nuri_generation_claim"},
    ]
    if follow_up:
        rows.append({"role": "user", "text": "What next?"})
    out = context(monkeypatch, ChatStore(rows))
    assert [r["text"] for r in out["recent_chat"]] == [correction, "OK"] + (["What next?"] if follow_up else [])
    assert not out["chat_summary"] and not out["saved_memories"]
    voice.family_store.load_known_memories.assert_not_awaited()
    voice.state_store.load.assert_not_awaited()


def test_legacy_plan_receipt_can_prove_a_change_without_roster_stamp(monkeypatch):
    rows = [{"role": "ai", "id": "old", "text": "OLD_PLAN",
             "plan_context": family_plans.roster_stamp(UID, BEFORE)}]
    out = context(monkeypatch, ChatStore(rows))
    assert out["recent_chat"] == [] and not out["chat_summary"]


@pytest.mark.parametrize("role", ["user", "ai"])
@pytest.mark.parametrize("prior", [None, BEFORE, NOW])
def test_voice_only_history_needs_a_matching_call_receipt_even_without_reply(monkeypatch, role, prior):
    stamp = family_plans.roster_stamp(UID, prior) if prior else None
    rows = [{"role": role, "id": "v", "text": "VOICE_ONLY",
             "transition_kind": "realtime_voice", "roster_context": stamp},
            {"role": "user", "id": "q", "text": "NEW_CHAT"}]
    out = context(monkeypatch, ChatStore(rows))
    assert out["recent_chat"][-1]["text"] == "NEW_CHAT"
    assert ("VOICE_ONLY" in str(out)) == (prior == NOW)
    assert bool(out["chat_summary"]) == (prior == NOW)
