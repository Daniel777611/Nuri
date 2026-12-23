"""Offline checks for topic-scoped push opt-outs and explicit reopening."""

import pytest

from backend.feed import family_queries as fq


SLEEP_STOPS = (
    "请不要再给我推关于睡眠的文章了",
    "别再给我推睡眠内容了",
    "不用再给我推睡眠了",
    "睡眠的内容就别推了",
    "停止推送睡眠内容",
    "Stop recommendations about sleep",
)


def _ranked(*, user_texts):
    return {candidate.need.id for candidate in fq.rank_needs(
        months=10,
        profile={"top_concerns": ["sleep", "food"]},
        topics=["周末想做陶艺", "辅食怎么安排", "睡眠问题"],
        memories=[{"category": "concern", "key": "sleep", "value": "最近夜醒"}],
        user_texts=user_texts,
        confirmed_needs=["sleep", "solids"],
    )}


@pytest.mark.parametrize("text", SLEEP_STOPS)
def test_sleep_only_optout_does_not_close_solids_or_interest(text):
    closed = fq.suppressed_needs(user_texts=[text])
    assert closed & {"sleep", "solids", "interest"} == {"sleep"}


@pytest.mark.parametrize("text", SLEEP_STOPS)
def test_sleep_only_optout_does_not_rank_sleep_or_hide_other_topics(text):
    ranked = _ranked(user_texts=[text])
    assert "sleep" not in ranked
    assert {"solids", "interest"} <= ranked


@pytest.mark.parametrize("text", ["停止所有推送", "stop all recommendations"])
def test_unscoped_stop_still_closes_all_topics(text):
    closed = fq.suppressed_needs(user_texts=[text])
    assert {"sleep", "solids", "interest"} <= closed
    assert _ranked(user_texts=[text]) == set()


def test_later_explicit_sleep_request_reopens_only_sleep():
    turns = ["不要推荐睡眠内容", "现在又需要睡眠建议，请继续推送睡眠内容"]
    assert "sleep" in fq.suppressed_needs(user_texts=turns[:1])
    closed = fq.suppressed_needs(user_texts=turns)
    assert "sleep" not in closed
    assert "sleep" in _ranked(user_texts=turns)


@pytest.mark.parametrize("text", [
    "孩子最近睡不着，睡眠没有改善",
    "最近夜醒，还没解决睡眠问题",
    "The baby can't sleep and has no improvement",
])
def test_negative_sleep_symptom_is_not_an_optout(text):
    assert "sleep" not in fq.suppressed_needs(user_texts=[text])
    assert "sleep" in _ranked(user_texts=[text])
