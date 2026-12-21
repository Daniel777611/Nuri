"""Check correction ownership in typed chat and the chat-to-voice handoff."""
import asyncio
from unittest.mock import AsyncMock

import pytest

from backend import alpha_voice_context as voice
from backend.tests.test_brain_qa9_corrections import CHILDREN, NOW, context, msg


@pytest.mark.parametrize("count", [1, 2])
@pytest.mark.parametrize("delay", [False, True])
@pytest.mark.parametrize("correction,keep", [
    ("朋友的孩子不是因为接送太累，是因为要上课。", True),
    ("Milo不去。朋友的孩子不是因为接送太累，是因为要上课。", True),
    ("朋友的孩子不是因为接送太累，是因为要上课。Milo另说。", True),
    ("Milo不是因为接送太累，是因为要上课。", False),
    ("Milo不是因为接送太累，是因为要上课。朋友的孩子也来。", False),
])
def test_correcting_someone_elses_child_does_not_hide_own_facts(count, delay, correction, keep):
    rows = [msg(correction)] + ([msg("带上水壶。")] if delay else []) + [msg("那Milo呢？", NOW)]
    result = context(rows, CHILDREN[:count])
    assert bool(result.family.memory_block) == keep
    assert bool(result.family.follow_up_block) == keep
    assert bool(result.state) == (keep and count == 1)


@pytest.mark.parametrize("question,personal", [
    ("Milo不去。朋友的孩子周末怎么安排？", False),
    ("Milo不去。两个孩子周末怎么安排？", False),
    ("Milo和其他孩子一起玩吗？", True),
    ("朋友的孩子不去。Milo怎么办？", True),
])
@pytest.mark.parametrize("count", [1, 2])
def test_voice_handoff_keeps_constraints_without_loading_wrong_recall(monkeypatch, question, personal, count):
    recall = AsyncMock(return_value=("记忆乙", ""))
    summary = AsyncMock(return_value=("摘要甲", 100))
    monkeypatch.setattr(voice, "_recent_text", AsyncMock(return_value=[msg(question)]))
    monkeypatch.setattr(voice, "_recall", recall)
    monkeypatch.setattr(voice.state_store, "load", summary)
    monkeypatch.setattr(voice.family_store, "voice_standing_context", AsyncMock(return_value="常驻约束"))
    result = asyncio.run(voice._history_context(object(), "tester", "chat", CHILDREN[:count]))
    assert result["standing_considerations"] == "常驻约束"
    assert result["recent_chat"]
    assert bool(result["saved_memories"]) == personal
    assert bool(result["chat_summary"]) == (personal and count == 1)
    assert recall.await_count == int(personal)
    assert summary.await_count == int(personal and count == 1)
