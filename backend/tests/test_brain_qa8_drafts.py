"""Offline draft acceptance with a synthetic model; no network or storage."""

import asyncio
import json
from types import SimpleNamespace

import pytest
from fastapi import HTTPException

from backend import family_plans as plans


BASE = plans.Plan(title="交接", columns=["时间", "执行人", "事项"],
                  rows=[["08:00", "妈妈", "准备"], ["09:00", "爸爸", "游戏"]], notes=[])


def _body(instruction, base=BASE):
    return plans.Draft(session_id="s", message_id="m", instruction=instruction, base=base)


def _model(monkeypatch, payload, *, finish="stop", refusal=None):
    calls = []
    logs = []

    async def generate(**kwargs):
        calls.append(kwargs)
        return SimpleNamespace(choices=[SimpleNamespace(
            finish_reason=finish,
            message=SimpleNamespace(content=json.dumps(payload, ensure_ascii=False), refusal=refusal),
        )], usage=None)

    async def record(*args, **kwargs):
        logs.append(kwargs)

    monkeypatch.setattr(plans.runtime, "aoai", SimpleNamespace(
        chat=SimpleNamespace(completions=SimpleNamespace(create=generate))))
    monkeypatch.setattr(plans.llm_usage, "arecord", record)
    return calls, logs


def test_one_time_and_actor_edit_cannot_change_another_cell(monkeypatch):
    instruction = "只改09:00的执行人，其他格子不变"
    payload = {"edits": [{"row": 1, "column": 1, "value": "妈妈"},
                         {"row": 0, "column": 2, "value": "检查"}], "clarification": ""}
    calls, logs = _model(monkeypatch, payload)
    with pytest.raises(HTTPException) as exc:
        asyncio.run(plans._draft(_body(instruction), "原答复包含两段交接", "synthetic"))
    assert exc.value.status_code == 502
    assert len(calls) == 1 and logs[-1]["status"] == "error"
    payload["edits"] = payload["edits"][:1]
    result = asyncio.run(plans._draft(_body(instruction), "原答复包含两段交接", "synthetic"))
    assert result[0].rows == [["08:00", "妈妈", "准备"], ["09:00", "妈妈", "游戏"]]


def test_column_only_edit_keeps_other_columns(monkeypatch):
    payload = {"edits": [{"row": 0, "column": 1, "value": "爸爸"},
                         {"row": 1, "column": 2, "value": "阅读"}], "clarification": ""}
    _model(monkeypatch, payload)
    with pytest.raises(HTTPException) as exc:
        asyncio.run(plans._draft(_body("只改执行人列"), "原答复", "synthetic"))
    assert exc.value.status_code == 502


def test_time_replacement_changes_only_time_cell(monkeypatch):
    payload = {"edits": [{"row": 1, "column": 0, "value": "10:00"},
                         {"row": 1, "column": 2, "value": "阅读"}], "clarification": ""}
    _model(monkeypatch, payload)
    with pytest.raises(HTTPException) as exc:
        asyncio.run(plans._draft(_body("把09:00改成10:00，其他不变"), "原答复", "synthetic"))
    assert exc.value.status_code == 502
    payload["edits"] = payload["edits"][:1]
    result = asyncio.run(plans._draft(_body("把09:00改成10:00，其他不变"), "原答复", "synthetic"))
    assert result[0].rows == [["08:00", "妈妈", "准备"], ["10:00", "爸爸", "游戏"]]


def test_new_time_matching_another_row_does_not_authorize_that_row(monkeypatch):
    base = plans.Plan(title="交接", columns=["时间", "事项"],
                      rows=[["09:00", "准备"], ["10:00", "游戏"]], notes=[])
    payload = {"edits": [{"row": 0, "column": 0, "value": "10:00"},
                         {"row": 1, "column": 1, "value": "阅读"}], "clarification": ""}
    _model(monkeypatch, payload)
    with pytest.raises(HTTPException) as exc:
        asyncio.run(plans._draft(_body("把09:00改成10:00，其他不变", base), "原答复", "synthetic"))
    assert exc.value.status_code == 502


def test_time_in_second_column_still_binds_requested_row(monkeypatch):
    base = plans.Plan(title="交接", columns=["事项", "时间", "执行人"],
                      rows=[["准备", "08:00", "妈妈"], ["游戏", "09:00", "爸爸"]], notes=[])
    payload = {"edits": [{"row": 1, "column": 2, "value": "妈妈"},
                         {"row": 0, "column": 2, "value": "爸爸"}], "clarification": ""}
    _model(monkeypatch, payload)
    with pytest.raises(HTTPException) as exc:
        asyncio.run(plans._draft(_body("只改09:00的执行人", base), "原答复", "synthetic"))
    assert exc.value.status_code == 502


def test_multiple_requested_cells_in_one_column_remain_usable(monkeypatch):
    payload = {"edits": [{"row": 0, "column": 1, "value": "爸爸"},
                         {"row": 1, "column": 1, "value": "妈妈"}], "clarification": ""}
    _model(monkeypatch, payload)
    result = asyncio.run(plans._draft(_body("只改执行人列"), "原答复", "synthetic"))
    assert result[0].rows == [["08:00", "爸爸", "准备"], ["09:00", "妈妈", "游戏"]]


def test_explicit_step_count_is_not_ignored(monkeypatch):
    generated = {"plans": [{"title": "安排", "columns": ["步骤", "事项"],
                             "rows": [["一", "准备"], ["二", "执行"], ["三", "检查"]],
                             "notes": []}], "clarification": ""}
    _model(monkeypatch, generated)
    with pytest.raises(HTTPException) as exc:
        asyncio.run(plans._draft(plans.Draft(session_id="s", message_id="m"),
                                 "只做两步：先准备，再执行。", "synthetic"))
    assert exc.value.status_code == 502


@pytest.mark.parametrize("finish,refusal", [("length", None), ("stop", "cannot comply")])
def test_truncated_or_refused_json_is_not_accepted(monkeypatch, finish, refusal):
    generated = {"plans": [{"title": "安排", "columns": ["步骤", "事项"],
                             "rows": [["一", "准备"]], "notes": []}], "clarification": ""}
    calls, logs = _model(monkeypatch, generated, finish=finish, refusal=refusal)
    with pytest.raises(HTTPException) as exc:
        asyncio.run(plans._draft(plans.Draft(session_id="s", message_id="m"),
                                 "准备并检查。", "synthetic"))
    assert exc.value.status_code == 502
    assert len(calls) == 1 and logs[-1]["status"] == "error"


@pytest.mark.parametrize("instruction,col,wrong,right", [
    ("只把09:00的执行人改成“乙组”，其他不变", 1, "丙组", "乙组"),
    ("把09:00改为10:15", 0, "10:45", "10:15"),
    ("把09:00的爸爸换成妈妈", 1, "乙组", "妈妈"),
    ("把第2行事项改为「收拾书包」", 2, "查看书包", "收拾书包"),
])
def test_right_cell_but_wrong_explicit_replacement_is_not_done(instruction, col, wrong, right):
    def apply(value):
        return plans._draft_result(_body(instruction), {
            "edits": [{"row": 1, "column": col, "value": value}], "clarification": "",
        })[0]
    with pytest.raises(ValueError):
        apply(wrong)
    assert apply(right).rows[1][col] == right


def test_impossible_row_is_not_permission_to_edit_a_different_one():
    with pytest.raises(ValueError):
        plans._draft_result(_body("只改第9行的执行人"), {
            "edits": [{"row": 0, "column": 1, "value": "乙组"}], "clarification": "",
        })


@pytest.mark.parametrize("row,column,value", [(1, 0, "暖场"), (0, 1, "暖场"), (0, 0, "练习")])
def test_attended_partial_edit_instruction_targets_exact_cell(row, column, value):
    request = _body("只把第一行第一列改成 暖场，其余格子保持不变。")
    def edit(r, c, v):
        return plans._draft_result(request, {
            "edits": [{"row": r, "column": c, "value": v}], "clarification": "",
        })[0]
    with pytest.raises(ValueError):
        edit(row, column, value)
    assert edit(0, 0, "暖场").rows[0][0] == "暖场"


def test_preserved_column_is_not_edit_permission():
    with pytest.raises(ValueError):
        plans._draft_result(_body("只改执行人列，时间和事项保持不变"), {
            "edits": [{"row": 1, "column": 0, "value": "10:00"}], "clarification": "",
        })


def test_fresh_instruction_has_priority_over_original_count():
    body = plans.Draft(session_id="s", message_id="m", instruction="改成两步，不再分三步")
    result = {"plans": [BASE.model_dump()], "clarification": ""}
    assert plans._draft_result(body, result, source="一共三步") == [BASE]
    result["plans"][0]["rows"].append(["10:00", "乙组", "休息"])
    with pytest.raises(ValueError):
        plans._draft_result(body, result, source="一共三步")


def test_format_request_does_not_cancel_pinned_times(monkeypatch):
    body = plans.Draft(session_id="s", message_id="m", instruction="请整理成可打印的表格")
    generated = {"plans": [{"title": "交接", "columns": ["事项", "执行人"],
                            "rows": [["准备", "A"], ["游戏", "B"]], "notes": []}]}
    _model(monkeypatch, generated)
    result = asyncio.run(plans._draft(body, "0–2分钟准备，2–8分钟游戏。", "synthetic"))[0]
    assert [row[0] for row in result.rows] == ["0–2分钟", "2–8分钟"]
