"""Non-personal discovery, never a ranking of accounts' reads or private recommendations."""
from datetime import datetime, timezone

from fastapi import HTTPException

from backend import runtime
from backend.content_library import LEARNING_CONTENT_BY_ID
from backend.feed import push_policy, public_selection
from backend.feed.editorial_quality import work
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
            if (source.get("kind") == "article" and source.get("title")
                    and public_selection.usable_url(url) and source.get("display_allowed") is True
                    and source.get("public_display_allowed") is True
                    and source.get("status", "available") == "available"):
                entries[url] = source
    now = datetime.now(timezone.utc)
    try:
        rows = await push_policy.catalog() if entries else None
    except Exception:
        raise HTTPException(503, "Public selection unavailable") from None
    eligible = [r for r in rows or [] if r.get("canonical_url") in entries
                and r.get("content_type") in {"U1", "U2"}
                and category in {"all", "articles", r.get("topic_key")}
                and reviewed_content._eligible(r, language=locale, age_months=None, region=None, now=now)]
    eligible.sort(key=lambda r: (reviewed_content._utc(r["reviewed_at"]), r["canonical_url"]), reverse=True)
    cards, items = await public_selection.select(locale, category, limit, now)
    seen = {work(i["source_url"]) for i in cards + items}
    for row in eligible:
        url = row["canonical_url"]
        if work(url) in seen:
            continue
        seen.add(work(url))
        source = entries[url]
        items.append(dict(title=source["title"], summary=source.get("description") or "",
                          source_url=url, publisher=source.get("publisher"), category=row.get("topic_key"),
                          reading_kind="resource_guide", reviewed_at=row["reviewed_at"]))
    items.sort(key=lambda r: reviewed_content._utc(r["reviewed_at"]), reverse=True)
    return dict(cards=cards, items=items[:limit], state="ready" if cards or items else "empty",
                contract="p01-v1", locale=locale, category=category,
                card_order="reviewed_at_desc_per_category_round_robin",
                ranking_basis="editorial_reviewed_at_desc", popularity_available=False)
