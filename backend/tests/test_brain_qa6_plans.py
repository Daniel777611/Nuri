"""Offline plan candidates: different household actions vs. new presentation only."""
import json

import pytest

from backend import family_plans as plans
from backend.tests.test_family_plans import PATH, SOURCE, api


def _table(headers, rows, title="晚间交接"):
    return dict(title=title, columns=headers, rows=rows, notes=[])


def _compare(a, b, *rest):
    items = [a, b, *rest]
    return plans._draft_result(plans.Draft(**SOURCE, variants=len(items)), {"plans": items})


FIRST = _table(["家长", "孩子", "注意事项"],
               [["收小件", "推小车", "注意地面"], ["收积木", "送玩偶回家", "慢慢走"]])


@pytest.mark.parametrize("same", [
    _table(["孩子", "大人"], [["推小车", "收小件"], ["送玩偶回家", "收积木"]]),
    _table(["家长", "孩子", "备注"], [["收小件。", "推小车", "准备"], ["收积木", "送玩偶回家！", "完成"]]),
    _table(["家长", "孩子", "完成标准"], [["收小件", "推小车", "地面没有零件"], ["收积木", "送玩偶回家", "玩具归位"]]),
    _table(["大人", "小朋友", "注意事项", "打勾"], [["收小件", "推小车", "保持通道畅通", "□"], ["收积木", "送玩偶回家", "结束", "□"]]),
])
def test_caption_checkbox_and_notes_are_not_second_workflows(same):
    with pytest.raises(ValueError, match="distinct"):
        _compare(FIRST, same)


def test_changes_to_who_does_what_survive_column_reordering():
    a = _table(["妈妈", "爸爸"], [["洗杯子", "整理书包"], ["收餐具", "选绘本"]])
    b = _table(["妈妈", "爸爸"], [["整理书包", "洗杯子"], ["选绘本", "收餐具"]])
    assert len(_compare(a, b)) == 2
    renamed = _table(["爸爸", "妈妈"], [["整理书包", "洗杯子"], ["选绘本", "收餐具"]])
    with pytest.raises(ValueError):
        _compare(a, renamed)


def test_english_notes_and_reordered_fields_cannot_pad_three_options():
    a = _table(
        ["Activity", "Notes"], [["Draw", "a"], ["Read", "b"]])
    b = _table(["Activity", "Time"], [["Read", "5 pm"], ["Draw", "6 pm"]])
    c = _table(["Check", "Activity"], [["☐", "draw."], ["☐", "Read"]])
    with pytest.raises(ValueError):
        _compare(a, b, c)


def test_single_call_assigns_different_goals_but_keeps_public_contract(api):
    client, db, _, calls = api
    alternate = _table(["家长", "孩子"], [["检查安全", "挑一件玩具"], ["示范收纳", "轮流放回"]])
    db.generated["plans"] = [FIRST, alternate]
    response = client.post(PATH + "/drafts", json={**SOURCE, "variants": 2})
    assert response.status_code == 200 and response.json()["plans"] == [FIRST, alternate]
    assert len(calls) == 1
    data = json.loads(calls[0]["messages"][-1]["content"])
    assert len(set(data["variant_goals"])) == 2
    assert "help" not in str(data) and "session_id" not in data
    assert client.get(PATH).json() == {"plans": []}


def test_duplicate_in_disguise_cannot_reach_library_or_trigger_paid_retry(api):
    client, db, _, calls = api
    db.generated["plans"] = [FIRST, _table(["家长", "孩子"], [r[:2] for r in FIRST["rows"]])]
    response = client.post(PATH + "/drafts", json={**SOURCE, "variants": 2})
    assert response.status_code == 502
    assert len(calls) == 1 and client.get(PATH).json()["plans"] == []
