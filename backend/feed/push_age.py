"""Conservative age gate for unreviewed push candidate titles and snippets.

Only explicit age language is interpreted. Separate age claims are intersected:
an inconsistent title is not a safe source of eligibility. This is a lexical
gate, not editorial proof that a video actually suits the child's stage.
"""

from __future__ import annotations

import re
import unicodedata


_NUMBER = r"(?:\d{1,3}(?:\.\d)?|[零〇一二两兩三四五六七八九十]+)"
_UNIT = r"(?:(?:个|個)?月(?:龄|齡)?|岁|歲|months?|mos?\.?|years?|yrs?\.?)"
_AGE = rf"(?<!\d)(?P<num>{_NUMBER})\s*-?\s*(?P<unit>{_UNIT})"
_RANGE = re.compile(
    rf"(?<!\d)(?P<first>{_NUMBER})\s*(?P<first_unit>{_UNIT})?\s*"
    rf"(?:-|~|至|到|to)\s*(?P<last>{_NUMBER})\s*(?P<last_unit>{_UNIT})",
    re.I,
)
_AGE_RANGE = re.compile(r"\bages?\s+(?P<first>\d{1,2})\s*(?:-|to)\s*(?P<last>\d{1,2})\b", re.I)
_PREFIX_LIMIT = re.compile(
    rf"(?P<direction>under|below|younger\s+than|less\s+than|over|older\s+than|"
    rf"at\s+least|up\s+to|不满|不滿|未满|未滿|小于|小於|大于|大於|超过|超過|至少)\s*{_AGE}",
    re.I,
)
_SUFFIX_LIMIT = re.compile(
    rf"{_AGE}\s*(?P<direction>及以下|或以下|及以内|或以内|以下|以内|以內|"
    rf"以上|及以上|或以上|and\s+up|and\s+older|or\s+older|\+)",
    re.I,
)
_PLUS_BEFORE_UNIT = re.compile(rf"(?<!\d)(?P<num>{_NUMBER})\s*\+\s*(?P<unit>{_UNIT})", re.I)
_AGE_PLUS = re.compile(r"\bages?\s+(?P<num>\d{1,2})\s*\+", re.I)
_SINGLE = re.compile(_AGE, re.I)
_STAGES = re.compile(
    r"婴幼儿|嬰幼兒|新生儿|新生兒|婴儿|嬰兒|幼儿|幼兒|学龄前|學齡前|"
    r"学龄儿童|學齡兒童|小学生|小學生|青少年|"
    r"\bnewborns?\b|\binfants?\b|\btoddlers?\b|\bpreschool(?:ers?|[- ]age)\b|"
    r"\bschool[- ]aged?\b|\bteenagers?\b",
    re.I,
)
_CHINESE_DIGITS = {"零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "兩": 2,
                   "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9}
_OPEN_END = 10**9


def _number(value: str) -> float | None:
    try:
        return float(value)
    except ValueError:
        if "十" in value:
            before, after = value.split("十", 1)
            if before and before not in _CHINESE_DIGITS:
                return None
            if after and after not in _CHINESE_DIGITS:
                return None
            return float(10 * _CHINESE_DIGITS.get(before, 1) + _CHINESE_DIGITS.get(after, 0))
        return float(_CHINESE_DIGITS[value]) if value in _CHINESE_DIGITS else None


def _age_span(number: str, unit: str, *, half: bool = False) -> tuple[int, int] | None:
    value = _number(number)
    if value is None or value < 0:
        return None
    is_year = unit.lower().startswith(("year", "yr")) or unit in {"岁", "歲"}
    months = value * (12 if is_year else 1) + (6 if half and is_year else 0)
    if not months.is_integer():
        return None
    lower = int(months)
    # A whole-number year age names the entire year; a stated month or half
    # year names a particular month. This matters for "3-year-old" at 40 months.
    upper = lower + 11 if is_year and value.is_integer() and not half else lower
    return lower, upper


def _consume(text: str, match: re.Match[str]) -> str:
    return text[:match.start()] + " " * (match.end() - match.start()) + text[match.end():]


def _claims(text: str) -> list[tuple[int, int]]:
    claims: list[tuple[int, int]] = []
    remaining = text

    def take(pattern: re.Pattern[str], parse) -> None:
        nonlocal remaining
        for match in list(pattern.finditer(remaining)):
            claim = parse(match)
            if claim is not None:
                claims.append(claim)
                remaining = _consume(remaining, match)

    def range_claim(match: re.Match[str]) -> tuple[int, int] | None:
        first_unit = match.group("first_unit") or match.group("last_unit")
        first = _age_span(match.group("first"), first_unit)
        last = _age_span(match.group("last"), match.group("last_unit"))
        if first is None or last is None:
            return None
        return first[0], last[1]

    take(_RANGE, range_claim)
    take(_AGE_RANGE, lambda m: (int(m.group("first")) * 12, int(m.group("last")) * 12 + 11))

    def limit_claim(match: re.Match[str]) -> tuple[int, int] | None:
        span = _age_span(match.group("num"), match.group("unit"))
        if span is None:
            return None
        direction = match.group("direction").lower()
        if direction in {"under", "below", "younger than", "less than", "不满", "不滿", "未满", "未滿", "小于", "小於", "以下"}:
            return 0, span[0] - 1
        if direction in {"over", "older than", "大于", "大於", "超过", "超過"}:
            return span[0] + 1, _OPEN_END
        if direction in {"up to", "及以下", "或以下", "及以内", "或以内", "以内", "以內"}:
            return 0, span[1]
        return span[0], _OPEN_END

    take(_PREFIX_LIMIT, limit_claim)
    take(_SUFFIX_LIMIT, limit_claim)
    take(_PLUS_BEFORE_UNIT, lambda m: (span[0], _OPEN_END) if (span := _age_span(m.group("num"), m.group("unit"))) is not None else None)
    take(_AGE_PLUS, lambda m: (int(m.group("num")) * 12, _OPEN_END))

    def single_claim(match: re.Match[str]) -> tuple[int, int] | None:
        tail = remaining[match.end():]
        # A length of time or a follow-up date is not an audience age.
        if re.match(r"\s*(?:of\b|ago\b|later\b|后|後)", tail, re.I):
            return None
        half = bool(re.match(r"\s*半", tail))
        return _age_span(match.group("num"), match.group("unit"), half=half)

    take(_SINGLE, single_claim)
    for match in _STAGES.finditer(text):
        stage = match.group().lower()
        if stage in {"新生儿", "新生兒", "newborn", "newborns"}:
            claims.append((0, 1))
        elif stage in {"婴儿", "嬰兒", "infant", "infants"}:
            claims.append((0, 11))
        elif stage in {"婴幼儿", "嬰幼兒"}:
            claims.append((0, 35))
        elif stage in {"幼儿", "幼兒", "toddler", "toddlers"}:
            claims.append((12, 35))
        elif stage in {"学龄儿童", "學齡兒童", "小学生", "小學生", "school-age", "school-aged"}:
            claims.append((72, 143))
        elif stage in {"青少年", "teenager", "teenagers"}:
            claims.append((156, 215))
        else:
            claims.append((36, 71))
    return claims


def age_allows(text: str, months: int | None) -> bool:
    """Return whether explicit age claims allow this age; unknown age fails closed.

    Text without a recognized age claim is unrestricted. This deliberately
    favors omission when several claims disagree, instead of treating any one
    compatible number in an ambiguous title as approval.
    """
    normalized = unicodedata.normalize("NFKC", text or "").translate(
        str.maketrans({"–": "-", "—": "-", "−": "-", "～": "~"})
    ).lower()
    claims = _claims(normalized)
    if not claims:
        return True
    if not isinstance(months, int) or isinstance(months, bool) or months < 0:
        return False
    minimum = max(lower for lower, _ in claims)
    maximum = min(upper for _, upper in claims)
    return minimum <= months <= maximum
