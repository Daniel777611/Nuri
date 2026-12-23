"""Synthetic Alpha memory regressions. No network, customer content or real model."""
import asyncio
from unittest.mock import AsyncMock

import pytest

from backend import runtime
from backend.nuri_core import family, family_store


@pytest.fixture(autouse=True)
def alpha(monkeypatch):
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    family.clear_cache()
    yield
    family.clear_cache()


@pytest.mark.parametrize("text", ["我要商品链接", "不要体罚", "宝宝总爱敲鼓", "她最近喜欢跳舞"])
def test_short_specific_signal(text):
    assert family_store.worth_extracting([{"role": "user", "text": text}])


@pytest.mark.parametrize("text", ["好", "知道了", "谢谢你", "ok", "[图片]"])
def test_no_new_fact(text):
    assert not family_store.worth_extracting([{"role": "user", "text": text}])


def test_link_preference_without_another_model_call(monkeypatch):
    write = AsyncMock()
    monkeypatch.setattr(family_store, "chat_source_current", AsyncMock(return_value=True))
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=[]))
    monkeypatch.setattr(family_store, "upsert_memories", write)
    monkeypatch.setattr(family_store, "extract_memories_sync", lambda *_: pytest.fail("unneeded model"))
    asyncio.run(family.extract_and_upsert_memories(
        [{"role": "user", "text": "我要商品链接", "id": "u"}], "acct", "sid"))
    write.assert_awaited_once()
    assert write.await_args.kwargs["child_id"] is None
    assert write.await_args.args[0][0]["category"] == "preference"


def _extract(monkeypatch, parent, items, kids=(), current=True):
    write = AsyncMock()
    monkeypatch.setattr(family_store, "load_children", AsyncMock(return_value=list(kids)))
    monkeypatch.setattr(family_store, "chat_source_current", AsyncMock(return_value=current))
    monkeypatch.setattr(family_store, "load_memory_snapshot", AsyncMock(return_value=[]))
    monkeypatch.setattr(family_store, "upsert_memories", write)
    monkeypatch.setattr(family_store, "upsert_follow_ups", AsyncMock())
    monkeypatch.setattr(family_store, "extract_memories_sync", lambda *_: {"memories": items})
    asyncio.run(family.extract_and_upsert_memories([
        {"role": "ai", "text": "可以玩球"},
        {"role": "user", "id": "turn", "text": parent},
    ], "owner", "chat"))
    return write.await_args_list


def proposal(value, proof, category="child_state"):
    return dict(category=category, value=value, key="play/interest", child_evidence="",
                confidence=.95, parent_evidence=proof)


def test_unassigned_is_not_a_household_fact_and_does_not_absorb_assistant(monkeypatch):
    parent = "我们坚持正面引导，宝宝最近喜欢画画。"
    writes = _extract(monkeypatch, parent, [
        proposal("喜欢画画", "宝宝最近喜欢画画"),
        proposal("喜欢玩球", "可以玩球"),
        proposal("坚持正面引导", "我们坚持正面引导", "preference"),
    ])
    assert [(c.kwargs.get("pending", False), c.args[0][0]["value"]) for c in writes] == [
        (True, "喜欢画画"), (False, "坚持正面引导")]
    assert writes[0].kwargs["source_id"] == "turn"


def test_known_child_and_deleted_source(monkeypatch):
    phrase = "宝宝最近喜欢画画"
    fact = proposal("喜欢画画", phrase)
    assert not _extract(monkeypatch, phrase, [fact], current=False)
    kids = [{"id": "a", "nickname": "Oak"}, {"id": "b", "nickname": "Sky"}]
    assert not _extract(monkeypatch, phrase, [fact], kids)
    calls = _extract(monkeypatch, phrase, [fact], kids[:1])
    assert calls[0].kwargs["child_id"] == "a"
    assert not calls[0].kwargs.get("pending")


@pytest.mark.parametrize("text", ["朋友家宝宝最近喜欢画画", "帖子说宝宝最近喜欢画画", "如果宝宝最近喜欢画画呢？"])
def test_do_not_assign_others(monkeypatch, text):
    assert not _extract(monkeypatch, text, [proposal("喜欢画画", "宝宝最近喜欢画画")])


def test_pending_is_idempotent_visible_to_owner_only_and_never_auto_bound(monkeypatch):
    from backend.tests.test_standing_memory import _DB, _Query

    class Query(_Query):
        def gte(self, key, cutoff):
            self.cutoff = cutoff
            return self

        def _rows(self):
            return [r for r in super()._rows() if r["updated_at"] >= getattr(self, "cutoff", "")]

        def insert(self, row):
            self.db["user_memories"].append(row)
            return self

    rows = []
    db = _DB(rows)
    monkeypatch.setattr(runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(db, "table", lambda name: Query(db.tables, name))
    observation = proposal("喜欢画画", "喜欢画画")
    for _ in range(2):
        asyncio.run(family_store.upsert_memories(
            [observation], user_id="parent", child_id=None, source_type="chat",
            source_id="message", pending=True))
    assert len(rows) == 1 and rows[0]["status"] == "pending_child"
    assert rows[0]["last_confirmed_at"] is None and rows[0]["child_id"] is None
    get = family_store.get_recalled_memory_context
    assert "喜欢画画" in asyncio.run(get("parent", include_unassigned=True))
    assert not asyncio.run(get("parent"))
    assert not asyncio.run(get("another", include_unassigned=True))
    assert not asyncio.run(get("parent", target_child_id="later", include_unassigned=True))
    rows[0]["updated_at"] = "2000-01-01T00:00:00Z"
    assert not asyncio.run(get("parent", include_unassigned=True))


def test_ranking_tracks_changed_query_and_roster():
    from backend.nuri_core.contracts import FamilyState
    from backend.nuri_core.ports import CorePorts
    read = AsyncMock(side_effect=lambda _, query, **kw: query)
    ports = CorePorts(memory_context=read)
    state = FamilyState(uid="parent", fingerprint="a")
    for query in ("散步", "绘本", "绘本"):
        row = asyncio.run(family.enrich(state, ports, query=query))
        assert row.memory_block == query
    assert read.await_count == 2
    assert read.await_args.kwargs["include_unassigned"]
    kid = FamilyState(uid="parent", fingerprint="b", child_profiles=[{"id": "a"}])
    asyncio.run(family.enrich(kid, ports, query="绘本"))
    assert not read.await_args.kwargs["include_unassigned"]


def test_extractor_never_uses_assistant_examples_as_parent_evidence(monkeypatch):
    from types import SimpleNamespace
    from unittest.mock import Mock

    response = SimpleNamespace(choices=[SimpleNamespace(message=SimpleNamespace(
        content='{"memories":[],"follow_ups":[],"retire":[]}'
    ))])
    create = Mock(return_value=response)
    fake = SimpleNamespace(chat=SimpleNamespace(completions=SimpleNamespace(create=create)))
    monkeypatch.setattr(family_store, "oai", fake)
    monkeypatch.setattr(family_store.llm_usage, "record", lambda *a, **kw: None)
    family_store.extract_memories_sync([
        {"role": "user", "text": "她最近喜欢画画"},
        {"role": "ai", "text": "可以试试海绵印章"},
    ])
    args = create.call_args.kwargs
    prompt = args["messages"][-1]["content"]
    assert "画画" in prompt and "印章" not in prompt
    props = args["response_format"]["json_schema"]["schema"]["properties"]
    for group in ("memories", "follow_ups"):
        assert "parent_evidence" in props[group]["items"]["required"]


def test_confirmation_boundary(monkeypatch):
    assert family_store.explicit_link_preference("别给我商品链接") is None
    assert family_store.explicit_link_preference("他要商品链接") is None
    assert family_store.explicit_link_preference("我要的是产品链接。")
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: False)
    assert not family_store.worth_extracting([{"role": "user", "text": "宝宝总爱画画"}])
