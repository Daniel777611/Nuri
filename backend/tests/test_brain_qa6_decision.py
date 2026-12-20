"""Replay a clarification with a correction through the real four-model prompt."""
import asyncio
from types import SimpleNamespace

import pytest

from backend import main
from backend.nuri_core import dialogue_reply
from backend.nuri_core.orchestrator import run_turn_context
from backend.tests.test_nuri_core import _ports, _route_turn


def _compile(text, *, first="我在想要不要换幼儿园。", question="是什么事让你开始考虑换幼儿园？",
             last="2026-12-20T02:59:20Z", now="2026-12-20T03:00:00Z"):
    transcript = [
        {"role": "user", "text": first, "created_at": last},
        {"role": "ai", "text": question, "created_at": last},
        {"role": "user", "text": text, "created_at": now},
    ]
    bundle = asyncio.run(run_turn_context(
        history=[{**m, "text": "ROUTER_REDACTED"} for m in transcript],
        identity_history=transcript, user_text=text, uid="test",
        context_hints={"children": [{"id": "c", "nickname": "米米"}]},
        ports=_ports(), route_turn=_route_turn,
    ))
    prompt, window = main._plan_prompt(SimpleNamespace(plan=bundle.plan))
    messages, _ = dialogue_reply.nuri_messages(
        transcript, system_prompt=prompt, history_window=window,
    )
    return bundle.plan, "\n".join(m["content"] for m in messages if m["role"] == "system")


@pytest.mark.parametrize("text", [
    "不是因为我接送累。她很喜欢现在的老师。我只是想判断有没有必要换，先不用教我怎么换。",
    "她很喜欢老师，也没有不适应。我还是拿不准要不要转。",
    "不是因为费用。",
    "我不想说原因。",
    "放学时间提早半小时，我下班赶不到。这样有没有必要换？",
])
def test_do_not_repeat_the_reason_question_after_clarification(text):
    plan, system = _compile(text)
    assert plan.reply_mode == "decision_review"
    assert not plan.proactive
    assert "不再问" in system and "只能是一个简短、开放的问句" not in system
    assert "只用一个自然的开放问题" not in system
    assert "紧急情况下" in system


def test_english_decline_and_question():
    plan, _ = _compile("It's not the commute. Should we change schools?",
                       first="I'm wondering whether to change schools.",
                       question="What made you consider a different school?")
    assert plan.reply_mode == "decision_review"


def test_no_why_without_permission_even_on_first_turn():
    for text in ["我该不该换班？不用再问我原因。", "Should we move schools? Please don't ask why."]:
        assert _compile(text, question="你好！")[0].reply_mode == "decision_review"


@pytest.mark.parametrize("text,overrides,expected", [
    ("我在想要不要换班。", {"question": "今天过得如何？"}, "decision"),
    ("要不要换班？", {"last": "2026-12-18T23:59:59Z"}, "decision"),
    ("换个话题，我要不要改作息？", {}, "decision"),
    ("孩子不呼吸，要不要换地方？", {}, ""),
    ("我只想说说，别再问了。", {}, "listen"),
    ("我下班太晚。请给我三个实际办法。", {}, ""),
    ("我只是想确认孩子现在的月龄。", {}, ""),
])
def test_do_not_blunt_safety_or_hijack_unrelated_tasks(text, overrides, expected):
    assert _compile(text, **overrides)[0].reply_mode == expected
