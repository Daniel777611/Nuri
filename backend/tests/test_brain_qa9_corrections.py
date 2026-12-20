"""Grounding and prompt assembly around an overnight parent correction."""
import asyncio

import pytest

from backend.nuri_core import brain_v2, family, family_store
from backend.nuri_core.orchestrator import run_turn_context
from backend.tests.test_nuri_core import _async, _ports, _route_turn


CHILDREN = [
    {"id": "older", "nickname": "Milo", "birth_date": "2020-01-01", "allergies": ["芝麻"]},
    {"id": "younger", "nickname": "Luna", "birth_date": "2024-01-01", "allergies": ["花生"]},
]
BEFORE = "2026-12-19T23:55:00-06:00"
NOW = "2026-12-20T00:05:00-06:00"


def msg(text, stamp=BEFORE, role="user"):
    return {"role": role, "text": text, "created_at": stamp}


def target(text, *earlier, children=CHILDREN):
    return brain_v2.ground_turn([*earlier, msg(text, NOW)], text, children)


@pytest.mark.parametrize("denial", [
    "不是在说他。", "我没说是他。", "我指的并不是这个宝宝。",
    "I'm not talking about him.", "I didn't mean him.", "Not that child.",
])
def test_rejected_subject_breaks_pronoun_chain(denial):
    previous = msg("Milo不想参加。")
    assert target("他今天呢？", previous, msg(denial)).ambiguous
    assert target(denial, previous).child is None


@pytest.mark.parametrize("denial", [
    "不是他，是另一个孩子。", "I mean my other child.", "不是在说这个孩子。",
])
def test_only_registered_child_may_not_be_the_subject(denial):
    result = target(denial, msg("Milo不想参加。"), children=CHILDREN[:1])
    assert result.ambiguous and result.child is None
    assert "多个孩子" not in result.instruction()


@pytest.mark.parametrize("prior", [None, "not-a-date", "2026-12-18T23:55:00-06:00", "2026-12-20T00:07:00-06:00"])
def test_untrusted_or_stale_history_cannot_ground_dated_pronoun(prior):
    result = target("他要去吗？", msg("Milo还在考虑。", prior))
    assert result.ambiguous and not result.child


def test_midnight_is_not_a_hard_subject_reset():
    assert target("他要去吗？", msg("Milo还在考虑。")).child == CHILDREN[0]
    assert target("不是在说他，我指的是Luna。", msg("Milo还在考虑。")).child == CHILDREN[1]
    assert target("他不是不想去。", msg("Milo还在考虑。")).child == CHILDREN[0]


@pytest.mark.parametrize("text", [
    "I'm not talking about Milo, I mean Luna.",
    "I didn't mean Milo. I meant Luna.",
    "我说的并非是Milo，而是Luna。",
])
def test_explicit_replacement_overrides_rejected_name(text):
    result = target(text, msg("Milo报名了。"))
    assert result.child == CHILDREN[1] and result.corrected


def context(history, children=CHILDREN[:1]):
    family.clear_cache()
    ports = _ports(
        profile_ctx=family_store.profile_ctx, standing_context=_async("常驻约束：不能接触芝麻"),
        memory_context=_async("旧档案：原因是接送太累"),
        follow_up_context=_async("旧跟进：接送太累"),
        conversation_state=_async(("旧摘要：接送太累", 3000)),
    )
    return asyncio.run(run_turn_context(
        history=history, identity_history=history, user_text=history[-1]["text"],
        uid="test-parent", session_id="test-session", ports=ports,
        context_hints={"children": children}, route_turn=_route_turn,
    ))


@pytest.mark.parametrize("denial", [
    "Milo不是因为接送太累，是因为想和朋友在一起。",
    "It's not because of the commute. Milo wants to see friends.",
])
def test_denial_survives_an_adjacent_followup_without_dropping_constraints(denial):
    history = [msg(denial), msg("那就先考虑朋友。", role="ai")]
    for turn in ([history[0]], [*history, msg("他应该换班吗？", NOW)]):
        bundle = context(turn)
        prompt = bundle.plan.system_prompt("Nuri")
        assert not bundle.state and not bundle.family.memory_block and not bundle.family.follow_up_block
        assert "接送太累" not in prompt
        assert "不能接触芝麻" in prompt and "Milo" in prompt


def test_old_or_reset_correction_does_not_turn_off_recall_indefinitely():
    for earlier, question in [
        (msg("不是这个原因", "2026-12-16T23:55:00-06:00"), "他今天呢？"),
        (msg("不是这个原因"), "换个话题。Milo下周怎么安排？"),
        (msg("不是这个原因", role="ai"), "Milo下周怎么安排？"),
    ]:
        bundle = context([earlier, msg(question, NOW)])
        assert bundle.state and bundle.family.memory_block


def test_single_registered_profile_does_not_leak_after_a_reset():
    bundle = context([msg("Milo不想参加。"), msg("不是他，我指的是另一个孩子。", NOW)])
    prompt = bundle.plan.system_prompt("Nuri")
    assert all(value not in prompt for value in ("Milo", "芝麻", "旧档案", "旧跟进", "旧摘要"))
