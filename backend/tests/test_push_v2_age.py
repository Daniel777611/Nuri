"""Synthetic boundaries for title/snippet age eligibility in push candidates."""

import pytest

from backend.feed.push_age import age_allows


@pytest.mark.parametrize(
    ("text", "months", "expected"),
    [
        ("6–12 Months: sleep tips", 6, True),
        ("6–12 Months: sleep tips", 12, True),
        ("6–12 Months: sleep tips", 5, False),
        ("6–12 Months: sleep tips", 13, False),
        ("6–12 Months: sleep tips", None, False),
        ("6至12月龄陪伴", 9, True),
        ("6至12月齡陪伴", 13, False),
        ("2岁到3岁亲子活动", 36, True),
        ("2歲到3歲親子活動", 37, True),
        ("2歲到3歲親子活動", 48, False),
        ("2岁以上亲子游戏", 23, False),
        ("2岁以上亲子游戏", 24, True),
        ("18个月以下睡眠", 17, True),
        ("18个月以下睡眠", 18, False),
        ("未滿18個月的遊戲", 17, True),
        ("未滿18個月的遊戲", 18, False),
        ("6个月及以下", 6, True),
        ("6个月及以下", 7, False),
        ("under 2 years old", 23, True),
        ("under 2 years old", 24, False),
        ("at least 6 months old", 5, False),
        ("at least 6 months old", 6, True),
        ("ages 2+", 23, False),
        ("ages 2+", 24, True),
        ("3-year-old routines", 36, True),
        ("3-year-old routines", 47, True),
        ("3-year-old routines", 48, False),
        ("2-3 years old", 40, True),
        ("ages 2-3", 40, True),
        ("3岁孩子的沟通", 40, True),
        ("3岁孩子的沟通", 48, False),
        ("6个月宝宝的睡眠", 6, True),
        ("6个月宝宝的睡眠", 18, False),
        ("一岁半幼儿的语言", 18, True),
        ("一岁半幼儿的语言", 24, False),
        ("infant sleep", 11, True),
        ("infant sleep", 12, False),
        ("toddler emotions", 12, True),
        ("toddler emotions", 36, False),
        ("学龄前儿童游戏", 36, True),
        ("學齡前兒童遊戲", 72, False),
        ("school-aged children", 90, True),
        ("school-aged children", 40, False),
        ("6-12 months; 8-18 months", 8, True),
        ("6-12 months; 8-18 months", 13, False),
        ("6-12 months; 2-3 years", 8, False),
        ("6-12 months; 2-3 years", 30, False),
        ("under 6 months; 12 months and up", 4, False),
        ("2026年版：3个方法，视频时长15分钟", None, True),
        ("2026年版：3个方法，视频时长15分钟", 80, True),
        ("2026年版：2岁亲子游戏", 24, True),
        ("2026年版：2岁亲子游戏", 12, False),
        ("25岁成人的回忆", 6, False),
        ("2026-year-old history", None, True),
        ("6-12分钟的亲子游戏", None, True),
        ("3个月后复查提醒", None, True),
        ("6 months of research", None, True),
    ],
)
def test_age_allows(text: str, months: int | None, expected: bool) -> None:
    assert age_allows(text, months) is expected


def test_unrestricted_content_does_not_reject_unknown_age() -> None:
    assert age_allows("可以试试的亲子共读方法", None)
    assert age_allows("", None)


def test_invalid_age_input_fails_closed_when_age_is_explicit() -> None:
    assert not age_allows("6-12 months", -1)
    assert not age_allows("6-12 months", True)
