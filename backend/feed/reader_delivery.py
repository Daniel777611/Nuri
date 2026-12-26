"""Bind an existing eligible delivery to an immutable, human-reviewed reader.

Only an id/version/review tuple is kept in the user's existing delivery. The
document is never taken from a request, a generated card or a device cache.
"""
from __future__ import annotations

import logging
import os
from datetime import datetime, timezone

import anyio
from fastapi import HTTPException

from backend import runtime
from backend.nuri_core import reviewed_content as pool

_COLUMNS = """content_id,version_no,review_id,verification_id,verified_at,reviewed_at,
    valid_from,valid_until,age_min_months,age_max_months,region_code,risk_level,
    title_zh,summary_zh,canonical_url,language_code,content_type,bundle"""


def enabled():
    return (os.getenv("NURI_READER_EDITIONS_ENABLED") == "1"
            and runtime.alpha_features_available() and pool.enabled())


def _ref(row):
    return {k: row[k] for k in ("content_id", "version_no", "review_id")}


def _lookup(ref, url):
    if not enabled():
        return None
    if ref is not None:
        if (not isinstance(ref, dict) or not isinstance(ref.get("content_id"), str)
                or any(type(ref.get(k)) is not int for k in ("version_no", "review_id"))):
            return None
        clause = "content_id=%s and version_no=%s and review_id=%s"
        params = (ref["content_id"], ref["version_no"], ref["review_id"])
    elif isinstance(url, str) and url.startswith("https://"):
        clause, params = "canonical_url=%s and content_type='U2'", (url,)
    else:
        return None
    with pool._connect(os.environ["NURI_REVIEWED_CONTENT_DATABASE_URL"]) as conn:
        with conn.cursor() as cur:
            cur.execute("set transaction read only")
            cur.execute("set local role service_role")
            cur.execute("set local statement_timeout = '1500ms'")
            cur.execute("select current_user as role_name")
            if cur.fetchone()["role_name"] != "service_role":
                return None
            cur.execute("select " + _COLUMNS + " from nuri_content_pool.available_reader_editions where "
                        + clause + " limit 2", params)
            rows = cur.fetchall()
    return rows[0] if len(rows) == 1 else None


async def lookup(*, ref=None, url=None):
    try:
        return await anyio.to_thread.run_sync(_lookup, ref, url)
    except Exception as exc:
        logging.getLogger(__name__).warning("Reader edition store unavailable: %s", type(exc).__name__)
        raise HTTPException(503, "READER_STORE_UNAVAILABLE") from None


def projection(row, cid, template, locale):
    from backend.feed.reader_v2 import project_reader

    if not row or row.get("content_type") != template:
        raise ValueError("edition unavailable")
    try:
        edition = project_reader(row.get("bundle"), content_id=cid)
    except (TypeError, KeyError) as exc:
        raise ValueError("malformed edition") from exc
    if (edition["push_template"] != template or edition["locale"] != locale
            or edition["title"] != row["title_zh"]):
        raise ValueError("edition metadata mismatch")
    return edition


class ProjectedCard(dict):
    """In-process marker, never accepted from JSON or persisted as authority."""


async def render(kind, card):
    from backend.feed.push_content import content_id

    ref = card.get("reader_ref")
    row = await lookup(ref=ref) if enabled() and isinstance(ref, dict) else None
    cid = content_id(kind, card["id"], card.get("recommendation_id"), card.get("content_category"))
    locale = card.get("preferred_locale") or card.get("locale")
    try:
        template = card.get("push_template", "U1") if kind == "daily_post" else "U2"
        edition = projection(row, cid, template, locale)
        if kind == "learning_card" and not any(
                r.get("kind") == "article" and r.get("url") == row["canonical_url"]
                for r in card.get("resources") or []):
            raise ValueError("prepared article changed")
    except ValueError:
        raise HTTPException(409, "PUSH_CONTENT_UNAVAILABLE") from None
    result = ProjectedCard(card)
    result.pop("reader_ref", None)
    result.update(edition)
    result.update(source_status="available", source_count=len(edition["source_index"]),
                  display_title=edition["title"], headline=edition["title"],
                  summary=edition["blocks"][0]["text"])
    return result


async def daily_candidate(rows, plan, locale, exclude, standing, now):
    from backend.feed import daily_post, daily_summary, push_policy

    for candidate in push_policy.reviewed(rows, plan, locale, now, {"U1", "U2"}):
        template = candidate["content_type"]
        url = candidate["canonical_url"]
        if url in exclude or daily_post.is_blocked(url):
            continue
        ref = _ref(candidate)
        row = await lookup(ref=ref)
        try:
            dto = projection(row, candidate["content_id"], template, locale)
        except ValueError:
            continue
        blocks = dto["blocks"]
        text = "\n".join([dto["title"], *(b["text"] for b in blocks)])
        if not push_policy.eligible_text(plan, text):
            continue
        if standing and await anyio.to_thread.run_sync(lambda: daily_summary.standing_guard.conflicts(
            text, standing, call_site="feed.daily_post_standing_check")):
            continue
        plan.source, plan.review = "reviewed", (push_policy.review_ref(row),)
        # Legacy envelope for existing list/notification consumers. The actual
        # reader is re-resolved from the current view when opened.
        return {"reader_ref": ref, "push_template": template,
                "format": "summary", "locale": locale, "source_url": url,
                "source_label": candidate.get("publisher_name") or "", "headline": dto["title"],
                "question": dto["title"], "situation": blocks[0]["text"], "takeaways": [
                    b["text"] for b in blocks if b["kind"] in {"tip", "step", "section"}], "caution": "",
                "basis": plan.basis, "concern": plan.concern, "why_this": daily_summary.why_this(plan, locale)}
    return None


async def shelf_edition(article_url, locale, months, prior=None, *, topic=None):
    """No fuzzy title matching; never rebind a saved reference to a new article."""
    row = await lookup(ref=prior) if prior else await lookup(url=article_url)
    if (not row or row["canonical_url"] != article_url or not pool._eligible(
            row, age_months=months, language=locale, region=None, now=datetime.now(timezone.utc))):
        return None
    try:
        dto = projection(row, row["content_id"], "U2", locale)
    except ValueError:
        return None
    from backend.feed import push_policy
    text = dto["read_aloud_text"]
    if not push_policy.fits(text, months) or (topic != "sleep" and push_policy.SLEEP_CONTENT.search(text)):
        return None
    return _ref(row), dto
