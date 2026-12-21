"""Synthetic sibling-scoped recall after a parent corrects one child's motive."""

import asyncio

from backend.nuri_core import family, family_store
from backend.nuri_core.orchestrator import run_turn_context
from backend.tests.test_brain_qa9_corrections import CHILDREN, NOW, context, msg
from backend.tests.test_nuri_core import _async, _ports, _route_turn


CORRECTION = "Milo不是因为接送太累，是因为想和朋友在一起。"
STANDING = "常驻约束：Milo不能接触芝麻；Luna不能接触花生"


def _history(question):
    return [
        msg(CORRECTION),
        msg("明白，我先按这个原因考虑。", role="ai"),
        msg("今天还整理了书架。", NOW),
        msg("好的。", NOW, role="ai"),
        msg(question, NOW),
    ]


def _scoped_context(history, *, memory, follow_up, standing=STANDING):
    family.clear_cache()
    ports = _ports(
        profile_ctx=family_store.profile_ctx,
        standing_context=_async(standing),
        memory_context=_async(memory),
        follow_up_context=_async(follow_up),
        conversation_state=_async(("旧摘要：接送太累", 3000)),
    )
    return asyncio.run(run_turn_context(
        history=history, identity_history=history, user_text=history[-1]["text"],
        uid="synthetic-parent", session_id="synthetic-session", ports=ports,
        context_hints={"children": CHILDREN}, route_turn=_route_turn,
    ))


def test_named_child_correction_still_suppresses_old_recall_after_an_unrelated_round():
    history = _history("Milo后来怎么办？")
    bundle = context(history, children=CHILDREN)
    prompt = bundle.plan.system_prompt("Nuri")
    assert bundle.family.standing_block and "芝麻" in prompt
    assert "接送太累" not in bundle.family.memory_block
    assert "接送太累" not in bundle.family.follow_up_block
    assert "接送太累" not in prompt


def test_same_child_keeps_unrelated_memory_and_standing_rule():
    history = _history("Milo后来怎么办？")
    bundle = _scoped_context(
        history, memory="Milo旧原因：接送太累；Milo喜欢画画",
        follow_up="跟进：Milo接送太累",
        standing="常驻约束：Milo不能接触芝麻",
    )
    assert "接送太累" not in bundle.family.memory_block
    assert "接送太累" not in bundle.family.follow_up_block
    assert "Milo喜欢画画" in bundle.family.memory_block
    assert "芝麻" in bundle.family.standing_block


def test_siblings_independent_facts_and_standing_constraints_survive():
    history = _history("Luna后来怎么办？")
    bundle = _scoped_context(
        history, memory="Luna的接送让她太累；Luna喜欢画画",
        follow_up="跟进：Luna接送后太累",
        standing="常驻约束：Luna不能接触花生",
    )
    prompt = bundle.plan.system_prompt("Nuri")
    assert "接送" in bundle.family.memory_block
    assert "接送" in bundle.family.follow_up_block
    assert "花生" in bundle.family.standing_block and "花生" in prompt
    assert "芝麻" not in prompt


def test_ambiguous_multi_child_question_does_not_reuse_one_child_recall():
    history = _history("Milo还是Luna要参加？")
    bundle = _scoped_context(
        history, memory="Milo旧动因：接送太累；Luna喜欢画画",
        follow_up="跟进：Milo接送太累",
    )
    prompt = bundle.plan.system_prompt("Nuri")
    assert not bundle.family.memory_block and not bundle.family.follow_up_block
    assert "Milo旧动因" not in prompt and "Luna喜欢画画" not in prompt
