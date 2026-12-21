"""Synthetic same-message pivots must follow the final subject, not the first name."""

import pytest

from backend.tests.test_brain_qa9_corrections import CHILDREN, NOW, context, msg


THIRD_PARTY_PIVOT = "Milo没报名。我想问朋友的孩子，周末怎么安排？"
PRIVATE_MARKERS = ("旧档案", "旧跟进", "接送太累", "不能接触芝麻")


def _no_single_child(bundle):
    prompt = bundle.plan.system_prompt("Nuri")
    assert not bundle.family.child_profiles
    assert not bundle.family.memory_block
    assert not bundle.family.follow_up_block
    assert "Milo" not in bundle.family.profile_block
    assert all(marker not in prompt for marker in PRIVATE_MARKERS)


def _named_milo(bundle):
    assert len(bundle.family.child_profiles) == 1
    assert bundle.family.child_profiles[0]["id"] == CHILDREN[0]["id"]
    assert "旧档案" in bundle.family.memory_block
    assert "旧跟进" in bundle.family.follow_up_block
    assert "芝麻" in bundle.family.standing_block


@pytest.mark.parametrize("text", [
    THIRD_PARTY_PIVOT,
    "Milo想参加，两个孩子怎么分工？",
    "Milo is staying home. How can both kids practice?",
])
def test_name_before_third_party_or_group_pivot_does_not_load_one_child(text):
    _no_single_child(context([msg(text, NOW)], children=CHILDREN))


def test_pronoun_after_a_third_party_pivot_cannot_reselect_earlier_named_child():
    _no_single_child(context([
        msg(THIRD_PARTY_PIVOT, NOW), msg("他呢？", NOW),
    ], children=CHILDREN))


@pytest.mark.parametrize("text", [
    "Milo和其他孩子一起玩吗？",
    "朋友的孩子不去。Milo怎么办？",
])
def test_named_child_remains_available_when_final_question_targets_them(text):
    _named_milo(context([msg(text, NOW)], children=CHILDREN))


def test_explicit_renaming_after_pivot_restores_only_that_child():
    _named_milo(context([
        msg(THIRD_PARTY_PIVOT, NOW), msg("那Milo呢？", NOW),
    ], children=CHILDREN))
