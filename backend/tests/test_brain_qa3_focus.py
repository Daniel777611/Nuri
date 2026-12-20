"""Response contracts that must survive real profile and directive assembly."""
import asyncio
from datetime import datetime, timezone

import pytest

from backend import family_plans
from backend.nuri_core import temporal
from backend.nuri_core.orchestrator import run_turn_context
from backend.tests.test_nuri_core import _ports, _route_turn


def _plan(text):
    return asyncio.run(run_turn_context(
        history=[{"role": "user", "text": text}], user_text=text,
        uid="synthetic", context_hints={"children": [{"id": "a", "nickname": "米米"}]},
        ports=_ports(), route_turn=_route_turn,
    )).plan


@pytest.mark.parametrize("text,expected", [
    ("我在考虑要不要换个幼儿园。", "不列可能动因"),
    ("I'm wondering whether to move schools.", "不列可能动因"),
    ("我只想说说，别给建议。", "不代述情绪"),
    ("Just listen, please.", "不代述情绪"),
    ("只给我一句跟孩子说的话", "不加前言"),
    ("Only one sentence please.", "不加前言"),
    ("今晚帮我排一个轮流整理玩具的清单", "相对时长"),
    ("Please make a checklist for tonight", "相对时长"),
])
def test_user_format_or_clarification_silences_unrelated_followups(text, expected):
    plan = _plan(text)
    assert not plan.proactive
    assert expected in plan.system_prompt("NURI")


def test_safety_is_not_overridden_by_listening():
    plan = _plan("孩子不呼吸。只想说说。")
    assert "不代述情绪" not in plan.system_prompt("NURI")
    assert not plan.proactive


def test_planning_uses_current_local_evening_and_keeps_durations():
    now = datetime(2026, 12, 20, 5, 12, tzinfo=timezone.utc)
    clock = temporal.prompt_block(temporal.build_context("America/Chicago", now_utc=now))
    assert "2026-12-19 23:12" in clock and "已过去" in clock
    assert "相对时长" in family_plans._INSTRUCTIONS
