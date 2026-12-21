"""Literal, bounded checks on explicit parent corrections, not a fact extractor."""
from __future__ import annotations

import re
from collections.abc import Iterable, Sequence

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


def recent_claims(rows: Sequence[dict]) -> dict[str, bool]:
    # Short exchanges can push a correction out of the reply window long
    # before a summary refresh is due. Use only the already scoped rows.
    remaining = _RECENT_PARENT_CHARS
    parents = []
    for row in reversed(rows):
        if row.get("role") != "user":
            continue
        text = (row.get("text") or "")[-remaining:]
        parents.append(text)
        remaining -= len(text)
        if not remaining:
            break
    return _claims(reversed(parents))


def compatible_summary(summary: str, claims: dict[str, bool]) -> str:
    """During asynchronous refresh, withhold contradictions but keep unrelated context."""
    if not summary or not claims:
        return summary
    return summary if _matches(_normalize(summary), claims, require_new=False) else ""


def compatible_memories(block: str, claims: dict[str, bool]) -> str:
    """Only for independently rendered recall rows, never standing constraints."""
    if not block or not claims:
        return block
    return "\n".join(line for line in block.splitlines() if compatible_summary(line, claims))
