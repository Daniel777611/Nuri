"""Alpha synthetic voice recall, retaining stable child slots through redaction."""
import asyncio
import json
from unittest.mock import AsyncMock

import pytest

from backend import alpha_voice_context as voice


CHILDREN = [
    {"id": "qa-slot-a", "nickname": "Milo"},
    {"id": "qa-slot-b", "nickname": "Luna", "notes": "喜欢自然探索", "birth_date": "2023-02-03"},
]


def read(monkeypatch, children, correction, *, share=False, role="user"):
    history = [{"role": role, "text": correction}, {"role": "ai", "text": "好。"},
               {"role": "user", "text": "带上绘本。"}, {"role": "user", "text": "出门要带什么？"}]
    facts = [{"category": "fact", "child_id": c["id"], "value": "周三出门"} for c in CHILDREN]
    facts.extend([
        {"category": "fact", "child_id": "qa-slot-b", "value": "带水杯；准备公园地图"},
        {"category": "preference", "value": "家长在周三出门"},
        {"category": "fact", "child_id": "removed", "value": "OLD_CHILD"},
    ])
    monkeypatch.setattr(voice.stores, "get_privacy", AsyncMock(return_value={"allow_history_training": True}))
    monkeypatch.setattr(voice.family_store, "load_profile", AsyncMock(return_value=({}, children)))
    monkeypatch.setattr(voice.family_store, "load_children", AsyncMock(return_value=children))
    monkeypatch.setattr(voice, "_recent_text", AsyncMock(return_value=history))
    monkeypatch.setattr(voice.family_store, "load_known_memories", AsyncMock(return_value=facts))
    monkeypatch.setattr(voice.family_store, "voice_standing_context", AsyncMock(return_value="孩子2：避免芝麻"))
    result = asyncio.run(voice.load_context(
        object(), "owner", "chat", AsyncMock(), share_profile=share, share_context=True))
    assert "qa-slot" not in result and "OLD_CHILD" not in result
    if not share:
        assert all(x not in result for x in ("Milo", "Luna", "2023-02-03"))
    data = json.loads(result)
    assert "避免芝麻" in data["standing_considerations"]
    assert not data["chat_summary"]
    return data


@pytest.mark.parametrize("share", [False, True])
@pytest.mark.parametrize("reverse", [False, True])
def test_only_the_named_child_loses_the_contradicted_fact(monkeypatch, share, reverse):
    children = CHILDREN[::-1] if reverse else CHILDREN
    data = read(monkeypatch, children, "Milo不是周三，是周五。", share=share)
    recalled = data["saved_memories"]
    assert f"孩子{2 if reverse else 1}：周三出门" not in recalled
    assert f"孩子{1 if reverse else 2}：周三出门" in recalled
    assert "家长在周三出门" in recalled
    for line in recalled.splitlines():
        if "公园地图" in line:
            assert f"孩子{1 if reverse else 2}：" in line
    assert "公园地图" in recalled


@pytest.mark.parametrize("share", [False, True])
def test_missing_first_child_details_do_not_renumber_the_second(monkeypatch, share):
    data = read(monkeypatch, [{"id": "qa-slot-a"}, CHILDREN[1]], "明天再说。", share=share)
    if share:
        profiles = data["confirmed_profile"]["children"]
        assert not profiles[0] and profiles[1]["nickname"] == "Luna"
    else:
        assert "孩子 2：" in data["confirmed_profile"] and "孩子 1：" not in data["confirmed_profile"]
    assert "孩子2" in data["child_stage"] and "孩子1" not in data["child_stage"]


@pytest.mark.parametrize("role,text", [
    ("ai", "Milo不是周三，是周五。"),
    ("user", "不是周三，是周五。"),
    ("user", "Milo和Luna不是周三，是周五吗？"),
])
def test_no_source_or_owner_guessing(monkeypatch, role, text):
    saved = read(monkeypatch, CHILDREN, text, role=role)["saved_memories"]
    assert "孩子1：周三出门" in saved and "孩子2：周三出门" in saved
