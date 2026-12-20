"""Offline late-memory writes: a stale background extraction must fail closed."""

import asyncio
from types import SimpleNamespace

import pytest

from backend.nuri_core import family, family_store


HISTORY = [
    {"id": "m1", "role": "user", "text": "小满最近总是半夜醒来，我们想记录睡眠变化。"},
    {"id": "a1", "role": "assistant", "text": "我们先观察。"},
]
CHILD = {"id": "child-a", "nickname": "小满", "birth_date": "2024-01-01",
         "gender": "unknown", "allergies": [], "notes": ""}


class Query:
    def __init__(self, rows):
        self.rows = rows
        self.filters = []
        self.orders = []
        self.maximum = None

    def select(self, *_): return self
    def eq(self, key, value): self.filters.append((key, value)); return self
    def order(self, key, desc=False): self.orders.append((key, desc)); return self
    def limit(self, count): self.maximum = count; return self
    def execute(self):
        result = [row for row in self.rows if all(row.get(k) == v for k, v in self.filters)]
        for key, desc in reversed(self.orders):
            result.sort(key=lambda row: row.get(key) or "", reverse=desc)
        return SimpleNamespace(data=[dict(row) for row in result[:self.maximum]])


class FakeDB:
    def __init__(self):
        self.sessions = [{"id": "s1", "user_id": "parent"}]
        self.messages = [{"id": "m1", "session_id": "s1", "role": "user",
                          "created_at": "2026-12-20T10:00:00Z"}]

    def table(self, name):
        return Query({"chat_sessions": self.sessions, "chat_messages": self.messages}[name])


@pytest.mark.parametrize("change", ["cleared", "wrong_owner", "new_correction", "changed_child", "forget", "tie"])
def test_late_extraction_cannot_write_after_source_changes(monkeypatch, change):
    db = FakeDB()
    child = dict(CHILD)
    writes = []
    child_reads = []

    async def children(_):
        child_reads.append(1)
        return [dict(child)]

    def extract(*_args):
        if change == "cleared":
            db.sessions.clear()
        elif change == "wrong_owner":
            db.sessions[0]["user_id"] = "other"
        elif change == "new_correction":
            db.messages.append({"id": "m2", "session_id": "s1", "role": "user",
                                "created_at": "2026-12-20T10:01:00Z"})
        elif change == "tie":
            db.messages.append({**db.messages[0], "id": "m2"})
        elif change == "changed_child":
            child["birth_date"] = "2025-01-01"
        elif change == "forget":
            # A single memory was forgotten locally; the session itself survives.
            family.invalidate("parent")
        return {"memories": [{"category": "child_state", "key": "sleep", "value": "夜醒",
                              "child_evidence": "小满最近总是半夜醒来"}],
                "retire": [{"category": "child_state", "key": "sleep"}],
                "follow_ups": [{"topic": "睡眠", "note": "再问睡眠", "scope": "child",
                                "child_evidence": "小满最近总是半夜醒来"}]}

    async def known(_): return [{"category": "child_state", "key": "sleep",
                                 "value": "旧说法", "child_id": "child-a"}]
    async def retire(*_a, **_k): writes.append("retire")
    async def upsert(*_a, **_k): writes.append("memory")
    async def followup(*_a, **_k): writes.append("followup")

    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(family_store, "load_children", children)
    monkeypatch.setattr(family_store, "load_memory_snapshot", known)
    monkeypatch.setattr(family_store, "extract_memories_sync", extract)
    monkeypatch.setattr(family_store, "retire_memories", retire)
    monkeypatch.setattr(family_store, "upsert_memories", upsert)
    monkeypatch.setattr(family_store, "upsert_follow_ups", followup)
    monkeypatch.setattr(family_store, "worth_extracting", lambda _history: True)
    asyncio.run(family.extract_and_upsert_memories(HISTORY, "parent", "s1"))
    assert writes == []


def test_stale_after_retirement_skips_upsert_and_invalidates_cached_memory(monkeypatch):
    db = FakeDB()
    writes = []
    monkeypatch.setattr(family, "_cache", {("parent", ""): object()})
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)

    async def children(_): return [dict(CHILD)]
    async def known(_): return [{"category": "fact", "key": "place", "value": "old", "child_id": None}]

    async def retire(*_args, **_kwargs):
        writes.append("retired")
        db.sessions.clear()
        return 1

    async def upsert(*_args, **_kwargs):
        writes.append("new")

    monkeypatch.setattr(family_store, "load_children", children)
    monkeypatch.setattr(family_store, "load_memory_snapshot", known)
    monkeypatch.setattr(family_store, "retire_memories", retire)
    monkeypatch.setattr(family_store, "upsert_memories", upsert)
    monkeypatch.setattr(family_store, "worth_extracting", lambda _history: True)
    monkeypatch.setattr(family_store, "extract_memories_sync", lambda *_: {
        "retire": [{"category": "fact", "key": "place"}],
        "memories": [{"category": "fact", "key": "place", "value": "new"}],
    })
    asyncio.run(family.extract_and_upsert_memories(HISTORY, "parent", "s1"))
    assert writes == ["retired"]
    assert ("parent", "") not in family._cache


def test_unchanged_source_still_writes_without_using_training_consent(monkeypatch):
    db = FakeDB()
    writes = []
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(family_store, "load_children", lambda _uid: _children())
    async def _children(): return [dict(CHILD)]
    async def known(_): return []
    def extract(*_):
        return {"memories": [{"category": "fact", "key": "preference", "value": "喜欢歌谣"}],
                "retire": [], "follow_ups": []}
    async def upsert(*_a, **_k): writes.append("memory")
    async def followup(*_a, **_k): writes.append("followup")
    monkeypatch.setattr(family_store, "load_memory_snapshot", known)
    monkeypatch.setattr(family_store, "extract_memories_sync", extract)
    monkeypatch.setattr(family_store, "upsert_memories", upsert)
    monkeypatch.setattr(family_store, "upsert_follow_ups", followup)
    monkeypatch.setattr(family_store, "worth_extracting", lambda _history: True)
    asyncio.run(family.extract_and_upsert_memories(HISTORY, "parent", "s1"))
    assert writes == ["memory", "followup"]


def test_missing_source_at_start_does_not_even_call_extractor(monkeypatch):
    db = FakeDB()
    db.sessions.clear()
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(family_store, "worth_extracting", lambda _history: True)
    monkeypatch.setattr(family_store, "extract_memories_sync", lambda *_: pytest.fail("stale task used model"))
    asyncio.run(family.extract_and_upsert_memories(HISTORY, "parent", "s1"))


def test_source_guard_fails_closed_on_storage_error(monkeypatch):
    class BrokenDB:
        def table(self, _name): raise RuntimeError("synthetic failure")

    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: BrokenDB())
    assert asyncio.run(family_store.chat_source_current("s1", "parent", "m1")) is False
