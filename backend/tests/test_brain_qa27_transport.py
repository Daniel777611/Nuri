"""Direct corrections over the real chat endpoints, with fake storage/providers."""
import asyncio
from unittest.mock import AsyncMock, Mock

import pytest
from fastapi.testclient import TestClient

from backend import main
from backend.nuri_core import family, family_store
from backend.tests.test_brain_qa2_failure import env
from backend.tests.test_brain_qa26_durable import _EXTRACT, _db
from backend.tests.test_standing_memory import _Query

CHILDREN = [{"id": "a", "nickname": "小葵"}, {"id": "b", "nickname": "大葵"}]
SESSION = "session-a"
TEXT = "小葵不是画画，是跳舞"


def _setup(monkeypatch):
    rows = _db(monkeypatch)
    for row in rows:
        row.update(source_type="chat", source_id=SESSION, key="routine/活动", value="画画")
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=CHILDREN))
    monkeypatch.setattr(family_store, "extract_memories_sync", Mock(return_value={}))
    return rows


def _apply(text=TEXT, message_id="turn-a", session=SESSION, source="chat"):
    history = [{"role": "user", "text": text, "id": message_id}, {"role": "ai", "text": "好。"}]
    asyncio.run(_EXTRACT(history, "parent-1", session, source))
    family_store.extract_memories_sync.assert_not_called()


@pytest.mark.parametrize("stream", [False, True])
@pytest.mark.parametrize("key,old,new", [
    ("routine/活动", "画画", "跳舞"), ("activity", "游泳", "唱歌"), ("課程", "彈琴", "畫畫"),
    ("routine/上课日", "周五", "周三"), ("weekday", "週六", "週日"),
])
def test_direct_change_survives_new_chat_with_empty_history(monkeypatch, env, stream, key, old, new):
    provider, _, _ = env
    provider.failure = None
    rows = _setup(monkeypatch)
    rows[0].update(key=key, value=old)
    before = [r.copy() for r in rows]
    monkeypatch.setattr(family, "extract_and_upsert_memories", _EXTRACT)
    url = "/api/chat/sessions/session-a/messages"
    body = {"text": f"小葵不是{old}，是{new}。", "client_message_id": "qa27-replay"}
    with TestClient(main.app) as client:
        result = client.post(url + ("/stream" if stream else ""), json=body)
        assert result.status_code == 200
        if stream:
            assert '"done"' in result.text
        assert client.post(url, json=body).json()["replayed"]
    family_store.extract_memories_sync.assert_not_called()
    family_store.upsert_follow_ups.assert_not_awaited()
    assert rows[1:] == before[1:]
    assert rows[0]["value"] == new and rows[0]["key"] == key
    family.clear_cache()
    fresh = asyncio.run(family_store.get_memory_context("parent-1", target_child_id="a"))
    assert new in fresh and old not in fresh


@pytest.mark.parametrize("text", [
    "不是画画，是跳舞", "小葵不是画画，是跳舞？", "小葵不是画画，是跳舞吗",
    "小葵不是画画，是跳舞吧", "小葵不是画画，是周二", "小葵不是画画，是吃药",
    "小葵不是画画，是大葵", "小葵不是画画，是没去", "小葵不是唱歌，是跳舞",
    "小葵不是画画，是不去", "小葵不是画画，是画画", "小葵不是画画，是跳舞的",
    "好", "谢谢", "[图片]",
])
def test_not_a_clear_activity_change(monkeypatch, text):
    rows = _setup(monkeypatch)
    before = [r.copy() for r in rows]
    _apply(text)
    assert rows == before


@pytest.mark.parametrize("delta", [
    {"status": "archived"}, {"source_id": "different"}, {"source_type": "task_reflection"},
    {"child_id": None}, {"category": "constraint"}, {"category": "preference"},
    {"value": "曾经学画画"}, {"key": "routine/tag:walking"}, {"key": "weekday"},
    {"id": None}, {"updated_at": None},
])
def test_never_insert_or_reactivate(monkeypatch, delta):
    rows = _setup(monkeypatch)
    rows[0].update(delta)
    before = [r.copy() for r in rows]
    _apply()
    assert rows == before


@pytest.mark.parametrize("reason", ["duplicate", "names", "ids", "stale", "changed", "missing", "later"])
def test_ambiguous_or_stale_target(monkeypatch, reason):
    rows = _setup(monkeypatch)
    if reason == "duplicate":
        rows.append(dict(rows[0], id="second", key="activity"))
    if reason in {"names", "ids"}:
        field = "nickname" if reason == "names" else "id"
        duplicate = [CHILDREN[0], {**CHILDREN[1], field: CHILDREN[0][field]}]
        monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=duplicate))
    if reason == "stale":
        monkeypatch.setattr(family_store, "chat_source_current", AsyncMock(side_effect=[True, False]))
    if reason == "changed":
        monkeypatch.setattr(family_store, "load_children", AsyncMock(side_effect=[CHILDREN, CHILDREN[1:]]))
    before = [r.copy() for r in rows]
    if reason == "later":
        update = _Query.update
        before[0].update(value="跑步", updated_at="2026-05-01T00:00:00Z")

        def race(query, values):
            rows[0].update(before[0])
            return update(query, values)

        monkeypatch.setattr(_Query, "update", race)
    _apply(message_id="" if reason == "missing" else "m1")
    assert rows == before


def test_second_correction_evicts_cached_fact(monkeypatch):
    rows = _setup(monkeypatch)
    cache = {("parent-1", "a"): object(), ("other", "a"): object()}
    monkeypatch.setattr(family, "_cache", cache)
    _apply()
    assert set(cache) == {("other", "a")}
    assert rows[0]["value"] == "跳舞"
    _apply("小葵不是跳舞，是画画", "m2")
    assert rows[0]["value"] == "画画"


@pytest.mark.parametrize("nickname", ["小葵", "小小葵", "Milo", "Alexandra"])
@pytest.mark.parametrize("language", ["zh", "en"])
def test_direct_edit_is_not_sensitive_to_name_length(monkeypatch, nickname, language):
    rows = _setup(monkeypatch)
    monkeypatch.setattr(family_store, "load_children", AsyncMock(
        return_value=[dict(CHILDREN[0], nickname=nickname), CHILDREN[1]]))
    if language == "en":
        rows[0].update(value="swimming", key="activity")
        _apply(nickname + " is not swimming but painting.")
        assert rows[0]["value"] == "painting"
    else:
        _apply(nickname + "不是画画，是跳舞。")
        assert rows[0]["value"] == "跳舞"


@pytest.mark.parametrize("text", [
    "小葵不是因为画画，是因为跳舞。", "小葵不是画画，是跳舞吗？", "朋友的孩子小葵不是画画，是跳舞",
    "小葵不是画画，是跳舞。大葵另说。", "小葵不是画画，是跳舞还是体操？",
])
def test_not_a_literal_edit_does_not_skip_the_normal_extractor(monkeypatch, text):
    rows = _setup(monkeypatch)
    before = [r.copy() for r in rows]
    monkeypatch.setattr(family_store, "upsert_follow_ups", AsyncMock())
    monkeypatch.setattr(family_store, "direct_edit_target", AsyncMock())
    asyncio.run(_EXTRACT([{"role": "user", "text": text, "id": "m1"}], "parent-1", SESSION))
    assert rows == before
    family_store.direct_edit_target.assert_not_awaited()
    family_store.extract_memories_sync.assert_called_once()


def test_ordinary_long_extraction_still_runs_without_an_existing_slot(monkeypatch):
    rows = _setup(monkeypatch)
    rows[0]["key"] = "something-else"
    text = "关于小葵，不是画画，是跳舞。"
    asyncio.run(_EXTRACT([{"role": "user", "text": text, "id": "m1"}], "parent-1", SESSION))
    family_store.extract_memories_sync.assert_called_once()
    assert rows[0]["value"] == "画画"
