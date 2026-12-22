"""Offline acceptance for two explicit plan edits in one parent request."""

import pytest
from fastapi import HTTPException

from backend import family_plans as plans


CHINESE = plans.Plan(
    title="交接", columns=["时间", "执行人", "事项"],
    rows=[["08:00", "妈妈", "准备"], ["09:00", "爸爸", "游戏"]], notes=[],
)
ENGLISH = plans.Plan(
    title="Handoff", columns=["Time", "Caregiver", "Task"],
    rows=[["08:00", "Mom", "Prep"], ["09:00", "Dad", "Play"]], notes=[],
)
CAREGIVERS = plans.Plan(
    title="交接", columns=["时间", "执行人", "事项"],
    rows=[["08:00", "外婆", "准备"], ["09:00", "爷爷", "游戏"]], notes=[],
)


def _draft(base, instruction, edits):
    body = plans.Draft(session_id="synthetic", message_id="m1", base=base,
                       instruction=instruction)
    return plans._draft_result(body, {"edits": [
        {"row": row, "column": column, "value": value}
        for row, column, value in edits
    ], "clarification": ""})[0]


@pytest.mark.parametrize("separator", ["；", "，"])
def test_chinese_time_and_caregiver_both_apply_without_changing_base(separator):
    instruction = f"把08:00的时间改成08:30{separator}把09:00的执行人改成妈妈"
    edited = _draft(CHINESE, instruction, [(1, 1, "妈妈"), (0, 0, "08:30")])
    assert edited.rows == [["08:30", "妈妈", "准备"], ["09:00", "妈妈", "游戏"]]
    assert CHINESE.rows == [["08:00", "妈妈", "准备"], ["09:00", "爸爸", "游戏"]]


@pytest.mark.parametrize("edits", [
    [(0, 1, "08:30"), (1, 0, "妈妈")],  # Cartesian-product row/column swap.
    [(0, 0, "08:45"), (1, 1, "妈妈")],  # Right cell, wrong explicit value.
    [(0, 0, "08:30")],                  # One of two requests silently omitted.
])
def test_chinese_multiedit_rejects_crossed_wrong_or_missing_change(edits):
    instruction = "把08:00的时间改成08:30；把09:00的执行人改成妈妈"
    with pytest.raises((ValueError, HTTPException)):
        _draft(CHINESE, instruction, edits)
    assert CHINESE.rows[0][0] == "08:00" and CHINESE.rows[1][1] == "爸爸"


@pytest.mark.parametrize("separator", ["; ", ", "])
def test_english_row_column_edits_accept_out_of_order_and_preserve_base(separator):
    instruction = f"Change row 1 column 2 to Dad{separator}change row 2 column 3 to Story"
    edited = _draft(ENGLISH, instruction, [(1, 2, "Story"), (0, 1, "Dad")])
    assert edited.rows == [["08:00", "Dad", "Prep"], ["09:00", "Dad", "Story"]]
    assert ENGLISH.rows == [["08:00", "Mom", "Prep"], ["09:00", "Dad", "Play"]]


@pytest.mark.parametrize("edits", [
    [(0, 2, "Dad"), (1, 1, "Story")],
    [(0, 1, "Aunt"), (1, 2, "Story")],
    [(0, 1, "Dad")],
])
def test_english_multiedit_rejects_crossed_wrong_or_missing_change(edits):
    instruction = "Change row 1 column 2 to Dad; change row 2 column 3 to Story"
    with pytest.raises((ValueError, HTTPException)):
        _draft(ENGLISH, instruction, edits)


def test_two_caregivers_cannot_be_assigned_each_others_requested_value():
    instruction = "把08:00的执行人改成妈妈；把09:00的执行人改成爸爸"
    with pytest.raises((ValueError, HTTPException)):
        _draft(CAREGIVERS, instruction, [(0, 1, "爸爸"), (1, 1, "妈妈")])
    edited = _draft(CAREGIVERS, instruction, [(1, 1, "爸爸"), (0, 1, "妈妈")])
    assert edited.rows == [["08:00", "妈妈", "准备"], ["09:00", "爸爸", "游戏"]]
    assert CAREGIVERS.rows == [["08:00", "外婆", "准备"], ["09:00", "爷爷", "游戏"]]
