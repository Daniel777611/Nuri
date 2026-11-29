from __future__ import annotations

import asyncio
import json
import re
from types import SimpleNamespace

from backend import main


class Query:
    def __init__(self, db, table):
        self.db, self.table = db, table
        self.filters, self.orders, self.limit_count = [], [], None

    def select(self, *_args): return self
    def eq(self, key, value): self.filters.append(lambda row: row.get(key) == value); return self
    def in_(self, key, values): self.filters.append(lambda row: row.get(key) in set(values)); return self
    def lt(self, key, value): self.filters.append(lambda row: str(row.get(key) or "") < str(value)); return self
    def or_(self, expression):
        match = re.fullmatch(r"created_at\.lt\.(.+),and\(created_at\.eq\.\1,id\.lt\.(.+)\)", expression)
        assert match, expression
        stamp, message_id = (json.loads(part) for part in match.groups())
        cursor_key = (main.core_temporal.parse_created_at(stamp), message_id)
        self.filters.append(lambda row: (main.core_temporal.parse_created_at(row.get("created_at")), row["id"]) < cursor_key)
        return self
    def order(self, key, desc=False): self.orders.append((key, desc)); return self
    def limit(self, count): self.limit_count = count; return self

    def execute(self):
        hits = [row for row in self.db.tables.get(self.table, []) if all(f(row) for f in self.filters)]
        for key, desc in reversed(self.orders):
            hits.sort(key=lambda row: str(row.get(key) or ""), reverse=desc)
        if self.limit_count is not None:
            hits = hits[: self.limit_count]
        return SimpleNamespace(data=[dict(row) for row in hits])


class Database:
    def __init__(self, count):
        self.tables = {
            "chat_sessions": [{"id": "s1", "user_id": "u1", "created_at": "2026-01-01T00:00:00Z"}],
            "chat_messages": [
                {
                    "id": f"m{i:03d}", "session_id": "s1", "role": "user" if i % 2 else "ai",
                    "text": f"message {i}", "created_at": f"2026-01-01T00:{i // 60:02d}:{i % 60:02d}Z",
                    "transition": None,
                }
                for i in range(count)
            ],
            "chat_message_feedback": [],
        }

    def table(self, name): return Query(self, name)


def _setup(monkeypatch, count, *, mock_recovery=True):
    db = Database(count)
    monkeypatch.setattr(main, "_require_chat_storage", lambda: db)
    monkeypatch.setattr(main, "_get_supabase", lambda: db)

    async def no_recovery(*_args, **_kwargs): return None
    if mock_recovery:
        monkeypatch.setattr(main, "_memory_recovery_message", no_recovery)
    return db


def test_first_page_is_the_newest_messages_in_reading_order(monkeypatch):
    _setup(monkeypatch, 30)
    page = asyncio.run(main.get_messages("s1", "u1", limit=10))
    assert [m["id"] for m in page["messages"]] == [f"m{i:03d}" for i in range(20, 30)]
    assert page["has_more"] is True


def test_older_pages_walk_back_to_the_start(monkeypatch):
    _setup(monkeypatch, 25)
    seen: list[str] = []
    before = None
    while True:
        page = asyncio.run(main.get_messages("s1", "u1", limit=10, before=before))
        seen = [m["id"] for m in page["messages"]] + seen
        if not page["has_more"]:
            break
        before = page["messages"][0]["created_at"]
    assert seen == [f"m{i:03d}" for i in range(25)]


def test_legacy_call_keeps_the_newest_rows_when_capped(monkeypatch):
    _setup(monkeypatch, 12)
    monkeypatch.setattr(main, "CHAT_HISTORY_MAX_ROWS", 5)
    history = asyncio.run(main.get_messages("s1", "u1"))
    assert isinstance(history, list)
    assert [m["id"] for m in history] == [f"m{i:03d}" for i in range(7, 12)]


def test_keyset_paging_crosses_equal_timestamps_and_hidden_claims(monkeypatch):
    db = _setup(monkeypatch, 9)
    for row in db.tables["chat_messages"]:
        row["created_at"] = "2026-01-01T00:00:00Z"
    for i in (5, 6, 7):
        db.tables["chat_messages"][i].update(role="ai", transition={"kind": main._GENERATION_CLAIM_KIND})

    first = asyncio.run(main.get_messages("s1", "u1", page_size=3))
    assert [row["id"] for row in first["messages"]] == ["m008"]
    second = asyncio.run(main.get_messages("s1", "u1", page_size=3, history_cursor=first["next_cursor"]))
    assert [row["id"] for row in second["messages"]] == ["m003", "m004"]
    third = asyncio.run(main.get_messages("s1", "u1", page_size=3, history_cursor=second["next_cursor"]))
    assert [row["id"] for row in third["messages"]] == ["m000", "m001", "m002"]
    assert third["next_cursor"] is None


def test_keyset_page_byte_limit_keeps_all_photos_on_following_pages(monkeypatch):
    db = _setup(monkeypatch, 3)
    monkeypatch.setattr(main, "CHAT_HISTORY_PAGE_BYTES", 600)
    for index, row in enumerate(db.tables["chat_messages"]):
        row["image_base64"] = "data:image/jpeg;base64," + "ABCD" * 48 + str(index)

    cursor = None
    actual = []
    for _ in db.tables["chat_messages"]:
        page = asyncio.run(main.get_messages("s1", "u1", page_size=40, history_cursor=cursor))
        assert len(page["messages"]) == 1
        actual = page["messages"] + actual
        cursor = page["next_cursor"]
    assert cursor is None
    assert [(row["id"], row["image_base64"]) for row in actual] == [
        (row["id"], row["image_base64"]) for row in db.tables["chat_messages"]
    ]


def test_partial_first_page_keeps_only_genuine_recovery_context(monkeypatch):
    db = _setup(monkeypatch, 3, mock_recovery=False)
    db.tables["chat_messages"][1]["role"] = "ai"
    db.tables["user_memories"] = [
        {
            "user_id": "u1", "category": "child_state", "key": "orphan", "value": "A saved family detail.",
            "source_type": "chat", "source_id": "missing", "status": "active",
            "updated_at": "2026-01-02T00:00:00Z",
        },
        {
            "user_id": "u1", "category": "child_state", "key": "survived", "value": "A surviving source.",
            "source_type": "chat", "source_id": "m000", "status": "active",
            "updated_at": "2026-01-02T00:00:00Z",
        },
    ]
    first = asyncio.run(main.get_messages("s1", "u1", page_size=1))
    assert [row["id"] for row in first["messages"][1:]] == ["m002"]
    assert first["messages"][0]["transition"]["kind"] == main.MEMORY_CONTEXT
    assert [item["text"] for item in first["messages"][0]["transition"]["items"]] == ["A saved family detail."]

    db.tables["chat_messages"][0]["role"] = "user"
    first_with_older_parent = asyncio.run(main.get_messages("s1", "u1", page_size=1))
    assert [row["id"] for row in first_with_older_parent["messages"]] == ["m002"]
