"""Preservation constraints at the synthetic family-plan draft API boundary."""

import pytest

from backend.tests.test_family_plans import PATH, SOURCE, api


BASE = {"title": "安排", "columns": ["时间", "执行人", "事项"],
        "rows": [["08:00", "Aunt", "Read"], ["09:00", "Mom", "Play"]], "notes": []}
EN = {**BASE, "columns": ["Time", "Owner", "Task"]}
TW = {**BASE, "columns": ["時間", "執行人", "事項"]}
SIMILAR = {**BASE, "columns": ["时间", "活动", "活动备注"]}
SIMILAR_EN = {**BASE, "columns": ["Time", "Task", "Task notes"]}


def _post(client, db, base, instruction, *edits):
    db.generated = {"edits": [dict(row=r, column=c, value=value) for r, c, value in edits],
                    "clarification": ""}
    return client.post(PATH + "/drafts", json={**SOURCE, "base": base, "instruction": instruction})


@pytest.mark.parametrize("base,instruction,allowed,protected", [
    (BASE, "换个轻松的安排，不要改时间", (0, 2), (1, 0)),
    (BASE, "调整一下安排，时间和执行人保持不变", (0, 2), (0, 1)),
    (TW, "換個安排，時間和執行人保持不變", (1, 2), (1, 0)),
    (BASE, "调整一下执行人，08:00那一行不要动", (1, 1), (0, 1)),
    (BASE, "调整一下安排，第一行第二列不变", (0, 2), (0, 1)),
    (BASE, "请调整一下，第一行第二列保持不变，第二行第三列不要改", (1, 1), (1, 2)),
    (EN, "Update the schedule; keep row 1, column 2 unchanged", (1, 1), (0, 1)),
    (EN, "Make it easier; don't change Owner or Time", (1, 2), (1, 1)),
    (EN, "Adjust the schedule but leave Time unchanged", (1, 2), (1, 0)),
    (BASE, "调整一下安排，但别动第一行和第二列", (1, 2), (0, 2)),
    (BASE, "调整一下安排，但别动第一行和第二列", (1, 2), (1, 1)),
    (EN, "Keep row 1 and column 2 unchanged; adjust the rest", (1, 2), (0, 2)),
    (BASE, "调整一下，08:00的执行人不要改", (0, 2), (0, 1)),
    (BASE, "调整一下，08:00的执行人不要改", (1, 1), (0, 1)),
    (EN, "Adjust the schedule; keep the 08:00 Owner unchanged", (1, 1), (0, 1)),
    (BASE, "调整安排，08:00的执行人和事项不要动", (1, 2), (0, 2)),
    (BASE, "调整安排，保留08:00和09:00的执行人", (0, 2), (0, 1)),
    (BASE, "调整安排，保留第一、二列", (1, 2), (1, 1)),
    (EN, "Adjust the plan; keep columns 1 and 2 unchanged", (1, 2), (0, 0)),
    (EN, "Adjust the plan; keep row 1 Owner and Task unchanged", (1, 2), (0, 2)),
    (EN, "Adjust the plan; keep row 1 and row 2 Owner unchanged", (0, 2), (1, 1)),
    (BASE, "调整一下，第一行第二列、第二行第三列不变", (1, 1), (1, 2)),
    (BASE, "调整一下，时间和执行人不变，第一行照旧", (1, 2), (0, 2)),
    (EN, "调整一下，Time和Owner不要动", (1, 2), (0, 1)),
    (BASE, "Update the plan; keep 执行人 unchanged", (0, 2), (1, 1)),
    (SIMILAR, "只改活动，活动备注保持不变", (1, 1), (1, 2)),
    (SIMILAR, "调整安排，第一行的活动备注不要改", (0, 1), (0, 2)),
    (SIMILAR_EN, "Change Task; keep Task notes unchanged", (1, 1), (1, 2)),
    (SIMILAR_EN, "Update Task notes only", (0, 2), (0, 1)),
    (SIMILAR_EN, "Adjust the schedule; keep Task and Task notes unchanged", (0, 0), (1, 1)),
])
def test_protected_patch_invalidates_the_entire_draft(api, base, instruction, allowed, protected):
    client, db, _, _ = api
    edit = (*allowed, "New")
    valid = _post(client, db, base, instruction, edit)
    assert valid.status_code == 200
    plan = valid.json()["plans"][0]
    assert plan["rows"][allowed[0]][allowed[1]] == "New"
    assert plan["rows"][protected[0]][protected[1]] == base["rows"][protected[0]][protected[1]]
    rejected = _post(client, db, base, instruction, edit, (*protected, "Wrong"))
    assert rejected.status_code == 502 and "plans" not in rejected.json()
    assert client.get(PATH).json()["plans"] == []


@pytest.mark.parametrize("base,instruction", [
    (BASE, "把第一行第二列改成爸爸，第一行不要动"),
    (BASE, "把第一行第二列改成爸爸，第二行第三列改成游戏，执行人不要改"),
    (BASE, "调整一下，第一行和第二行不要改"),
    (EN, "Change row 1 column 3 to Read; keep Task unchanged"),
    (EN, "Update the schedule; keep row 9 unchanged"),
    (BASE, "调整一下，不要改不存在的列"),
])
def test_contradiction_or_unknown_protected_scope_is_preflight_only(api, base, instruction):
    client, db, _, calls = api
    result = _post(client, db, base, instruction, (0, 1, "爸爸"))
    assert result.status_code == 422
    assert not calls
    assert "plans" not in result.json()


def test_literal_containing_keep_words_is_not_a_guard(api):
    client, db, _, _ = api
    text = "不要改时间，照旧"
    result = _post(client, db, BASE, f"第一行第三列改成“{text}”，执行人不变", (0, 2, text))
    assert result.status_code == 200
    assert result.json()["plans"][0]["rows"][0] == ["08:00", "Aunt", text]


def test_protection_follows_original_time_not_patch_order(api):
    client, db, _, _ = api
    request = "调整安排，08:00的执行人不要动"
    for edits in [[(0, 0, "08:30"), (0, 1, "Dad")], [(0, 1, "Dad"), (0, 0, "08:30")]]:
        assert _post(client, db, BASE, request, *edits).status_code == 502
    assert _post(client, db, BASE, request, (0, 0, "08:30")).status_code == 200
