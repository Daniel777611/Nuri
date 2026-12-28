"""Non-personal discovery, never a ranking of accounts' reads or private recommendations."""
from datetime import datetime, timezone

from fastapi import HTTPException

from backend import runtime
from backend.content_library import LEARNING_CONTENT_BY_ID
from backend.feed import daily_post, push_policy
from backend.feed.editorial_writer import _public_url
from backend.nuri_core import reviewed_content


async def topics(locale, category, limit):
    if not runtime.alpha_features_available():
        raise HTTPException(404, "Not found")
    # Eligibility alone is NOT public display permission. Only publish the
    # existing public library metadata, never a private pool summary or ID.
    entries = {}
    for card in LEARNING_CONTENT_BY_ID.values():
        for source in card.get("resources", []):
            url = source.get("url")
            if (source.get("kind") == "article" and source.get("title") and _public_url(url)
                    and not daily_post.is_blocked(url) and source.get("display_allowed", True)
                    and source.get("status", "available") == "available"):
                entries[url] = source
    try:
        rows = await push_policy.catalog()
    except Exception:
        raise HTTPException(503, "Public selection unavailable") from None
    now = datetime.now(timezone.utc)
    eligible = [r for r in rows or [] if r.get("canonical_url") in entries
                and r.get("content_type") in {"U1", "U2"}
                and category in {"all", "articles", r.get("topic_key")}
                and reviewed_content._eligible(r, language=locale, age_months=None, region=None, now=now)]
    eligible.sort(key=lambda r: (reviewed_content._utc(r["reviewed_at"]), r["canonical_url"]), reverse=True)
    items, seen = [], set()
    for row in eligible:
        url = row["canonical_url"]
        if url in seen:
            continue
        seen.add(url)
        source = entries[url]
        items.append(dict(title=source["title"], summary=source.get("description") or "",
                          source_url=url, publisher=source.get("publisher"), category=row.get("topic_key"),
                          reading_kind="resource_guide", reviewed_at=row["reviewed_at"]))
        if len(items) >= limit:
            break
    return dict(items=items, state="ready" if items else "empty",
                ranking_basis="editorial_reviewed_at_desc", popularity_available=False)
