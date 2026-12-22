"""Offline Alpha: a printed plan must respect the selected schedule and the latest request."""
import json

import pytest

from backend import family_plans as plans
from backend.tests.test_brain_qa8_snapshots import _create, _read_file
from backend.tests.test_family_plans import PATH, SOURCE, api

MINUTES = "第0-3分钟：准备。3-9分钟：整理。9-12分钟：收尾。"
EN = "0–3 min: prepare\n3–9 minutes: sort\n9–12 min: finish"
CLOCK = "08:30 准备\n09:45 整理\n10:00 收尾"
TIMES = ["08:30", "09:45", "10:00"]
RELATIVE = ["0–3分钟", "3–9分钟", "9–12分钟"]


def _plan(*, length=3, times=None, actor="A"):
    rows = [[task, actor] for task in ["准备", "整理", "收尾"][:length]]
    columns = ["事项", "执行人"]
    if times:
        columns.append("时间")
        for row, time in zip(rows, times, strict=True):
            row.append(time)
    return dict(title="整理", columns=columns, rows=rows, notes=[])


def _request(api, source, instruction, *tables):
    client, db, _, _ = api
    db.tables["chat_messages"][1]["text"] = source
    db.generated = {"plans": list(tables), "clarification": ""}
    return client.post(PATH + "/drafts", json=dict(SOURCE, variants=len(tables), instruction=instruction))


@pytest.mark.parametrize("source,instruction,expected", [
    (MINUTES, "时间保持不变，整理成表格", RELATIVE),
    (MINUTES, "保留原时段，只整理成三步。", RELATIVE),
    (EN, "Keep the original time slots.", ["0–3 min", "3–9 min", "9–12 min"]),
    (CLOCK, "保留原时间，整理成表格", TIMES),
    ("- **08:30** prepare\n- **09:45** tidy\n- **10:00** finish", "Keep the original times.", TIMES),
    ("08:30–08:45 准备\n09:45–10:00 整理\n10:00–10:05 收尾", "按原时间生成表格",
     ["08:30–08:45", "09:45–10:00", "10:00–10:05"]),
])
def test_timeline_survives_missing_time_column_and_print(api, source, instruction, expected):
    client, db, _, calls = api
    result = _request(api, source, instruction, _plan())
    assert result.status_code == 200, result.text
    table, = result.json()["plans"]
    assert [row[0] for row in table["rows"]] == expected
    assert json.loads(calls[0]["messages"][-1]["content"])["fixed_time_slots"] == expected
    assert not db.tables.get(plans.TABLE)
    saved = _create(client, table)
    for fmt in ("docx", "xlsx"):
        export = client.get(f"{PATH}/{saved['id']}/export", params={"version": 1, "format": fmt})
        assert _read_file(export.content, fmt, 1) == table


@pytest.mark.parametrize("source,instruction", [
    (MINUTES, "时间保持不变"),
    (EN, "Do not change the timing."),
    (CLOCK, "Keep all original times."),
    (CLOCK, "保持時間不變，製作交接表。"),
])
@pytest.mark.parametrize("wrong", ["column", "inline", "short"])
def test_no_drift_in_either_option(api, source, instruction, wrong):
    _, db, _, calls = api
    other = _plan(length=2 if wrong == "short" else 3,
                  times=["07:00", "08:00", "09:00"] if wrong == "column" else None, actor="B")
    if wrong == "inline":
        other["rows"][0][0] = "07:00 开始准备"
    result = _request(api, source, instruction, _plan(), other)
    assert result.status_code == 502
    assert len(calls) == 1 and not db.tables.get(plans.TABLE)


@pytest.mark.parametrize("instruction", [
    "时间保持不变，同时压缩成两步", "Keep the times unchanged. Exactly two steps.",
    "保留原时间，换成0-2分钟、2-7分钟。", "只做0步", "Exactly 61 steps please.",
])
def test_inconsistent_request_clarifies_before_generation(api, instruction):
    result = _request(api, MINUTES, instruction, _plan())
    assert result.status_code == 422 and not api[3]


@pytest.mark.parametrize("instruction", [
    "改成两步", "Exactly two steps please.", "Split into two steps.", "原来分成三步，改为两步",
])
def test_new_step_count_supersedes_old_time_axis(api, instruction):
    result = _request(api, "共三步：" + MINUTES, instruction, _plan(length=2))
    assert result.status_code == 200
    assert result.json()["plans"] == [_plan(length=2)]


def test_explicit_new_timeline_supersedes_old_count(api):
    result = _request(api, "共三步：" + MINUTES, "换成0-2分钟、2-7分钟", _plan(length=2))
    assert result.status_code == 200
    assert [row[0] for row in result.json()["plans"][0]["rows"]] == ["0–2分钟", "2–7分钟"]


@pytest.mark.parametrize("source", [
    "昨天 08:00 出发，今天 08:30 出发。", "08:30 等候\n08:30 出发",
    "7:00 AM prepare\n7:45 PM finish", "23:00 收拾\n01:00 离开",
])
def test_no_invented_schedule_from_ambiguous_clocks(api, source):
    result = _request(api, source, "整理成表格", _plan())
    assert result.status_code == 200 and result.json()["plans"] == [_plan()]


@pytest.mark.parametrize("instruction,expected", [
    ("原来分成三步，现在最多两步", (1, 2)),
    ("之前分成三步，現在只做兩步", (2, 2)),
    ("Exactly 3 steps, no, make it at most 2 steps", (1, 2)),
    ("至少两步，最多四步", (2, 4)),
    ("At least two steps, no more than four steps", (2, 4)),
    ("Exactly two steps, not three steps.", (2, 2)),
    ("把标题设为“只做两步”", None),
    ("Title it \"Exactly two steps\".", None),
])
def test_bound_corrections_and_quoted_titles(instruction, expected):
    assert plans._step_limits(instruction) == expected


@pytest.mark.parametrize("source", [
    "23:00 收拾\n01:00 离开", "08:30 等候\n08:30 出发", "0-4分钟准备，3-9分钟执行。",
])
def test_ambiguous_preservation_request_does_not_silently_replace_times(api, source):
    result = _request(api, source, "保留原时间，做一张表", _plan())
    assert result.status_code == 422 and not api[3]


@pytest.mark.parametrize("source,times", [(CLOCK, TIMES), (MINUTES, RELATIVE)])
def test_alternate_plans_keep_matching_times_without_duplicate_columns(api, source, times):
    first = _plan(times=times)
    other = _plan(actor="B")
    other["rows"][1][0] = "分区收纳"
    result = _request(api, source, "保持时间不变，给我两份不同方案", first, other)
    assert result.status_code == 200
    assert len(result.json()["plans"]) == 2
    for table in result.json()["plans"]:
        assert table["columns"] == ["时间", "事项", "执行人"]
        assert [row[0] for row in table["rows"]] == times


@pytest.mark.parametrize("instruction", ["去掉时间列，只保留事项和执行人", "Remove the time column"])
def test_explicit_time_column_removal_is_not_format_only(api, instruction):
    result = _request(api, CLOCK, instruction, _plan())
    assert result.status_code == 200 and result.json()["plans"] == [_plan()]


@pytest.mark.parametrize("instruction,slots", [
    ("压缩到两步：0-2分钟，2-4分钟。", ["0–2分钟", "2–4分钟"]),
    ("換成兩步：0-2分鐘，2-4分鐘。", ["0–2分鐘", "2–4分鐘"]),
    ("Two steps:0–2 min, 2–4 min.", ["0–2 min", "2–4 min"]),
    ("安排：0-2分钟，接着：2-4分钟。", ["0–2分钟", "2–4分钟"]),
])
def test_adjacent_label_colon_is_not_a_wall_clock(api, instruction, slots):
    result = _request(api, "共三步：" + MINUTES, instruction, _plan(length=2))
    assert result.status_code == 200
    assert [r[0] for r in result.json()["plans"][0]["rows"]] == slots


@pytest.mark.parametrize("prefix", ["9:", "09：", "9: ", "9：  ", "1.", "09 : "])
def test_no_partial_minute_timeline_from_clock_or_decimal(prefix):
    assert plans._time_slots(prefix + "00-3分钟，3-5分钟") == []
