"""Synthetic subject changes across plan receipts, memory and follow-ups."""
import asyncio
from unittest.mock import AsyncMock

import pytest

from backend import family_plans
from backend.nuri_core import family, family_store
from backend.tests.test_brain_core_v2 import _DB
from backend.tests.test_brain_qa9_corrections import CHILDREN, NOW, context, msg, target
from backend.tests.test_nuri_core import _async


@pytest.mark.parametrize("pivot", [
    "她們兩個呢？", "兩個寶寶呢？", "俩孩子一起去。", "他们俩呢？",
    "What about both kids?", "Can they go together?", "My friend's child is going.",
    "我同事家的孩子也会去。", "朋友的宝宝也想去。", "孩子周末呢？", "My child?",
])
def test_unidentified_subject_breaks_single_child_plan_chain(pivot):
    history = [msg("Milo参加。"), msg(pivot, NOW)]
    assert target(pivot, history[0]).child is None
    assert target("他呢？", *history).child is None
    assert family_plans.source_stamp("test", CHILDREN, history, pivot, "Milo的安排") == "unconfirmed"
    assert target("那Luna呢？", *history).child == CHILDREN[1]


@pytest.mark.parametrize("query", [
    "他有其他办法吗？", "这个孩子还去吗？", "Can she go too?", "Milo还有别的安排吗？",
    "她能和其他孩子一起玩吗？", "Can she play with other kids?", "Can he join them?",
])
def test_specific_continuations_still_work(query):
    assert target(query, msg("Milo已经报名。")).child == CHILDREN[0]
    assert target("他呢？", msg("Milo已经报名。"), msg(query)).child == CHILDREN[0]


@pytest.mark.parametrize("query", ["吉他课呢？", "其他活动呢？", "还有其他建议吗？"])
def test_word_fragments_are_not_pronouns(query):
    assert target(query, msg("Milo参加。")).child is None


def test_outside_child_cannot_close_only_registered_childs_followup():
    row = {"id": "goal", "child_id": "older", "topic": "托婴适应"}
    resolve = family_store._resolved_follow_up_ids
    assert resolve("Milo的托婴适应已经好了", CHILDREN[:1], [row]) == {"goal"}
    assert not resolve("朋友的孩子托婴适应已经好了", CHILDREN[:1], [row])


@pytest.mark.parametrize("prior", ["朋友的孩子", "两个孩子", "Milo"])
@pytest.mark.parametrize("owner", ["他的", "", "Milo的", "我家孩子的"])
def test_resolution_after_subject_change_needs_a_confirmed_child(monkeypatch, prior, owner):
    db = _DB([{"id": "goal", "user_id": "test", "child_id": "older",
               "topic": "托婴适应", "status": "pending"}])
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    text = owner + "托婴适应已经好了"
    turns = [msg(prior + "开始托婴了。"), msg(text, NOW)]
    confirmed = prior == "Milo" or owner in ("Milo的", "我家孩子的")
    closed = asyncio.run(family_store.close_resolved_follow_ups("test", text, CHILDREN[:1], history=turns))
    assert closed == int(confirmed)
    assert db.rows[0]["status"] == ("done" if confirmed else "pending")
    assert bool(target(text, turns[0], children=CHILDREN[:1]).child) == confirmed


@pytest.mark.parametrize("query", ["朋友的孩子不肯去托婴。", "两个孩子不肯去托婴。"])
def test_single_profile_is_not_the_default_for_group_or_outside_child(query):
    history = [msg("Milo参加。"), msg(query, NOW)]
    state = context(history, CHILDREN[:1])
    assert not state.family.child_profiles and not state.family.memory_block and not state.state


@pytest.mark.parametrize("query,expected", [
    ("他还是不肯去托婴。", True), ("我朋友的孩子不肯去托婴。", False),
    ("两个孩子都不肯去托婴。", False),
])
def test_no_inferred_single_child_writes_on_subject_change(monkeypatch, query, expected):
    extracted = {"memories": [{"category": "child_state", "key": "托婴", "value": "不肯去托婴"}],
                 "follow_ups": [{"scope": "child", "topic": "托婴", "note": "下周询问"}]}
    monkeypatch.setattr(family_store, "worth_extracting", lambda _: True)
    monkeypatch.setattr(family_store, "load_children", _async(CHILDREN[:1]))
    monkeypatch.setattr(family_store, "load_known_memories", _async([]))
    monkeypatch.setattr(family_store, "extract_memories_sync", lambda *_: extracted)
    memories, followups = AsyncMock(), AsyncMock()
    monkeypatch.setattr(family_store, "upsert_memories", memories)
    monkeypatch.setattr(family_store, "upsert_follow_ups", followups)
    asyncio.run(family.extract_and_upsert_memories([msg("Milo参加。"), msg(query, NOW)], "test", "msg"))
    assert bool(memories.await_count) == expected
    assert bool(followups.await_count and followups.await_args.args[0]) == expected
