"""Opt-in, read-only retrieval from the private V1 reviewed content pool.

Only the database view decides editorial eligibility. The application applies
the turn's age, language and region constraints *after* fetching public content
metadata, so no question, family profile or address is sent to the pool.
"""

from __future__ import annotations

import os
import re
from datetime import datetime, timezone
from urllib.parse import urlsplit
from typing import Any, Callable
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from backend.nuri_core import brain_v2


TEST_REF = "kyxnnrmyzmdutqylsxpw"
_SELECT = """select content_id, version_no, content_type, topic_key, title_zh,
    summary_zh, why_fit_zh, scenario, language_code, audio_language_code,
    subtitle_language_code, age_min_months, age_max_months, region_code,
    risk_level, valid_from, valid_until, activity_city, activity_timezone,
    activity_start_at, activity_end_at,
    registration_status, registration_closes_at, canonical_url,
    publisher_name, verification_id, verified_at, review_id, reviewed_at
  from nuri_content_pool.available_contents
  order by reviewed_at desc, content_id
  limit %s"""
_CJK = re.compile(r"[\u3400-\u9fff]{2,}")
_WORD = re.compile(r"[a-z0-9]{3,}")
_RESOURCE = re.compile(r"文章|视频|播客|活动|资料|资源|链接|出处|来源|原文")
_DIRECT_REQUEST = re.compile(
    r"(?:^|[，,。！!？?；;])\s*(?:请|麻烦)?(?:帮我)?"
    r"(?:给我|发我|推荐(?!的)|找|看看|看|听|提供|列出|要|有没有|有什么|哪里有|"
    r"我想看|我想听|我想找|我想要|想看|想听|想找|想要)"
    r"|(?:请|麻烦)(?:帮我)?(?:给我|发我|推荐|找|看看|看|听|提供|列出)"
)
_RESOURCE_FIRST = re.compile(
    r"(?:文章|视频|播客|活动|资料|资源|链接|出处|来源|原文)"
    r".{0,10}(?:在哪里|在哪|有吗|可以推荐|能推荐|推荐一下|推荐给我)"
)
_DECLINE = r"(?:不要|[别別]|不用|[无無]需|不需要|不必|不想|先不|[暂暫][时時]不|停止)"
_REFUSAL = re.compile(
    _DECLINE + r"[^，,。；;！？!?\n]{0,12}"
    r"(?:搜|查|找|推[荐薦]|[给給]|看|[资資]料|[资資]源|文章|[视視][频頻]|影片|播客|活[动動]|[链鏈]接|連結|圖片|图片|照片)"
)
_SEARCH_REFUSAL = re.compile(
    _DECLINE + r"[^，,。；;！？!?\n]{0,8}"
    r"(?:搜|查|[检檢]索|找(?:[资資]料|[资資]源|文章|[视視][频頻]|影片|[链鏈]接|連結))"
)
_EN_RESOURCE = re.compile(r"\b(?:articles?|videos?|podcasts?|events?|resources?|sources?|links?|guides?)\b", re.I)
_EN_REQUEST = re.compile(
    r"\b(?:could|can|would)\s+you\s+(?:please\s+)?(?:share|find|recommend|send|link|show|give)\b"
    r"|\bplease\s+(?:share|find|recommend|send|link|show|give)\b"
    r"|\b(?:i want|i'd like|i would like)\s+(?:to\s+)?(?:read|watch|hear|find|see)\b"
    r"|\b(?:share|find|recommend|send|link|show|give)\s+me\b"
    r"|\bdo\s+you\s+have\b"
    r"|\bany\s+(?:specific\s+)?(?:articles?|videos?|podcasts?|resources?|links?)\b",
    re.I,
)
_EN_DECLINE = r"\b(?:don['’]t|do not|no need to|stop|no more)\b[^,.;!?\n]{0,28}\b"
_EN_MEDIA_NOUN = r"(?:articles?|videos?|clips?|resources?|links?|images?|pictures?|photos?)\b"
_EN_REFUSAL = re.compile(
    _EN_DECLINE + r"(?:(?:search|look up|find|send|share|recommend)\b|" + _EN_MEDIA_NOUN + r")"
    r"|\bno " + _EN_MEDIA_NOUN, re.I | re.ASCII,
)
_EN_SEARCH_REFUSAL = re.compile(
    _EN_DECLINE + r"(?:search(?:es|ing)?|look(?:ing)? up|find(?:ing)?)\b"
    r"|\bno (?:web |online )?search(?:es|ing)?\b",
    re.I,
)
# Speech transcripts often omit the stop in "no advice. Just find ...".
# Insert a boundary only after an advice noun, never after "don't search".
_ADVICE_BOUNDARY = re.compile(
    r"(?<=建[议議])(?=只[给給要])|(?<=advice)\s+(?=just\s+(?:send|show|share|give|find|recommend)\b)",
    re.I,
)
# Never split the verb from a preceding negative ("不要帮我搜视频").
_SWITCH_BOUNDARY = re.compile(
    r"(?:[频頻片章料源接結图圖了]|\b" + _EN_MEDIA_NOUN + r")\s*"
    r"(?=只要|[改换換]成|[请請][给給找搜查帮幫]|[帮幫]我[找搜查推給给]|"
    r"我(?:想|要)[看找要听聽]|please\s+(?:find|send|share|show|give|recommend|search)\b)",
    re.I | re.ASCII,
)
_INTENT_SPLIT = re.compile(r"[，,。.；;！？!?\n]|但是|不过|而是|但|\bbut\b", re.I)
_MIXED_RESOURCE_REFUSAL = re.compile(
    _DECLINE + r"[^，,。；;！？!?\n]{0,12}\b" + _EN_MEDIA_NOUN + r"|"
    r"\b(?:don['’]t|do not|no need to|stop|no more)\b[^，,。；;！？!?\n]{0,28}"
    r"(?:文章|[视視][频頻]|影片|[资資]料|[资資]源|[链鏈]接|連結|圖片|图片|照片)", re.I | re.ASCII,
)
_MIXED_SEARCH_REFUSAL = re.compile(
    _DECLINE + r"[^，,。；;！？!?\n]{0,8}\b(?:search(?:es|ing)?|look(?:ing)? up|find(?:ing)?)\b|"
    r"\b(?:don['’]t|do not|no need to|stop|no more)\b[^，,。；;！？!?\n]{0,28}"
    r"(?:搜|查|[检檢]索)", re.I | re.ASCII,
)
_FORMAT_NOUN = re.compile(
    r"(?:文章|[视視][频頻]|影片|[链鏈]接|連結|article|video|link)\s*"
    r"(?:格式|形式|排版|format|style)", re.I,
)
_ANY_RESOURCE = re.compile(
    _RESOURCE.pattern + r"|影片|[视視][频頻]|[资資]料|[资資]源|連結|[图圖]片|照片|\b"
    + _EN_MEDIA_NOUN + r"|" + _EN_RESOURCE.pattern, re.I | re.ASCII,
)
_TRAD_REQUEST = re.compile(
    r"(?:請|幫我|給我).{0,8}(?:給|找|搜|查|推薦)|只給我.{0,8}"
    r"(?:文章|影片|[资資]料|[资資]源|連結)", re.I,
)


def resource_clauses(text: str) -> str:
    return _ADVICE_BOUNDARY.sub(",", text or "")


def intent_clauses(text: str) -> list[str]:
    separated = _SWITCH_BOUNDARY.sub(r"\g<0>,", resource_clauses(text))
    return [part.strip() for part in _INTENT_SPLIT.split(separated) if part.strip()]


def _positive_resource_clause(clause: str) -> bool:
    if not _ANY_RESOURCE.search(clause):
        return False
    return bool(re.match(r"^(?:只要(?![^，。]{0,24}就)|[改换換]成|改[为為]|just\b|only\b)", clause, re.I)
                or _TRAD_REQUEST.search(clause) or _RESOURCE_FIRST.search(clause)
                or _EN_REQUEST.search(clause) or _DIRECT_REQUEST.search(clause))


_STOP = {
    "宝宝", "孩子", "我们", "怎么", "最近", "今天", "一个", "可以", "需要", "什么",
    "家长", "育儿", "文章", "资源", "方法", "推荐", "关于", "内容", "资料", "看看",
    "article", "articles", "video", "videos", "podcast", "podcasts", "resource", "resources",
    "link", "links", "source", "sources", "please", "could", "would", "about", "share",
}


def explicit_resource_request(user_text: str) -> bool:
    """Conservative local fallback for a router that missed a direct ask.

    A refusal without a separate affirmative resource request wins. This only
    permits the private reviewed pool; it never changes the public-web route.
    """
    text = (user_text or "").strip()
    if resource_refused(text):
        return False
    if _EN_RESOURCE.search(text):
        for match in _EN_REQUEST.finditer(text):
            if _EN_RESOURCE.search(text[match.start():match.end() + 64]):
                return True
    if _RESOURCE_FIRST.search(text):
        return True
    return any(_RESOURCE.search(text[match.end():match.end() + 32])
               for match in _DIRECT_REQUEST.finditer(text))


def resource_selection(user_text: str) -> str | None:
    """None: no rejection; empty: refused; otherwise only the accepted request."""
    refused = False
    accepted = []
    for clause in intent_clauses(user_text):
        # A format/style preference is not a refusal to retrieve that medium.
        subject = _FORMAT_NOUN.sub("格式", clause)
        declined = bool(_REFUSAL.search(subject) or _EN_REFUSAL.search(subject)
                        or _MIXED_RESOURCE_REFUSAL.search(subject))
        refused |= declined
        if not declined and _positive_resource_clause(clause):
            accepted.append(clause)
    return " ".join(accepted) if refused else None


def resource_refused(user_text: str) -> bool:
    return resource_selection(user_text) == ""


def search_refused(user_text: str) -> bool:
    """A direct request to avoid searching overrides a nonmedical router hit."""
    for clause in intent_clauses(user_text):
        subject = _FORMAT_NOUN.sub("格式", clause)
        if (_SEARCH_REFUSAL.search(subject) or _EN_SEARCH_REFUSAL.search(subject)
                or _MIXED_SEARCH_REFUSAL.search(subject)):
            return True
    return False


def skip_optional_search(text: str) -> bool:
    """One turn only: a router hit must not override an opt-out or a listening turn."""
    return search_refused(text) or brain_v2.conversation_mode(text or "") == "listen"


def enabled() -> bool:
    """Require an explicit Alpha test target; never infer it from branch name."""
    if os.getenv("NURI_REVIEWED_CONTENT_ENABLED") != "1":
        return False
    if (os.getenv("SUPABASE_URL") or "").rstrip("/") != f"https://{TEST_REF}.supabase.co":
        return False
    dsn = os.getenv("NURI_REVIEWED_CONTENT_DATABASE_URL") or ""
    try:
        url = urlsplit(dsn)
        # Reject libpq query overrides, look-alike hosts and multi-host DSNs.
        if (url.scheme not in {"postgres", "postgresql"} or url.path != "/postgres"
                or url.query or url.fragment or url.port not in {None, 5432, 6543}
                or any(c in dsn for c in ("\\", ",", "\n", "\r", "\t"))):
            return False
        host = url.hostname or ""
        if host == f"db.{TEST_REF}.supabase.co":
            return url.username == "postgres"
        return (url.username == f"postgres.{TEST_REF}"
                and bool(re.fullmatch(r"aws-[0-9]+-[a-z0-9-]+\.pooler\.supabase\.com", host)))
    except ValueError:
        return False


def _connect(dsn: str):
    # Imported lazily: the feature has no import-time effect on existing Alpha.
    import psycopg
    from psycopg.rows import dict_row

    return psycopg.connect(dsn, connect_timeout=2, sslmode="require", row_factory=dict_row)


def fetch_available(*, connect: Callable[[str], Any] | None = None, limit: int = 3000) -> list[dict]:
    """Read only the private, security-invoker view as service_role.

    The PostgreSQL connection remains private to the backend. Its DSN must
    target the international test project; the database session switches to
    service_role before reading, then queries only the eligibility view.
    """
    if not enabled():
        return []
    dsn = os.environ["NURI_REVIEWED_CONTENT_DATABASE_URL"]
    with (connect or _connect)(dsn) as conn:
        with conn.cursor() as cur:
            cur.execute("set transaction read only")
            cur.execute("set local role service_role")
            cur.execute("set local statement_timeout = '1500ms'")
            cur.execute("select current_user as role_name")
            if cur.fetchone()["role_name"] != "service_role":
                return []
            # Read the whole bounded public catalog in one snapshot. The extra
            # row detects overflow; never recommend from an arbitrary prefix.
            max_rows = min(max(limit, 1), 3000)
            cur.execute(_SELECT, (max_rows + 1,))
            rows = cur.fetchall()
            if len(rows) > max_rows:
                return []
    return [dict(row) for row in rows]


def _terms(value: str) -> set[str]:
    value = (value or "").lower()
    terms = set(_WORD.findall(value))
    for run in _CJK.findall(value):
        terms.update(run[i:i + 2] for i in range(len(run) - 1))
    return terms - _STOP


def _utc(value: Any) -> datetime | None:
    if value is None:
        return None
    if isinstance(value, str):
        try:
            value = datetime.fromisoformat(value.replace("Z", "+00:00"))
        except ValueError:
            return None
    if not isinstance(value, datetime) or value.tzinfo is None:
        return None
    return value.astimezone(timezone.utc)


def _eligible(row: dict, *, age_months: int | None, language: str,
              region: str | None, now: datetime) -> bool:
    # These IDs and timestamps are supplied by the approved view, never by a
    # candidate table. Missing evidence is an invalid row, even in a fake.
    if not all(row.get(k) for k in ("content_id", "version_no", "verification_id",
                                    "review_id", "title_zh", "canonical_url")):
        return False
    verified_at = _utc(row.get("verified_at"))
    reviewed_at = _utc(row.get("reviewed_at"))
    if verified_at is None or reviewed_at is None:
        return False
    if verified_at > now or reviewed_at > now or reviewed_at < verified_at:
        return False
    valid_from, valid_until = _utc(row.get("valid_from")), _utc(row.get("valid_until"))
    if row.get("valid_until") is not None and valid_until is None:
        return False
    if valid_from is None or valid_from > now or (valid_until is not None and valid_until <= now):
        return False
    if row.get("risk_level") == "high":
        return False  # needs a dedicated safety presentation, not chat advice

    wanted = (language or "").lower()
    language_fields = ["language_code"]
    if row.get("content_type") in {"U3", "U4"}:
        language_fields.extend(("audio_language_code", "subtitle_language_code"))
    available = {str(row.get(k) or "").lower() for k in language_fields}
    if not wanted or not any(v == wanted or v == wanted.split("-")[0] for v in available):
        return False

    minimum, maximum = row.get("age_min_months"), row.get("age_max_months")
    if minimum is not None or maximum is not None:
        if age_months is None or isinstance(age_months, bool):
            return False
        if minimum is not None and age_months < minimum:
            return False
        if maximum is not None and age_months > maximum:
            return False

    item_region = (row.get("region_code") or "").strip().lower()
    if item_region and (not region or item_region != region.strip().lower()):
        return False
    if row.get("content_type") == "U6":
        if not item_region or not region or row.get("registration_status") != "open":
            return False
        if not str(row.get("activity_city") or "").strip():
            return False
        timezone_name = str(row.get("activity_timezone") or "").strip()
        if not timezone_name:
            return False
        try:
            ZoneInfo(timezone_name)
        except (ZoneInfoNotFoundError, ValueError):
            return False
        start = _utc(row.get("activity_start_at"))
        end = _utc(row.get("activity_end_at"))
        close = _utc(row.get("registration_closes_at"))
        if row.get("registration_closes_at") is not None and close is None:
            return False
        if (start is None or start <= now or end is None or end <= start
                or (close is not None and close <= now)):
            return False
    return True


def select(rows: list[dict], query: str, *, age_months: int | None,
           language: str, region: str | None = None, now: datetime | None = None,
           top_k: int = 3) -> list[dict]:
    """Rank locally and drop everything without a concrete topic overlap."""
    now = now or datetime.now(timezone.utc)
    query_terms = _terms(query)
    if not query_terms:
        return []
    ranked = []
    for row in rows:
        if not _eligible(row, age_months=age_months, language=language, region=region, now=now):
            continue
        title = _terms(f"{row.get('title_zh', '')} {row.get('topic_key', '')}")
        body = _terms(f"{row.get('summary_zh', '')} {row.get('scenario', '')} {row.get('why_fit_zh', '')}")
        score = 3 * len(query_terms & title) + len(query_terms & body)
        if score:
            ranked.append((score, row))
    ranked.sort(key=lambda item: (-item[0], str(item[1]["content_id"])))
    return [row for _, row in ranked[:top_k]]


def _local_schedule(row: dict) -> str:
    """Render eligible activity instants in the venue's zone, not the server's."""
    if row.get("content_type") != "U6":
        return ""
    zone = ZoneInfo(row["activity_timezone"].strip())

    def local(key: str) -> str:
        instant = _utc(row.get(key))
        return instant.astimezone(zone).isoformat(" ", timespec="minutes") if instant else ""

    start, end = local("activity_start_at"), local("activity_end_at")
    deadline = local("registration_closes_at")
    return (f"活动当地时间（{row['activity_city']}，{zone.key}）：{start} 至 {end}\n"
            + (f"报名截止：{deadline}\n" if deadline else ""))


def render(rows: list[dict]) -> str:
    """Only reviewed editorial summaries and original links enter the prompt."""
    if not rows:
        return ""
    lines = [
        "以下是已核验并人工审核的延伸参考内容；如家长正在阅读某条材料，先依据该材料的当前版本与原文回答。"
        "本区仅作一般信息，不能替代个别诊断。"
    ]
    for row in rows:
        lines.append(
            f"[审核内容 {row['content_id']} v{row['version_no']}] "
            f"{row['title_zh']}｜{row.get('publisher_name') or '原发布者'}\n"
            f"简介：{row.get('summary_zh') or ''}\n"
            f"适合原因：{row.get('why_fit_zh') or ''}\n"
            f"{_local_schedule(row)}"
            f"原链接：{row['canonical_url']}"
        )
    return "\n\n".join(lines)


def retrieve(query: str, *, age_months: int | None, language: str,
             region: str | None = None, connect: Callable[[str], Any] | None = None) -> str:
    if not enabled():
        return ""
    rows = fetch_available(connect=connect)
    return render(select(rows, query, age_months=age_months, language=language, region=region))
