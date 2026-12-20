"""Pure, conservative turn grounding for Brain V2.

Only the parent's words and the account's own child profiles can establish a
child target. A guess from the youngest child's age is never an identity.
"""
from __future__ import annotations

import re
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from typing import Sequence

from backend.nuri_core import family_store


@dataclass(frozen=True)
class TurnGrounding:
    child: dict | None = None
    ambiguous: bool = False
    corrected: bool = False
    direct_task: bool = False

    def instruction(self) -> str:
        if self.ambiguous:
            return (
                "家里有多个孩子，当前指代不清，资料暂不带入。安全处置优先。"
                "如果回答取决于具体孩子，先只问一个问题：指的是哪位孩子？"
                "只需昵称，不问年龄或生日；不推测原因或感受，不提前给具体干预步骤。"
                "全家通用或无需区分孩子的请求直接完成，不多问。"
            )
        parts = []
        if self.child:
            parts.append(
                f"这一轮明确对象是{self.child.get('nickname') or '该孩子'}。"
                "年龄、家庭记忆和后续跟进只按这个对象解释，其他孩子的事实不可移用。"
            )
        if self.corrected:
            parts.append("家长本轮纠正高于旧摘要和旧记忆；立即按新说法作答，不复述已被纠正的旧事实。")
        if self.direct_task:
            parts.append("家长提出明确任务：先直接交付所求答案或步骤；只在缺少会改变答案的关键事实时问一个最小问题。")
        return "".join(parts)


_CORRECTION = re.compile(r"(?<!是)不是|并非|搞错|说错|纠正|其实是|应该是|not\s+.*but|I meant", re.I)
_DIRECT = re.compile(
    r"(?:^|[。！？!?；;，,\n]\s*)(?:请|帮我|给我|列出|写一|告诉我|怎么|如何|能否|可不可以|"
    r"please\b|how\b|what\b|give me\b|list\b|show me\b)", re.I,
)
_PRONOUN = re.compile(r"他|她|这个孩子|那个孩子|宝宝|孩子|\b(?:he|she|my child)\b", re.I)
_NEGATED = re.compile(r"(?:(?<!是)不是|并非|说的不是|\bnot\b)\s*[^，,。；;!?！？]{0,12}", re.I)
_TARGET_RESET = re.compile(
    r"(?:(?<!是)不是|并非|不说|别说|不再说)\s*(?:他|她|这个孩子|那个孩子|前面那个孩子)|"
    r"(?:另一个|另外一个|其他|别的|换个|换一个)\s*(?:孩子|宝宝)|"
    r"\b(?:not (?:him|her)|(?:my |the )?other child)\b", re.I,
)
_TOPIC_RESET = re.compile(r"换个(?:话题|问题)|说点别的|\b(?:different topic|switch topics)\b", re.I)
_FRESH_REFERENCE = timedelta(hours=24)
_PAST_FRAME = re.compile(r"之前|以前|原来|过去|昨天|上周|上个月|先前|刚才|earlier|previously", re.I)
_CURRENT_FRAME = re.compile(r"今天|现在|目前|这次|接下来|换成|改成|改问|now|today|currently", re.I)

# Narrow cues only. Do not turn the user's words into system instructions,
# infer a motive, or assume that an earlier constraint is still in force.
_LISTEN = re.compile(
    r"只(?:是)?想(?:和你|跟你)?(?:说说|說說|倾诉|傾訴|吐槽|聊聊而已)|听我说就好|"
    r"\b(?:just listen|just (?:want|need) to vent)\b", re.I,
)
_DECIDE = re.compile(
    r"要不要|有没有必要|有沒有必要|该不该|該不該|是否(?:要|应该|需要)|"
    r"\b(?:should (?:we|I)|whether to|do (?:I|we) need to)\b", re.I,
)
_ONE_LINE = re.compile(
    r"(?:只|就|仅|僅)(?:需|要|用|给我|給我|给|回|说|写)?一(?:句|行)|"
    r"\b(?:(?:only|just|exactly|in) (?:one|1) (?:sentence|line)|one sentence only)\b", re.I,
)
_SCHEDULE = re.compile(
    r"计划表|作息表|时间表|日程表|(?:今晚|今天|现在|马上|今日|今夜).{0,50}(?:清单|分工|步骤|安排|流程|规划|时间)|"
    r"(?:清单|分工|步骤|安排|流程|规划|时间).{0,40}(?:今晚|今天|现在|马上)|"
    r"\b(?:timetable|schedule|(?:plan|checklist) for (?:tonight|today))\b", re.I,
)


_DELIVERABLE = re.compile(
    r"(?:请|帮我|希望你|能否|具体|直接).{0,8}(?:列|写|讲|说[明一下]|给|告诉|建议|比较|分析)|"
    r"(?:比较表|对比表|清单|计划表|评估表|作息表)|"
    r"\b(?:give me|list the|help me (?:write|make)|compare the)\b", re.I,
)
_NOT_LISTEN = re.compile(
    r"(?:不是|不止|不只是|并非|并不|不光)只?(?:是)?想|"
    r"\b(?:don't|do not|not)\s+just (?:listen|want|need)\b", re.I,
)


def conversation_mode(text: str) -> str:
    """Choose the response contract, not the answer or the parent's reason."""
    if _DELIVERABLE.search(text) or _ONE_LINE.search(text):
        return ""
    if _LISTEN.search(text) and not _NOT_LISTEN.search(text):
        return "listen"
    return "decision" if _DECIDE.search(text) else ""


def reply_focus(text: str) -> str:
    """Flag turns where advice, a follow-up or invented context would distract."""
    hints = []
    mode = conversation_mode(text)
    if mode == "listen":
        hints.append("若此刻只想倾诉，简短陪伴即可；不代述情绪，不总结矛盾，不建议、不追问。")
    elif mode == "decision":
        hints.append(
            "若家长在考虑改变，先看家长自己有没有说出动因（你的猜测、先前选项和被否定的理由都不算）。"
            "缺动因且影响判断时，整条回复只用一个自然的开放问题问缘由；不列可能动因，不给例子、分析或倾向。"
            "动因已明确或可直接回答的事实问题不要反问。"
        )
    if _ONE_LINE.search(text):
        hints.append("只要一句话时，只输出可直接使用的那句话；不加前言、解释、引号或追问。")
    if _SCHEDULE.search(text):
        hints.append(
            "安排当天任务时，没有指定开始钟点就用相对时长（从开始起第几分钟），不要编钟点。"
            "遵守指定步骤数和分工；不假定还有另一名大人在场。幼儿只做适龄的简单动作，细小零件由成人处理。"
        )
    return "".join(hints)


def _timestamp(message: dict) -> datetime | None:
    raw = (message or {}).get("created_at")
    if not raw:
        return None
    try:
        stamp = datetime.fromisoformat(str(raw).replace("Z", "+00:00"))
        return stamp if stamp.tzinfo else stamp.replace(tzinfo=timezone.utc)
    except (TypeError, ValueError):
        return None


def ground_turn(history: Sequence[dict], user_text: str, children: Sequence[dict]) -> TurnGrounding:
    text = str(user_text or "").strip()
    rows = list(children or [])
    mentioned = family_store.child_mentions(text, rows)
    corrected = bool(_CORRECTION.search(text))
    direct = bool(_DIRECT.search(text))
    if mentioned:
        # “不是小满” is evidence *against* selecting that profile. Do not
        # infer a sibling merely by elimination, even in a two-child family.
        clauses = re.split(r"而是|应该是|其实是|其實是|\bbut\b|\bI meant\b|[，,。；;!?！？]", text, flags=re.I)
        excluded = [c for clause in clauses for neg in _NEGATED.findall(clause)
                    for c in family_store.child_mentions(neg, rows)]
        if excluded:
            choices = [c for c in mentioned if c not in excluded]
            if len(choices) == 1:
                return TurnGrounding(choices[0], corrected=True, direct_task=direct)
            return TurnGrounding(ambiguous=True, corrected=True, direct_task=direct)
        if len(mentioned) > 1:
            # A completed earlier clause cannot compete with the current
            # problem clause. Two live questions still remain ambiguous.
            clauses = [c.strip() for c in re.split(r"[，,。；;!?！？]", text) if c.strip()]
            named_clauses = [(c, family_store.child_mentions(c, rows)) for c in clauses]
            named_clauses = [(c, names) for c, names in named_clauses if names]
            if len(named_clauses) > 1:
                current_clause, current_names = named_clauses[-1]
                earlier = [c for c, _names in named_clauses[:-1]]
                if len(current_names) == 1 and all(
                    family_store.is_explicit_resolution(c) or _PAST_FRAME.search(c)
                    for c in earlier
                ) and (
                    all(family_store.is_explicit_resolution(c) for c in earlier)
                    or _CURRENT_FRAME.search(current_clause)
                ):
                    return TurnGrounding(current_names[0], corrected=corrected, direct_task=direct)
    if len(mentioned) == 1:
        return TurnGrounding(mentioned[0], corrected=corrected, direct_task=direct)
    if len(mentioned) > 1:
        return TurnGrounding(ambiguous=True, corrected=corrected, direct_task=direct)
    if len(rows) == 1:
        return TurnGrounding(rows[0], corrected=corrected, direct_task=direct)
    if len(rows) > 1 and (_TARGET_RESET.search(text) or
                          (_TOPIC_RESET.search(text) and _PRONOUN.search(text))):
        return TurnGrounding(ambiguous=True, corrected=corrected, direct_task=direct)
    if len(rows) > 1 and _PRONOUN.search(text):
        # Only the current turn can set the clock. An identical question
        # somewhere earlier in the history must not revive an old target.
        last = (history[-1] or {}) if history else {}
        current_stamp = (_timestamp(last) if last.get("role") == "user"
                         and str(last.get("text") or "").strip() == text else None)
        current_stamp = current_stamp or datetime.now(timezone.utc)
        for message in reversed(list(history or ())[-8:]):
            if (message or {}).get("role") != "user":
                continue
            prior = str((message or {}).get("text") or "")
            if prior == text:
                continue
            if not family_store.child_mentions(prior, rows):
                if _TARGET_RESET.search(prior) or _TOPIC_RESET.search(prior):
                    break
                continue
            prior_stamp = _timestamp(message)
            if prior_stamp and not timedelta(0) <= current_stamp - prior_stamp <= _FRESH_REFERENCE:
                return TurnGrounding(ambiguous=True, corrected=corrected, direct_task=direct)
            previous = ground_turn([], prior, rows)
            if previous.child:
                return TurnGrounding(previous.child, corrected=corrected, direct_task=direct)
            if previous.ambiguous:
                break
        return TurnGrounding(ambiguous=True, corrected=corrected, direct_task=direct)
    return TurnGrounding(corrected=corrected, direct_task=direct)
