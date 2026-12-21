"""Longer-lived memory corrections with synthetic families and a filtering fake."""
import asyncio
from unittest.mock import AsyncMock

import pytest
from fastapi.testclient import TestClient

from backend import main
from backend.nuri_core import family, family_store, summary_facts
from backend.tests.test_brain_qa2_failure import env
from backend.tests.test_brain_qa15_write import _run
from backend.tests.test_standing_memory import _DB, _Query

_EXTRACT = family.extract_and_upsert_memories
KIDS = [{"id": "a", "nickname": "Milo"}, {"id": "b", "nickname": "Luna"}]
OLD, NEW = "接送太累", "周五上课"
TEXT = "Milo不是因为接送太累，是因为周五上课。"


def _proposal(value, quote="", confidence=0.6):
    return dict(category="child_state", key="reason", value=value,
                child_evidence=quote, confidence=confidence)


@pytest.mark.parametrize("count", [1, 2])
@pytest.mark.parametrize("text,old,new", [
    (TEXT, OLD, NEW),
    ("Milo並非因為接送太累，而是因為週五上課。", OLD, "週五上課"),
    ("Milo is not swimming but painting.", "swimming", "painting"),
    ("Milo: I meant painting, not swimming.", "swimming", "painting"),
])
def test_schedule_checks_topic_and_note_without_quote(monkeypatch, count, text, old, new):
    proposals = [dict(scope="child", topic=topic, note=note)
                 for topic, note in ((old, "update"), ("update", old), ("update", new))]
    writes = _run(monkeypatch, text, {"follow_ups": proposals}, children=KIDS[:count])
    assert [(r["child_id"], r["note"]) for r in writes["followup"]] == [("a", new)]


@pytest.mark.parametrize("reminder", [True, False])
def test_stale_recall_in_later_extraction_does_not_reopen_issue(monkeypatch, reminder):
    history = [{"role": "user", "text": TEXT},
               {"role": "ai", "text": "Milo不是因为周五上课，是因为接送太累。"},
               {"role": "user", "text": "Milo准备好明天的所有活动了吗？"}]
    upsert, follow = AsyncMock(), AsyncMock()
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=KIDS[:1]))
    monkeypatch.setattr(family_store, "load_known_memories", AsyncMock(return_value=[]))
    proposal = ({"follow_ups": [dict(scope="child", topic="安排", note=OLD)]}
                if reminder else {"memories": [_proposal(OLD)]})
    monkeypatch.setattr(family_store, "extract_memories_sync", lambda *_: proposal)
    monkeypatch.setattr(family_store, "upsert_memories", upsert)
    monkeypatch.setattr(family_store, "upsert_follow_ups", follow)
    asyncio.run(_EXTRACT(history, "tester", "s2"))
    upsert.assert_not_awaited()
    assert not any(call.args[0] for call in follow.await_args_list)


def _db(monkeypatch):
    rows = [dict(id=str(i), user_id=uid, child_id=child, status="active", category="child_state",
                 key="reason", value=OLD, confidence=0.95, source_id="old-session",
                 updated_at="2026-01-01T00:00:00Z", last_confirmed_at="2026-01-01T00:00:00Z")
            for i, (uid, child) in enumerate([("parent-1", "a"), ("parent-1", "b"), ("other", "a")])]
    db = _DB(rows)
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(family_store, "chat_source_current", AsyncMock(return_value=True))
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=KIDS))
    monkeypatch.setattr(family_store, "upsert_follow_ups", AsyncMock())
    return rows


@pytest.mark.parametrize("value,renew", [(OLD, True), (NEW, False)])
def test_weaker_guess_cannot_refresh_unconfirmed_prose(monkeypatch, value, renew):
    row = _db(monkeypatch)[0]
    before = row.copy()
    asyncio.run(family_store.upsert_memories([_proposal(value)], user_id="parent-1", child_id="a",
                                              source_type="chat", source_id="new-session"))
    assert row["value"] == OLD and row["confidence"] == 0.95
    assert (row["source_id"] == "new-session") == renew
    if not renew:
        assert row == before


@pytest.mark.parametrize("stream", [False, True])
@pytest.mark.parametrize("bad_first", [False, True])
def test_transport_reopen_without_history_or_cached_claims(env, monkeypatch, stream, bad_first):
    provider, _, _ = env
    provider.failure = None
    rows = _db(monkeypatch)
    others = [r.copy() for r in rows[1:]]
    monkeypatch.setattr(family, "extract_and_upsert_memories", _EXTRACT)
    calls = []

    def extract(*_):
        calls.append(1)
        values = [_proposal(NEW, TEXT), _proposal(OLD, TEXT, 0.99)]
        return {"memories": values[::-1] if bad_first else values}

    monkeypatch.setattr(family_store, "extract_memories_sync", extract)
    url = "/api/chat/sessions/session-a/messages"
    body = {"text": TEXT, "client_message_id": "qa26-synthetic-replay"}
    with TestClient(main.app) as client:
        response = client.post(url + ("/stream" if stream else ""), json=body)
        assert response.status_code == 200
        if stream:
            assert '"done"' in response.text
        assert client.post(url, json=body).json()["replayed"]
    assert calls == [1]
    assert rows[1:] == others
    assert rows[0]["value"] == NEW
    assert rows[0]["source_id"] == "session-a"
    family.clear_cache()
    # The new chat has none of the old session's messages to mask stale data.
    read = asyncio.run(family_store.get_memory_context("parent-1", target_child_id="a"))
    assert NEW in read and OLD not in read


@pytest.mark.parametrize("text,old,new", [
    ("Milo is not swimming but painting.", "swimming", "painting"),
    ("Milo is NOT morning BUT afternoon.", "morning", "afternoon"),
    ("Milo: I meant painting, not swimming.", "swimming", "painting"),
    ("Milo並非因為接送太累，而是因為週五上課。", OLD, "週五上課"),
    ("Milo不是周三，是周五。", "周三", "周五"),
])
@pytest.mark.parametrize("count", [1, 2])
def test_both_halves_of_named_statement(monkeypatch, text, old, new, count):
    proposals = [_proposal(value, text) for value in (old, new)]
    writes = _run(monkeypatch, text, {"memories": proposals}, children=KIDS[:count])
    assert [(child, row["value"]) for child, rows in writes["memory"]
            for row in rows] == [("a", new)]


@pytest.mark.parametrize("text", [
    "Milo不是因为接送太累，是因为周五上课？",
    "Milo不是因为接送太累，是因为周五上课。Luna也是。",
    "Luna不是因为接送太累，是因为周五上课。",
    "不是因为接送太累，是因为周五上课。",
    "朋友的孩子Milo不是因为接送太累，是因为周五上课。",
    "Milo不是因为接送太累，是因为没有上课。",
])
def test_no_confidence_override_from_unconfirmed_or_mixed_statements(text):
    assert summary_facts.named_replacement(text, KIDS, "a") is None


@pytest.mark.parametrize("category,previous,value", [
    ("constraint", OLD, NEW),
    ("child_state", "其他旧说法", NEW),
    ("child_state", OLD, "周五上课，另有新说法"),
])
def test_only_exact_non_constraint_correction_can_override_confidence(monkeypatch, category, previous, value):
    row = _db(monkeypatch)[0]
    row.update(category=category, value=previous)
    before = row.copy()
    asyncio.run(family_store.upsert_memories([dict(_proposal(value), category=category)],
                                              user_id="parent-1", child_id="a", source_type="chat",
                                              source_id="s2", replacement=(OLD, NEW)))
    assert row == before


@pytest.mark.parametrize("change", ["newer", "archived", "reassigned"])
def test_an_intervening_session_wins_after_the_final_select(monkeypatch, change):
    row = _db(monkeypatch)[0]
    update = _Query.update
    intervening = {"source_id": "other-session", "updated_at": "2026-02-01T00:00:00Z",
                   "value": "新会话事实"}
    if change == "archived":
        intervening = {"status": "archived"}
    elif change == "reassigned":
        intervening = {"child_id": "b"}
    before = row.copy()

    def race(query, values):
        row.update(intervening)
        return update(query, values)

    monkeypatch.setattr(_Query, "update", race)
    asyncio.run(family_store.upsert_memories([_proposal(NEW)], user_id="parent-1", child_id="a",
                                              source_type="chat", source_id="s2", replacement=(OLD, NEW)))
    assert row == {**before, **intervening}


@pytest.mark.parametrize("count", [1, 2])
def test_latest_explicit_reversal_wins_over_earlier_denial(monkeypatch, count):
    history = [{"role": "user", "text": TEXT},
               {"role": "ai", "text": "好的。"},
               {"role": "user", "text": "Milo不是因为周五上课，是因为接送太累。"}]
    upsert = AsyncMock()
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=KIDS[:count]))
    monkeypatch.setattr(family_store, "load_known_memories", AsyncMock(return_value=[]))
    proposal = {"memories": [_proposal(v, history[-1]["text"]) for v in (NEW, OLD)]}
    monkeypatch.setattr(family_store, "extract_memories_sync", lambda *_: proposal)
    monkeypatch.setattr(family_store, "upsert_memories", upsert)
    monkeypatch.setattr(family_store, "upsert_follow_ups", AsyncMock())
    asyncio.run(_EXTRACT(history, "tester", "s2"))
    upsert.assert_awaited_once()
    assert [r["value"] for r in upsert.await_args.args[0]] == [OLD]
