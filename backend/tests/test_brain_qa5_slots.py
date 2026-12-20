"""Time constraints must survive the alternative strategy, not only the first table."""
import pytest

from backend import family_plans as plans


SOURCE = "1. 第0–3分钟：准备。\n2. 3到9分钟：整理。\n3. 9-12分钟：收尾。"
SLOTS = ["0–3分钟", "3–9分钟", "9–12分钟"]


def plan(cols, rows):
    return dict(title="整理", columns=cols, rows=rows, notes=[])


def test_second_workflow_missing_time_keeps_same_axis():
    body = plans.Draft(session_id="session", message_id="reply", variants=2)
    a = plan(["时间", "动作"], [["0-3分钟", "准备"], ["3-9分钟", "分类"], ["9-12分钟", "归位"]])
    b = plan(["区域", "动作"], [["地面", "捡起"], ["桌面", "取下"], ["柜子", "归位"]])
    result = plans._draft_result(body, {"plans": [a, b]}, slots=SLOTS)
    for item in result:
        assert item.columns[0] == "时间" and [r[0] for r in item.rows] == SLOTS
    assert [r[1:] for r in result[1].rows] == b["rows"]


def test_relative_times_only_for_unambiguous_contiguous_steps():
    assert plans._time_slots(SOURCE) == SLOTS
    assert plans._time_slots("0–3 min: sort\n3–9 minutes: pick\n9–12 min: finish") == [
        "0–3 min", "3–9 min", "9–12 min"]
    for text in ("5-8分钟", "0-2分钟，4-9分钟", "0-5分钟、4-8分钟", "0-4岁；4-9岁",
                 "0-4分钟；4-4分钟", "9:00–10分钟和10–15分钟"):
        assert plans._time_slots(text) == []


@pytest.mark.parametrize("rows", [
    [["半小时", "准备"], ["3-9分钟", "分类"], ["9-12分钟", "归位"]],
    [["0-3分钟", "准备"], ["3-9分钟", "分类"], ["9-20分钟", "归位"]],
    [["0-3分钟", "准备"], ["3-9分钟", "分类"]],
])
def test_reject_conflict_instead_of_guessing(rows):
    body = plans.Draft(session_id="session", message_id="reply")
    with pytest.raises(ValueError):
        plans._draft_result(body, {"plans": [plan(["时间", "内容"], rows)]}, slots=SLOTS)
