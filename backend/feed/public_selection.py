"""Read-only, independently released public material. Never derive grants from search.

These tuples are intentionally empty until the publisher supplies verifiable
permissions. No client, model, database candidate or admin preview can add entries.
"""
from __future__ import annotations

import asyncio
from datetime import datetime, timezone
from urllib.parse import urlsplit

from backend.feed import daily_post, daily_video, video_availability
from backend.feed.editorial_quality import work
from backend.feed.editorial_writer import _public_url
from backend.feed.push_content import digest
from backend.nuri_core.reviewed_content import _utc

RELEASES: tuple[dict, ...] = ()
ARTWORK: tuple[dict, ...] = ()
CATEGORIES = {"U1": "articles", "U2": "articles", "U3": "podcasts",
              "U4": "videos", "U6": "activities"}


def usable_url(url):
    if not _public_url(url) or daily_post.is_blocked(url):
        return False
    parts = urlsplit(url)
    # Only canonical, permanent links, never bearer links or signed/private media.
    return (not parts.fragment and "/api/" not in parts.path.lower()
            and (not parts.query or (daily_video.video_id_of(url)
                 and url == daily_video.watch_url(daily_video.video_id_of(url)))))


def _text(row, *keys):
    return all(isinstance(row.get(k), str) and row[k].strip() for k in keys)


def _released(row, now):
    if not isinstance(row, dict):
        return False
    reviewed, expires = _utc(row.get("reviewed_at")), _utc(row.get("valid_until"))
    return (row.get("status") == "available" and row.get("review_status") == "approved"
            and row.get("public_display_allowed") is True and row.get("display_allowed") is True
            and not any(row.get(k) for k in ("withdrawn", "retracted", "preview", "is_mock", "isMock",
                                            "requires_auth", "user_id", "household_id", "family_id"))
            and _text(row, "approval_ref", "rights_ref", "version", "source_url")
            and reviewed is not None and expires is not None and reviewed <= now < expires
            and usable_url(row["source_url"]))


def artwork(source, version, slot, context, now=None):
    """Match an editor's placement, not merely a publisher, broad topic or array index."""
    now = now or datetime.now(timezone.utc)
    for asset in ARTWORK:
        if (not _released(asset, now) or asset["source_url"] != source or asset["version"] != version
                or asset.get("slot") != slot or asset.get("context") != context
                or not _text(asset, "alt", "url", "credit") or not usable_url(asset["url"])
                or urlsplit(asset["url"]).query):
            continue
        generated = asset.get("origin") == "ai_generated"
        if not ((generated and asset.get("license") == "nuri_generated")
                or (asset.get("origin") == "original" and asset.get("license") in {"licensed", "owned", "cc_by", "cc0"})):
            continue
        return dict(url=asset["url"], credit=asset["credit"], alt=asset["alt"], slot=slot,
                    source_slot=slot, role=slot, caption="AI illustration" if generated else asset["credit"],
                    origin=asset["origin"], generated=generated, license=asset["license"],
                    display_allowed=True, status="available", review_status="approved",
                    requires_auth=False, source_url=source, expires_at=_utc(asset["valid_until"]).isoformat(),
                    asset_id="pub_" + digest(source, version, slot, context, asset["url"], asset["approval_ref"]))
    return None


def _project(row, locale, category, now):
    if (not _released(row, now) or row.get("locale") != locale or row.get("risk_level") != "low"
            or row.get("audience") != "general" or not _text(row, "title", "summary", "publisher", "verification_ref")
            or row.get("placement") not in {"card", "topic"}
            or any(row.get(k) is not None for k in ("age_min_months", "age_max_months", "user_id", "region_code"))):
        return
    lane = CATEGORIES.get(row.get("template"))
    if not lane or category not in {"all", lane}:
        return
    url, version = row["source_url"], row["version"]
    verified = _utc(row.get("verified_at"))
    if not verified or verified > _utc(row["reviewed_at"]):
        return
    more = {}
    if lane == "activities":
        start, end = _utc(row.get("starts_at")), _utc(row.get("ends_at"))
        if (not start or not end or not now < start < end or row.get("registration_open") is not True
                or row.get("online") is not True):
            return
        more.update(starts_at=start.isoformat(), ends_at=end.isoformat())
    if lane == "videos":
        vid = daily_video.video_id_of(url)
        if not vid or url != daily_video.watch_url(vid):
            return
        more["video_id"] = vid
    context = digest(locale, row["template"], row["title"], row["summary"])
    role = "cover" if row["placement"] == "card" else "topic"
    cover = artwork(url, version, role, context, now)
    thumb = artwork(url, version, "thumbnail", context, now) or cover
    if row.get("visual_required", True) is not False and not cover:
        return
    cid = "pub_" + digest(url, locale)
    entry = dict(id=cid, title=row["title"], summary=row["summary"], publisher=row["publisher"],
                 source_url=url, category=lane, locale=locale, push_template=row["template"],
                 reviewed_at=_utc(row["reviewed_at"]).isoformat(), reading_kind="resource_guide",
                 valid_until=_utc(row["valid_until"]).isoformat(), cover=cover, thumbnail=thumb,
                 image_url=cover["url"] if cover else None, thumbnail_url=thumb["url"] if thumb else None,
                 **more)
    entry["content_version"] = "ver_" + digest(entry, version, row["approval_ref"])
    for place, asset in (("cover", cover), ("thumbnail", thumb)):
        if asset:
            entry[place] = dict(asset, slot=place, cache_key=digest(
                cid, entry["content_version"], place, asset["asset_id"]))
    return entry


def guide_art(article, locale):
    """A learning recommendation may reuse only the exact released article guide."""
    for row in RELEASES:
        if (not isinstance(row, dict) or row.get("source_url") != article.get("url")
                or row.get("title") != article.get("title") or row.get("summary") != article.get("description")
                or row.get("placement") != "card"):
            continue
        entry = _project(row, locale, "articles", datetime.now(timezone.utc))
        if entry and entry["cover"]:
            return {k: entry[k] for k in ("cover", "thumbnail", "image_url", "thumbnail_url")}
    return {}


async def select(locale, category, limit, now):
    """Same anonymous catalog for every account. Never run a writer on a GET."""
    candidates = []
    for row in RELEASES:
        try:
            item = _project(row, locale, category, now)
        except (TypeError, ValueError, KeyError):
            continue
        if item:
            candidates.append((row["placement"], item))
    candidates.sort(key=lambda x: (_utc(x[1]["reviewed_at"]), x[1]["id"]), reverse=True)
    # Bound the fan-out, fail closed for anything that wasn't probed.
    videos = list(dict.fromkeys(item["video_id"] for _, item in candidates if "video_id" in item))[:10]
    playable = dict(zip(videos, await asyncio.gather(*(video_availability.available(v) for v in videos))))
    lanes, items = {}, []
    for place, item in candidates:
        if "video_id" in item and not playable.get(item["video_id"]):
            continue
        if place == "topic":
            items.append(item)
        else:
            lanes.setdefault(item["category"], []).append(item)
    # Interleave for All rather than letting one frequently updated format hide the others.
    cards = [group[i] for i in range(max(map(len, lanes.values()), default=0))
             for group in lanes.values() if i < len(group)]
    seen, images = set(), set()

    def unique(batch):
        result = []
        for item in batch:
            key = work(item["source_url"])
            urls = {item[k] for k in ("image_url", "thumbnail_url") if item[k]}
            if key in seen or urls & images:
                continue
            seen.add(key)
            images.update(urls)
            result.append(item)
            if len(result) == limit:
                break
        return result

    return unique(cards), unique(items)
