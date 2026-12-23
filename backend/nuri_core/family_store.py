"""1 家庭模型 — persistence.

The tables this subsystem owns, and the rendering that turns them into the
blocks a prompt can use: `users` and `children` (identity and stage),
`user_memories` (what has been confirmed about this family), `follow_ups`
(what is worth coming back to) and `normalized_inputs` (the canonical log of
what the parent actually said).

Split from `family.py`, which assembles and caches the state: this module talks
to the database and knows nothing about a turn, that one knows about turns and
never touches the database. The split is what lets the state cache live in one
place with nothing underneath it to invalidate.

Every read degrades to an empty block and every write to a warning. A family
model that can fail a turn is worse than one that occasionally forgets
something.
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import os
import re
import uuid
from datetime import date, datetime, time as dt_time, timedelta, timezone
from typing import Any, Optional

import anyio

from backend.nuri_core import context_budget, memory_taxonomy, temporal
from backend import llm_usage, runtime
from backend.runtime import (
    OPENAI_FAST_TIMEOUT_S,
    now,
    oai,
)

MEMORY_CATEGORY_LABELS = {
    "preference": "家庭偏好",
    "constraint": "约束条件",
    "concern": "家长关注点",
    "child_state": "孩子当前状态",
    "fact": "其他信息",
}

PARENT_ROLE_LABELS = {
    "mom": "妈妈", "dad": "爸爸", "grandparent": "祖父母/外祖父母", "other": "其他家庭照顾者",
}
CONCERN_LABELS = {
    "sleep": "睡眠", "food": "饮食", "emotion": "情绪", "development": "发展",
    "parenting": "教养方式", "health": "健康", "childcare": "托育",
    "family": "家庭关系", "unknown": "还不确定", "other": "其他",
}
# Onboarding asks the parent how they want to be answered, so these map to
# instructions rather than to descriptions.
HELP_PREF_LABELS = {
    "empathy": "希望先被理解，先回应感受",
    "solution": "希望一起想办法，给出具体选择",
    "both": "既希望被理解，也希望一起想办法",
    "research": "希望看到专业研究和知识依据，可以适度引用理论",
    "experience": "希望听到真实家长的经验分享，多用具体情境而不是理论",
    "analysis": "希望一步一步分析原因，先讲清楚为什么再给做法",
    "actionable": "希望直接拿到可执行的方法，少铺垫",
}
INFO_SOURCE_LABELS = {
    "research": "专业研究／论文", "expert": "医师或专家",
    "parents": "其他家长经验", "all": "都会参考",
}
GENDER_LABELS = {"boy": "男孩", "girl": "女孩"}
FREQUENCY_LABELS = {
    "daily": "每天一次", "weekly_2_3": "每周 2～3 次",
    "weekly": "每周一次", "on_demand": "有需要时再推播",
}


_ENGLISH_MONTHS = (
    "January", "February", "March", "April", "May", "June",
    "July", "August", "September", "October", "November", "December",
)


def redact_child_profile_text(value: object, children: Optional[list] = None, *, on: Optional[date] = None) -> str:
    """Remove saved child identifiers from text crossing a retrieval boundary.

    The dialogue model is allowed to use the account's confirmed child profile,
    but the router and search providers only need developmental stage.  Redact
    against the actual saved values instead of trying to guess whether arbitrary
    words are names.  A known birthday is replaced by the derived age so a
    useful search query keeps its most important relevance signal.
    """

    text = str(value or "")
    child_rows = list(children or [])

    # Dates must be handled before nicknames. A valid nickname can also be an
    # English month name (for example, "May"); replacing the name first would
    # otherwise break the birthday pattern and leave its day/year exposed.
    for child in child_rows:
        raw_birth_date = str(child.get("birth_date") or "")[:10]
        try:
            born = date.fromisoformat(raw_birth_date)
        except (TypeError, ValueError):
            continue
        replacement = stage_label(raw_birth_date, on=on) or "孩子当前年龄"
        year, month, day = born.year, born.month, born.day
        month_name = _ENGLISH_MONTHS[month - 1]
        month_short = month_name[:3]
        date_patterns = (
            # ISO, slash, dotted and Chinese year-month-day forms, allowing
            # optional zero padding and spaces around separators.
            rf"(?<!\d){year}\s*[-/.年]\s*0?{month}\s*[-/.月]\s*0?{day}\s*日?(?!\d)",
            rf"(?<!\d)0?{month}\s*[-/.]\s*0?{day}\s*[-/.]\s*{year}(?!\d)",
            # Parents and the model often say only the birthday's month/day.
            rf"(?<!\d)0?{month}\s*月\s*0?{day}\s*[日号](?!\d)",
            # Two-digit years are common in casual chat.  Restrict the match
            # to the saved birthday's actual final two digits so unrelated
            # dates are not consumed.
            rf"(?<!\d)0?{month}\s*[-/.]\s*0?{day}\s*[-/.]\s*{year % 100:02d}(?!\d)",
            # ``\w`` also treats adjacent Chinese characters as word
            # characters, so use ASCII-letter guards here. A model commonly
            # emits forms such as ``生日是October 10, 2025`` without a space.
            rf"(?<![A-Za-z])(?:{month_name}|{month_short}\.?)\s+0?{day}(?:st|nd|rd|th)?\s*,?\s*{year}(?![A-Za-z])",
        )
        for pattern in date_patterns:
            text = re.sub(pattern, replacement, text, flags=re.IGNORECASE)

    # Longest first prevents a shorter nickname from partially consuming a
    # longer one in a multi-child household.
    nicknames = sorted(
        {
            str(child.get("nickname") or "").strip()
            for child in child_rows
            if str(child.get("nickname") or "").strip()
        },
        key=len,
        reverse=True,
    )
    for nickname in nicknames:
        escaped = re.escape(nickname)
        # Any Latin nickname needs ASCII word guards: a child named "May"
        # must not turn "maybe" into "孩子be". Chinese names are exact account
        # values and can be replaced wherever they appear.
        pattern = (
            rf"(?<![A-Za-z0-9]){escaped}(?![A-Za-z0-9])"
            if nickname.isascii()
            else escaped
        )
        text = re.sub(pattern, "孩子", text, flags=re.IGNORECASE)
    return text


def redact_child_profile_history(
    history: list[dict], children: Optional[list] = None, *, on: Optional[date] = None,
) -> list[dict]:
    """Return a copy of chat history safe for routing and retrieval models."""

    sanitized: list[dict] = []
    for message in history or []:
        item = dict(message)
        if "text" in item:
            item["text"] = redact_child_profile_text(item.get("text"), children, on=on)
        sanitized.append(item)
    return sanitized


_STALE_CHILD_FACT_RE = re.compile(
    r"(?:出生(?:日期|年月|时间)?|生日|生辰|月龄|年龄|"
    r"(?<!\d)\d{1,3}\s*(?:个月(?:大|龄|左右)?|月(?:大|龄|左右))|"
    r"(?<!\d)\d{1,2}\s*岁(?:大|左右)?|"
    r"[一二三四五六七八九十两零〇]{1,4}\s*(?:个月(?:大|龄|左右)?|月龄|月大)(?!前)|"
    r"[一二三四五六七八九十两零〇]{1,4}\s*岁(?:大|左右)?(?!前)|"
    r"(?<!\d)\d{4}\s*[-/.年]\s*\d{1,2}\s*[-/.月]\s*\d{1,2}\s*日?\s*生|"
    r"\bborn\s+(?:on\s+)?\d{4}[-/.]\d{1,2}[-/.]\d{1,2}|"
    r"\bbirth\s*date\b|\bbirthday\b|\bage\b|"
    r"\b\d{1,3}\s*months?\s*old\b|\b\d{1,2}\s*years?\s*old\b)",
    flags=re.IGNORECASE,
)
_BIRTH_OR_AGE_LABEL_RE = re.compile(
    r"出生|生日|生辰|月龄|年龄|(?<!\d)\d{4}\s*[-/.年]\s*\d{1,2}\s*[-/.月]\s*\d{1,2}\s*日?\s*生|"
    r"\bborn\s+(?:on\s+)?\d{4}[-/.]\d{1,2}[-/.]\d{1,2}|"
    r"\bbirth\s*date\b|\bbirthday\b|\bage\b",
    flags=re.IGNORECASE,
)
_MONTH_DURATION_RE = re.compile(
    r"(?:最近|过去|近|连续|持续)\s*(?:\d{1,3}|[一二三四五六七八九十两零〇]{1,4})\s*个?月|"
    r"(?:\d{1,3}|[一二三四五六七八九十两零〇]{1,4})\s*个?月(?:前|后|都|没|未|不|以来|一直|才)"
)
_CHILD_SUBJECT_RE = re.compile(r"孩子|宝宝|小孩|婴儿|儿子|女儿|老大|老二")
_OTHER_SUBJECT_RE = re.compile(r"^(?:家长|妈妈|爸爸|父母|我们|我)")
_SIBLING_RE = re.compile(r"^(?:哥哥|姐姐|妹妹|弟弟|老大|老二|老三|大宝|二宝|小宝|另一个孩子)")


def reconcile_context_with_child_profile(
    value: object, children: Optional[list] = None,
) -> str:
    """Remove stale age/birthday claims when structured profile facts exist.

    Long-term memories and rolling conversation summaries predate profile
    edits.  A remembered sentence such as ``birthday not confirmed`` must not
    compete with the current ``children`` row in the final model prompt.  The
    profile block owns these facts, so discard only age/birthday clauses and
    preserve every unrelated family memory.
    """

    text = str(value or "")
    children = children or []
    confirmed = [
        child for child in children
        if stage_label(str(child.get("birth_date") or "")[:10])
    ]
    if not text or not confirmed:
        return text

    def one_subject(named: list[dict]) -> str:
        return str(named[0].get("nickname") or "") if len(named) == 1 else ""

    def stale(clause: str, subjects: list[dict], *, child_heading: bool, parent_heading: bool) -> bool:
        if not _STALE_CHILD_FACT_RE.search(clause):
            return False
        if subjects and not all(child in confirmed for child in subjects):
            return False
        if (parent_heading or _OTHER_SUBJECT_RE.search(clause)) and not subjects:
            return False
        if _BIRTH_OR_AGE_LABEL_RE.search(clause):
            return True
        if not _STALE_CHILD_FACT_RE.search(_MONTH_DURATION_RE.sub("", clause)):
            return False
        return bool(subjects or child_heading or _CHILD_SUBJECT_RE.search(clause))

    kept_lines: list[str] = []
    for line in text.splitlines():
        prefix = ""
        body = line
        if "：" in line:
            maybe_prefix, body = line.split("：", 1)
            prefix = maybe_prefix + "："
        parent_heading = bool(_OTHER_SUBJECT_RE.search(prefix))
        heading_children = child_mentions(prefix, children)
        child_heading = bool(_CHILD_SUBJECT_RE.search(prefix))
        heading_stale = bool(_BIRTH_OR_AGE_LABEL_RE.search(prefix)) and not parent_heading and (
            not heading_children or all(child in confirmed for child in heading_children)
        )
        if not heading_stale and not _STALE_CHILD_FACT_RE.search(body):
            kept_lines.append(line)
            continue
        # Chinese commas and sentence stops often separate an old age claim
        # from a still-valid allergy or routine in the same summary line.
        clauses = re.split(r"([；;，。])", body)
        kept: list[str] = []
        carried = heading_children if heading_stale else []
        removed = heading_stale
        for index in range(0, len(clauses), 2):
            clause = clauses[index].strip()
            if not clause:
                continue
            # Only a comma continuation may inherit an explicit child.
            # A sibling, a parent or a new sentence starts its own scope.
            if ((index and clauses[index - 1] != "，")
                    or _OTHER_SUBJECT_RE.search(clause) or _SIBLING_RE.search(clause)):
                carried = []
            named = child_mentions(clause, children)
            if named:
                carried = named
            if (heading_stale and index == 0) or stale(
                clause, carried or heading_children, child_heading=child_heading, parent_heading=parent_heading,
            ):
                removed = True
                continue
            subject = one_subject(carried)
            kept.append(f"{subject}：{clause}" if subject and not named else clause)
        if not removed:
            kept_lines.append(line)
            continue
        if kept:
            kept_lines.append(("" if heading_stale else prefix) + "；".join(kept))
    return "\n".join(kept_lines)


def age_in_months(birth_date: str, *, on: Optional[date] = None) -> Optional[int]:
    """Completed months since a birth date, or None if it can't be read.

    Split out from age_label because the four-model pipeline needs the number,
    not the label: directive conditions are written as month ranges, and
    parsing "2岁3个月" back into one would be absurd.
    """
    try:
        born = date.fromisoformat(str(birth_date)[:10])
    except (ValueError, TypeError):
        return None
    today = on or date.today()
    months = (today.year - born.year) * 12 + (today.month - born.month)
    # Treat the last day of a shorter month as the completed monthly
    # anniversary for birthdays on the 29th-31st. This keeps Jan 31 -> Feb 28
    # and leap-day birthdays aligned with ordinary calendar-age expectations.
    next_month = today.replace(day=28) + timedelta(days=4)
    current_month_last_day = (next_month - timedelta(days=next_month.day)).day
    anniversary_day = min(born.day, current_month_last_day)
    if today.day < anniversary_day:
        months -= 1
    return months if months >= 0 else None


def age_label(birth_date: str, *, on: Optional[date] = None) -> str:
    """Render a birth date as an age NURI can reason about. Advice for a
    6-month-old and a 6-year-old share almost nothing, so this is the single
    most load-bearing fact in the profile."""
    months = age_in_months(birth_date, on=on)
    if months is None:
        return ""
    if months < 24:
        return f"{months}个月" if months else "未满1个月"
    years, rest = divmod(months, 12)
    return f"{years}岁{rest}个月" if rest else f"{years}岁"


#: A full-term pregnancy, in days. A child's birth_date may be a due date this
#: far ahead; the row then describes a baby on the way, and becomes a newborn
#: on its own once the date passes.
PREGNANCY_DAYS = 280


def pregnancy_weeks(birth_date: str, *, on: Optional[date] = None) -> Optional[int]:
    """Completed weeks of pregnancy when `birth_date` is a due date, else None."""
    try:
        due = date.fromisoformat(str(birth_date)[:10])
    except (ValueError, TypeError):
        return None
    days_left = (due - (on or date.today())).days
    if days_left <= 0 or days_left > PREGNANCY_DAYS:
        return None
    return (PREGNANCY_DAYS - days_left) // 7


def pregnancy_label(birth_date: str, *, on: Optional[date] = None) -> str:
    weeks = pregnancy_weeks(birth_date, on=on)
    if weeks is None:
        return ""
    return f"尚未出生，怀孕约{weeks}周" if weeks else "尚未出生，刚怀孕不久"


def stage_label(birth_date: str, *, on: Optional[date] = None) -> str:
    """age_label for a child who is born, pregnancy_label for one on the way."""
    return age_label(birth_date, on=on) or pregnancy_label(birth_date, on=on)


def safe_child_recommendation_context(children: list[dict], *, on: Optional[date] = None) -> dict[str, str]:
    """Return age-only family context plus an opaque profile version.

    Exact birthdays and child names stay inside NURI.  External content
    research only needs the completed age label, while the fingerprint makes a
    saved recommendation stale as soon as the underlying child profile (or a
    monthly age boundary) changes.
    """

    ages: list[str] = []
    fingerprint_rows: list[str] = []
    for child in children:
        birth_date = str(child.get("birth_date") or "")[:10]
        age = stage_label(birth_date, on=on)
        if age:
            ages.append(age)
        if birth_date:
            fingerprint_rows.append(
                "|".join(
                    (
                        birth_date,
                        str(child.get("gender") or ""),
                        age,
                    )
                )
            )
    fingerprint_material = "\n".join(sorted(fingerprint_rows)) or "no-children"
    return {
        "child_age_context": (
            f"孩子当前年龄：{'、'.join(ages[:3])}" if ages else ""
        ),
        "child_profile_fingerprint": hashlib.sha256(
            fingerprint_material.encode("utf-8")
        ).hexdigest()[:24],
    }


def safe_normalized_input_context(profile: dict, children: list[dict]) -> dict:
    """Minimal structured context retained with canonical input logs.

    Normalized input rows are for auditing the user turn, not a second copy of
    the family profile.  Keep only opaque/derived child stage and fixed
    questionnaire codes; names, birthdays, city and free-form notes remain in
    their authoritative account tables.
    """

    context: dict = safe_child_recommendation_context(children)
    for key in ("help_preference", "info_source"):
        value = str(profile.get(key) or "").strip()
        if value:
            context[key] = value
    return context


async def attach_child_recommendation_context(uid: str, context: dict) -> dict:
    """Attach safe child-stage and questionnaire recommendation context.

    Exact birthdays, names and free-form profile fields never enter this
    structure.  The two questionnaire values are fixed enum-like codes used
    only to calculate an explainable content-category prior.
    """

    profile, children = await load_profile(uid)
    return attach_loaded_recommendation_context(context, profile, children)


def attach_loaded_recommendation_context(context: dict, profile: dict, children: list[dict]) -> dict:
    """Apply a single profile snapshot without putting child identifiers in the feed."""
    # Feed ranking and web research work on this copy, never on the durable
    # chat transcript.  Remove exact child identifiers before any topic/title/
    # recommendation-focus text can be derived from the conversation.
    if context.get("messages"):
        context["messages"] = redact_child_profile_history(
            list(context.get("messages") or []), children,
        )
    context.update(safe_child_recommendation_context(children))
    context["help_preference"] = str(profile.get("help_preference") or "")
    context["info_source"] = str(profile.get("info_source") or "")
    return context


def profile_ctx(row: dict, children: Optional[list] = None, *, on: Optional[date] = None,
                for_display: bool = False) -> str:
    """Turn the onboarding answers into a prompt block, so NURI knows who it's
    talking to from the first reply instead of only picking this up once enough
    chat history has accumulated.

    Everything the questionnaire collects belongs here — anything omitted is a
    question the parent answered for nothing.
    """
    parts = []
    nickname = (row.get("nickname") or "").strip()
    if nickname:
        parts.append(f"称呼：{nickname}")
    role = PARENT_ROLE_LABELS.get(row.get("parent_role"))
    if role:
        parts.append(f"档案角色：{role}")
        if not for_display and row.get("parent_role") == "mom":
            parts.append("该角色可能来自旧版默认值，优先用昵称，勿断言用户是妈妈；若被问及，只说明档案设置，以本人纠正为准")
    city = (row.get("city") or "").strip()
    if city:
        parts.append(f"所在城市：{city}")

    concerns = [CONCERN_LABELS.get(c, c) for c in (row.get("top_concerns") or [])]
    other = (row.get("concern_other") or "").strip()
    if other:
        concerns = [c for c in concerns if c != "其他"] + [other]
    if concerns:
        parts.append(f"主要关心：{'、'.join(concerns)}")

    hobbies = (row.get("hobbies") or "").strip()
    if hobbies:
        parts.append(f"兴趣或家庭习惯：{hobbies}")
    info_source = INFO_SOURCE_LABELS.get(row.get("info_source"))
    if info_source:
        parts.append(f"比较信任的信息来源：{info_source}")
    frequency = FREQUENCY_LABELS.get(row.get("content_frequency"))
    if frequency:
        parts.append(f"内容频率偏好：{frequency}")

    child_parts: list[str] = []
    has_confirmed_child_fact = False
    for child in children or []:
        desc = []
        name = (child.get("nickname") or "").strip()
        # A child's birthday is an account-level fact the parent explicitly
        # saved.  The chat model needs the exact date to answer direct profile
        # questions and to reason about time without asking for the same fact
        # again.  Only render dates that also pass the age validator: malformed
        # or future legacy rows must not become authoritative prompt facts.
        birth_date = str(child.get("birth_date") or "")[:10]
        age = age_label(birth_date, on=on)
        expecting = "" if age else pregnancy_label(birth_date, on=on)
        if age:
            has_confirmed_child_fact = True
            desc.append(f"已确认出生日期：{birth_date}")
            if not for_display:
                desc.append(f"当前年龄：{age}")
        elif expecting:
            # A due date the parent saved: the baby is not born yet.
            has_confirmed_child_fact = True
            desc.append(f"预产期：{birth_date}")
            if not for_display:
                desc.append(expecting)
        gender = GENDER_LABELS.get(child.get("gender"))
        if gender:
            desc.append(gender)
        allergies = [a for a in (child.get("allergies") or []) if a]
        if allergies:
            desc.append(f"过敏：{'、'.join(allergies)}")
        notes = (child.get("notes") or "").strip()
        if notes:
            desc.append(notes)
        if desc or name:
            child_parts.append(
                f"孩子{('（' + name + '）') if name else ''}" + ("：" + "，".join(desc) if desc else "")
            )

    if has_confirmed_child_fact and not for_display:
        parts.append(
            "资料使用规则：以下结构化孩子资料是账号中当前已确认的信息；"
            "若与旧对话摘要或长期记忆冲突，以这里为准。已有的姓名、出生日期、"
            "年龄等信息请直接使用，不要说未确认，也不要再次询问"
        )
    parts.extend(child_parts)

    block = "；".join(parts)
    help_pref = HELP_PREF_LABELS.get(row.get("help_preference"))
    if help_pref and for_display:
        block = "；".join(filter(None, [block, "回答偏好：" + help_pref]))
    elif help_pref:
        block += f"\n这位家长{help_pref}。在不违反上述规则的前提下，按这个偏好来组织回答。"
    return block

PROFILE_FIELDS = (
    "nickname,city,parent_role,top_concerns,concern_other,hobbies,"
    "help_preference,info_source,content_frequency"
)


def profile_memories(profile: dict, children: list[dict]) -> list[dict]:
    """Live projection, not mutable chat facts: no stale copies or extraction lag."""
    rows = []

    def add(key, text, child_id=None):
        if text:
            rows.append({
                "id": "profile:" + key, "child_id": child_id, "text": text,
                "standing": False, "source": "onboarding", "deletable": False,
                "editable_in": "profile", "updated_at": None,
            })

    add("parent", profile_ctx(profile, for_display=True))
    for child in children:
        cid = str(child.get("id") or "")
        if cid:
            add("child:" + cid, profile_ctx({}, [child], for_display=True), cid)
    return rows


class ProfileStorageUnavailable(RuntimeError):
    """The account profile could not be read from its durable source."""


def child_name_mentioned(text: str, nickname: str) -> bool:
    name = nickname.strip()
    if len(name) < 2:
        return False
    pattern = re.escape(name)
    if name.isascii():
        pattern = rf"(?<![A-Za-z0-9]){pattern}(?![A-Za-z0-9])"
    return bool(re.search(pattern, text, re.IGNORECASE))


def _child_mention_spans(text: str, children: list[dict]) -> list[tuple[int, int, int]]:
    """Maximal nickname spans, with child indexes retained for duplicate names.

    A shorter nickname inside a longer matched nickname is not an independent
    mention. The same short name elsewhere in the turn remains a mention.
    Equal spans for two profiles remain distinct and therefore ambiguous.
    """
    found: list[tuple[int, int, int]] = []
    for index, child in enumerate(children):
        name = str(child.get("nickname") or "").strip()
        if len(name) < 2:
            continue
        pattern = re.escape(name)
        if name.isascii():
            pattern = rf"(?<![A-Za-z0-9]){pattern}(?![A-Za-z0-9])"
        found.extend((match.start(), match.end(), index)
                     for match in re.finditer(pattern, text, re.IGNORECASE))
    # For equal starts, check longest first. A contained match cannot extend
    # the right edge. Avoid comparing every pair in a long chat or plan.
    maximal: list[tuple[int, int, int]] = []
    for span in sorted(found, key=lambda s: (s[0], -s[1], s[2])):
        if not maximal or span[1] > maximal[-1][1] or span[:2] == maximal[-1][:2]:
            maximal.append(span)
    return maximal


def child_mentions(text: str, children: list[dict]) -> list[dict]:
    indexes = {index for _start, _end, index in _child_mention_spans(text, children)}
    return [child for index, child in enumerate(children) if index in indexes]


async def load_children(user_id: str, *, include_ids: bool = True) -> list[dict]:
    sb = runtime.get_supabase()
    if not sb:
        return []
    columns = "nickname,birth_date,gender,allergies,notes"
    if include_ids:
        columns = f"id,{columns}"
    try:
        r = await anyio.to_thread.run_sync(
            lambda: sb.table("children").select(columns)
            .eq("user_id", user_id).execute()
        )
        return (r.data if r else None) or []
    except Exception as exc:
        print(f"[warn] load_profile children: {type(exc).__name__}")
        raise ProfileStorageUnavailable("Child profile query failed") from exc


async def chat_source_current(session_id: str, user_id: str, user_message_id: str) -> bool:
    """Fail closed if a background extraction no longer owns the latest turn."""
    if not session_id or not user_id or not user_message_id:
        return False
    sb = runtime.get_supabase()
    if not sb:
        return False
    try:
        session = await anyio.to_thread.run_sync(
            lambda: sb.table("chat_sessions").select("id,user_id")
            .eq("id", session_id).eq("user_id", user_id).limit(1).execute()
        )
        if not session.data:
            return False
        latest = await anyio.to_thread.run_sync(
            lambda: sb.table("chat_messages").select("id")
            .eq("session_id", session_id).eq("role", "user")
            .order("created_at", desc=True).order("id", desc=True)
            .limit(1).execute()
        )
        return bool(latest.data and str(latest.data[0].get("id") or "") == str(user_message_id))
    except Exception as exc:
        print(f"[warn] chat_source_current: {type(exc).__name__}")
        return False


async def load_parent_profile(user_id: str) -> dict:
    """Fetch the durable parent answers for callers that do not need child rows."""
    sb = runtime.get_supabase()
    if not sb:
        return {}
    try:
        r = await anyio.to_thread.run_sync(
            lambda: sb.table("users").select(PROFILE_FIELDS)
            .eq("id", user_id).maybe_single().execute()
        )
        return (r.data if r else None) or {}
    except Exception as exc:
        print(f"[warn] load_profile user: {type(exc).__name__}")
        raise ProfileStorageUnavailable("User profile query failed") from exc


async def load_profile(user_id: Optional[str], *, include_child_ids: bool = False) -> tuple[dict, list]:
    """Fetch the profile answers and children behind the prompt block.

    One loader for every caller: the chat path used to select a narrower column
    set than profile_ctx reads, so answers the parent had given were silently
    dropped in chat while showing up in the intro message. Recommendation
    ranking opts into stable child IDs to associate memory with siblings.
    """
    if not user_id:
        return {}, []
    profile, children = await asyncio.gather(
        load_parent_profile(user_id), load_children(user_id, include_ids=include_child_ids),
    )
    return profile, children


async def save_normalized_input(
    *, user_id: Optional[str], session_id: Optional[str], source: str,
    raw_text: str = "", raw_image_base64: Optional[str] = None,
    card_ref: Optional[dict] = None, context_hints: Optional[dict] = None,
    child_id: Optional[str] = None,
) -> None:
    """Log every user turn through one canonical shape before it reaches the router/LLM."""
    sb = runtime.get_supabase()
    if not sb:
        return
    row = {
        "id": str(uuid.uuid4()),
        "user_id": user_id,
        "child_id": child_id,
        "session_id": session_id,
        "source": source,
        "raw_text": raw_text,
        "normalized_text": raw_text.strip(),
        "normalization_version": "v1",
        "raw_image_base64": raw_image_base64,
        "card_ref": card_ref,
        "context_hints": context_hints or {},
        "created_at": now(),
    }
    try:
        await anyio.to_thread.run_sync(lambda: sb.table("normalized_inputs").insert(row).execute())
    except Exception as e:
        print(f"[warn] save_normalized_input: {e}")

EXTRACTION_MESSAGES = 8


def _known_memories_block(known: Optional[list[dict]]) -> str:
    """What NURI already remembers, shown to the extractor so it can reuse a
    key for the same fact and retire one the conversation has overturned."""
    lines = []
    for m in (known or [])[:KNOWN_MEMORIES_FOR_EXTRACTION]:
        key, value = (m.get("key") or "").strip(), (m.get("value") or "").strip()
        if key and value:
            lines.append(f"- [{memory_taxonomy.known_label(m)}] {key}：{value[:80]}")
    if not lines:
        return ""
    return "已经记住的信息（[category/subcategory] key：value）：\n" + "\n".join(lines)


def extract_memories_sync(
    history: list[dict],
    temporal_context: Optional[temporal.TemporalContext] = None,
    known: Optional[list[dict]] = None,
) -> dict:
    """Ask a small model whether this conversation contains stable, reusable
    facts, and which remembered ones it has overturned."""
    if not oai:
        return {"memories": [], "follow_ups": [], "retire": []}
    recent = history[-EXTRACTION_MESSAGES:]
    alpha = runtime.alpha_features_available()
    if alpha:
        # Never turn a model example, recommendation or a card into a parent statement.
        recent = [m for m in recent if m.get("role") == "user"]
    if temporal_context is not None:
        recent = temporal.annotate_history(recent, temporal_context)
    convo = "\n".join(
        f"{'用户' if m['role'] == 'user' else 'NURI'}: {m.get('text', '')}"
        for m in recent if m.get("text")
    )
    if not convo.strip():
        return {"memories": [], "follow_ups": [], "retire": []}
    system = (
        "从下面这段育儿助手对话里提取三种东西。都没有就都返回空数组，不要勉强凑数。\n\n"
        "memories：值得长期记住的、稳定的事实——长期偏好、过敏史、育儿理念上的坚持、"
        "孩子的持续性状态。不要提取一次性的、当下情绪化的、或还不确定的内容。"
        "如果 value 中必须保留时间，把相对时间改成绝对日期或明确持续时长；无法确定就写具体日期未确认。\n"
        "- category=constraint 只用于以后每一次回复、每一张推荐内容都必须遵守的事实："
        "孩子的诊断、身体或行动上的限制、过敏，家长明确拒绝或已经停止的做法"
        "（例如「不再训睡了」「不想用配方奶」），以及会让一般育儿建议不适用的家庭处境。"
        "constraint 的 value 写成一句能直接拿来检查推荐的话，不超过 40 字，"
        "例如「已决定不做睡眠训练，不要再推荐训睡方法」「孩子下肢瘫痪，不能建议跑跳类活动」。\n"
        "- 同一件事有了新情况，原样照抄已记住的那条 key（包括斜杠前面的部分）写新的 value。\n"
        "- 若家长最后一句话明确说了某个孩子的名字，且这条记忆只关于该孩子，"
        "child_evidence 填最后一句话中同时包含名字及这件事的原文片段。其余情况留空；勿从 NURI 的回复摘抄。\n"
        "- 孩子姓名、出生日期、年龄不要复制到 key 或 value。\n"
        + memory_taxonomy.extraction_guide() + "\n\n"
        "retire：已经记住的信息里，被这段对话明确推翻、不再成立的条目"
        "（例如以前记着在训睡，现在家长说不训了），填它原来的 category 和 key。"
        "只是没提到的不算推翻；拿不准就不要填。\n\n"
        "follow_ups：过一段时间值得回头关心一次的事。包括家长提到的有日期的安排"
        "（几号开始托婴、哪天回诊、下周满两岁），也包括正在进行、需要一段时间才看得出结果的事"
        "（在戒尿布、刚换睡眠作息、在试新食材），以及 NURI 自己刚承诺过要之后再看的事。\n"
        "- topic：4-8 字的短标题，同一件事每次都要用同样的写法，这是去重的依据"
        "（例如固定写「托婴适应」，不要一次写「托婴」一次写「上托婴中心的适应」）\n"
        "- note：一句话说清楚要问什么，要带上具体背景，让之后问起来不像罐头问候\n"
        "- child_evidence：仅当家长最后一句原话同时包含孩子姓名和这件事时，"
        "摘录那一小段原话；关于家长本人或对象不明时留空。不要从 NURI 的回复推断对象。\n"
        "- scope：此事明确针对孩子填 child，针对家长或全家填 family；对象不明填 unknown。\n"
        "- due_date：家长明确讲了日期就填 YYYY-MM-DD，没讲就填空字符串。"
        "一段话里出现好几个日期时，填最值得回头关心的那个未来日期"
        "（例如同时提到「7/30 签约」和「9/1 开始托婴」，要问的是入托适应，就填 9/1）\n"
        "- 纯粹的情绪倾诉、已经解决完的事、不需要再追问的闲聊，不要放进来"
    )
    if temporal_context is not None:
        system += (
            "\n\n" + temporal.prompt_block(temporal_context) +
            "\n- 提取 memories.value、follow_up.note 和 due_date 时，将相对日期规范化为用户当地的绝对日期。"
            "无法从时间标注确定的日期不要猜，due_date 留空。"
        )
    proof_fields = {}
    if alpha:
        system += (
            "\n仅最后一条家长消息提供新证据。前文只消解指代；不要重存旧事实、转述、假设、提问中的猜测。"
            "parent_evidence 必须是最后一条家长输入中支持本项的连续原文（不带时间标注）。"
            "分别提取家长的教育理念、服务偏好、实际场景和安全需求。明确拒绝的方法是 constraint。"
            "即使没有孩子档案，也要用 child_state 分项提取反复行为、兴趣、阶段变化、值得复盘的安全事件。"
            "不要把孩子的行为写成全家偏好。保留频率、否定和事件时间，不推断动机、身份、诊断。"
            "不要将临时购买需求写成家庭习惯。不要根据旧记忆自行确认或刷新。"
        )
        proof_fields = {"parent_evidence": {"type": "string"}}
    known_block = _known_memories_block(known)
    if known_block:
        convo = f"{known_block}\n\n对话：\n{convo}"
    try:
        resp = oai.chat.completions.create(
            model="gpt-5.4-mini",
            messages=[{"role": "system", "content": system}, {"role": "user", "content": convo}],
            response_format={
                "type": "json_schema",
                "json_schema": {
                    "name": "memory_extraction",
                    "strict": True,
                    "schema": {
                        "type": "object",
                        "properties": {
                            "memories": {
                                "type": "array",
                                "items": {
                                    "type": "object",
                                    "properties": {
                                        "category": {
                                            "type": "string",
                                            "enum": ["preference", "concern", "child_state", "fact", "constraint"],
                                        },
                                        "subcategory": {
                                            "type": "string",
                                            "enum": memory_taxonomy.subcategory_ids(),
                                        },
                                        # A behavior the child is showing, from the
                                        # closed vocabulary; "" for everything else.
                                        "tag": {
                                            "type": "string",
                                            "enum": ["", *memory_taxonomy.BEHAVIOR_TAGS_BY_ID],
                                        },
                                        "key": {"type": "string"},
                                        "value": {"type": "string"},
                                        "confidence": {"type": "number"},
                                        "child_evidence": {"type": "string", "description": "Exact quote from the last parent message, or empty"},
                                        **proof_fields,
                                    },
                                    "required": ["category", "subcategory", "tag", "key", "value", "confidence", "child_evidence", *proof_fields],
                                    "additionalProperties": False,
                                },
                            },
                            "follow_ups": {
                                "type": "array",
                                "items": {
                                    "type": "object",
                                    "properties": {
                                        # Short handle, reused as the dedupe key.
                                        "topic": {"type": "string"},
                                        "note": {"type": "string"},
                                        # "" when the parent named no date; the
                                        # topic then decides the interval.
                                        "due_date": {"type": "string"},
                                        "child_evidence": {"type": "string"},
                                        "scope": {"type": "string", "enum": ["child", "family", "unknown"]},
                                        **proof_fields,
                                    },
                                    "required": ["topic", "note", "due_date", "child_evidence", "scope", *proof_fields],
                                    "additionalProperties": False,
                                },
                            },
                            "retire": {
                                "type": "array",
                                "items": {
                                    "type": "object",
                                    "properties": {
                                        "category": {"type": "string"},
                                        "key": {"type": "string"},
                                    },
                                    "required": ["category", "key"],
                                    "additionalProperties": False,
                                },
                            },
                        },
                        "required": ["memories", "follow_ups", "retire"],
                        "additionalProperties": False,
                    },
                },
            },
        )
        llm_usage.record(
            "chat.memory_extract", "gpt-5.4-mini", usage=getattr(resp, "usage", None),
        )
        data = json.loads(resp.choices[0].message.content)
        return {
            "memories": [labelled_memory(m) for m in data.get("memories", [])[:8 if alpha else 5]],
            "follow_ups": data.get("follow_ups", [])[:3],
            "retire": data.get("retire", [])[:5],
        }
    except Exception as e:
        print(f"[error] extract_memories_sync failed: {type(e).__name__}")
        return {"memories": [], "follow_ups": [], "retire": []}

def labelled_memory(m: dict) -> dict:
    """An extracted memory with its subcategory and tag folded into the key
    (memory_taxonomy.make_key). `replaces` keeps the key the extractor copied,
    so a row stored before subcategories existed is renamed, not duplicated."""
    if not isinstance(m, dict):
        return m
    raw = (m.get("key") or "").strip()
    out = {k: v for k, v in m.items() if k not in ("subcategory", "tag")}
    out["key"] = memory_taxonomy.make_key(m.get("subcategory") or "", raw, m.get("tag") or "")
    if raw and raw != out["key"]:
        out["replaces"] = raw
    return out


def _session_child_state(query, user_id: str, child_id: str, session_id: str):
    return (query.eq("user_id", user_id).eq("child_id", child_id).eq("category", "child_state")
            .eq("status", "active").eq("source_type", "chat").eq("source_id", session_id))


async def direct_edit_target(user_id: str, child_id: str, session_id: str,
                             old: str, keys: frozenset[str]) -> Optional[dict]:
    """No guess from partial results. Match the prose locally, not in a query URL."""
    sb = runtime.get_supabase()
    if not sb:
        return None
    query = sb.table("user_memories").select("id,key,value,updated_at")
    scoped = _session_child_state(query, user_id, child_id, session_id)
    result = await anyio.to_thread.run_sync(scoped.limit(KNOWN_MEMORIES_FOR_EXTRACTION + 1).execute)
    if not isinstance(result.data, list) or len(result.data) > KNOWN_MEMORIES_FOR_EXTRACTION:
        return None
    matches = [row for row in result.data if str(row.get("value") or "").strip().casefold() == old]
    if len(matches) != 1:
        return None
    row = matches[0]
    if not row.get("id") or not row.get("updated_at"):
        return None
    return row if memory_taxonomy.bare_key(row.get("key") or "").casefold() in keys else None


async def apply_direct_edit(user_id: str, child_id: str, session_id: str, row: dict, value: str) -> None:
    """Update only the selected revision. Never upsert, rename, or reactivate."""
    sb = runtime.get_supabase()
    if not sb:
        return
    stamp = now()
    update = sb.table("user_memories").update(
        {"value": value, "last_confirmed_at": stamp, "updated_at": stamp}
    )
    scoped = _session_child_state(update, user_id, child_id, session_id)
    guarded = scoped.eq("id", row["id"]).eq("key", row["key"]).eq("updated_at", row["updated_at"])
    await anyio.to_thread.run_sync(guarded.execute)


PENDING_CHILD = "pending_child"
REPORT_PREFIX = "unassigned:"


async def upsert_memories(
    memories: list[dict], *, user_id: str, child_id: Optional[str],
    source_type: str, source_id: Optional[str],
    replacement: Optional[tuple[str, str]] = None, pending: bool = False,
) -> None:
    """A weaker guess can't renew or replace an active fact. Only literal,
    parent-confirmed replacements can override confidence for a child's state."""
    sb = runtime.get_supabase()
    if not sb or not memories:
        return
    if pending and (child_id or not runtime.alpha_features_available()):
        return
    status = PENDING_CHILD if pending else "active"
    now_iso = now()
    for m in memories:
        key = (m.get("key") or "").strip()
        value = (m.get("value") or "").strip()
        category = m.get("category") or "fact"
        confidence = float(m["confidence"] if m.get("confidence") is not None else 0.7)
        if not key or not value or key.startswith(REPORT_PREFIX):
            continue
        if pending:
            category = "child_state"
            key = REPORT_PREFIX + hashlib.sha256(key.encode()).hexdigest()[:24]
        try:
            # The same fact may be stored under its key from before
            # subcategories (memory_taxonomy): find it and rename it.
            keys = [key] if pending else list(dict.fromkeys(
                k for k in (key, (m.get("replaces") or "").strip(), memory_taxonomy.bare_key(key))
                if k and not k.startswith(REPORT_PREFIX)
            ))
            q = (sb.table("user_memories").select("id,key,value,confidence,status,updated_at")
                 .eq("user_id", user_id).eq("category", category))
            q = q.eq("key", key) if len(keys) == 1 else q.in_("key", keys)
            q = q.is_("child_id", "null") if child_id is None else q.eq("child_id", child_id)
            existing = await anyio.to_thread.run_sync(lambda: q.execute())
            if existing.data:
                match = next((r for r in existing.data if r.get("key") == key), existing.data[0])
                row_id = match["id"]
                old_confidence = match.get("confidence") or 0
                updates = {
                    "source_id": source_id,
                    "last_confirmed_at": None if pending else now_iso,
                    "updated_at": now_iso,
                    "status": status,
                }
                # A retired row's confidence described a fact that is no
                # longer true; it gives no reason to keep the old wording.
                retired = (match.get("status") or "active") != status
                previous = str(match.get("value") or "").strip()
                corrected = (
                    child_id and category == "child_state" and match.get("key") == key
                    and replacement == (previous.casefold(), value.casefold())
                )
                if not retired and confidence < old_confidence and previous != value and not corrected:
                    # Don't give old prose a fresh confirmation date or source.
                    continue
                if match.get("key") != key:
                    updates["key"] = key
                if confidence >= old_confidence or retired or corrected:
                    updates["value"] = value
                    updates["confidence"] = confidence
                update = (sb.table("user_memories").update(updates).eq("id", row_id)
                          .eq("user_id", user_id).eq("category", category).eq("key", match["key"]))
                update = update.is_("child_id", "null") if child_id is None else update.eq("child_id", child_id)
                if match.get("status"):
                    update = update.eq("status", match["status"])
                if match.get("updated_at"):
                    update = update.eq("updated_at", match["updated_at"])
                result = await anyio.to_thread.run_sync(update.execute)
            else:
                row = {
                    "id": str(uuid.uuid4()), "user_id": user_id, "child_id": child_id,
                    "category": category, "key": key, "value": value, "confidence": confidence,
                    "source_type": source_type, "source_id": source_id, "status": status,
                    "created_at": now_iso, "updated_at": now_iso,
                    "last_confirmed_at": None if pending else now_iso,
                }
                result = await anyio.to_thread.run_sync(lambda: sb.table("user_memories").insert(row).execute())
            if runtime.alpha_features_available():
                print(f"[memory] target={status} result={'written' if result.data else 'no_change'}")
        except Exception as e:
            print(f"[warn] upsert_memories target={status} failed: {type(e).__name__}")

#: A parent message shorter than this rarely carries a durable fact. "嗯"、
#: "好的"、"谢谢" are the common case, and running an extraction over them is a
#: model call spent to be told there is nothing to remember.
MEMORY_MIN_USER_CHARS = int(os.getenv("MEMORY_MIN_USER_CHARS", "12"))

# These signals only admit the message to extraction; they are not facts.
_SHORT_SIGNAL = re.compile(
    r"不要|不再|不想|不[打骂罵]|不喜[欢歡]|拒[绝絕]|[讨討][厌厭]|偏好|喜[欢歡]|感[兴興]趣|"
    r"[总總]是|[总總][爱愛]|常常|[经經]常|每天|每晚|最近|每次|一直|[过過]敏|"
    r"[链鏈連]接|連結|以后|以後|[记記]住|[坚堅]持|[习習][惯慣]|"
    r"\b(?:always|often|allergic|prefers?|loves?|never|no spanking|links?)\b", re.I,
)


def explicit_link_preference(text: str) -> dict | None:
    """A direct format correction, not an endorsement of any product."""
    text = text.strip().rstrip("。.!！")
    if not re.fullmatch(
        r"(?:(?:请|請|麻烦|麻煩)?(?:直接)?(?:给我|給我|发我|發我|我要的是|我想要|我要|我需要)"
        r"(?:直接)?(?:产品|商品|购买|购物|產品|購買|購物)(?:的)?(?:链接|連結|鏈接)|"
        r"(?:please |i want |i need |give me |send me )(?:the |direct )?(?:product|purchase) links?)",
        text, re.I,
    ):
        return None
    return {"category": "preference", "key": "shopping/direct_links",
            "value": "推荐商品时偏好直接提供商品链接", "confidence": 1.0}


def worth_extracting(history: list[dict]) -> bool:
    """Whether this turn plausibly contains something to remember.

    Extraction used to run on every single turn. It is a background task so it
    never cost latency, but it did cost a model call each time — including for
    acknowledgements and thanks, which by definition state nothing new.
    """
    latest = next(
        (m for m in reversed(history) if m.get("role") == "user" and (m.get("text") or "").strip()),
        None,
    )
    if not latest:
        return False
    text = (latest.get("text") or "").strip()
    if text == "[图片]":
        return False
    return len(text) >= MEMORY_MIN_USER_CHARS or (
        runtime.alpha_features_available() and bool(_SHORT_SIGNAL.search(text))
    )


# Default gap before checking back, when the parent didn't give a date. Without
# these most follow-ups would never come due: "最近在戒尿布" is worth revisiting
# but carries no deadline of its own. Keyed by the topic words the extractor is
# told to use; anything unmatched falls back to the default.
FOLLOW_UP_INTERVALS = {
    "睡眠": 4, "喂养": 5, "餵養": 5, "副食品": 5, "辅食": 5,
    "就医": 3, "就醫": 3, "生病": 3, "发烧": 2, "發燒": 2, "疫苗": 3,
    "情绪": 7, "情緒": 7, "行为": 7, "行為": 7,
    "发展": 21, "發展": 21, "里程碑": 21,
    "托婴": 14, "托嬰": 14, "入园": 14, "幼儿园": 14, "幼兒園": 14,
    "戒奶": 14, "戒尿布": 14, "断奶": 14, "斷奶": 14,
}
FOLLOW_UP_DEFAULT_DAYS = int(os.getenv("FOLLOW_UP_DEFAULT_DAYS", "7"))
#: Anything not asked within this window of falling due is stale — a parenting
#: situation a month old has usually resolved itself, and asking about it reads
#: as not having been paying attention.
FOLLOW_UP_EXPIRE_DAYS = int(os.getenv("FOLLOW_UP_EXPIRE_DAYS", "30"))


def follow_up_due_at(
    item: dict,
    temporal_context: Optional[temporal.TemporalContext] = None,
) -> tuple[str, str]:
    """Resolve when to come back to something, and record where the date came
    from. A parent-stated date is used as given; otherwise the topic decides."""
    stated = (item.get("due_date") or "").strip()
    local_today = (
        temporal_context.user_local.date()
        if temporal_context is not None else date.today()
    )
    if stated:
        try:
            d = date.fromisoformat(stated[:10])
            # A date already in the past was probably mentioned as history
            # rather than as a plan; check in tomorrow instead of never.
            if d < local_today:
                d = local_today + timedelta(days=1)
            target_zone = (
                temporal_context.user_local.tzinfo
                if temporal_context is not None else timezone.utc
            )
            local_due = datetime.combine(d, dt_time(9, 0), tzinfo=target_zone)
            return local_due.astimezone(timezone.utc).isoformat(), "stated"
        except (ValueError, TypeError):
            pass
    topic = (item.get("topic") or "") + (item.get("note") or "")
    days = next((v for k, v in FOLLOW_UP_INTERVALS.items() if k in topic), FOLLOW_UP_DEFAULT_DAYS)
    if temporal_context is not None:
        # Follow-ups are a user-facing local-day concept, not a fixed number of
        # elapsed UTC hours. Scheduling at 09:00 on the target local date keeps
        # them natural across DST transitions (where +N*24h would drift by an
        # hour) and consistent with explicitly stated dates above.
        target_date = local_today + timedelta(days=days)
        local_due = datetime.combine(
            target_date, dt_time(9, 0), tzinfo=temporal_context.user_local.tzinfo,
        )
        return local_due.astimezone(timezone.utc).isoformat(), "inferred"
    return (datetime.now(timezone.utc) + timedelta(days=days)).isoformat(), "inferred"


# A reminder being drafted is still open for corrections and resolution.
# Only the scheduler distinguishes an available item from an in-flight one.
_OPEN_FOLLOW_UP_STATES = ("pending", "dispatching")


async def upsert_follow_ups(
    items: list[dict], *, user_id: str, source_id: Optional[str],
    temporal_context: Optional[temporal.TemporalContext] = None,
    children: Optional[list[dict]] = None,
) -> None:
    """Update the open follow-up for this child and topic, including drafts."""
    sb = runtime.get_supabase()
    if not sb or not items:
        return
    now_iso = now()
    valid_child_ids = {str(c.get("id")) for c in (children or []) if c.get("id")}
    for item in items[:3]:
        topic = (item.get("topic") or "").strip()
        if not topic:
            continue
        child_id = item.get("child_id") or None
        if child_id and children is not None and str(child_id) not in valid_child_ids:
            continue
        due_at, due_source = follow_up_due_at(item, temporal_context)
        try:
            def _open_query():
                query = (sb.table("follow_ups").select("id,due_source")
                         .eq("user_id", user_id).eq("topic", topic)
                         .in_("status", _OPEN_FOLLOW_UP_STATES))
                return query.eq("child_id", child_id) if child_id else query.is_("child_id", "null")
            existing = await anyio.to_thread.run_sync(
                lambda: _open_query().execute()
            )
            if existing.data:
                row_id = existing.data[0]["id"]
                # Never let an inferred date overwrite one the parent gave.
                patch = {
                    "note": (item.get("note") or "").strip(),
                    "updated_at": now_iso,
                }
                if not (existing.data[0].get("due_source") == "stated" and due_source == "inferred"):
                    patch.update({"due_at": due_at, "due_source": due_source})
                await anyio.to_thread.run_sync(
                    lambda: sb.table("follow_ups").update(patch)
                    .eq("id", row_id).eq("user_id", user_id)
                    .in_("status", _OPEN_FOLLOW_UP_STATES).execute()
                )
            else:
                row = {
                    "id": str(uuid.uuid4()), "user_id": user_id, "child_id": child_id,
                    "topic": topic, "note": (item.get("note") or "").strip(),
                    "due_at": due_at, "due_source": due_source,
                    "source_message_id": source_id, "status": "pending",
                    "created_at": now_iso, "updated_at": now_iso,
                }
                await anyio.to_thread.run_sync(
                    lambda: sb.table("follow_ups").insert(row).execute()
                )
        except Exception as e:
            print(f"[warn] upsert_follow_ups topic={topic}: {e}")


_RESOLVED_RE = re.compile(
    r"好了|解决了|结束了|恢复了|已(?:经)?(?:解决|结束|恢复正常|没事|完全康复)|"
    r"(?:不用|不必|不要)(?:再)?(?:跟进|提醒|回访|问)|"
    r"\b(resolved|is fine now|stop reminding|no longer an issue)\b", re.I,
)
_UNSURE = re.compile(
    r"还没|并没|没有|不是|未能|尚未|并未|不算|如果|假如|会不会|是否|怎么|希望|等到|[吗么嗎?？]|"
    r"\b(not|never|if|isn['’]t|hasn['’]t|maybe)\b", re.I,
)


def _resolved_clauses(text: str):
    for clause in re.split(r"[，,。！!；;\n]|但是|不过|可是|然而|但|\bbut\b", str(text or ""), flags=re.I):
        if _RESOLVED_RE.search(clause) and not _UNSURE.search(clause):
            yield clause


def resolved_topic(text: str, topic: str) -> bool:
    # “睡眠好了，但吃饭还没好” should not close the food reminder.
    if not topic:
        return False
    # A stored label like 睡眠问题 is often spoken as 睡眠好了. Require the
    # resolution immediately after the stem, not a related topic like 睡眠环境.
    stem = topic.removesuffix("问题")
    for clause in _resolved_clauses(text):
        if topic in clause:
            return True
        if stem != topic and len(stem) >= 2 and re.search(
            re.escape(stem) + r"(?:已经|现在|目前)?(?:好了|解决了|恢复正常了)[。.\s]*$", clause,
        ):
            return True
    return False


def is_explicit_resolution(text: str) -> bool:
    return any(_resolved_clauses(text))


_GENERIC_RESOLUTION = re.compile(r"(?:已(?:经)?|现在|目前)?(?:好了|解决了|没事了|恢复正常了)[。.!！\s]*$")
_RESOLUTION_CONTEXT_WINDOW = timedelta(hours=24)


def _resolution_time(value: object) -> Optional[datetime]:
    if not value:
        return None
    try:
        parsed = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
        return parsed.astimezone(timezone.utc) if parsed.tzinfo else None
    except (TypeError, ValueError):
        return None


async def _asked_within_day(sb: Any, user_id: str) -> bool:
    cutoff = datetime.now(timezone.utc) - timedelta(days=1)
    recent = await anyio.to_thread.run_sync(
        lambda: sb.table("follow_ups").select("id")
        .eq("user_id", user_id).eq("status", "asked")
        .gte("asked_at", cutoff.isoformat()).limit(1).execute()
    )
    return bool(recent.data)


def _recent_resolution_context(prior: Optional[dict], current: dict) -> bool:
    before = _resolution_time((prior or {}).get("created_at"))
    after = _resolution_time(current.get("created_at"))
    return bool(before and after and timedelta(0) <= after - before <= _RESOLUTION_CONTEXT_WINDOW)


def _rejected_subject(text: str, children: list[dict], history=()) -> bool:
    # Delayed import: brain_v2 uses this store's name and resolution helpers.
    from backend.nuri_core.brain_v2 import ground_turn

    subject = ground_turn(history, text, children)
    return subject.unbound_facts or (subject.ambiguous and (subject.corrected or len(children) == 1))


def _resolved_follow_up_ids(
    parent_text: str, children: list[dict], rows: list[dict],
    *, prior: Optional[dict] = None, current: Optional[dict] = None,
    history: Optional[list[dict]] = None,
) -> set[str]:
    """Resolve a topic only when the current or immediately prior turn binds it."""
    named = child_mentions(parent_text, children)
    recent = history if history is not None else [m for m in (prior, current) if m]
    if len(named) > 1 or _rejected_subject(parent_text, children, recent):
        return set()
    target_id = str(named[0].get("id") or "") if named else ""
    if not target_id and len(children) == 1:
        target_id = str(children[0].get("id") or "")
    explicit = {
        str(row["id"]) for row in rows
        if resolved_topic(parent_text, str(row.get("topic") or ""))
        and (not row.get("child_id") or str(row.get("child_id")) == target_id)
        and (row.get("child_id") or len(children) == 1)
        and (target_id or not row.get("child_id"))
    }
    if explicit:
        return explicit
    # A bare "已经好了" can refer to the previous turn, but neither the number
    # of open reminders nor a model guess is evidence of its child and topic.
    if not _GENERIC_RESOLUTION.fullmatch(parent_text.strip()):
        return set()
    if current is None or not _recent_resolution_context(prior, current):
        return set()
    prior_text = str((prior or {}).get("text") or "")
    prior_children = child_mentions(prior_text, children)
    if len(prior_children) != 1 or _rejected_subject(prior_text, children):
        return set()
    # A single pending row does not make a two-issue utterance unambiguous.
    prior_body = prior_text.rstrip("。.!！ ")
    if re.search(r"[，,。；;、\n]", prior_body) or re.search(
        r"(?:和|与|以及|还有).{0,16}(?:问题|困難|困难|情况)", prior_body
    ):
        return set()
    child_id = str(prior_children[0].get("id") or "")
    candidates = [
        row for row in rows
        if str(row.get("child_id") or "") == child_id
        and bool(row.get("topic")) and str(row["topic"]) in prior_text
    ]
    return {str(candidates[0]["id"])} if len(candidates) == 1 else set()


async def close_resolved_follow_ups(
    user_id: str, parent_text: str, children: list[dict],
    *, history: Optional[list[dict]] = None,
) -> int:
    """Close an explicit topic or a uniquely grounded recent resolution.

    Ambiguous pronouns or a generic "better" do not authorize retiring a
    sibling's reminder. This intentionally leaves uncertain cases pending.
    """
    if not user_id or not is_explicit_resolution(parent_text):
        return 0
    sb = runtime.get_supabase()
    if not sb:
        return 0
    try:
        res = await anyio.to_thread.run_sync(
            lambda: sb.table("follow_ups").select("id,child_id,topic")
            .eq("user_id", user_id).in_("status", _OPEN_FOLLOW_UP_STATES).execute()
        )
        turns = [m for m in (history or []) if m.get("role") == "user"]
        current = turns[-1] if turns and str(turns[-1].get("text") or "") == parent_text else None
        prior = turns[-2] if current is not None and len(turns) > 1 else None
        matched = _resolved_follow_up_ids(
            parent_text, children, list(res.data or []), prior=prior, current=current, history=turns,
        )
        closed = 0
        for row in res.data or []:
            if str(row["id"]) not in matched:
                continue
            result = await anyio.to_thread.run_sync(
                lambda row_id=row["id"]: sb.table("follow_ups")
                .update({"status": "done", "updated_at": now()})
                .eq("id", row_id).eq("user_id", user_id)
                .in_("status", _OPEN_FOLLOW_UP_STATES).execute()
            )
            closed += int(bool(result.data))
        return closed
    except Exception as e:
        print(f"[warn] close_resolved_follow_ups: {e}")
        return 0


_CHECK_IN_TURN_LIMIT = 256


async def _check_in_history(sb, user_id: str, item_time: datetime) -> Optional[dict[str, list[dict]]]:
    """Return complete, owner-scoped evidence or None (defer, never guess)."""
    # A reply in an old session can be newer than the reminder. Fetch by
    # message time, including enough prior context for a bare "已经好了".
    since = item_time - _RESOLUTION_CONTEXT_WINDOW
    result = await anyio.to_thread.run_sync(
        lambda: sb.table("chat_messages")
        .select("session_id,role,text,created_at,chat_sessions!inner(user_id)", count="exact")
        .eq("chat_sessions.user_id", user_id).eq("role", "user")
        .gte("created_at", since.isoformat()).order("created_at")
        .limit(_CHECK_IN_TURN_LIMIT).execute()
    )
    # A row cap, partial response or missing count is not a clean history.
    rows = result.data
    if not isinstance(rows, list) or result.count != len(rows) or len(rows) > _CHECK_IN_TURN_LIMIT:
        return None
    sessions: dict[str, list[dict]] = {}
    for message in rows:
        session = message.get("chat_sessions")
        sid = message.get("session_id")
        if (not isinstance(session, dict) or session.get("user_id") != user_id
                or not isinstance(sid, str) or not sid or message.get("role") != "user"
                or not isinstance(message.get("text"), str)):
            return None
        sessions.setdefault(sid, []).append(message)
    return sessions


async def follow_up_still_pending(user_id: str, item: dict, *, draft: str = "") -> bool:
    """Recheck a composed check-in immediately before delivery.

    A false or uncertain read must suppress sending. The caller still owns the
    send and should call this after composition, just before its side effect.
    """
    if not user_id or not item.get("id"):
        return False
    sb = runtime.get_supabase()
    if not sb:
        return False
    try:
        expected_status = "dispatching" if item.get("_claimed") else "pending"
        res = await anyio.to_thread.run_sync(
            lambda: sb.table("follow_ups").select("id,child_id,topic,note,due_at,status,created_at")
            .eq("id", item["id"]).eq("user_id", user_id)
            .eq("status", expected_status).maybe_single().execute()
        )
        row = res.data or {}
        if not row or str(row.get("child_id") or "") != str(item.get("child_id") or ""):
            return False
        if expected_status == "dispatching" and await _asked_within_day(sb, user_id):
            return False
        if str(row.get("topic") or "") != str(item.get("topic") or ""):
            return False
        if row.get("note") != item.get("note"):
            return False
        due = datetime.fromisoformat(str(row.get("due_at") or "").replace("Z", "+00:00"))
        if due > datetime.now(timezone.utc):
            return False
        # A background extraction may still be running after the parent says a
        # matter is settled. Check the last user turns as well as the row.
        created_at = row.get("created_at")
        if not created_at:
            return False
        pending = await anyio.to_thread.run_sync(
            lambda: sb.table("follow_ups").select("id,child_id,topic,due_at,status")
            .eq("user_id", user_id).in_("status", _OPEN_FOLLOW_UP_STATES).execute()
        )
        pending_rows = list(pending.data or [])
        if any(other.get("id") != row["id"] and other.get("child_id") == row.get("child_id")
               and other.get("topic") == row.get("topic") for other in pending_rows):
            return False
        refreshed = next((candidate for candidate in pending_rows if
            str(candidate.get("id") or "") == str(row["id"])
            and candidate.get("status") == expected_status
            and str(candidate.get("child_id") or "") == str(row.get("child_id") or "")
            and str(candidate.get("topic") or "") == str(row.get("topic") or "")
        ), None)
        if refreshed is None:
            return False
        refreshed_due = _resolution_time(refreshed.get("due_at"))
        if refreshed_due is None or refreshed_due > datetime.now(timezone.utc):
            return False
        item_time = _resolution_time(created_at)
        if item_time is None:
            return False
        children = await load_children(user_id)
        sessions = await _check_in_history(sb, user_id, item_time)
        if sessions is None:
            return False
        later_turns = []
        for messages in sessions.values():
            timed = [(_resolution_time(m.get("created_at")), m) for m in messages]
            if any(moment is None for moment, _ in timed):
                return False
            timed.sort(key=lambda pair: pair[0])
            turns = [message for _, message in timed]
            for index, (message_time, message) in enumerate(timed):
                if message_time <= item_time:
                    continue
                later_turns.append((message_time, message))
                text = message["text"]
                # Ordinary turns are still evidence for corrections and for
                # the next turn, but need no topic-by-topic resolution pass.
                if not (_RESOLVED_RE.search(text) or _GENERIC_RESOLUTION.fullmatch(text.strip())):
                    continue
                matched = _resolved_follow_up_ids(
                    text, children, pending_rows,
                    prior=turns[index - 1] if index else None, current=message,
                    history=turns[max(0, index - 7):index + 1],
                )
                if str(row["id"]) in matched:
                    return False
                # Ambiguous resolution cannot retire any row, but neither can
                # we safely ask about that same topic until it is clarified.
                topic = str(row.get("topic") or "")
                if resolved_topic(text, topic):
                    if _rejected_subject(text, children):
                        return False
                    named = child_mentions(text, children)
                    bound = str(row.get("child_id") or "")
                    if not bound or len(named) != 1 or str(named[0].get("id") or "") == bound:
                        return False
                if index and topic and _GENERIC_RESOLUTION.fullmatch(text.strip()):
                    prior = turns[index - 1]
                    prior_text = str(prior.get("text") or "")
                    if (topic in prior_text and _recent_resolution_context(prior, message)
                            and _rejected_subject(prior_text, children)):
                        return False
        if later_turns and row.get("child_id"):
            # Keep conversational resolution local to each session, but apply
            # explicit named corrections in event order even across sessions.
            # Delayed import: summary_facts uses this store's name matching.
            from backend.nuri_core import summary_facts

            if not summary_facts.compatible_check_in(
                later_turns, children, str(row["child_id"]),
                (row.get("topic") or "", row.get("note") or "", draft),
            ):
                return False
        if item.get("_claimed"):
            # The chat/background writer can close or revise the reminder while
            # we read the sessions. Never send a draft for a different snapshot.
            latest = await anyio.to_thread.run_sync(
                lambda: sb.table("follow_ups").select("id,child_id,topic,due_at,note")
                .eq("user_id", user_id).eq("id", item["id"])
                .eq("status", "dispatching").maybe_single().execute()
            )
            return bool(latest and latest.data and all(
                latest.data.get(key) == item.get(key)
                for key in ("id", "child_id", "topic", "due_at", "note")
            ))
        return True
    except Exception as e:
        print(f"[warn] follow_up_still_pending: {type(e).__name__}")
        return False


async def get_follow_up_context(
    user_id: Optional[str], limit: int = 3, *, target_child_id: Optional[str] = None,
) -> str:
    """Open follow-ups that have come due, for the reply prompt.

    This is the quieter of the two channels. The scheduled check-in is what
    makes a parent feel remembered; this one just stops NURI from asking about
    副食品 while the parent is already talking about it, and lets it close the
    loop naturally when they happen to be here anyway.
    """
    if not user_id:
        return ""
    sb = runtime.get_supabase()
    if not sb:
        return ""
    try:
        def _read():
            q = (sb.table("follow_ups").select("child_id,topic,note,due_at")
                 .eq("user_id", user_id).eq("status", "pending")
                 .lte("due_at", now()))
            if target_child_id:
                q = q.eq("child_id", target_child_id)
            return q.order("due_at").limit(limit).execute()
        res = await anyio.to_thread.run_sync(_read)
        rows = res.data or []
    except Exception as e:
        print(f"[warn] get_follow_up_context: {e}")
        return ""
    if not rows:
        return ""
    lines = "\n".join(f"- {r['topic']}：{r.get('note') or ''}" for r in rows)
    return (
        "之前聊过、现在到了可以回头关心一下的事：\n" + lines +
        "\n如果和家长这一轮说的自然接得上，就顺势关心一句；接不上就不要硬提，"
        "更不要一次问完好几件。"
    )


async def take_due_follow_up(user_id: str) -> Optional[dict]:
    """Atomically claim the oldest due item for this family.

    One at a time, deliberately. A family can easily have five things due at
    once — sleep, solids, daycare, a check-up — and a digest of all five is a
    to-do list rather than someone remembering to ask after you.
    """
    sb = runtime.get_supabase()
    if not sb:
        return {"_suppressed": True}
    cutoff = (datetime.now(timezone.utc) - timedelta(days=FOLLOW_UP_EXPIRE_DAYS)).isoformat()
    try:
        # Aged-out items are retired first, so a long-abandoned topic can't sit
        # at the head of the queue blocking everything behind it.
        await anyio.to_thread.run_sync(
            lambda: sb.table("follow_ups").update({"status": "expired", "updated_at": now()})
            .eq("user_id", user_id).eq("status", "pending").lt("due_at", cutoff).execute()
        )
        # A different scheduler may be composing or sending for this account.
        # Do not take its next due item while that delivery is in flight.
        busy = await anyio.to_thread.run_sync(
            lambda: sb.table("follow_ups").select("id")
            .eq("user_id", user_id).eq("status", "dispatching").limit(1).execute()
        )
        if busy.data:
            return {"_suppressed": True}
        # Re-running the daily trigger after a completed delivery must not
        # advance to a second due topic for the same family.
        if await _asked_within_day(sb, user_id):
            return {"_suppressed": True}
        res = await anyio.to_thread.run_sync(
            lambda: sb.table("follow_ups").select("id,child_id,topic,note,due_at")
            .eq("user_id", user_id).eq("status", "pending")
            .lte("due_at", now()).order("due_at").order("id").limit(1).execute()
        )
        rows = res.data or []
        if not rows:
            return None
        candidate = rows[0]
        # The update predicate is the cross-process claim. A second worker
        # racing on the same row gets no returned row and must not send.
        claimed = await anyio.to_thread.run_sync(
            lambda: sb.table("follow_ups")
            .update({"status": "dispatching", "updated_at": now()})
            .eq("id", candidate["id"]).eq("user_id", user_id)
            .eq("status", "pending").lte("due_at", now())
            .select("id,child_id,topic,note,due_at,created_at").execute()
        )
        if not claimed.data:
            return {"_suppressed": True}
        claims = await anyio.to_thread.run_sync(
            lambda: sb.table("follow_ups").select("id,due_at")
            .eq("user_id", user_id).eq("status", "dispatching").execute()
        )
        winner = min(claims.data or [], key=lambda row: (str(row.get("due_at") or ""), str(row.get("id") or "")), default={})
        if str(winner.get("id") or "") != str(candidate["id"]):
            await release_follow_up_claim(candidate["id"], user_id=user_id)
            return {"_suppressed": True}
        return {**claimed.data[0], "_claimed": True}
    except Exception as e:
        print(f"[warn] take_due_follow_up {user_id}: {e}")
        return {"_suppressed": True}


async def release_follow_up_claim(follow_up_id: str, *, user_id: str) -> None:
    """Return an unsent claim to pending; never reset a later terminal state."""
    sb = runtime.get_supabase()
    if not sb:
        return
    try:
        await anyio.to_thread.run_sync(
            lambda: sb.table("follow_ups")
            .update({"status": "pending", "updated_at": now()})
            .eq("id", follow_up_id).eq("user_id", user_id)
            .eq("status", "dispatching").execute()
        )
    except Exception as e:
        print(f"[warn] release_follow_up_claim {follow_up_id}: {e}")


async def mark_follow_up_asked(follow_up_id: str, *, user_id: str, claimed: bool = False) -> None:
    sb = runtime.get_supabase()
    if not sb:
        return
    try:
        now_iso = now()
        await anyio.to_thread.run_sync(
            lambda: sb.table("follow_ups")
            .update({
                "status": "asked", "asked_at": now_iso,
                "updated_at": now_iso,
            })
            .eq("id", follow_up_id).eq("user_id", user_id)
            .eq("status", "dispatching" if claimed else "pending").execute()
        )
    except Exception as e:
        print(f"[warn] mark_follow_up_asked {follow_up_id}: {e}")


#: How many rows to fetch before ranking. Wider than what ships in the prompt
#: because the top three are picked by relevance to *this* question, and a
#: recency-ordered fetch of exactly three would pre-empt that choice.
MEMORY_FETCH_LIMIT = 40


async def get_memory_context(
    user_id: Optional[str], query: str = "", limit: int = MEMORY_FETCH_LIMIT,
    *, include_standing: bool = True, target_child_id: Optional[str] = None,
) -> str:
    """The few long-term memories that bear on this question.

    Was: the twelve most recently updated, always, grouped by category. Two
    problems with that. Recency makes it a second short history rather than a
    profile, duplicating what the recent-message window already carries; and
    twelve unbounded values is a block with no ceiling sitting in front of every
    single turn.

    Now: fetch a wider set, rank against the parent's current message, keep the
    top three, cap each. Grouping by category is kept — it reads as a profile
    rather than a list of overheard remarks — but only over what survives.

    `include_standing=False` leaves the constraint rows out of the ranking:
    the four-model pipeline renders them every turn through
    `get_standing_context`, and ranking them here as well would spend one of
    the three slots on a fact the prompt already carries.
    """
    if not user_id:
        return ""
    sb = runtime.get_supabase()
    if not sb:
        return ""
    try:
        def _read():
            q = (sb.table("user_memories").select("category,key,value,updated_at")
                 .eq("user_id", user_id).eq("status", "active"))
            if target_child_id:
                q = q.eq("child_id", target_child_id)
            return q.order("updated_at", desc=True).limit(limit).execute()
        res = await anyio.to_thread.run_sync(_read)
        rows = res.data or []
    except Exception as e:
        print(f"[warn] get_memory_context: {e}")
        return ""
    if not rows:
        return ""
    picked = context_budget.select_memories(
        [
            {"text": r["value"], "category": r["category"],
             "updated_at": r.get("updated_at") or ""}
            for r in rows
            if (r.get("value") or "").strip()
            and (include_standing or r.get("category") != STANDING_CATEGORY)
        ],
        query,
    )
    grouped: dict[str, list[str]] = {}
    for m in picked:
        label = MEMORY_CATEGORY_LABELS.get(m["category"], "其他信息")
        grouped.setdefault(label, []).append(m["text"])
    return "\n".join(f"{label}：{'；'.join(values)}" for label, values in grouped.items())


# ── Standing memories ────────────────────────────────────────────────────────
#
# The few facts every reply and every recommendation must respect: a diagnosis,
# a mobility limit, an allergy, a practice the parent has said they stopped or
# refuse. Ranking memories by overlap with the current message is right for
# everything else and wrong for these — "孩子下肢瘫痪" shares no characters with
# "周末带他去哪里玩", which is exactly the turn where it matters. So they skip
# the ranking and ride along whole, and the home feed reads them too, which
# before this read no long-term memory at all.
#
# Stored as ordinary `user_memories` rows with category='constraint', so no
# migration is involved; retiring one sets status='archived'.

STANDING_CATEGORY = "constraint"
#: A ceiling, not a target. A family with more than this many standing facts
#: has had preferences misfiled as constraints; the newest win.
STANDING_LIMIT = int(os.getenv("STANDING_MEMORY_LIMIT", "8"))
STANDING_TOKEN_LIMIT = int(os.getenv("STANDING_MEMORY_TOKEN_LIMIT", "40"))
#: How much of what is already remembered the extractor sees. Enough to cover a
#: typical family; the extractor only needs it to reuse and retire keys.
KNOWN_MEMORIES_FOR_EXTRACTION = 30


async def load_standing_memories(
    user_id: Optional[str], children: Optional[list] = None,
    *, target_child_id: Optional[str] = None,
) -> list[str]:
    """The active constraint values, newest first, each clipped.

    With `children`, child names and birthdays are redacted, for callers whose
    text crosses into a search or a recommendation model. Never raises: a
    missing constraint is worse than a slow one, but a failed turn is worse
    than both.
    """
    if not user_id:
        return []
    sb = runtime.get_supabase()
    if not sb:
        return []
    try:
        def _read():
            q = (sb.table("user_memories").select("value,updated_at")
                 .eq("user_id", user_id).eq("status", "active")
                 .eq("category", STANDING_CATEGORY))
            if target_child_id:
                q = q.or_(f"child_id.is.null,child_id.eq.{target_child_id}")
            return q.order("updated_at", desc=True).limit(STANDING_LIMIT).execute()
        res = await anyio.to_thread.run_sync(_read)
        rows = res.data or []
    except Exception as e:
        print(f"[warn] load_standing_memories: {e}")
        return []
    out: list[str] = []
    for r in rows:
        value = context_budget.clip(str(r.get("value") or ""), STANDING_TOKEN_LIMIT)
        if children is not None:
            value = redact_child_profile_text(value, children)
        if value and value not in out:
            out.append(value)
    return out


async def get_recalled_memory_context(
    user_id: Optional[str], query: str = "", *, target_child_id: Optional[str] = None,
    include_unassigned: bool = False,
) -> str:
    """The ranked memories without the standing ones, for a pipeline that
    renders those separately (see `get_standing_context`)."""
    active = get_memory_context(
        user_id, query, include_standing=False, target_child_id=target_child_id,
    )
    if not (include_unassigned and user_id and not target_child_id and runtime.alpha_features_available()):
        return await active
    confirmed, reports = await asyncio.gather(active, _unassigned_context(user_id, query))
    return "\n".join(filter(None, [confirmed, reports]))


async def _unassigned_context(uid: str, query: str) -> str:
    """Chat only. Never send provisional observations to the feed or a new profile."""
    try:
        sb = runtime.get_supabase()
        if not sb:
            return ""
        cutoff = (datetime.now(timezone.utc) - timedelta(days=30)).isoformat()
        result = await anyio.to_thread.run_sync(
            lambda: sb.table("user_memories").select("value,updated_at")
            .eq("user_id", uid).eq("status", PENDING_CHILD).eq("category", "child_state")
            .is_("child_id", "null").gte("updated_at", cutoff)
            .order("updated_at", desc=True).limit(MEMORY_FETCH_LIMIT).execute()
        )
        overview = re.search(r"了解.{0,12}多少|记得.{0,8}(?:什么|哪些)|了解我家|記得.{0,8}哪些|what do you (?:know|remember)", query, re.I)
        picked = context_budget.select_memories(
            [{"text": r["value"], "updated_at": r["updated_at"]} for r in result.data or []], query,
            top_k=8 if overview else context_budget.MEMORY_TOP_K,
        )
        if not picked:
            return ""
        return "家长曾描述（孩子归属未确认；仅作回顾，不推测身份、年龄或现状）：\n" + "\n".join(
            f"- {r['updated_at'][:10]} {r['text']}" for r in picked
        )
    except Exception as exc:
        print(f"[memory] pending_read_failed={type(exc).__name__}")
        return ""


def render_standing(values: list[str]) -> str:
    return "\n".join(f"- {v}" for v in values if v)


async def get_standing_context(
    user_id: Optional[str], *, target_child_id: Optional[str] = None,
) -> str:
    """The standing memories as a prompt block. Rendered newest first so a
    fact that changed reads in its current form at the top."""
    return render_standing(await load_standing_memories(
        user_id, target_child_id=target_child_id,
    ))


async def load_known_memories(user_id: Optional[str]) -> list[dict]:
    """Best-effort context for read-only consumers and legacy flows."""
    if not user_id:
        return []
    try:
        return await load_memory_snapshot(user_id)
    except ProfileStorageUnavailable:
        return []


_VOICE_CHILD_SUBJECT = re.compile(
    r"孩子|宝宝|寶寶|小孩|儿子|兒子|女儿|女兒|"
    r"\b(?:child|baby|toddler|son|daughter)\b", re.I,
)


def _voice_child_indexes(children: list[dict]) -> dict[str, int]:
    ids = [row.get("id") for row in children if isinstance(row, dict)]
    return {value: index for index, value in enumerate(ids, 1)
            if isinstance(value, str) and value and ids.count(value) == 1}


def voice_memory_rows(rows: list[dict], children: list[dict]) -> list[dict]:
    """Keep only current, attributable facts for an untargeted voice call."""
    roster = list(children or [])
    indexes = _voice_child_indexes(roster)
    out = []
    for row in rows or []:
        if not isinstance(row, dict) or not str(row.get("value") or "").strip():
            continue
        child_id = row.get("child_id")
        item = dict(row)
        if child_id is not None:
            index = indexes.get(child_id) if isinstance(child_id, str) else None
            if index is None:
                continue
            mentioned = child_mentions(str(item.get("value") or ""), roster)
            if any(child.get("id") != child_id for child in mentioned):
                continue
            if len(roster) > 1:
                # Keep the slot attached to the whole row. The voice
                # renderer otherwise splits semicolons into unlabelled facts.
                value = " ".join(str(item["value"]).splitlines()).replace("；", "，")
                item["value"] = f"孩子{index}：{value}"
        else:
            text = f"{item.get('key') or ''} {item['value']}"
            if (item.get("category") in {"child_state", "concern"}
                    or _VOICE_CHILD_SUBJECT.search(text) or child_mentions(text, roster)):
                continue
        out.append(item)
    return out


async def voice_standing_context(uid: Optional[str], children: list[dict]) -> str:
    """Fetch current household and child constraints without a stale roster."""
    if not uid:
        return ""
    try:
        sb = runtime.get_supabase()
    except Exception:
        return ""
    if not sb:
        return ""
    roster = list(children or [])
    indexes = _voice_child_indexes(roster)
    try:
        def read_family():
            return (sb.table("user_memories").select("value,child_id,updated_at")
                    .eq("user_id", uid).eq("status", "active")
                    .eq("category", STANDING_CATEGORY).is_("child_id", "null")
                    .order("updated_at", desc=True).limit(STANDING_LIMIT).execute().data)

        def read_children():
            return (sb.table("user_memories").select("value,child_id,updated_at")
                    .eq("user_id", uid).eq("status", "active")
                    .eq("category", STANDING_CATEGORY).in_("child_id", list(indexes))
                    .order("updated_at", desc=True).limit(min(40, STANDING_LIMIT * len(indexes))).execute().data)

        family_rows = await anyio.to_thread.run_sync(read_family)
        child_rows = await anyio.to_thread.run_sync(read_children) if indexes else []
        if not isinstance(family_rows, list) or not isinstance(child_rows, list):
            return ""
    except Exception as exc:
        print(f"[warn] voice_standing_context: {type(exc).__name__}")
        return ""

    rows = [{**row, "category": STANDING_CATEGORY} for row in (*family_rows, *child_rows)
            if isinstance(row, dict)]
    rows.sort(key=lambda row: str(row.get("updated_at") or ""), reverse=True)
    values = []
    for row in voice_memory_rows(rows, roster)[:STANDING_LIMIT * 2]:
        value = redact_child_profile_text(row["value"], roster)
        clipped = context_budget.clip(value, STANDING_TOKEN_LIMIT)
        if clipped and clipped not in values:
            values.append(clipped)
    return render_standing(values)


async def load_memory_snapshot(user_id: str) -> list[dict]:
    """A failed comparison read must not look like an empty memory history."""
    try:
        sb = runtime.get_supabase()
        if not sb or not user_id:
            raise ProfileStorageUnavailable("Memory snapshot unavailable")
        res = await anyio.to_thread.run_sync(
            # The dates let a behavior tag run out (critical_periods).
            lambda: sb.table("user_memories").select("category,key,value,child_id,updated_at,last_confirmed_at")
            .eq("user_id", user_id).eq("status", "active")
            .order("updated_at", desc=True).limit(KNOWN_MEMORIES_FOR_EXTRACTION).execute()
        )
        if not isinstance(res.data, list):
            raise ProfileStorageUnavailable("Invalid memory snapshot")
        return res.data
    except ProfileStorageUnavailable:
        raise
    except Exception as e:
        print(f"[warn] load_memory_snapshot: {type(e).__name__}")
        raise ProfileStorageUnavailable("Memory snapshot query failed") from e


async def retire_memories(retire: list[dict], *, user_id: str) -> int:
    """Archive memories the conversation overturned. Only keys the user
    actually has are touched, by (user_id, category, key). Returns how many
    requests were sent."""
    sb = runtime.get_supabase()
    if not sb or not retire:
        return 0
    sent = 0
    now_iso = now()
    for item in retire:
        key = (item.get("key") or "").strip()
        category = (item.get("category") or "").strip()
        if not key or not category:
            continue
        try:
            query = sb.table("user_memories").update({"status": "archived", "updated_at": now_iso})
            query = query.eq("user_id", user_id).eq("category", category).eq("key", key).eq("status", "active")
            child_id = item.get("child_id")
            query = query.eq("child_id", child_id) if child_id else query.is_("child_id", "null")
            await anyio.to_thread.run_sync(query.execute)
            sent += 1
        except Exception as e:
            print(f"[warn] retire_memories key={key}: {e}")
    return sent
