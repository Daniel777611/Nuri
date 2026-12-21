"""Synthetic multi-subject turns must not inherit a prior child's private context."""

import pytest

from backend.tests.test_brain_qa9_corrections import BEFORE, CHILDREN, NOW, context, msg


PRIOR = msg("Milo今天想参加活动。", BEFORE)
PRIVATE_MARKERS = ("旧档案", "旧跟进", "接送太累", "不能接触芝麻")


def _assert_no_prior_child(bundle):
    prompt = bundle.plan.system_prompt("Nuri")
    assert not bundle.family.child_profiles
    assert not bundle.family.memory_block
    assert not bundle.family.follow_up_block
    assert "Milo" not in bundle.family.profile_block
    assert all(marker not in prompt for marker in PRIVATE_MARKERS)


@pytest.mark.parametrize("question", [
    "两个孩子一起玩好吗？",
    "他们两个呢？",
    "孩子们的周末怎么安排？",
    "其他活动还有什么？",
    "我朋友的孩子应该去吗？",
])
def test_plural_topic_shift_and_third_party_do_not_reuse_one_child(question):
    bundle = context([PRIOR, msg(question, NOW)], children=CHILDREN)
    _assert_no_prior_child(bundle)


def test_singular_pronoun_after_plural_turn_cannot_reselect_old_child():
    bundle = context([
        PRIOR,
        msg("两个孩子一起玩好吗？", NOW),
        msg("他呢？", NOW),
    ], children=CHILDREN)
    _assert_no_prior_child(bundle)


@pytest.mark.parametrize("question", ["Milo今天适合去吗？", "他今天适合去吗？"])
def test_explicit_name_and_normal_midnight_pronoun_keep_one_child(question):
    bundle = context([PRIOR, msg(question, NOW)], children=CHILDREN)
    assert len(bundle.family.child_profiles) == 1
    assert bundle.family.child_profiles[0]["id"] == CHILDREN[0]["id"]
    assert "旧档案" in bundle.family.memory_block
    assert "旧跟进" in bundle.family.follow_up_block
    assert "芝麻" in bundle.family.standing_block
