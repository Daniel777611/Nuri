"""Behavior contracts separate from human review of actual Alpha replies."""
import pytest

from backend import family_plans
from backend.nuri_core import brain_v2, dialogue, register

KIDS = [{"id": "a", "nickname": "云松"}, {"id": "b", "nickname": "月影"}]


def test_an_ordinary_yes_no_question_is_not_a_correction():
    target = brain_v2.ground_turn([], "云松是不是到了换班的年龄？", KIDS)
    assert not target.corrected
    assert target.child == KIDS[0]
    prior = [{"role": "user", "text": "月影是今天上课。"}]
    assert brain_v2.ground_turn(prior, "是不是她今天还要练习？", KIDS).child == KIDS[1]


def test_new_family_wide_task_is_not_a_missing_child():
    history = [{"role": "user", "text": "月影的生日是几号？"}]
    target = brain_v2.ground_turn(history, "换个话题。请给全家列出三步清单。", KIDS)
    assert target.direct_task and not target.child and not target.ambiguous


def test_unnamed_child_after_an_intervening_reset_never_inherits_old_subject():
    history = [{"role": "user", "text": "云松改时间了"},
               {"role": "user", "text": "不说他了，换个孩子。"}]
    assert brain_v2.ground_turn(history, "他还要准备什么？", KIDS).ambiguous


def test_clarification_seeks_identity_without_requesting_known_age():
    note = brain_v2.ground_turn([], "她又醒了", KIDS).instruction()
    assert "哪位孩子" in note and "不问年龄" in note
    assert all(c["nickname"] not in note for c in KIDS)


def test_decision_is_not_a_request_to_execute():
    text = register.render("persona")
    assert "是否要改变" in text and "不替家长选边" in text


def test_operator_guidance_does_not_overrule_clarification_or_listening():
    note = dialogue.STYLE_RULE_OVERRIDES["style-inquiry-01"]["rule"]
    assert "给出最可能情况下的建议" not in note
    assert "只问" in note and "倾诉" in note and "紧急" in note
    assert "不推测" in brain_v2.ground_turn([], "他昨晚又醒了", KIDS).instruction()
    assert "每个实质回答" not in register.render("persona")


def test_explicit_current_language_wins_over_previous_turns():
    rule = dialogue.STYLE_RULE_OVERRIDES["style-lang-01"]["rule"]
    assert "本轮" in rule and "明确" in rule


def test_reformatting_identical_cells_is_not_a_second_plan():
    draft = family_plans.Draft(session_id="s", message_id="m", variants=2)
    plan = dict(title="练习", columns=["分工", "安排"], rows=[["A", "拼图"], ["B", "收纳"]], notes=[])
    other = dict(title="另一个标题", columns=["任务", "谁做"], rows=[["拼图", "A"], ["收纳", "B"]], notes=["备注"])
    with pytest.raises(ValueError):
        family_plans._draft_result(draft, {"plans": [plan, other]})
