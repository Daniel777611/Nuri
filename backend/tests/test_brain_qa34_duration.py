"""Offline age parsing: elapsed time must not replace a child's age."""

import pytest

from backend import alpha_milestones


CHILDREN = [{"id": "c1", "nickname": "小橙", "birth_date": "synthetic-14-months"}]


@pytest.fixture(autouse=True)
def synthetic_profile_age(monkeypatch):
    monkeypatch.setattr(
        alpha_milestones, "age_in_months",
        lambda birth_date, **kwargs: 14 if birth_date == "synthetic-14-months" else None,
    )


@pytest.mark.parametrize("text", [
    "最近3个月小橙喜欢积木",
    "小橙最近3个月喜欢积木",
    "过去2个月一直下雨",
    "We have been traveling for 3 months.",
    "The child has been traveling for 3 months.",
])
def test_elapsed_months_keep_single_child_profile_age(text):
    assert alpha_milestones.child_age(text, CHILDREN, []) == 14


@pytest.mark.parametrize("text", [
    "最近3个月喜欢积木",
    "过去2个月一直下雨",
    "Traveling for 3 months.",
])
def test_elapsed_months_do_not_invent_age_without_profile(text):
    assert alpha_milestones.child_age(text, [], []) is None


@pytest.mark.parametrize("earlier", [
    "最近3个月喜欢积木",
    "Traveling for 3 months.",
])
def test_elapsed_months_in_recent_requests_do_not_backfill_unknown_age(earlier):
    assert alpha_milestones.child_age("请推荐适合的玩具", [], [earlier]) is None


@pytest.mark.parametrize("text", [
    "请推荐适合8个月大宝宝的绘本",
    "Find toys for an 8-month-old child.",
])
def test_explicit_child_age_overrides_saved_profile(text):
    assert alpha_milestones.child_age(text, CHILDREN, []) == 8
