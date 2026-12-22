"""Offline row-count acceptance for new family plans, one step per row."""

import pytest

from backend import family_plans


def _draft(instruction: str, row_count: int, *, source: str = ""):
    body = family_plans.Draft(
        session_id="synthetic-session", message_id="synthetic-message",
        instruction=instruction,
    )
    result = {"plans": [{
        "title": "家庭安排", "columns": ["步骤", "事项"],
        "rows": [[f"第{index}步", f"任务{index}"]
                 for index in range(1, row_count + 1)],
        "notes": [],
    }]}
    return family_plans._draft_result(body, result, source=source)


@pytest.mark.parametrize("instruction", [
    "原来分成三步，改成两步",
    "Exactly two steps please",
    "Split it into 2 steps",
])
def test_latest_explicit_two_steps_accepts_two_rows(instruction):
    plans = _draft(instruction, 2, source="原回答分成三步")
    assert len(plans) == 1 and len(plans[0].rows) == 2


@pytest.mark.parametrize("instruction", [
    "原来分成三步，改成两步",
    "Exactly two steps please",
    "Split it into 2 steps",
])
def test_latest_explicit_two_steps_rejects_three_rows(instruction):
    with pytest.raises(ValueError, match="step count"):
        _draft(instruction, 3, source="原回答分成三步")


def test_source_three_steps_still_applies_without_a_new_count():
    source = "原回答分成三步"
    assert len(_draft("请整理为表格", 3, source=source)[0].rows) == 3
    with pytest.raises(ValueError, match="step count"):
        _draft("请整理为表格", 2, source=source)


@pytest.mark.parametrize("row_count", [1, 2, 3])
def test_at_most_three_steps_allows_any_count_under_bound(row_count):
    assert len(_draft("At most three steps please", row_count)[0].rows) == row_count


def test_at_most_three_steps_rejects_four_rows():
    with pytest.raises(ValueError, match="step count"):
        _draft("At most three steps please", 4)
