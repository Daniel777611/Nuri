"""Synthetic roster changes for live-voice ordinary and standing memory."""

import asyncio
from types import SimpleNamespace

from backend import runtime
from backend.nuri_core import family_store


CHILDREN = [{"id": "child-a", "nickname": "小满"}, {"id": "child-b", "nickname": "小乐"}]


def test_voice_memory_rows_excludes_removed_and_ambiguous_child_facts():
    rows = [
        {"category": "child_state", "key": "sleep", "value": "小满最近夜醒", "child_id": "child-a"},
        {"category": "fact", "key": "hobby", "value": "小乐喜欢画画", "child_id": "child-b"},
        {"category": "child_state", "key": "wrong_owner", "value": "小乐挑食", "child_id": "child-a"},
        {"category": "constraint", "key": "allergy", "value": "旧孩子对花生过敏", "child_id": "removed"},
        {"category": "preference", "key": "language", "value": "家长偏好中文资料", "child_id": None},
        {"category": "constraint", "key": "approach", "value": "全家不使用训睡方法", "child_id": None},
        {"category": "child_state", "key": "food", "value": "孩子挑食", "child_id": None},
        {"category": "constraint", "key": "allergy", "value": "小乐对花生过敏", "child_id": None},
    ]
    before = [dict(row) for row in rows]
    scoped = family_store.voice_memory_rows(rows, CHILDREN)
    assert [row["key"] for row in scoped] == ["sleep", "hobby", "language", "approach"]
    assert scoped[0]["value"].startswith("孩子1：")
    assert scoped[1]["value"].startswith("孩子2：")
    assert scoped[2]["value"] == "家长偏好中文资料"
    assert rows == before


def test_voice_memory_rows_requires_stable_current_ids_and_keeps_family_scope():
    rows = [
        {"category": "child_state", "value": "旧孩子事实", "child_id": "removed"},
        {"category": "child_state", "value": "含糊的孩子事实", "child_id": None},
        {"category": "preference", "value": "家长希望用中文", "child_id": None},
        {"category": "constraint", "value": "小满不吃花生", "child_id": None},
        {"category": "fact", "value": "小满最近学会走路", "child_id": "child-a"},
    ]
    assert [row["value"] for row in family_store.voice_memory_rows(rows, [CHILDREN[0]])] == [
        "家长希望用中文", "小满最近学会走路",
    ]
    assert [row["value"] for row in family_store.voice_memory_rows(rows, [{"nickname": "小满"}])] == [
        "家长希望用中文",
    ]


class Query:
    def __init__(self, db):
        self.db = db
        self.filters = []
        self.max_rows = None

    def select(self, *_):
        return self

    def eq(self, key, value):
        self.filters.append(lambda row: row.get(key) == value)
        return self

    def is_(self, key, value):
        assert value == "null"
        self.filters.append(lambda row: row.get(key) is None)
        return self

    def in_(self, key, values):
        self.filters.append(lambda row: row.get(key) in values)
        return self

    def order(self, *_args, **_kw):
        return self

    def limit(self, value):
        self.max_rows = value
        return self

    def execute(self):
        self.db.reads.append(self.max_rows)
        assert self.max_rows and self.max_rows <= 40
        if self.db.fail:
            raise RuntimeError("synthetic storage failure")
        rows = [dict(row) for row in self.db.rows if all(check(row) for check in self.filters)]
        rows.sort(key=lambda row: row.get("updated_at") or "", reverse=True)
        return SimpleNamespace(data=rows[:self.max_rows])


class DB:
    def __init__(self, rows, *, fail=False):
        self.rows, self.fail, self.reads = rows, fail, []

    def table(self, name):
        assert name == "user_memories"
        return Query(self)


def test_voice_standing_context_filters_roster_and_labels_current_children(monkeypatch):
    rows = [
        {"user_id": "u1", "status": "active", "category": "constraint", "child_id": "removed",
         "value": "旧孩子不能吃花生", "updated_at": "2026-12-20T10:00:00Z"},
        {"user_id": "u1", "status": "active", "category": "constraint", "child_id": "child-a",
         "value": "小满对鸡蛋过敏", "updated_at": "2026-12-19T10:00:00Z"},
        {"user_id": "u1", "status": "active", "category": "constraint", "child_id": "child-b",
         "value": "小乐不做睡眠训练", "updated_at": "2026-12-18T10:00:00Z"},
        {"user_id": "u1", "status": "active", "category": "constraint", "child_id": None,
         "value": "全家不使用暴力方法", "updated_at": "2026-12-17T10:00:00Z"},
        {"user_id": "u1", "status": "archived", "category": "constraint", "child_id": "child-a",
         "value": "已撤回的限制", "updated_at": "2026-12-21T10:00:00Z"},
        {"user_id": "u2", "status": "active", "category": "constraint", "child_id": "child-a",
         "value": "别人的限制", "updated_at": "2026-12-21T10:00:00Z"},
    ]
    db = DB(rows)
    monkeypatch.setattr(runtime, "get_supabase", lambda: db)
    context = asyncio.run(family_store.voice_standing_context("u1", CHILDREN))
    assert "孩子1：" in context and "孩子2：" in context
    assert "鸡蛋过敏" in context and "睡眠训练" in context and "全家不使用暴力方法" in context
    assert "旧孩子" not in context and "已撤回" not in context and "别人的限制" not in context
    assert "child-a" not in context and "child-b" not in context
    assert len(db.reads) == 2


def test_voice_standing_context_fails_closed_without_storage_or_child_ids(monkeypatch):
    monkeypatch.setattr(runtime, "get_supabase", lambda: None)
    assert asyncio.run(family_store.voice_standing_context("u1", CHILDREN)) == ""
    db = DB([{"user_id": "u1", "status": "active", "category": "constraint",
              "child_id": "child-a", "value": "小满过敏"}])
    monkeypatch.setattr(runtime, "get_supabase", lambda: db)
    assert asyncio.run(family_store.voice_standing_context("u1", [{"nickname": "小满"}])) == ""
    db.fail = True
    assert asyncio.run(family_store.voice_standing_context("u1", CHILDREN)) == ""
