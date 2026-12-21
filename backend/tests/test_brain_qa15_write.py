"""Synthetic write-side checks: uncertain child facts never become household facts."""

import asyncio

from backend.nuri_core import family, family_store


CHILDREN = [{"id": "older", "nickname": "小满"}, {"id": "younger", "nickname": "小乐"}]
TEXT = "小满最近夜醒，小乐最近挑食。我们偏好中文资料。"


def _run(monkeypatch, text, extracted, *, children=CHILDREN, known=()):
    writes = {"memory": [], "retire": [], "followup": []}

    async def load_children(_uid):
        return children

    async def load_known(_uid):
        return list(known)

    async def upsert(rows, *, child_id, **_kw):
        writes["memory"].append((child_id, rows))

    async def retire(rows, **_kw):
        writes["retire"].extend(rows)

    async def followups(rows, **_kw):
        writes["followup"].extend(rows)

    monkeypatch.setattr(family_store, "load_children", load_children)
    monkeypatch.setattr(family_store, "load_known_memories", load_known)
    monkeypatch.setattr(family_store, "worth_extracting", lambda _history: True)
    monkeypatch.setattr(family_store, "extract_memories_sync", lambda *_args: extracted)
    monkeypatch.setattr(family_store, "upsert_memories", upsert)
    monkeypatch.setattr(family_store, "retire_memories", retire)
    monkeypatch.setattr(family_store, "upsert_follow_ups", followups)
    monkeypatch.setattr(family_store, "is_explicit_resolution", lambda _text: False)
    asyncio.run(family.extract_and_upsert_memories([{"role": "user", "text": text}], "synthetic", "s1"))
    return writes


def test_unquoted_child_state_does_not_become_household_fact(monkeypatch):
    rows = {"memories": [
        {"category": "child_state", "key": "sleep", "value": "夜醒", "child_evidence": ""},
        {"category": "child_state", "key": "food", "value": "挑食", "child_evidence": "小满最近夜醒"},
        {"category": "child_state", "key": "food", "value": "小乐挑食", "child_evidence": "小满最近夜醒"},
        {"category": "child_state", "key": "sleep", "value": "夜醒", "child_evidence": "小满最近夜醒"},
        {"category": "preference", "key": "language", "value": "家长偏好中文资料", "child_evidence": ""},
    ], "retire": [], "follow_ups": []}
    writes = _run(monkeypatch, TEXT, rows)
    assert [child_id for child_id, _ in writes["memory"]] == ["older", None]
    assert [row["key"] for _, group in writes["memory"] for row in group] == ["sleep", "language"]


def test_ambiguous_child_constraint_and_fact_do_not_become_household(monkeypatch):
    rows = {"memories": [
        {"category": "constraint", "key": "allergy", "value": "孩子对花生过敏", "child_evidence": ""},
        {"category": "fact", "key": "hobby", "value": "喜欢画画", "child_evidence": ""},
        {"category": "preference", "key": "language", "value": "家长偏好中文资料", "child_evidence": ""},
    ], "retire": [], "follow_ups": []}
    writes = _run(monkeypatch, TEXT, rows)
    assert writes["memory"] == [(None, [{"category": "preference", "key": "language",
                                           "value": "家长偏好中文资料"}])]


def test_single_child_unquoted_state_is_bound_to_only_profile(monkeypatch):
    rows = {"memories": [{"category": "child_state", "key": "sleep", "value": "夜醒",
                          "child_evidence": ""}], "retire": [], "follow_ups": []}
    writes = _run(monkeypatch, "孩子最近夜醒", rows, children=[CHILDREN[0]])
    assert writes["memory"] == [("older", [{"category": "child_state", "key": "sleep",
                                              "value": "夜醒"}])]


def test_ambiguous_retire_and_followup_stay_closed_but_family_note_survives(monkeypatch):
    known = [{"category": "child_state", "key": "sleep", "value": "旧夜醒", "child_id": "older"},
             {"category": "child_state", "key": "sleep", "value": "旧夜醒", "child_id": "younger"}]
    rows = {"memories": [], "retire": [{"category": "child_state", "key": "sleep"}],
            "follow_ups": [
                {"topic": "睡眠", "note": "小满夜醒后再问", "scope": "child", "child_evidence": ""},
                {"topic": "睡眠", "note": "小满夜醒后再问", "scope": "family", "child_evidence": ""},
                {"topic": "资料", "note": "问家长是否仍需要中文资料", "scope": "family", "child_evidence": ""},
            ]}
    writes = _run(monkeypatch, TEXT, rows, known=known)
    assert writes["retire"] == []
    assert [row["topic"] for row in writes["followup"]] == ["资料"]
