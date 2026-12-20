"""New synthetic counterexamples for multi-turn Brain V2 grounding."""
import asyncio
from datetime import datetime, timedelta, timezone

from backend.nuri_core.brain_v2 import ground_turn
from backend.nuri_core import family
from backend.nuri_core.orchestrator import run_turn_context
from backend.tests.test_nuri_core import _ports, _route_turn


CHILDREN = [
    {"id": "older", "nickname": "小满", "birth_date": "2022-01-01", "allergies": ["芝麻"]},
    {"id": "younger", "nickname": "小乐", "birth_date": "2025-01-01", "allergies": ["花生"]},
]


def test_denied_pronoun_does_not_reuse_previous_child():
    history = [{"role": "user", "text": "小满最近睡不好"}]
    target = ground_turn(history, "不是他，是另一个孩子。请给我办法", CHILDREN)
    assert target.ambiguous and target.child is None


def test_goal_switch_does_not_inherit_previous_child():
    history = [{"role": "user", "text": "小满最近睡不好"}]
    target = ground_turn(history, "换个孩子问一下，他最近不肯吃饭", CHILDREN)
    assert target.ambiguous and target.child is None


def test_current_problem_clause_selects_younger_after_older_resolution():
    target = ground_turn([], "小满已经好了；小乐现在还发烧，怎么办？", CHILDREN)
    assert target.child and target.child["id"] == "younger"
    assert not target.ambiguous


def test_two_live_questions_remain_ambiguous():
    target = ground_turn([], "小满怎么睡？小乐怎么吃？", CHILDREN)
    assert target.ambiguous and target.child is None


def test_explicit_time_shift_selects_current_child_and_next_pronoun():
    shifted = "之前是小满，今天换成小乐。请按今天的情况回答"
    target = ground_turn([], shifted, CHILDREN)
    assert target.child and target.child["id"] == "younger"
    follow = ground_turn([{"role": "user", "text": shifted}], "他现在怎么办", CHILDREN)
    assert follow.child and follow.child["id"] == "younger"


def test_old_named_turn_cannot_anchor_new_pronoun():
    now = datetime.now(timezone.utc)
    history = [
        {"role": "user", "text": "小满最近睡不好",
         "created_at": (now - timedelta(days=30)).isoformat()},
        {"role": "user", "text": "他现在又睡不好",
         "created_at": now.isoformat()},
    ]
    target = ground_turn(history, "他现在又睡不好", CHILDREN)
    assert target.ambiguous and target.child is None


def test_correction_retires_only_affirmed_child_memory():
    known = [
        {"child_id": c["id"], "category": "child_state", "key": "sleep-training",
         "value": "还在训睡"} for c in CHILDREN
    ]
    retire = [{"category": "child_state", "key": "sleep-training"}]
    scoped = family._scoped_retirements(
        retire, known, "不是小满停训睡，是小乐停训睡了", CHILDREN,
    )
    assert scoped == [{**retire[0], "child_id": "younger"}]


def test_current_motive_correction_excludes_stale_recalled_memory():
    async def old_memory(_uid, **_kwargs):
        return "小满一直不肯吃饭，因为孩子挑食"

    hints = {"children": [CHILDREN[0]]}
    ports = _ports(memory_context=old_memory)
    bundle = asyncio.run(run_turn_context(
        history=[{"role": "user", "text": "小满不是不肯吃，是我那天没做饭"}],
        identity_history=[{"role": "user", "text": "小满不是不肯吃，是我那天没做饭"}],
        user_text="小满不是不肯吃，是我那天没做饭",
        uid="synthetic-parent", context_hints=hints, ports=ports,
        route_turn=_route_turn,
    ))
    prompt = bundle.plan.system_prompt("NURI")
    assert "我那天没做饭" not in bundle.memory
    assert "因为孩子挑食" not in prompt
    assert "本轮纠正" in prompt
