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


TEST_REF = "kyxnnrmyzmdutqylsxpw"
_SELECT = """select content_id, version_no, content_type, topic_key, title_zh,
    summary_zh, why_fit_zh, scenario, language_code, audio_language_code,
    subtitle_language_code, age_min_months, age_max_months, region_code,
    risk_level, valid_from, valid_until, activity_start_at, activity_end_at,
    registration_status, registration_closes_at, canonical_url,
    publisher_name, verification_id, verified_at, review_id, reviewed_at
  from nuri_content_pool.available_contents
  order by reviewed_at desc, content_id
  limit %s"""
_CJK = re.compile(r"[\u3400-\u9fff]{2,}")
_WORD = re.compile(r"[a-z0-9]{3,}")
_STOP = {"宝宝", "孩子", "我们", "怎么", "最近", "今天", "一个", "可以", "需要", "什么"}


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


def fetch_available(*, connect: Callable[[str], Any] | None = None, limit: int = 300) -> list[dict]:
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
            cur.execute(_SELECT, (min(max(limit, 1), 300),))
            rows = cur.fetchall()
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
    if _utc(row.get("verified_at")) is None or _utc(row.get("reviewed_at")) is None:
        return False
    if _utc(row["verified_at"]) > now or _utc(row["reviewed_at"]) > now:
        return False
    valid_from, valid_until = _utc(row.get("valid_from")), _utc(row.get("valid_until"))
    if row.get("valid_until") is not None and valid_until is None:
        return False
    if valid_from is None or valid_from > now or (valid_until is not None and valid_until <= now):
        return False
    if row.get("risk_level") == "high":
        return False  # needs a dedicated safety presentation, not chat advice

    wanted = (language or "").lower()
    available = {str(row.get(k) or "").lower() for k in
                 ("language_code", "audio_language_code", "subtitle_language_code")}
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
        if not region or row.get("registration_status") != "open":
            return False
        end = _utc(row.get("activity_end_at"))
        close = _utc(row.get("registration_closes_at"))
        if row.get("registration_closes_at") is not None and close is None:
            return False
        if end is None or end <= now or (close is not None and close <= now):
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
            f"原链接：{row['canonical_url']}"
        )
    return "\n\n".join(lines)


def retrieve(query: str, *, age_months: int | None, language: str,
             region: str | None = None, connect: Callable[[str], Any] | None = None) -> str:
    if not enabled():
        return ""
    rows = fetch_available(connect=connect)
    return render(select(rows, query, age_months=age_months, language=language, region=region))
