"""Synthetic Alpha /memories coverage for durable onboarding facts."""

from __future__ import annotations

import asyncio
import re
from types import SimpleNamespace

import pytest

from backend import main


class _Query:
    def __init__(self, db: "_DB", table: str):
        self.db = db
        self.table_name = table
        self.filters = []
        self.orders = []
        self.one = False

    def select(self, _columns):
        return self

    def eq(self, column, value):
        self.filters.append(lambda row: row.get(column) == value)
        return self

    def in_(self, column, values):
        self.filters.append(lambda row: row.get(column) in values)
        return self

    def order(self, column, desc=False):
        self.orders.append((column, desc))
        return self

    def limit(self, _count):
        return self

    def maybe_single(self):
        self.one = True
        return self

    def execute(self):
        source = self.db.tables[self.table_name]
        rows = list(source.values()) if isinstance(source, dict) else source
        found = [dict(row) for row in rows if all(check(row) for check in self.filters)]
        for column, descending in reversed(self.orders):
            found.sort(key=lambda row: str(row.get(column) or ""), reverse=descending)
        return SimpleNamespace(data=(found[0] if found else None) if self.one else found)


class _DB:
    def __init__(self):
        self.tables = {
            "users": {
                "u1": {"id": "u1", "nickname": "家长甲", "parent_role": "mom", "city": "甲城"},
                "u2": {"id": "u2", "nickname": "家长乙", "parent_role": "dad", "city": "乙城"},
            },
            "children": [
                {"id": "c1", "user_id": "u1", "nickname": "星星", "birth_date": "2025-03-04"},
                {"id": "c2", "user_id": "u1", "nickname": "月月", "birth_date": "2024-07-08"},
                {"id": "c3", "user_id": "u2", "nickname": "云云", "birth_date": "2023-09-10"},
            ],
            "user_memories": [],
        }

    def table(self, name):
        assert name in self.tables, f"Unexpected table: {name}"
        return _Query(self, name)


@pytest.fixture
def db(monkeypatch):
    database = _DB()
    monkeypatch.setattr(main, "_get_supabase", lambda: database)
    monkeypatch.setattr(main.runtime, "get_supabase", lambda: database)
    monkeypatch.setattr(main.runtime, "alpha_features_available", lambda: True)

    async def load_profile(uid, *, include_child_ids=False):
        parent = dict(database.tables["users"].get(uid) or {})
        children = [dict(row) for row in database.tables["children"] if row["user_id"] == uid]
        if not include_child_ids:
            for child in children:
                child.pop("id", None)
        return parent, children

    monkeypatch.setattr(main.core_family_store, "load_profile", load_profile)
    return database


def _list(uid: str) -> list[dict]:
    rows = asyncio.run(main.list_memories(uid))
    assert all("text" in row and "child_id" in row for row in rows)
    return rows


def _has(rows: list[dict], child_id: str | None, *parts: str) -> bool:
    return any(row["child_id"] == child_id and all(part in row["text"] for part in parts) for row in rows)


def _has_birth(rows: list[dict], child_id: str, year: int, month: int, day: int) -> bool:
    date = re.compile(rf"{year}\D*0?{month}\D*0?{day}(?!\d)")
    return any(row["child_id"] == child_id and date.search(row["text"]) for row in rows)


def test_existing_account_without_chat_memories_shows_parent_and_each_child(db):
    rows = _list("u1")
    assert _has(rows, None, "甲城")
    assert any(row["child_id"] is None and any(label in row["text"].lower() for label in ("妈妈", "母亲", "母親", "mom", "mother")) for row in rows)
    assert _has(rows, "c1", "星星") and _has_birth(rows, "c1", 2025, 3, 4)
    assert _has(rows, "c2", "月月") and _has_birth(rows, "c2", 2024, 7, 8)
    assert not _has(rows, "c3", "云云")


def test_profile_edits_and_child_deletion_leave_no_old_copy(db):
    before = _list("u1")
    assert _has(before, None, "甲城")
    assert _has(before, "c1", "星星") and _has_birth(before, "c1", 2025, 3, 4)

    db.tables["users"]["u1"]["city"] = "新城"
    db.tables["children"][0].update(nickname="新星", birth_date="2025-04-05")
    db.tables["children"] = [row for row in db.tables["children"] if row["id"] != "c2"]
    after = _list("u1")
    text = "\n".join(row["text"] for row in after)
    assert _has(after, None, "新城")
    assert _has(after, "c1", "新星") and _has_birth(after, "c1", 2025, 4, 5)
    assert all(row["child_id"] != "c2" for row in after)
    assert not any(old in text for old in ("甲城", "星星", "月月"))
    assert not _has_birth(after, "c1", 2025, 3, 4)
    assert not _has_birth(after, "c2", 2024, 7, 8)


def test_other_account_profile_and_memory_do_not_cross_over(db):
    db.tables["user_memories"] = [
        {"id": "m1", "user_id": "u1", "child_id": "c1", "category": "fact", "value": "只属甲户的事实", "status": "active", "updated_at": "2026-12-20"},
        {"id": "m2", "user_id": "u2", "child_id": "c3", "category": "fact", "value": "只属乙户的事实", "status": "active", "updated_at": "2026-12-21"},
    ]
    first, second = _list("u1"), _list("u2")
    assert _has(first, "c1", "只属甲户的事实")
    assert _has(second, "c3", "只属乙户的事实")
    assert _has(second, None, "乙城")
    assert _has(second, "c3", "云云") and _has_birth(second, "c3", 2023, 9, 10)
    assert not any("乙城" in row["text"] or "云云" in row["text"] or "只属乙户" in row["text"] or row["child_id"] == "c3" for row in first)
    assert not any("甲城" in row["text"] or "星星" in row["text"] or "只属甲户" in row["text"] or row["child_id"] in {"c1", "c2"} for row in second)


def test_unknown_parent_role_is_not_invented(db):
    db.tables["users"]["u1"]["parent_role"] = "unspecified"
    rows = _list("u1")
    assert _has(rows, None, "甲城")
    parent_text = "\n".join(row["text"].lower() for row in rows if row["child_id"] is None)
    assert not any(label in parent_text for label in ("妈妈", "爸爸", "母亲", "父亲", "mother", "father", "mom", "dad"))


def test_old_memory_rows_keep_text_and_child_id_and_archived_rows_stay_hidden(db):
    db.tables["user_memories"] = [
        {"id": "active", "user_id": "u1", "child_id": "c1", "category": "fact", "value": "喜欢画画", "status": "active", "updated_at": "2026-12-21"},
        {"id": "archived", "user_id": "u1", "child_id": "c1", "category": "fact", "value": "已更正的旧事实", "status": "archived", "updated_at": "2026-12-22"},
    ]
    rows = _list("u1")
    assert _has(rows, "c1", "喜欢画画")
    assert all("已更正的旧事实" not in row["text"] for row in rows)
