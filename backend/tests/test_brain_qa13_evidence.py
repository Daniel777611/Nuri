"""Memory and follow-up provenance for synthetic siblings, no providers."""
import asyncio

import pytest

from backend.nuri_core import family, family_store
from backend.nuri_core.orchestrator import run_turn_context
from backend.tests.test_nuri_core import _ports, _route_turn
from backend.tests.test_brain_core_v2 import _DB
from backend.tests.test_brain_qa3_followups import _messages, _rows

SIBLINGS = [{"id": "short", "nickname": "米米"}, {"id": "long", "nickname": "小米米"}]
LATIN = [{"id": "short", "nickname": "Ann"}, {"id": "long", "nickname": "Anna"}]


@pytest.mark.parametrize("children,parent,quote,expected", [
    (SIBLINGS, "小米米爱画画。", "米米爱画画", None),
    (SIBLINGS, "小米米爱画画，米米爱滑雪。", "米米爱画画", None),
    (SIBLINGS, "小米米爱画画，米米爱滑雪。", "米米爱滑雪", "short"),
    (SIBLINGS, "小米米爱画画，米米爱滑雪。", "小米米爱画画", "long"),
    (LATIN, "JoAnn loves games.", "Ann loves games", None),
    (LATIN, "The plan for Anna is ready.", "plan for Ann", None),
    (LATIN, "Ann likes red; JoAnn loves games.", "Ann loves games", None),
    (LATIN, "Ann likes red; Anna loves games.", "Ann likes red", "short"),
    (LATIN, "不是Anna，是Ann爱画画。", "Anna，是Ann爱画画", None),
])
def test_quote_cannot_cut_a_name(children, parent, quote, expected):
    assert family._memory_child_id({"child_evidence": quote}, parent, children) == expected


def test_bad_quote_is_not_a_memory_or_a_followup_for_either_child(monkeypatch):
    history = [{"role": "user", "id": "latest", "text": "小米米爱画画，米米爱滑雪。"}]
    facts, follow = [], []

    async def source(*_): return True
    async def children(*_): return SIBLINGS
    async def known(*_): return []
    async def write(rows, *, child_id, **_):
        facts.extend((child_id, item["key"]) for item in rows)
    async def reminders(rows, **_):
        follow.extend((item["child_id"], item["topic"]) for item in rows)

    def extract(*_):
        pairs = [("cropped", "米米爱画画"), ("draw", "小米米爱画画"), ("ski", "米米爱滑雪")]
        return {
            "memories": [dict(category="child_state", key=k, value=k, child_evidence=q) for k, q in pairs],
            "follow_ups": [dict(topic=k, scope="child", child_evidence=q) for k, q in pairs],
        }

    monkeypatch.setattr(family_store, "chat_source_current", source)
    monkeypatch.setattr(family_store, "load_children", children)
    monkeypatch.setattr(family_store, "load_memory_snapshot", known)
    monkeypatch.setattr(family_store, "extract_memories_sync", extract)
    monkeypatch.setattr(family_store, "upsert_memories", write)
    monkeypatch.setattr(family_store, "upsert_follow_ups", reminders)
    monkeypatch.setattr(family_store, "worth_extracting", lambda _: True)
    asyncio.run(family.extract_and_upsert_memories(history, "synthetic", "session-13"))
    assert facts == follow == [("long", "draw"), ("short", "ski")]


@pytest.mark.parametrize("prior,current,count", [
    ("谈谈周末吧", "不是米米，睡眠问题已经好了", 2),
    ("谈谈周末吧", "我说的不是他，睡眠问题好了", 1),
    ("不是米米的睡眠问题", "已经好了", 2),
    ("不是米米的睡眠问题", "已经好了", 1),
])
def test_denial_cannot_retire_a_reminder(monkeypatch, prior, current, count):
    rows = _rows()[:count]
    kids = [dict(child, id=row["child_id"]) for child, row in zip(SIBLINGS, rows)]
    messages = _messages(prior=prior, current=current)
    db = _DB(rows, sessions=[{"id": "s1", "user_id": "parent"}], messages=messages)
    monkeypatch.setattr(family_store.runtime, "get_supabase", lambda: db)
    closed = asyncio.run(family_store.close_resolved_follow_ups(
        "parent", current, kids, history=messages))
    assert closed == 0 and all(row["status"] == "pending" for row in db.rows)

    async def children(_uid): return kids
    monkeypatch.setattr(family_store, "load_children", children)
    for row in rows:
        assert not asyncio.run(family_store.follow_up_still_pending("parent", row))


def test_correction_switch_and_pronoun_do_not_load_unscoped_long_summary():
    kids = [dict(c, allergies=["constraint-" + c["id"]]) for c in SIBLINGS]
    history = [{"role": "user", "text": "小米米之前的情况。" * 50}] * 25
    summary_reads = []

    async def summary(*_):
        summary_reads.append(True)
        return "旧摘要" * 500, 3000

    async def facts(_uid, *, target_child_id):
        return "recall-" + target_child_id

    ports = _ports(profile_ctx=family_store.profile_ctx, memory_context=facts,
                   follow_up_context=facts, conversation_state=summary)
    family.clear_cache()
    for text, target, remember in [
        ("小米米周末要去吗？", "long", True),
        ("不是小米米是米米", "short", False),
        ("她怎么准备呢？", "short", False),
        ("换个话题，小米米明天怎么安排？", "long", True),
    ]:
        history.append({"role": "user", "text": text})
        bundle = asyncio.run(run_turn_context(
            history=history[-8:], identity_history=history, user_text=text, uid="qa13-home",
            session_id="long-session", ports=ports, context_hints={"children": kids},
            route_turn=_route_turn,
        ))
        prompt = bundle.plan.system_prompt("Nuri")
        other = "short" if target == "long" else "long"
        assert "constraint-" + target in prompt and "constraint-" + other not in prompt
        assert not bundle.state and not summary_reads
        assert "recall-" + other not in prompt
        assert ("recall-" + target in prompt) is remember
        history.append({"role": "ai", "text": "猜的是小米米。"})
    family.clear_cache()
