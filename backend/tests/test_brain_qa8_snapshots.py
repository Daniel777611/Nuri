"""Exercise the library and actual Office writers with synthetic, local revisions only."""

from copy import deepcopy
from io import BytesIO
from uuid import uuid4

from docx import Document
from openpyxl import load_workbook
import pytest

from backend import family_plans
from backend.tests.test_family_plans import PATH, api


HANDOFF = {
    "title": "周末交接 / Weekend 🏡",
    "columns": ["时间", "执行人", "行动", "完成标记"],
    "rows": [["08:00", "A", "确认清单", "□"], ["08:20", "B", "整理\r\n放好", "#N/A"]],
    "notes": ["先选一人带队\r\n轮到下一位时交接", "=A2"],
}


def _create(client, plan):
    result = client.post(PATH, json={"request_id": str(uuid4()), "plan": plan})
    assert result.status_code == 200, result.text
    return result.json()


def _next(saved, plan):
    return dict(id=saved["id"], version=saved["version"], request_id=str(uuid4()), plan=plan)


def _read_file(content, fmt, version):
    if fmt == "docx":
        doc = Document(BytesIO(content))
        assert f"v{version}" in doc.sections[0].header.paragraphs[0].text
        header, *rows = [[c.text for c in r.cells] for r in doc.tables[0].rows]
        title, *notes = [p.text for p in doc.paragraphs if p.text]
    else:
        book = load_workbook(BytesIO(content))
        sheet = book.active
        assert f"v{version}" in sheet.oddFooter.center.text
        assert all(cell.data_type == "s" for row in sheet for cell in row if cell.value is not None)
        title = sheet["A1"].value
        header, *values = [list(row) for row in sheet.iter_rows(min_row=2, values_only=True)]
        rows = [row for row in values if row[1] is not None]
        notes = [row[0] for row in values if row[1] is None]
    return {"title": title, "columns": header, "rows": rows, "notes": notes}


def _printable(source):
    text = deepcopy(source)
    text["rows"][1][2] = "整理\n放好"
    text["notes"][0] = "先选一人带队\n轮到下一位时交接"
    return text


@pytest.mark.parametrize("fmt", ["docx", "xlsx"])
def test_handoff_export_preserves_each_line_and_literal(api, fmt):
    client, _, _, calls = api
    saved = _create(client, HANDOFF)
    response = client.get(f"{PATH}/{saved['id']}/export?format={fmt}&version=1")
    assert response.status_code == 200 and not calls
    assert _read_file(response.content, fmt, 1) == _printable(HANDOFF)


def test_open_old_revision_and_restore_as_new_without_clobbering_history(api):
    client, db, user, calls = api
    first = _create(client, HANDOFF)
    url = f"{PATH}/{first['id']}"
    changed = deepcopy(first["plan"])
    changed["rows"][0][:2] = ["09:00", "B"]
    second = client.post(PATH, json=_next(first, changed)).json()
    assert second["version"] == 2
    old = client.get(url + "?version=1")
    assert old.status_code == 200 and old.json() == first
    assert "no-store" in old.headers["cache-control"] and client.get(url).json() == second
    assert client.get(url + "?version=3").status_code == 404
    assert client.post(PATH, json=_next(first, old.json()["plan"])).status_code == 409
    assert len(db.tables[family_plans.TABLE]) == 2  # preview and stale save are not writes
    restore = _next(second, old.json()["plan"])
    third = client.post(PATH, json=restore).json()
    assert third["version"] == 3 and third["plan"] == first["plan"]
    assert client.post(PATH, json=restore).json() == third
    assert client.get(PATH).json() == {"plans": [third]}
    for item in [first, second, third]:
        v = item["version"]
        assert client.get(url, params={"version": v}).json() == item
        for fmt in ["docx", "xlsx"]:
            response = client.get(url + "/export", params={"version": v, "format": fmt})
            assert f"-v{v}.{fmt}" in response.headers["content-disposition"]
            assert "no-store" in response.headers["cache-control"]
            assert _read_file(response.content, fmt, v) == _printable(item["plan"])
    user[0] = "u2"
    for suffix in ["", "?version=1", "/export?version=2&format=xlsx", "/export?version=3&format=docx"]:
        assert client.get(url + suffix).status_code == 404
    assert client.post(PATH, json=_next(third, first["plan"])).status_code == 404
    user[0] = "u1"
    assert client.delete(url).status_code == 204
    assert client.get(url + "?version=2").status_code == 404
    assert client.post(PATH, json=restore).status_code == 404
    assert not calls and db.tables[family_plans.TABLE] == []


@pytest.mark.parametrize("version", ["0", "-1", "2147483648"])
def test_invalid_versions_are_rejected_before_querying_storage(api, version):
    client, _, _, _ = api
    url = f"{PATH}/{uuid4()}"
    for suffix in ["", "/export?format=docx"]:
        assert client.get(url + suffix + ("&" if suffix else "?") + "version=" + version).status_code == 422


def test_wide_sheet_keeps_a_long_instruction_readable(api):
    client, _, _, _ = api
    wide = {"title": "交接班", "columns": list("甲乙丙丁戊己庚辛"),
            "rows": [["短"] * 7 + ["分组再轮换。" * 40]], "notes": []}
    saved = _create(client, wide)
    sheet = load_workbook(BytesIO(client.get(
        f"{PATH}/{saved['id']}/export?format=xlsx").content)).active
    assert sheet["H3"].value == wide["rows"][0][-1]
    assert sheet.page_setup.orientation == "landscape" and sheet.page_setup.fitToWidth == 1
    # At two width units per ideograph, a narrow 18-unit column needs
    # 32 lines. The previous 405-point cap could accommodate only 21.
    usable = sheet.column_dimensions["H"].width - 3
    assert int((sheet.row_dimensions[3].height - 15) // 18) * usable >= 480
