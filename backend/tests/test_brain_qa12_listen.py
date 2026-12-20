"""Synthetic contract checks for listening versus a current deliverable."""

import pytest

from backend.nuri_core.brain_v2 import conversation_mode


@pytest.mark.parametrize("text", [
    "请不要给我推荐视频了。我只想说说。",
    "我只想说说，先不要给我建议。",
    "先別給我建議，請聽我說就好。",
    "我现在不需要建议，只想倾诉。",
    "Please just hear me out; I don't want advice.",
    "I just want to vent. Please don’t give me suggestions.",
    "请先听我说，不要分析。",
])
def test_explicit_listening_and_refusal_do_not_become_a_deliverable(text):
    assert conversation_mode(text) == "listen"


@pytest.mark.parametrize("text", [
    "I don’t just want to vent; please find an article.",
    "I just want to talk, but now please find an article about sleep.",
    "刚才只想说说，现在请帮我找一篇文章。",
    "我不是只想傾訴，請給我具體步驟。",
    "先不要给我建议，但请找一篇可靠文章。",
    "I don't want advice; please give me a checklist.",
    "不要给建议只给我一篇文章",
    "Don't give me advice just find an article",
])
def test_current_positive_task_wins_over_listening_cues(text):
    assert conversation_mode(text) == ""


def test_negative_contrast_and_existing_decision_contract():
    assert conversation_mode("我不是只想说说，但现在还不需要建议。") == ""
    assert conversation_mode("要不要换作息？") == "decision"
    assert conversation_mode("请列出今晚三步清单") == ""
