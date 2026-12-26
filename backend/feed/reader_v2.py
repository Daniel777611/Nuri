"""Validate and project a reviewed U1/U2 document into the existing reader wire shape.

The adapter never promotes a local draft to a published card. References and
assets are joined by stable IDs, independently of their input array positions.
"""

from __future__ import annotations

import hashlib
import json
from datetime import datetime, timezone
from urllib.parse import urlsplit


class ReaderValidationError(ValueError):
    """A document cannot safely be presented as the requested reader version."""


_BAD = {"withdrawn", "retracted", "removed", "expired", "blocked", "unavailable"}
_STEP_IMAGES = {"step", "step_image", "step_illustration", "instructional_step"}
_USABLE = {"available", "active", "approved", "published"}


def _get(row: dict, *names, default=None):
    for name in names:
        if name in row:
            return row[name]
    return default


def _str(value) -> str:
    return value.strip() if isinstance(value, str) else ""


def _rows(value, label: str) -> list[dict]:
    if not isinstance(value, list) or any(not isinstance(row, dict) for row in value):
        raise ReaderValidationError(f"{label} must be a list of objects")
    return value


def _ids(value, label: str) -> list[str]:
    if not isinstance(value, list) or any(not isinstance(item, (str, int)) or not str(item).strip() for item in value):
        raise ReaderValidationError(f"{label} must be a list of IDs")
    return list(dict.fromkeys(str(item).strip() for item in value))


def _url(value) -> bool:
    if not isinstance(value, str) or "\\" in value or any(ch.isspace() for ch in value):
        return False
    parsed = urlsplit(value)
    return parsed.scheme == "https" and bool(parsed.hostname) and not parsed.username and not parsed.password


def _approved(value) -> bool:
    if isinstance(value, dict):
        value = _get(value, "status", "decision")
    return value in {"approved", "passed"}


def _display_license_allowed(value: str, *, preview: bool) -> bool:
    name = value.casefold().replace("-", "_").replace(" ", "_")
    if not name or name in {"denied", "unknown", "pending", "unverified",
                            "link_only", "仅可贴链", "僅可貼鏈", "只可贴链",
                            "禁止展示", "不可展示", "no_display"}:
        return False
    return preview or name != "fixture_only"


def _crop(asset: dict):
    raw = _get(asset, "crop", "crop_rect", "cropRect", "xywh")
    if raw is None:
        return None
    if isinstance(raw, list) and len(raw) == 4:
        values = raw
    elif isinstance(raw, dict):
        values = [raw.get(key) for key in ("x", "y", "width", "height")]
    else:
        raise ReaderValidationError("crop needs integer xywh")
    if any(type(value) is not int or value < 0 for value in values) or values[2] <= 0 or values[3] <= 0:
        raise ReaderValidationError("crop needs nonnegative integer position and positive size")
    return dict(zip(("x", "y", "width", "height"), values))


def _published_at(value) -> str:
    raw = _str(value)
    if not raw:
        return ""
    try:
        date = datetime.fromisoformat(raw.replace("Z", "+00:00"))
    except ValueError as exc:
        raise ReaderValidationError("invalid published_at") from exc
    if date.tzinfo is None or date > datetime.now(timezone.utc):
        raise ReaderValidationError("published_at must be an elapsed aware time")
    return raw


def _index(rows: list[dict], label: str) -> dict[str, dict]:
    result = {}
    for row in rows:
        key = _str(_get(row, "id", f"{label[:-1]}_id", f"{label[:-1]}Id"))
        if not key or key in result:
            raise ReaderValidationError(f"{label} need unique IDs")
        result[key] = row
    return result


def project_reader(bundle: dict, *, content_id: str, preview: bool = False) -> dict:
    """Return a validated U1/U2 reader card or raise ``ReaderValidationError``.

    ``preview`` permits review-stage documents for isolated testing, but marks
    the projection non-publishable and never gives it a publication timestamp.
    """
    if not isinstance(bundle, dict) or not _str(content_id):
        raise ReaderValidationError("bundle and content_id are required")
    doc, refs, pub = (bundle.get(key) for key in ("document", "references", "publication"))
    if not all(isinstance(part, dict) for part in (doc, refs, pub)):
        raise ReaderValidationError("document, references and publication are required")
    template = _str(_get(doc, "push_template", "pushTemplate", "template"))
    subtype = _str(_get(doc, "subtype", "content_subtype", "contentSubtype"))
    title, locale = _str(doc.get("title")), _str(doc.get("locale"))
    if template not in {"U1", "U2"} or not title or not locale:
        raise ReaderValidationError("U1/U2 template, title and locale are required")
    if subtype not in ({"visual_steps", "quick_tip"} if template == "U1" else {"synthesis", "experience"}):
        raise ReaderValidationError("subtype does not match template")
    status = _str(pub.get("status"))
    if (status in _BAD or _str(doc.get("status")) in _BAD
            or pub.get("withdrawn") is True or _str(pub.get("withdrawn_at"))):
        raise ReaderValidationError("content is withdrawn or unavailable")
    if status.startswith("needs_") or _str(doc.get("status")).startswith("needs_"):
        raise ReaderValidationError("content has unresolved review needs")
    if (not isinstance(doc.get("issues", []), list) or doc.get("issues")
            or not isinstance(pub.get("issues", []), list) or pub.get("issues")):
        raise ReaderValidationError("content has unresolved issues")
    flags = _get(doc, "review_flags", "reviewFlags", default=[])
    pub_flags = _get(pub, "review_flags", "reviewFlags", default=[])
    if not isinstance(flags, list) or not isinstance(pub_flags, list):
        raise ReaderValidationError("review flags must be lists")
    specialist_required = ("specialist_review" in flags or "specialist_review" in pub_flags
                           or pub.get("specialist_required") is True)
    published_at = _published_at(pub.get("published_at"))
    if not preview:
        if status != "published" or not _approved(pub.get("editorial_review")):
            raise ReaderValidationError("published editorial approval is required")
        if specialist_required and not _approved(pub.get("specialist_review")):
            raise ReaderValidationError("specialist approval is required")
        if not published_at:
            raise ReaderValidationError("published_at is required")

    sources = _index(_rows(refs.get("sources"), "sources"), "sources")
    citations = _index(_rows(refs.get("citations"), "citations"), "citations")
    assets = _index(_rows(refs.get("assets"), "assets"), "assets")
    original_to_id: dict[str, str] = {}
    source_index: dict[str, dict] = {}
    citation_index: dict[str, dict] = {}
    asset_index: dict[str, dict] = {}
    blocks: list[dict] = []
    seen_blocks: set[str] = set()
    step_asset_owner: dict[str, str] = {}
    seen_sections: set[str] = set()
    last_section: str | None = None
    section_title: str | None = None
    summary_seen = False
    speech: list[str] = [title]

    def source(source_id: str) -> str:
        raw = sources.get(source_id)
        url = _get(raw, "url", "canonical_url", "canonicalUrl") if raw else None
        if raw is None or (_str(raw.get("status")) and _str(raw.get("status")) not in _USABLE) or not _url(url):
            raise ReaderValidationError(f"invalid source: {source_id}")
        if not _str(raw.get("title")) or not _str(_get(raw, "source_version", "sourceVersion")):
            raise ReaderValidationError(f"source needs title and version: {source_id}")
        original = _str(_get(raw, "original_work_id", "originalWorkId")) or url.split("#", 1)[0]
        canonical = original_to_id.setdefault(original, source_id)
        if canonical not in source_index:
            source_index[canonical] = {
                "source_id": canonical, "title": _str(raw.get("title")), "url": url,
                "source_version": _str(_get(raw, "source_version", "sourceVersion")) or None,
                "original_work_id": original,
            }
        return canonical

    for raw in _rows(doc.get("blocks"), "blocks"):
        block_id = _str(_get(raw, "block_id", "blockId", "id"))
        kind = _str(_get(raw, "kind", "type"))
        text = _str(_get(raw, "text", "body"))
        heading = _str(raw.get("heading"))
        if not block_id or block_id in seen_blocks or not kind or not (text or heading):
            raise ReaderValidationError("blocks need unique IDs, kind and text")
        seen_blocks.add(block_id)
        cited = []
        source_ids = []
        for citation_id in _ids(_get(raw, "citation_ids", "citationIds", default=[]), "citation_ids"):
            citation = citations.get(citation_id)
            if citation is None or (_str(citation.get("status")) and _str(citation.get("status")) not in _USABLE):
                raise ReaderValidationError(f"invalid citation: {citation_id}")
            claimed_block = _str(_get(citation, "block_id", "blockId"))
            if claimed_block and claimed_block != block_id:
                raise ReaderValidationError("citation belongs to another block")
            sid = _str(_get(citation, "source_id", "sourceId"))
            canonical = source(sid)
            version = _str(_get(citation, "source_version", "sourceVersion"))
            if not version or version != source_index[canonical]["source_version"]:
                raise ReaderValidationError("citation source version mismatch")
            anchor = _str(_get(citation, "anchor", "locator", "locator_url", "locatorUrl"))
            if not anchor or (anchor.startswith("http") and not _url(anchor)):
                raise ReaderValidationError("citation needs a valid source location")
            citation_index.setdefault(citation_id, {
                "citation_id": citation_id, "source_id": canonical,
                "source_version": source_index[canonical]["source_version"],
                "anchor": anchor, "title": source_index[canonical]["title"],
                "url": source_index[canonical]["url"],
            })
            cited.append(citation_id)
            if canonical not in source_ids:
                source_ids.append(canonical)
        ordered_assets = []
        for asset_id in _ids(_get(raw, "asset_ids", "assetIds", default=[]), "asset_ids"):
            asset = assets.get(asset_id)
            if (asset is None or _str(asset.get("status")) not in _USABLE
                    or not _url(asset.get("url"))):
                raise ReaderValidationError(f"invalid asset: {asset_id}")
            claimed_block = _str(_get(asset, "block_id", "blockId"))
            if claimed_block and claimed_block != block_id:
                raise ReaderValidationError("asset belongs to another block")
            role = _str(asset.get("role"))
            license_name = _str(_get(asset, "license", "display_license", "displayLicense"))
            display_license = _str(_get(asset, "display_license", "displayLicense"))
            origin = _str(_get(asset, "source_id", "sourceId"))
            if (not role or not _str(asset.get("alt")) or not license_name
                    or not _display_license_allowed(license_name, preview=preview)
                    or (display_license and not _display_license_allowed(display_license, preview=preview))
                    or not (origin or _str(asset.get("origin")))
                    or asset.get("display_allowed", asset.get("displayAllowed")) is not True
                    or not _approved(_get(asset, "review_status", "reviewStatus"))):
                raise ReaderValidationError(f"unapproved asset: {asset_id}")
            canonical_origin = source(origin) if origin else None
            asset_index.setdefault(asset_id, {
                "asset_id": asset_id, "url": asset["url"], "role": role,
                "alt": _str(asset["alt"]), "caption": _str(asset.get("caption")),
                "license": license_name, "origin": _str(asset.get("origin")) or None,
                "source_id": canonical_origin,
                "source_url": _get(sources[origin], "url", "canonical_url", "canonicalUrl") if origin else None,
                "source_title": _str(sources[origin].get("title")) if origin else None,
                "crop": _crop(asset),
                "derived_from": _get(asset, "derived_from", "derivedFrom"),
                "width": asset.get("width"), "height": asset.get("height"),
            })
            ordered_assets.append(asset_id)
        required = _get(raw, "visual_required", "visualRequired", default=False) is True
        if required and not ordered_assets:
            raise ReaderValidationError(f"block {block_id} needs an approved image")
        if kind == "step" and required:
            step_images = [aid for aid in ordered_assets if asset_index[aid]["role"] in _STEP_IMAGES]
            if not step_images:
                raise ReaderValidationError(f"step {block_id} needs an approved step image")
            for aid in step_images:
                if aid in step_asset_owner and step_asset_owner[aid] != block_id:
                    raise ReaderValidationError("required steps cannot share one asset ID")
                step_asset_owner[aid] = block_id
        if not cited:
            raise ReaderValidationError(f"block {block_id} needs a citation")
        section_id = _str(_get(raw, "section_id", "sectionId")) or None
        if template == "U2":
            if summary_seen:
                raise ReaderValidationError("U2 summary must be last")
            if kind == "section":
                if not section_id:
                    raise ReaderValidationError("U2 section needs a stable section_id")
                if section_id != last_section:
                    if section_id in seen_sections or not heading:
                        raise ReaderValidationError("U2 section group needs one stable headed anchor")
                    seen_sections.add(section_id)
                    section_title = heading
                elif heading:
                    if heading != section_title:
                        raise ReaderValidationError("conflicting headings for one section")
                    heading = ""
                last_section = section_id
            elif kind == "summary":
                summary_seen = True
            elif seen_sections:
                raise ReaderValidationError("U2 intro must precede sections")
        blocks.append({
            "block_id": block_id, "kind": kind, "text": text, "heading": heading,
            "section_id": section_id, "visual_required": required,
            "citation_ids": cited, "source_ids": source_ids, "asset_ids": ordered_assets,
        })
        for part in (heading, text, *[asset_index[aid]["caption"] for aid in ordered_assets]):
            if part:
                speech.append(part)
    if not blocks or not citation_index or not source_index:
        raise ReaderValidationError("document needs blocks and located references")
    if subtype == "visual_steps" and not any(block["kind"] == "step" for block in blocks):
        raise ReaderValidationError("visual_steps needs steps")
    if template == "U2" and (not seen_sections or not summary_seen):
        raise ReaderValidationError("U2 needs sections and a separate summary")
    # Identity is content-addressed: changing the text, evidence, asset or
    # publication review yields a new version even if an editor reused a label.
    encoded = json.dumps((doc, refs, pub), ensure_ascii=False, sort_keys=True, separators=(",", ":"), default=str)
    version = "ver_" + hashlib.sha256(encoded.encode("utf-8")).hexdigest()[:32]
    cited_sources = {row["source_id"] for row in citation_index.values()}
    return {
        "content_id": content_id.strip(), "content_version": version,
        "push_template": template, "subtype": subtype, "title": title, "locale": locale,
        "published_at": published_at if not preview else None,
        "publication_status": status if not preview else "preview",
        "preview": bool(preview), "publishable": not preview,
        "source_status": "available",
        "blocks": blocks, "citations": list(citation_index.values()),
        "source_index": [row for sid, row in source_index.items() if sid in cited_sources],
        "assets": list(asset_index.values()),
        "read_aloud_text": "\n".join(speech),
        "reading_minutes": _get(doc, "reading_minutes", "readingMinutes"),
    }
