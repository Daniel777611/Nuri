"""Literal, bounded checks on explicit parent corrections, not a fact extractor."""
from __future__ import annotations

import re
from collections.abc import Iterable, Sequence
from datetime import datetime

from backend.nuri_core import brain_v2, family_store

# These are short, explicit alternatives, not general natural language inference.
# Keep spaces inside English terms and match the *whole* replacement.
_TERM = r"[^，,。.；;？?！!\n]{1,48}"
_CN_NOT = r"(?<!是)不是|[并並]非是?"
_CN_PAIR = re.compile(
    rf"(?:{_CN_NOT})\s*({_TERM})[，,]\s*"
    rf"(?:而?是|[实實][际際][是为為]|[应應][该該]?[为為])\s*({_TERM})"
)
_EN_PAIR = re.compile(
    rf"\bnot\s+(?!only\b)({_TERM}?)"
    rf"(?: *,? +but +| *, *it(?:'s| is) +)({_TERM})"
)
_EN_REVERSE = re.compile(rf"\bi meant\s+({_TERM}),\s*not\s+({_TERM})")
_DENIAL = re.compile(
    rf"(?:(?<!有)[没沒]有|{_CN_NOT}|不再|"
    rf"\b(?:no longer (?:has|have)|(?:has|have) no|(?:does|do) not have|not because of)\s+)"
    rf"\s*({_TERM})"
)
_NEGATIVE = re.compile(
    r"[没沒]有|[并並]非|不是|不再|未曾|否[认認]|有[误誤]|"
    r"\b(?:not|no|never|denies|without|incorrect)\b|n['’]t\b"
)
_ATTRIBUTION = re.compile(r"家[长長](?:[已又]?[确確][认認]|表示|[说說])|\b(?:parent|caregiver) (?:said|confirmed)\b")
_SEPARATOR = re.compile(r"[，,。.;；!！?？\n]|而是|但|\bbut\b")
_POST_NEGATIVE = re.compile(r"^\s*(?:不去|不[对對]|不成立|有[误誤]|is (?:not correct|wrong)\b)")
_CN_NUMBERS = "零一二三四五六七八九十百千两兩"
_RECENT_PARENT_CHARS = 16_384


def _normalize(text: str) -> str:
    text = re.sub(r"[ \t]+", " ", text.casefold().replace("’", "'"))
    return re.sub(r"\b(is|does|do)n't\b", r"\1 not", text)


def _term(value: str) -> str:
    value = re.sub(r"^(?:因[为為]|because of )", "", value.strip())
    return value.strip(" \t\r\"'“”‘’「」")


def _claims(messages: Iterable[str]) -> dict[str, bool]:
    # Each label is either affirmed or denied. Last mention wins for chains
    # (A -> B -> C) and reversals (A -> B -> A), without keeping both answers.
    claims = {}
    for message in messages:
        for match in re.finditer(r"[^。.!！?？;；\n]+[?？]?", _normalize(message)):
            sentence = match[0].rstrip()
            if sentence.endswith(("?", "？")):
                continue
            events = []
            for pattern in (_CN_PAIR, _EN_PAIR, _EN_REVERSE):
                for pair in pattern.finditer(sentence):
                    old, new = (2, 1) if pattern is _EN_REVERSE else (1, 2)
                    events.extend([(pair.start(old), _term(pair[old]), False),
                                   (pair.start(new), _term(pair[new]), True)])
            for denial in _DENIAL.finditer(sentence):
                term = _term(denial[1])
                if len(term) >= 2:
                    events.append((denial.start(1), term, False))
            for _, term, affirmative in sorted(events):
                if term:
                    claims[term] = affirmative
    return claims


def _mentions(summary: str, term: str):
    if term not in summary:
        return
    # A correction from 12 to 2 must not pass just because "12" contains "2".
    start = r"(?<![a-z0-9])" if term[0].isascii() and term[0].isalnum() else ""
    if term[0] in _CN_NUMBERS:
        start = rf"(?<![{_CN_NUMBERS}])"
    end = r"(?![a-z0-9])" if term[-1].isascii() and term[-1].isalnum() else ""
    for hit in re.finditer(start + re.escape(term) + end, summary):
        prefix = _SEPARATOR.split(summary[max(0, hit.start() - 40):hit.start()])[-1]
        yield prefix, summary[hit.end():hit.end() + 24]


def _matches(summary: str, claims: dict[str, bool], *, require_new: bool) -> bool:
    for term, affirmative in claims.items():
        seen = False
        for prefix, suffix in _mentions(summary, term):
            denied = bool(_NEGATIVE.search(prefix) or _POST_NEGATIVE.match(suffix))
            if denied == affirmative:
                return False
            seen = True
        if affirmative and require_new and not seen:
            return False
    return True


def accepts_update(transcript: str, summary: str) -> bool:
    parents, assistants = [], []
    for block in re.split(r"(?m)^(?=家[长長]：|NURI：)", transcript):
        (assistants if block.startswith("NURI：") else parents).append(block)
    summary = _normalize(summary)
    if not _matches(summary, _claims(parents), require_new=True):
        return False
    # An assistant's alternative is not a statement by the caregiver.
    parent_text = _normalize("\n".join(parents))
    for term, affirmative in _claims(assistants).items():
        if affirmative and term not in parent_text:
            if any(_ATTRIBUTION.search(prefix) for prefix, _ in _mentions(summary, term)):
                return False
    return True


def _recent_parents(rows: Sequence[dict], *, whole: bool = False) -> Iterable[str]:
    # Short exchanges can push a correction out of the reply window long
    # before a summary refresh is due. Use only the already scoped rows.
    remaining = _RECENT_PARENT_CHARS
    parents = []
    for row in reversed(rows):
        if row.get("role") != "user":
            continue
        raw = row.get("text") or ""
        if whole and len(raw) > remaining:
            # Cropping can drop a second subject or shorten an overlapping name.
            break
        text = raw[-remaining:]
        parents.append(text)
        remaining -= len(text)
        if not remaining:
            break
    return reversed(parents)


def recent_claims(rows: Sequence[dict], children: Sequence[dict] = ()) -> dict[str, bool]:
    if not children:
        return _claims(_recent_parents(rows))
    # Do not crop away a different subject at the character budget boundary.
    statements = []
    for text in _recent_parents(rows, whole=True):
        normalized = _normalize(text)
        if any(p.search(normalized) for p in (_DENIAL, _EN_PAIR, _EN_REVERSE)):
            statements.append(brain_v2.correction_source(text, children))
    return _claims(statements)


_SUBJECT_PREFIX = re.compile(
    r"\s*(?:(?:关于|關於|说到|說到|至于|至於|更正|纠正|更準確地說|for|about|regarding|correction)"
    r"[\s:：,，]*)?", re.I,
)
_SUBJECT_GAP = re.compile(r"^[\s:：,，]*(?:其实也|其实|其實|现在|現在|最近|已经|已經|也|这次|這次|is |was )?\s*")


def recent_child_claims(rows: Sequence[dict], children: list[dict]) -> dict[str, dict[str, bool]]:
    """Bind a correction to a unique, explicit subject, never to a sibling by inference."""
    ids = [child.get("id") for child in children]
    by_child: dict[str, dict[str, bool]] = {}
    for text in _recent_parents(rows, whole=True):
        for sentence in re.findall(r"[^。.!！?？;；\n]+[?？]?", text):
            if sentence.endswith(("?", "？")):
                continue
            normalized = _normalize(sentence)
            if not any(p.search(normalized) for p in (_DENIAL, _EN_PAIR, _EN_REVERSE)):
                continue
            spans = family_store._child_mention_spans(sentence, children)
            if len({index for _, _, index in spans}) != 1:
                continue
            start, end, index = spans[0]
            key = ids[index]
            if not isinstance(key, str) or not key or ids.count(key) != 1:
                continue
            if not _SUBJECT_PREFIX.fullmatch(sentence[:start]):
                continue
            # Bind just the first predicate. A caregiver may switch to
            # their own plans after a comma within the same sentence.
            subject_text = _SUBJECT_GAP.sub("", _normalize(sentence[end:]))
            for pattern in (_CN_PAIR, _EN_PAIR, _EN_REVERSE, _DENIAL):
                matched = pattern.match(subject_text)
                if not matched:
                    continue
                claims = _claims([matched[0]])
                if claims:
                    by_child.setdefault(key, {}).update(claims)
                break
    return by_child


def named_replacement(text: str, children: list[dict], child_id: str) -> tuple[str, str] | None:
    """Only a single, complete, named A → B statement may override confidence."""
    sentence = text.strip().rstrip("。.!！").strip()
    spans = family_store._child_mention_spans(sentence, children)
    if len(spans) != 1:
        return None
    start, end, index = spans[0]
    if children[index].get("id") != child_id or not _SUBJECT_PREFIX.fullmatch(sentence[:start]):
        return None
    predicate = _SUBJECT_GAP.sub("", _normalize(sentence[end:]))
    for pattern in (_CN_PAIR, _EN_PAIR, _EN_REVERSE):
        pair = pattern.fullmatch(predicate)
        if pair:
            old, new = map(_term, pair.groups())
            if pattern is _EN_REVERSE:
                old, new = new, old
            if old != new and min(len(old), len(new)) >= 2 and not _NEGATIVE.search(new):
                return old, new
    return None


# No model interprets these edits. Only accept complete alternatives from
# the same closed domain; arbitrary free text, including questions, stays out.
_ACTIVITIES = frozenset("""
游泳 画画 畫畫 绘画 繪畫 唱歌 跳舞 舞蹈 弹琴 彈琴 钢琴 鋼琴 读书 讀書 看书 看書
阅读 閱讀 书法 書法 积木 積木 拼图 拼圖 手工 跑步 骑车 騎車 滑冰 滑雪 足球 篮球 籃球
网球 網球 体操 體操 芭蕾 围棋 圍棋 音乐 音樂 美术 美術
swimming painting drawing dancing singing piano soccer basketball gymnastics
""".split())
_WEEKDAY = re.compile(r"(?:周|週|星期)[一二三四五六日天]|(?:mon|tues|wednes|thurs|fri|satur|sun)day")


def _direct_edit_keys(old: str, new: str) -> frozenset[str]:
    """Restrict a literal edit to a matching everyday child-state field."""
    if old in _ACTIVITIES and new in _ACTIVITIES:
        return frozenset(("activity", "class", "course", "活动", "活動", "课程", "課程", "兴趣班", "興趣班"))
    if _WEEKDAY.fullmatch(old) and _WEEKDAY.fullmatch(new):
        return frozenset(("weekday", "class_day", "activity_day", "上课日", "上課日", "活动日", "活動日"))
    return frozenset()


def direct_child_edit(text: str, children: list[dict]) -> tuple[str, str, str, frozenset[str]] | None:
    """A change of reason ('not because of ...') is not a change of activity."""
    if not children or not re.search(r"不是|[并並]非|\bnot\b|n't\b|n’t\b", text, re.I):
        return None
    if re.search(r"因[为為]|\bbecause\b", text, re.I):
        return None
    target = brain_v2.ground_turn([], text, children)
    child_id = (target.child or {}).get("id")
    if (not child_id or target.unbound_facts or target.ambiguous
            or sum(c.get("id") == child_id for c in children) != 1):
        return None
    pair = named_replacement(text, children, child_id)
    if not pair:
        return None
    keys = _direct_edit_keys(*pair)
    return (child_id, *pair, keys) if keys else None


def compatible_summary(summary: str, claims: dict[str, bool]) -> str:
    """During asynchronous refresh, withhold contradictions but keep unrelated context."""
    if not summary or not claims:
        return summary
    return summary if _matches(_normalize(summary), claims, require_new=False) else ""


def compatible_check_in(
    turns: Sequence[tuple[datetime, dict]], children: list[dict], child_id: str,
    fields: Sequence[str],
) -> bool:
    """Check every post-creation parent turn in the bounded dispatch window."""
    latest: dict[str, datetime] = {}
    for moment, message in sorted(turns, key=lambda pair: pair[0], reverse=True):
        # The reply prompt can crop history. A delivery check cannot silently
        # lose an earlier correction or truncate an ambiguous subject.
        if len(message.get("text") or "") > _RECENT_PARENT_CHARS:
            return False
        claims = recent_child_claims([message], children).get(child_id, {})
        # A newer reversal supersedes the old value. In a tie neither
        # session wins: a draft must agree with both statements.
        relevant = {term: value for term, value in claims.items()
                    if latest.setdefault(term, moment) == moment}
        if relevant and any(field and not compatible_summary(field, relevant) for field in fields):
            return False
    return True


def compatible_memories(block: str, claims: dict[str, bool]) -> str:
    """Only for independently rendered recall rows, never standing constraints."""
    if not block or not claims:
        return block
    # Ranked rows are rendered as "category：fact；fact". Keep the heading
    # with surviving entries, but don't turn an arbitrary discarded prefix
    # into a new label (it may itself contain the contradicted term).
    lines = []
    for line in block.splitlines():
        heading, separator, body = line.partition("：")
        if separator and heading in family_store.MEMORY_CATEGORY_LABELS.values():
            prefix = heading + separator
        else:
            prefix, body = "", line
        kept = [item for item in body.split("；") if compatible_summary(item, claims)]
        if kept:
            lines.append(prefix + "；".join(kept))
    return "\n".join(lines)
