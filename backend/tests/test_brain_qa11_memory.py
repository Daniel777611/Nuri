"""Synthetic cross-session memory corrections; no model or database access."""

import asyncio

import pytest

from backend.nuri_core import family, family_store


HISTORY = [
    {"id": "old-turn", "role": "user", "text": "小满睡眠仍不好，小乐喜欢画画；我们喜欢一起唱歌。"},
    {"id": "old-answer", "role": "assistant", "text": "先观察。"},
]
CHILDREN = [{"id": "older", "nickname": "小满", "birth_date": "2024-01-01"},
            {"id": "younger", "nickname": "小乐", "birth_date": "2025-01-01"}]
INITIAL = [
    {"child_id": "older", "category": "child_state", "key": "sleep", "value": "旧睡眠情况", "updated_at": "t1"},
    {"child_id": "younger", "category": "child_state", "key": "drawing", "value": "喜欢画画", "updated_at": "t1"},
    {"child_id": None, "category": "preference", "key": "music", "value": "喜欢唱歌", "updated_at": "t1"},
]


@pytest.mark.parametrize("change", ["new_fact", "deleted"])
def test_other_session_change_blocks_only_conflicting_child_fact(monkeypatch, change):
    current = [dict(row) for row in INITIAL]
    writes = []
    reads = 0

    async def known(_uid):
        nonlocal reads
        reads += 1
        return [dict(row) for row in current]

    def extract(*_args):
        if change == "new_fact":
            current[0]["value"] = "新会话确认已睡好"
            current[0]["updated_at"] = "t2"
        else:
            current.pop(0)
        return {"memories": [
            {"category": "child_state", "key": "sleep", "value": "旧任务说仍夜醒",
             "child_evidence": "小满睡眠仍不好"},
            {"category": "child_state", "key": "drawing", "value": "喜欢画画",
             "child_evidence": "小乐喜欢画画"},
            {"category": "preference", "key": "music", "value": "喜欢唱歌"},
        ], "retire": [{"category": "child_state", "key": "sleep"}],
        "follow_ups": [{"topic": "睡眠", "note": "旧任务继续追问", "scope": "child",
                        "child_evidence": "小满睡眠仍不好"},
                       {"topic": "绘画", "note": "问小乐画画", "scope": "child",
                        "child_evidence": "小乐喜欢画画"}]}

    async def children(_uid): return [dict(row) for row in CHILDREN]
    async def source(*_): return True  # old turn remains newest in its own session
    async def retire(rows, **_): writes.extend(("retire", row["key"]) for row in rows)
    async def upsert(rows, *, child_id, **_):
        writes.extend((child_id, row["key"]) for row in rows)
    async def followups(rows, **_): writes.extend(("followup", row["topic"]) for row in rows)

    monkeypatch.setattr(family_store, "chat_source_current", source)
    monkeypatch.setattr(family_store, "load_children", children)
    monkeypatch.setattr(family_store, "load_memory_snapshot", known)
    monkeypatch.setattr(family_store, "extract_memories_sync", extract)
    monkeypatch.setattr(family_store, "retire_memories", retire)
    monkeypatch.setattr(family_store, "upsert_memories", upsert)
    monkeypatch.setattr(family_store, "upsert_follow_ups", followups)
    monkeypatch.setattr(family_store, "worth_extracting", lambda _history: True)
    asyncio.run(family.extract_and_upsert_memories(HISTORY, "parent", "old-session"))
    assert reads >= 2
    assert ("older", "sleep") not in writes
    assert ("retire", "sleep") not in writes
    assert ("followup", "睡眠") not in writes
    assert ("followup", "绘画") in writes
    assert ("younger", "drawing") in writes
    assert (None, "music") in writes


@pytest.mark.parametrize("change", ["other_key", "other_child_same_key"])
def test_unrelated_key_change_does_not_block_same_child_other_fact(monkeypatch, change):
    current = [dict(row) for row in INITIAL]
    writes = []

    async def known(_uid): return [dict(row) for row in current]
    def extract(*_):
        if change == "other_key":
            current[2]["value"] = "另一会话改了音乐偏好"
            current[2]["updated_at"] = "t2"
        else:
            current.append({"child_id": "younger", "category": "child_state", "key": "sleep",
                            "value": "小乐睡得好", "updated_at": "t2"})
        return {"memories": [{"category": "child_state", "key": "sleep", "value": "夜醒",
                              "child_evidence": "小满睡眠仍不好"}], "retire": [], "follow_ups": []}
    async def children(_uid): return [dict(row) for row in CHILDREN]
    async def source(*_): return True
    async def upsert(rows, *, child_id, **_): writes.append((child_id, rows[0]["key"]))
    async def noop(*_a, **_k): pass

    monkeypatch.setattr(family_store, "chat_source_current", source)
    monkeypatch.setattr(family_store, "load_children", children)
    monkeypatch.setattr(family_store, "load_memory_snapshot", known)
    monkeypatch.setattr(family_store, "extract_memories_sync", extract)
    monkeypatch.setattr(family_store, "upsert_memories", upsert)
    monkeypatch.setattr(family_store, "retire_memories", noop)
    monkeypatch.setattr(family_store, "upsert_follow_ups", noop)
    monkeypatch.setattr(family_store, "worth_extracting", lambda _history: True)
    asyncio.run(family.extract_and_upsert_memories(HISTORY, "parent", "old-session"))
    assert writes == [("older", "sleep")]


@pytest.mark.parametrize("stage", [1, 2])
@pytest.mark.parametrize("fault", ["exception", "unavailable", "null"])
def test_failed_snapshot_cannot_authorize_a_memory_write(monkeypatch, stage, fault):
    calls = []
    reads = 0

    class Query:
        def table(self, name):
            assert name == "user_memories"
            return self

        def select(self, *_): return self
        def eq(self, *_): return self
        def order(self, *_, **__): return self
        def limit(self, *_): return self

        def execute(self):
            if reads >= stage and fault == "exception":
                raise RuntimeError("synthetic failure")
            self.data = None if reads >= stage else []
            return self

    def db():
        nonlocal reads
        reads += 1
        return None if reads >= stage and fault == "unavailable" else Query()

    async def children(_uid): return CHILDREN
    async def source(*_): return True
    async def record(*_a, **_kw): calls.append("write")
    def extract(*_):
        calls.append("extract")
        return {"memories": [{"category": "preference", "key": "music", "value": "喜欢唱歌"}],
                "follow_ups": [{"scope": "family", "topic": "music"}]}

    monkeypatch.setattr(family_store.runtime, "get_supabase", db)
    monkeypatch.setattr(family_store, "chat_source_current", source)
    monkeypatch.setattr(family_store, "load_children", children)
    monkeypatch.setattr(family_store, "worth_extracting", lambda _: True)
    monkeypatch.setattr(family_store, "extract_memories_sync", extract)
    for name in ("upsert_memories", "retire_memories", "upsert_follow_ups"):
        monkeypatch.setattr(family_store, name, record)
    asyncio.run(family.extract_and_upsert_memories(HISTORY, "parent", "old-session"))
    assert calls == ([] if stage == 1 else ["extract"])
    # Optional read-only consumers may still degrade to an empty context.
    assert asyncio.run(family_store.load_known_memories("parent")) == []
