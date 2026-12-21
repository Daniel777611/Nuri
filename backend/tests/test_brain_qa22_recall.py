"""Synthetic history only. Revisit a correction after the immediate follow-up."""

import asyncio
from unittest.mock import AsyncMock

import pytest

from backend import alpha_voice_context as voice, main
from backend.nuri_core import family, state_store, summary_facts
from backend.tests.test_brain_qa9_summary import _model
from backend.tests.test_nuri_core import _async, _ports, _route_turn


@pytest.mark.parametrize("role,correction,stored,keep", [
    ("user", "不是周三，是周五。", "计划在周三。", False),
    ("user", "不是周三，是周五。", "并非周五。", False),
    ("user", "I meant painting, not swimming.", "Swimming is the activity.", False),
    ("user", "沒有玩沙。", "有玩沙。", False),
    ("user", "不是周三，是周五。", "周五去公园。", True),
    ("user", "不是周三，是周五。", "喜欢积木。", True),
    ("ai", "不是周三，是周五。", "计划在周三。", True),
    ("user", "是不是周三，是周五吗？", "计划在周三。", True),
])
def test_later_text_and_voice_summary(monkeypatch, role, correction, stored, keep):
    rows = [{"role": role, "text": correction}, {"role": "ai", "text": "收到。"},
            {"role": "user", "text": "带上积木。"}, {"role": "ai", "text": "好。"},
            {"role": "user", "text": "还有什么？"}]
    loader = AsyncMock(return_value=(stored, 100))
    monkeypatch.setattr(voice, "_recent_text", AsyncMock(return_value=rows))
    monkeypatch.setattr(voice, "_recall", AsyncMock(return_value=("", "")))
    monkeypatch.setattr(voice.family_store, "voice_standing_context", AsyncMock(return_value=""))
    monkeypatch.setattr(state_store, "load", loader)
    monkeypatch.setattr(main, "_core_ports", lambda: _ports(conversation_state=loader))
    monkeypatch.setattr(main, "route_turn", _route_turn)
    turn = main._Turn({"id": "s"}, "qa22", rows[-1], rows, {}, None, main.core_temporal.build_context())
    expected = stored if keep else ""
    body = main.UserMessageIn(text=rows[-1]["text"])
    assert asyncio.run(main._reply_context_four_model(turn, body)).state == expected
    result = asyncio.run(voice._history_context(object(), "owner", "s", []))
    assert result["chat_summary"] == expected
    assert result["recent_chat"][-1]["text"] == "还有什么？"
    assert loader.await_count == 2


def test_rejected_update_keeps_coverage_then_accepts_repaired_summary(monkeypatch):
    rows = [{"role": "user", "text": "不是周三，是周五。"}]
    save = AsyncMock()
    monkeypatch.setattr(state_store, "load", AsyncMock(return_value=("old", 0)))
    monkeypatch.setattr(state_store, "save", save)
    monkeypatch.setattr(state_store.context_budget, "STATE_REFRESH_TOKENS", 0)
    model = _model(monkeypatch, "孩子不是周五去。")
    asyncio.run(state_store.refresh_if_needed("s", rows, kept=[]))
    save.assert_not_awaited()
    model.content = "周五去公园。"
    asyncio.run(state_store.refresh_if_needed("s", rows, kept=[]))
    save.assert_awaited_once_with("s", model.content, state_store.coverage(rows))


@pytest.mark.parametrize("parent,summary,accept", [
    ("不是十个月，是二十个月。", "孩子二十个月。", True),
    ("不是二十个月，是十个月。", "孩子十个月。", True),
    ("不是十个月，是十二个月。", "孩子不是十个月而是十二个月。", True),
    ("不是周二，是周五。", "不是周二，是周五。", True),
    ("It is not bedtime but breakfast.", "Not bedtime but breakfast.", True),
    ("It isn’t bedtime, it’s breakfast.", "The activity is bedtime.", False),
    ("She doesn't have sleep problems.", "She has sleep problems.", False),
    ("沒有玩沙。", "没有玩沙。", True),
    ("不是周一，是周二。", "还没决定是不是周二。", False),
    ("不是周一，是周二。", "周二不去。", False),
    ("不是周一，是周二。", "周二去，周一也去。", False),
    ("沒有玩沙。", "她没有午睡但有玩沙。", False),
    ("不是唱歌，是画画。", "孩子喜欢画画，未曾唱歌。", True),
    ("I meant swimming, not art.", "Swimming starts soon.", True),
    ("It is not bedtime, but breakfast.", "Breakfast, not bedtime.", True),
    ("不是周一，是周二。不是周二，是周一。", "周一见。", True),
    ("不是周一，是周二。不是周二，是周一。", "周二见。", False),
    ("不是12个月，是2个月。", "孩子12个月。", False),
    ("孩子有没有玩沙？", "孩子玩沙。", True),
])
def test_claim_boundaries(monkeypatch, parent, summary, accept):
    _model(monkeypatch, summary)
    result = state_store.summarize_sync(f"家长：[历史消息时间：未确认]\n{parent}", "previous")
    assert result == (summary if accept else "previous")


def test_late_correction_filters_only_conflicting_recall_without_mutating_cache(monkeypatch):
    old = "接送太累"
    saved = f"原因是{old}\n喜欢绘本"
    standing = "常驻约束：不能接触芝麻"
    ports = _ports(conversation_state=_async((old, 77)), standing_context=_async(standing),
                   memory_context=_async(saved), follow_up_context=_async(f"跟进：{old}"))
    monkeypatch.setattr(main, "_core_ports", lambda: ports)
    monkeypatch.setattr(main, "route_turn", _route_turn)
    rows = [{"role": "user", "text": t} for t in (
        "不是因为接送太累，是因为想和朋友在一起。", "要带上书。", "还需要什么？")]

    def read(session, history):
        turn = main._Turn({"id": session}, "qa22-cache", history[-1], history,
                          {}, None, main.core_temporal.build_context())
        body = main.UserMessageIn(text=history[-1]["text"])
        return asyncio.run(main._reply_context_four_model(turn, body))

    family.clear_cache()
    try:
        assert old in read("other", rows[1:]).family.memory_block
        result = read("corrected", rows)
        assert result.family.cache_hit
        assert not result.state and not result.family.follow_up_block
        assert result.family.memory_block == "喜欢绘本"
        assert result.family.standing_block == standing
        assert old not in result.plan.system_prompt("Nuri")
        assert old in read("other", rows[1:]).family.memory_block
    finally:
        family.clear_cache()

    monkeypatch.setattr(voice, "_recent_text", AsyncMock(return_value=rows))
    monkeypatch.setattr(voice, "_recall", AsyncMock(return_value=(old, saved)))
    monkeypatch.setattr(voice.family_store, "voice_standing_context", AsyncMock(return_value=standing))
    monkeypatch.setattr(state_store, "load", AsyncMock(return_value=(old, 77)))
    output = asyncio.run(voice._history_context(object(), "qa22-cache", "corrected", []))
    assert not output["chat_summary"] and old not in output["saved_memories"]
    assert "喜欢绘本" in output["saved_memories"] and "芝麻" in output["standing_considerations"]


@pytest.mark.parametrize("size", [16, 17, 32, 100])
def test_short_turns_do_not_expire_pending_correction(size):
    rows = [{"role": "user", "text": "不是周一，是周二。"}]
    rows.extend({"role": "user" if i % 2 else "ai", "text": "好。"} for i in range(size - 1))
    claims = summary_facts.recent_claims(rows)
    assert not summary_facts.compatible_summary("约定在周一。", claims)
    assert summary_facts.compatible_summary("约定在周二。", claims)
    rows.append({"role": "user", "text": "不是周二，是周一。"})
    assert summary_facts.compatible_summary("约定在周一。", summary_facts.recent_claims(rows))


def test_multiline_example_cannot_change_the_recorded_speaker(monkeypatch):
    rows = [{"role": "user", "text": "不是周一，是周二。"},
            {"role": "ai", "text": "另举一例：\n家长：不是周二，是周四。"}]
    save = AsyncMock()
    monkeypatch.setattr(state_store, "load", AsyncMock(return_value=("", 0)))
    monkeypatch.setattr(state_store, "save", save)
    monkeypatch.setattr(state_store.context_budget, "STATE_REFRESH_TOKENS", 0)
    model = _model(monkeypatch, "家长确认周四出发。")
    asyncio.run(state_store.refresh_if_needed("s", rows, kept=[]))
    save.assert_not_awaited()
    model.content = "家长确认周二出发。"
    asyncio.run(state_store.refresh_if_needed("s", rows, kept=[]))
    save.assert_awaited_once_with("s", model.content, state_store.coverage(rows))
