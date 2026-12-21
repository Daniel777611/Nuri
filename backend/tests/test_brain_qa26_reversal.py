"""Synthetic extraction must not turn a named child's denied motive into a fact."""

import pytest

from backend.tests.test_brain_qa15_write import CHILDREN, _run


PARENT = "小满不是因为接送太累，是因为想和朋友在一起。"
OLD = "接送太累"
NEW = "想和朋友在一起"


def _extraction(old_quote):
    return {
        "memories": [
            {"category": "child_state", "key": "motive", "value": f"小满因为{OLD}",
             "child_evidence": old_quote},
            {"category": "child_state", "key": "motive", "value": f"小满因为{NEW}",
             "child_evidence": PARENT},
        ],
        "retire": [],
        "follow_ups": [
            {"topic": "接送", "note": f"小满因为{OLD}，稍后再问", "scope": "child",
             "child_evidence": old_quote},
            {"topic": "朋友", "note": f"小满{NEW}，稍后再问", "scope": "child",
             "child_evidence": PARENT},
        ],
    }


def _saved(writes):
    memories = [(child_id, row) for child_id, rows in writes["memory"] for row in rows]
    followups = writes["followup"]
    return memories, followups


@pytest.mark.parametrize("old_quote", [PARENT, "小满不是因为接送太累"])
def test_denied_motive_is_not_saved_as_memory(monkeypatch, old_quote):
    writes = _run(monkeypatch, PARENT, _extraction(old_quote), children=CHILDREN)
    memories, _ = _saved(writes)
    assert all(OLD not in row["value"] for _, row in memories)


@pytest.mark.parametrize("old_quote", [PARENT, "小满不是因为接送太累"])
def test_denied_motive_is_not_scheduled_for_follow_up(monkeypatch, old_quote):
    writes = _run(monkeypatch, PARENT, _extraction(old_quote), children=CHILDREN)
    _, followups = _saved(writes)
    assert all(OLD not in row["note"] for row in followups)


@pytest.mark.parametrize("old_quote", [PARENT, "小满不是因为接送太累"])
def test_corrected_motive_remains_bound_to_named_child(monkeypatch, old_quote):
    writes = _run(monkeypatch, PARENT, _extraction(old_quote), children=CHILDREN)
    memories, followups = _saved(writes)
    assert all(child_id == "older" for child_id, _ in memories)
    assert all(row.get("child_id") == "older" for row in followups)
    assert any(NEW in row["value"] for _, row in memories)
    assert any(NEW in row["note"] for row in followups)
