"""Synthetic family-plan revisions: strict targets, transient drafts, pinned exports."""
import io
from uuid import uuid4

import pytest
from docx import Document
from openpyxl import load_workbook

from backend.tests.test_family_plans import PATH, SOURCE, api


BASE = {"title": "Schedule", "columns": ["Time", "Caregiver", "Activity"],
        "rows": [["08:00", "Mom", "Read"], ["09:00", "Aunt", "Art"]], "notes": []}
CN = {**BASE, "columns": ["时间", "照护者", "活动"]}
TW = {**BASE, "columns": ["時間", "照護者", "活動"]}
DRAFT = PATH + "/drafts"


def _patches(*changes):
    return {"edits": [dict(row=r, column=c, value=v) for r, c, v in changes],
            "clarification": ""}


@pytest.mark.parametrize("base,request_text", [
    (BASE, 'Change 08:00 Caregiver to Dad; change 09:00 Activity to "Read, sing and play".'),
    (BASE, 'Change row 1, column 2 to Dad and change row 2, column 3 to "Read, sing and play".'),
    (BASE, 'Change row 1 column 2 to Dad. Change row 2 column 3 to "Read, sing and play".'),
    (CN, "把08:00的照护者改成Dad，09:00的活动改为“Read, sing and play”，其他不变"),
    (TW, "把08:00的照護者改為Dad；09:00的活動換成「Read, sing and play」。"),
])
@pytest.mark.parametrize("invalid", ["partial", "crossed", "wrong", "extra", "no-op", "valid"])
def test_compound_edit_is_all_or_nothing(api, base, request_text, invalid):
    client, db, _, calls = api
    a, b = (0, 1, "Dad"), (1, 2, "Read, sing and play")
    db.generated = _patches(*{
        "partial": [a],
        "crossed": [(0, 2, b[2]), (1, 1, a[2])],
        "wrong": [a, (1, 2, "Read")],
        "extra": [a, b, (0, 2, "Outside")],
        "no-op": [a, (1, 2, "Art")],
        "valid": [b, a],
    }[invalid])
    response = client.post(DRAFT, json={**SOURCE, "base": base, "instruction": request_text})
    assert len(calls) == 1
    assert client.get(PATH).json()["plans"] == []
    if invalid == "valid":
        assert response.status_code == 200
        assert response.json()["plans"] == [
            {**base, "rows": [["08:00", "Dad", "Read"], ["09:00", "Aunt", b[2]]]}
        ]
    else:
        assert response.status_code == 502
        assert "plans" not in response.json()


@pytest.mark.parametrize("kind", ["docx", "xlsx"])
def test_two_literal_edits_survive_explicit_save_without_rewriting_v1(api, kind):
    client, db, _, calls = api
    saved = client.post(PATH, json={"request_id": str(uuid4()), "plan": CN}).json()
    root = PATH + "/" + saved["id"]
    activity = "Walk to school, then read"
    db.generated = _patches((1, 2, activity), (0, 1, "爸爸"))
    result = client.post(DRAFT, json={**SOURCE, "base": CN, "instruction":
        f'把第一行第二列改成爸爸；第二行第三列改成“{activity}”。'})
    assert result.status_code == 200 and len(calls) == 1
    assert client.get(root).json()["version"] == 1
    new = client.post(PATH, json={"id": saved["id"], "version": 1, "request_id": str(uuid4()),
                                  "plan": result.json()["plans"][0]})
    assert new.status_code == 200 and new.json()["version"] == 2
    for version, expected in [(1, CN["rows"]), (2, [["08:00", "爸爸", "Read"], ["09:00", "Aunt", activity]])]:
        file = client.get(f"{root}/export?format={kind}&version={version}")
        assert file.status_code == 200 and "no-store" in file.headers["cache-control"]
        buf = io.BytesIO(file.content)
        if kind == "docx":
            table = Document(buf).tables[0]
            rows = [[cell.text for cell in row.cells] for row in table.rows[1:]]
        else:
            sheet = load_workbook(buf).active
            rows = [list(line) for line in sheet.iter_rows(min_row=3, max_row=4, values_only=True)]
        assert rows == expected


@pytest.mark.parametrize("instruction", [
    "Change row 1 column 2 to Dad; do not change row 2 column 3 to Read",
    "Don't change row 2 column 3 to Read, change row 1 column 2 to Dad",
    "把第一行第二列改成Dad，不要把第二行第三列改成Read",
])
@pytest.mark.parametrize("extra", [False, True])
def test_prohibition_is_not_an_edit(api, instruction, extra):
    client, db, _, _ = api
    changes = [(0, 1, "Dad")]
    if extra:
        changes.append((1, 2, "Read"))
    db.generated = _patches(*changes)
    result = client.post(DRAFT, json={**SOURCE, "base": BASE, "instruction": instruction})
    assert result.status_code == (502 if extra else 200)


@pytest.mark.parametrize("instruction", [
    'Change Caregiver to "08:00"; change 09:00 Activity to "Read"',
    "Change row 1 column 2 to Dad; change row 1 column 2 to Bob",
    "Do not change row 1 column 2 to Dad",
    "Do not change row 1, column 2 to Dad",
    "不要把第一行，第二列改成Dad",
    "Don't change row 2, column 3",
    "Change row 1 column 2 to Dad; do not change row 1 column 2 to Dad",
    "Change row 1 column 2 to Dad; row 99 column 3 to Read",
    "不要修改第一行第二列",
])
def test_ambiguous_or_conflicting_targets_need_clarification(api, instruction):
    client, db, _, calls = api
    db.generated = _patches((0, 1, "08:00"), (1, 2, "Read"))
    result = client.post(DRAFT, json={**SOURCE, "base": BASE, "instruction": instruction})
    assert result.status_code == 422
    assert not calls
    assert client.get(PATH).json()["plans"] == []


@pytest.mark.parametrize("activity", ["Go to school", "Read books"])
def test_multiword_value_is_bound_to_its_own_cell(api, activity):
    client, db, _, _ = api
    request = {**SOURCE, "base": BASE,
               "instruction": f"Change row 1 column 3 to {activity}; row 2 column 2 to Bob"}
    for actual, status in [(activity, 200), ("Wrong", 502)]:
        db.generated = _patches((0, 2, actual), (1, 1, "Bob"))
        assert client.post(DRAFT, json=request).status_code == status


@pytest.mark.parametrize("instruction", [
    "Do not change row 2 column 3; change row 1 column 2 to Dad",
    "Do not change row 2, column 3; change row 1, column 2 to Dad",
    "Change row 1 column 2 to Dad and don't change row 2 column 3",
    "第二行第三列不要改，第一行第二列改成Dad",
])
def test_keep_clause_does_not_cancel_an_unrelated_change(api, instruction):
    client, db, _, _ = api
    data = {**SOURCE, "base": BASE, "instruction": instruction}
    db.generated = _patches((0, 1, "Dad"))
    assert client.post(DRAFT, json=data).status_code == 200
    db.generated = _patches((0, 1, "Dad"), (1, 2, "Dad"))
    assert client.post(DRAFT, json=data).status_code == 502


def test_three_edits_can_mix_coordinate_styles(api):
    client, db, _, _ = api
    instruction = "I want to change row 1 column 2 to Dad; 09:00 Activity to Read books; row 1 column 1 to 08:15."
    data = {**SOURCE, "base": BASE, "instruction": instruction}
    db.generated = _patches((1, 2, "Read books"), (0, 0, "08:15"), (0, 1, "Dad"))
    assert client.post(DRAFT, json=data).status_code == 200
    db.generated["edits"].pop()
    assert client.post(DRAFT, json=data).status_code == 502
