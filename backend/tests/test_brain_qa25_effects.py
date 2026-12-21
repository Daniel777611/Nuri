"""A named child in one clause is not consent to bind a different clause."""
import asyncio
from unittest.mock import AsyncMock

import pytest

from backend import family_plans
from backend.nuri_core import family, family_store
from backend.tests.test_brain_core_v2 import _DB
from backend.tests.test_brain_qa9_corrections import CHILDREN, NOW, msg, target
from backend.tests.test_nuri_core import _async


@pytest.mark.parametrize("text", [
    "Milo没去。朋友的孩子需要一份安排。",
    "Milo没空，现在说另一个孩子的安排。",
    "Milo要出门，兩個孩子怎麼分工？",
    "Milo不去，我想问同事家孩子的安排。",
    "我朋友的孩子也叫Milo，他什么时候去？",
    "Milo stayed home. My friend's daughter needs a schedule.",
    "Milo is fine; what about the other child?",
    "Milo的同学周末要去吗？",
    "What about Milo's friend?",
])
@pytest.mark.parametrize("count", [1, 2])
def test_pivot_never_grants_plan_scope_to_the_mentioned_child(text, count):
    children = CHILDREN[:count]
    assert target(text, children=children).child is None
    assert target("他呢？", msg(text), children=children).child is None
    assert family_plans.source_stamp("test", children, [], text, "Milo的安排") == "unconfirmed"


@pytest.mark.parametrize("text", [
    "Milo和其他孩子一起玩吗？", "Can Milo play with other kids?",
    "我朋友的孩子没去。我家Milo怎么办？", "My friend's son stayed home. What about Milo?",
    "Milo和同学一起去。", "Milo想参加其他活动。",
    "Milo likes children's books. What should he read?",
])
def test_named_child_is_still_the_subject(text):
    assert target(text).child == CHILDREN[0]
    assert target("他呢？", msg(text)).child == CHILDREN[0]


@pytest.mark.parametrize("text,shared", [
    ("Milo和Luna两个孩子要一份作息表。", True),
    ("Give Milo and Luna a plan for both kids.", True),
    ("Milo和Luna先不管，给朋友的孩子做个方案。", False),
    ("Milo and Luna are going. My friend's daughter needs a plan.", False),
])
def test_named_group_plan_must_not_be_for_a_different_subject(text, shared):
    reply = "Milo和Luna的活动计划"
    stamp = family_plans.source_stamp("test", CHILDREN, [], text, reply)
    if shared:
        assert stamp.startswith("group:")
        assert family_plans._check_scope("test", stamp, CHILDREN[::-1], [reply]) == stamp
    else:
        assert stamp == "unconfirmed"


@pytest.mark.parametrize("text", [
    "Milo没去。朋友的孩子托婴适应已经好了。",
    "我同事家孩子托婴适应已经好了。Milo还在等。",
    "Milo的朋友托婴适应已经好了。",
    "Milo还没去，两个孩子托婴适应已经好了。",
])
@pytest.mark.parametrize("count", [1, 2])
def test_other_childs_resolution_does_not_close_own_followup(monkeypatch, text, count):
    db = _DB([{"id": "task", "user_id": "test", "child_id": "older",
               "topic": "托婴适应", "status": "pending"}])
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    closed = asyncio.run(family_store.close_resolved_follow_ups(
        "test", text, CHILDREN[:count], history=[msg(text, NOW)]))
    assert closed == 0 and db.rows[0]["status"] == "pending"


@pytest.mark.parametrize("text", [
    "Milo没去。朋友的孩子喜欢画画。",
    "朋友的孩子喜欢画画。Milo没去。",
    "我朋友的孩子Milo喜欢画画。",
    "Milo的同学喜欢画画。",
])
@pytest.mark.parametrize("count", [1, 2])
def test_mixed_turn_not_allowed_to_update_or_retire_a_single_child(monkeypatch, text, count):
    known = [{"child_id": "older", "category": "child_state", "key": "activity", "value": "喜欢看书"}]
    retire = [{"category": "child_state", "key": "activity"}]
    fact = {"category": "child_state", "key": "hobby", "value": "喜欢画画"}
    quoted = dict(fact, child_evidence=text)
    extracted = {"memories": [quoted, fact], "retire": retire,
                 "follow_ups": [{"scope": "child", "topic": "兴趣", "note": "问画画"}]}
    monkeypatch.setattr(family_store, "worth_extracting", lambda _: True)
    monkeypatch.setattr(family_store, "load_children", _async(CHILDREN[:count]))
    monkeypatch.setattr(family_store, "load_known_memories", _async(known))
    monkeypatch.setattr(family_store, "extract_memories_sync", lambda *_: extracted)
    writes = [AsyncMock() for _ in range(3)]
    for method, mock in zip(("upsert_memories", "retire_memories", "upsert_follow_ups"), writes):
        monkeypatch.setattr(family_store, method, mock)
    asyncio.run(family.extract_and_upsert_memories([msg(text)], "test", "chat"))
    assert not any(call.args[0] for mock in writes for call in mock.await_args_list)
    assert not family._memory_child_id(quoted, text, CHILDREN[:count])
    assert not family._scoped_retirements(retire, known, text, CHILDREN[:count])
