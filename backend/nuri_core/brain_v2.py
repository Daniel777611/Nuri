"""Pure, conservative turn grounding for Brain V2.

Only the parent's words and the account's own child profiles can establish a
child target. A guess from the youngest child's age is never an identity.
"""
from __future__ import annotations

import re
from dataclasses import dataclass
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
                "这一轮无法可靠确定在说哪个孩子。先给不依赖孩子身份的安全短答，"
                "只问一个能区分对象的问题；不要套用最小孩子或另一位孩子的年龄、记忆与跟进。"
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


_CORRECTION = re.compile(r"不是|并非|搞错|说错|纠正|其实是|应该是|not\s+.*but|I meant", re.I)
_DIRECT = re.compile(r"^(请|帮我|给我|列出|写一|告诉我|怎么|如何|能否|可不可以|please|how|what)", re.I)
_PRONOUN = re.compile(r"他|她|这个孩子|那个孩子|宝宝|孩子|\b(?:he|she|my child)\b", re.I)
_NEGATED = re.compile(r"(?:不是|并非|不是说|说的不是|\bnot\b)\s*[^，,。；;!?！？]{0,12}", re.I)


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
    if len(mentioned) == 1:
        return TurnGrounding(mentioned[0], corrected=corrected, direct_task=direct)
    if len(mentioned) > 1:
        return TurnGrounding(ambiguous=True, corrected=corrected, direct_task=direct)
    if len(rows) == 1:
        return TurnGrounding(rows[0], corrected=corrected, direct_task=direct)
    if len(rows) > 1 and _PRONOUN.search(text):
        for message in reversed(list(history or ())[-8:]):
            if (message or {}).get("role") != "user":
                continue
            prior = str((message or {}).get("text") or "")
            if prior == text:
                continue
            if not family_store.child_mentions(prior, rows):
                continue
            previous = ground_turn([], prior, rows)
            if previous.child:
                return TurnGrounding(previous.child, corrected=corrected, direct_task=direct)
            if previous.ambiguous:
                break
        return TurnGrounding(ambiguous=True, corrected=corrected, direct_task=direct)
    return TurnGrounding(corrected=corrected, direct_task=direct)
