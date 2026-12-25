"""Project existing server-owned cards into the push reader without inventing evidence."""
from __future__ import annotations

import hashlib
import json
import math
from urllib.parse import urldefrag, urlsplit

from fastapi import HTTPException

from backend.feed import daily_video
from backend.recommendation_feedback import canonical_resource_url


def digest(*fields) -> str:
    encoded = json.dumps(fields, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
    return hashlib.sha256(encoded.encode()).hexdigest()[:32]


def content_id(kind, item_id, recommendation_id=None, category=None):
    # Category cards can share one base topic yet refer to unrelated articles.
    return "pc_" + digest(kind, item_id, recommendation_id or category)


def _text(value):
    return value.strip() if isinstance(value, str) else ""


def _location(card):
    """Never use a parent location, unverified geocode, or Lab fallback."""
    raw = card.get("location") if isinstance(card.get("location"), dict) else {}
    name, address = _text(card.get("venue_name")), _text(card.get("address"))
    same = bool(name and address and name == raw.get("name") and address == raw.get("address"))
    result = {
        "id": (_text(raw.get("id")) if same else "") or "venue_" + digest(name, address),
        "name": name, "address": address, "detail": _text(raw.get("detail")) if same else "",
        "coordinate": None, "coordinateSource": None,
    }
    coordinate = raw.get("coordinate")
    if (not same or raw.get("isMock") or raw.get("is_mock") or not isinstance(coordinate, dict)
            or coordinate.get("coordinateSystem") != "WGS84" or raw.get("coordinateVerified") is not True
            or not _text(raw.get("coordinateSource")) or card.get("event_source_verified") is not True):
        return result
    lat, lon = coordinate.get("latitude"), coordinate.get("longitude")
    if (all(type(v) in (int, float) and math.isfinite(v) for v in (lat, lon))
            and -90 <= lat <= 90 and -180 <= lon <= 180 and (lat or lon)):
        result["coordinate"] = {"latitude": lat, "longitude": lon, "coordinateSystem": "WGS84"}
        result["coordinateSource"] = raw["coordinateSource"]
    return result


def _verified_recall(raw):
    """Two historical wire shapes. Never splice conflicting records."""
    if not isinstance(raw, dict) or raw.get("source_verified") is not True or raw.get("review_status") != "approved":
        return None
    if any(not _text(raw.get(k)) for k in ("official_notice_id", "region", "product_name",
            "manufacturer", "model", "status", "updated_at", "risk")):
        return None
    if raw["status"] in {"withdrawn", "expired", "retracted", "pending"}:
        return None
    url = raw.get("official_url") or raw.get("notice_url")
    steps = raw.get("steps") or raw.get("action_steps")
    if (not canonical_resource_url(url)
            or any(raw.get(k) and raw[k] != url for k in ("official_url", "notice_url"))
            or any(raw.get(k) and raw[k] != steps for k in ("steps", "action_steps"))):
        return None
    if not all(isinstance(arr, list) and arr and all(_text(x) for x in arr)
               for arr in (steps, raw.get("batches"))):
        return None
    return {**raw, "official_url": url, "notice_url": url, "action_steps": steps, "steps": steps}


def _images(rows, sid_for):
    """Pass through only ordered, approved material attached to this block."""
    seen = set()
    for raw in rows if isinstance(rows, list) else []:
        if not isinstance(raw, dict) or raw.get("isMock") or raw.get("is_mock"):
            continue
        sid, url = sid_for(raw.get("source_id")), _text(raw.get("url"))
        if (not sid or raw.get("review_status") != "approved" or raw.get("status") != "available"
                or raw.get("display_allowed") is not True or not canonical_resource_url(url)
                or raw.get("role") not in ("illustration", "source_image", "venue", "product")
                or not _text(raw.get("asset_id")) or not _text(raw.get("alt")) or raw["asset_id"] in seen):
            continue
        seen.add(raw["asset_id"])
        yield {"asset_id": raw["asset_id"], "url": url, "source_id": sid,
               "alt": raw["alt"], "role": raw["role"]}


def enrich(kind: str, original: dict) -> dict:
    """Add stable identity, ordered blocks and separately scoped references.

    Existing summary point numbers refer to sources[].n, never filtered list
    offsets. Source-level associations are not claims of reviewed excerpts.
    """
    from backend.feed.reader_delivery import ProjectedCard
    if isinstance(original, ProjectedCard):
        return original
    if "reader_ref" in original:
        # A bound edition must be re-opened through its current approved view.
        # Never silently downgrade a withdrawn edition to its cached headline.
        raise HTTPException(409, "PUSH_CONTENT_UNAVAILABLE")
    card = dict(original)
    template = {"daily_post": "U1", "daily_video": "U4", "local_activity": "U6",
                "learning_card": "U2"}[kind]
    if kind == "learning_card" and (card.get("template") or card.get("push_template")) in ("U3", "U7"):
        template = card.get("template") or card.get("push_template")
    cid = content_id(kind, card["id"], card.get("recommendation_id"), card.get("content_category"))
    if (card.get("withdrawn") or card.get("retracted") or card.get("isMock") or card.get("is_mock")
            or card.get("status") in ("blocked", "expired", "removed", "withdrawn", "retracted",
                                       "permission_denied", "unavailable", "pending")):
        raise HTTPException(409, "PUSH_CONTENT_UNAVAILABLE")
    sources, aliases, blocks, citations, assets = {}, {}, [], [], {}

    def sid_for(key):
        if type(key) not in (int, str):
            return None
        name = str(key)
        return aliases.get(name, name if name in sources else None)

    def source(row):
        if not isinstance(row, dict) or row.get("isMock") or row.get("is_mock"):
            return None
        url = _text(row.get("url"))
        if (not canonical_resource_url(url) or "\\" in url or row.get("status") in
                ("withdrawn", "removed", "expired", "unavailable", "permission_denied", "pending")):
            return None
        # canonical_resource_url intentionally drops non-video queries for
        # telemetry. Here preserve identity-bearing parameters on source URLs.
        identifier = "src_" + digest(urldefrag(url).url)
        sources.setdefault(identifier, {
            "source_id": identifier,
            "title": _text(row.get("title")) or _text(row.get("label")) or urlsplit(url).hostname,
            "url": url, "source_version": _text(row.get("source_version")) or None,
        })
        for name in (row.get("id"), row.get("source_id"), row.get("n")):
            if type(name) in (str, int) and str(name).strip():
                key = str(name)
                aliases[key] = identifier if aliases.get(key, identifier) == identifier else None
        return identifier

    def block(role, value, links=(), explicit_id=None, images=()):
        text = _text(value)
        if not text:
            return
        ids = list(dict.fromkeys(s for s in links if s in sources))
        key = "blk_" + digest(cid, role, explicit_id or text, ids)
        # A genuine duplicate paragraph still needs its own SwiftUI identity.
        repeats = sum(1 for b in blocks if b["block_id"].split(".")[0] == key)
        blocks.append({"block_id": key if not repeats else f"{key}.{repeats}",
                       "kind": role, "text": text, "source_ids": ids, "citation_ids": [],
                       "asset_ids": [a["asset_id"] for a in images]})
        return blocks[-1]["block_id"]

    primary = None
    if template in ("U1", "U2"):
        for row in (card.get("sources") or []) + (card.get("resources") or []):
            source(row)
    if template == "U1":
        if not card.get("sources"):
            source({"url": card.get("source_url"), "title": card.get("source_label")})
        block("intro", card.get("situation"))
        refs = card.get("takeaway_sources") or []
        card["takeaway_block_ids"] = []
        for i, text in enumerate(card.get("takeaways") or []):
            indices = refs[i] if i < len(refs) and isinstance(refs[i], list) else []
            identifier = block("takeaway", text, [sid_for(n) for n in indices if type(n) is int])
            card["takeaway_block_ids"].append(identifier)
        block("caution", card.get("caution"))
    elif template == "U2":
        block("summary", card.get("summary"))
        for part in _text(card.get("body")).split("\n\n"):
            block("paragraph", part)
        cleaned_sections = []
        for section in card.get("sections") or []:
            if isinstance(section, dict):
                aliases_in_section = section.get("source_ids") or section.get("sourceIds") or []
                ids = [sid_for(key) for key in aliases_in_section] if isinstance(aliases_in_section, list) else []
                images = []
                for image in _images(section.get("images"), sid_for):
                    aid = image["asset_id"]
                    if image["source_id"] in ids and assets.setdefault(aid, image) == image:
                        images.append(image)
                identifier = block("section", section.get("body") or section.get("text"), ids, section.get("id"), images)
                clean = {**section, "push_block_id": identifier}
                if "images" in clean:
                    clean["images"] = images
                cleaned_sections.append(clean)
        if "sections" in card:
            card["sections"] = cleaned_sections
        for row in card.get("resources") or []:
            sid = source(row)
            if sid:
                block("guide", row.get("chinese_guide") or row.get("description"), [sid])
    elif template == "U4":
        if card.get("video_id") and daily_video.video_id_of(card.get("source_url")) == card["video_id"]:
            primary = source({"url": card["source_url"], "title": card.get("title"),
                              "source_version": card.get("guide_source_version")})
        if primary:
            card["guide_scope"] = "description"
            block("guide", card.get("key_points") or card.get("summary"), [primary])
            if sources[primary]["source_version"]:
                if not card.get("key_points") or not card.get("summary"):
                    raise HTTPException(409, "PUSH_CONTENT_UNAVAILABLE")
                block("summary", card["summary"], [primary])
                for part in blocks:
                    key = "cit_" + digest(primary, sources[primary]["source_version"], part["block_id"])
                    part["citation_ids"].append(key)
                    citations.append({**sources[primary], "citation_id": key, "anchor": card["source_url"],
                                      "block_id": part["block_id"], "scope": "description"})
                card["thumbnail_url"] = daily_video.thumbnail_url(card["video_id"])
    elif template == "U6":
        card["location"] = _location(card)
        if card.get("event_source_verified") is True:
            primary = source({"url": card.get("source_url"), "title": card.get("title")})
            block("activity", card.get("description"), [primary])
    elif template == "U3":
        media = card.get("original_media") or {}
        if (media.get("kind") == "podcast" and media.get("source_verified") is True
                and _text(media.get("title")) and _text(media.get("publisher"))):
            primary = source(media)
            block("guide", card.get("summary"), [primary])
    elif template == "U7":
        recall = _verified_recall(card.get("recall"))
        if recall:
            card["recall"] = recall
            primary = source({"url": recall.get("official_url"), "title": card.get("title")})
            block("risk", recall["risk"], [primary])
            for step in recall["steps"]:
                block("step", step, [primary])

    if template in ("U3", "U4", "U6", "U7") and not primary:
        raise HTTPException(409, "PUSH_CONTENT_UNAVAILABLE")

    # Only pass through reviewed anchors for this exact block and source
    # version. Old cards have no such attestations; never invent offsets.
    by_id = {b["block_id"]: b for b in blocks}
    for citation in card.pop("reviewed_citations", None) or []:
        if not isinstance(citation, dict) or citation.get("review_status") != "approved":
            continue
        entry = by_id.get(_text(citation.get("block_id")))
        sid = sid_for(citation.get("source_id"))
        anchor = _text(citation.get("anchor"))
        if (not entry or sid not in entry["source_ids"] or not anchor or len(anchor) > 160
                or not sources[sid]["source_version"]
                or sources[sid]["source_version"] != citation.get("source_version")):
            continue
        key = "cit_" + digest(sid, citation["source_version"], anchor, entry["block_id"])
        if key not in entry["citation_ids"]:
            entry["citation_ids"].append(key)
            citations.append({**sources[sid], "citation_id": key, "anchor": anchor})

    version = "ver_" + digest(cid, template, sources, blocks, citations, assets, {
        k: card.get(k) for k in ("title", "display_title", "headline", "question", "summary", "locale",
                                  "preferred_locale", "starts_at", "ends_at", "location", "recall",
                                  "prepared_content_set_id", "image_url", "thumbnail_url")
    })
    card.update(content_id=cid, content_version=version, push_template=template,
                blocks=blocks, citations=citations, source_index=list(sources.values()), assets=list(assets.values()),
                primary_source_id=primary, source_status="available" if sources else "unavailable")
    return card
