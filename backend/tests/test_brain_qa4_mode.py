"""Verify the actual four-model messages, not a substring in an unused rule."""
from types import SimpleNamespace

import pytest

from backend import family_plans, main
from backend.nuri_core import dialogue_reply, exemplars
from backend.tests.test_brain_qa3_focus import _plan


def _compiled(text):
    plan = _plan(text)
    prompt, window = main._plan_prompt(SimpleNamespace(plan=plan))
    messages, count = dialogue_reply.nuri_messages(
        [{"role": "user", "text": text}], system_prompt=prompt, history_window=window,
    )
    return plan, messages, count


@pytest.mark.parametrize("text,mode", [
    ("我在想要不要换幼儿园。", "decision"),
    ("不是接送累，我只是想判断有没有必要换班。", "decision"),
    ("应该留在现在的班吗？我只想说说，先不用建议。", "listen"),
    ("Please just listen.", "listen"),
    ("I'm considering whether to switch schools.", "decision"),
])
def test_conversational_turns_have_no_advice_template(monkeypatch, text, mode):
    monkeypatch.setattr(exemplars, "ENABLED", True)
    plan, messages, count = _compiled(text)
    assert count == 0 and not plan.proactive
    assert plan.reply_mode == mode
    assert "紧急情况下" in messages[0]["content"]
    assert "答案或判断" not in messages[0]["content"]
    assert "quick_replies" in messages[0]["content"]
    assert not any(d.mode == "advisory" for d in plan.directives)
    assert messages[-1]["content"] == text


@pytest.mark.parametrize("text", [
    "怎么判断要不要换园？请给我一个比较表。",
    "孩子不呼吸。先别提建议，只想说说。",
    "我不是只想说说，请明确告诉我怎么做。",
    "我不是只想说说而已。",
    "我只想说说我的情况，帮我列出三个办法。",
    "我下班晚了，有什么可行的具体办法？",
])
def test_concrete_task_or_risk_keeps_normal_contract(text):
    plan, messages, _ = _compiled(text)
    assert not plan.reply_mode
    assert dialogue_reply.NURI_JSON_SUFFIX in messages[0]["content"]


def test_alternatives_need_a_distinct_workflow():
    assert "执行路径" in family_plans._INSTRUCTIONS
