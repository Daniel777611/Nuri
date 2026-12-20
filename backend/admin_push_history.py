"""Admin-only, read-only timeline. Never open a notification or regenerate a card."""
from __future__ import annotations

from collections import defaultdict
from datetime import date
from urllib.parse import parse_qsl, urlsplit
from zoneinfo import ZoneInfo

from backend import usage_dashboard as usage
from backend.feed import daily_post

PAGE_SIZE = 20
CARD_FIELDS = ("headline", "title", "display_title", "question", "situation", "excerpt",
               "why_this", "caution", "source_label", "channel", "key_points", "summary", "body",
               "intro", "topic_label", "type_label", "hook_line")


def _source_url(url):
    if not isinstance(url, str) or "\\" in url or any(c.isspace() or ord(c) < 32 for c in url):
        return None
    try:
        parsed = urlsplit(url)
        host = (parsed.hostname or "").rstrip(".")
        if (parsed.scheme != "https" or parsed.username is not None or parsed.password is not None
                or parsed.port not in (None, 443) or "." not in host or ":" in host
                or host.replace(".", "").isdigit() or host.endswith((".local", ".localhost", ".internal", ".lan", ".home"))):
            return None
        private = {"access_token", "refresh_token", "authorization", "password", "api_key", "apikey", "jwt"}
        if not any(key.lower() in private for key, _ in parse_qsl(parsed.query)):
            return url
    except ValueError:
        pass
    return None


def _card(card):
    """Expose only the reader-facing parts, never targeting, queries, or internal context."""
    if not isinstance(card, dict):
        return None
    result = {k: card[k] for k in CARD_FIELDS if isinstance(card.get(k), str) and card[k].strip()}
    points = card.get("takeaways")
    if isinstance(points, list):
        result["takeaways"] = [s for s in points if isinstance(s, str) and s.strip()]
    url = _source_url(card.get("source_url"))
    if url:
        result["source_url"] = url
    if card.get("format") == "summary" and isinstance(card.get("sources"), list):
        sources = []
        for ref in card["sources"]:
            source = _source_url(ref.get("url")) if isinstance(ref, dict) else None
            if source and not daily_post.is_blocked(source):
                text = {k: ref[k] for k in ("title", "label") if isinstance(ref.get(k), str)}
                sources.append({"url": source, **text})
        if sources:
            result["sources"] = sources
    return result or None


def _cards(sb, uid, items, warnings):
    """Fetch exact card IDs for this page. The current daily card may be a different one."""
    for key, table in (("daily_post_id", "daily_post_cards"), ("daily_video_id", "daily_video_cards")):
        ids = {item["data"].get(key) for item in items if isinstance(item["data"].get(key), str)}
        if not ids:
            continue
        try:
            rows = (sb.table(table).select("id,user_id,status,card,source_url")
                    .eq("user_id", uid).eq("status", "ready").in_("id", sorted(ids)).execute().data or [])
        except Exception:
            warnings.append(table)
            continue
        found = {}
        for row in rows:
            if row.get("user_id") != uid or row.get("status") != "ready" or not isinstance(row.get("card"), dict):
                continue
            card = row["card"]
            if key == "daily_post_id" and any(daily_post.is_blocked(url) for url in (
                row.get("source_url"), card.get("source_url")) if isinstance(url, str)):
                continue
            found[row["id"]] = _card(card)
        for item in items:
            target = item["data"].get(key)
            if isinstance(target, str) and target in found:
                item["card"] = found[target]


def _account_rows(sb, table, columns, uid):
    # Only a single user's lightweight sort keys. Page past the overview's
    # global reporting limit, anchoring each batch by its unique primary key.
    cursor = None
    while True:
        query = sb.table(table).select(columns).eq("user_id", uid).order("id", desc=True)
        if cursor:
            query = query.lt("id", cursor)
        rows = query.range(0, usage.PAGE_SIZE - 1).execute().data or []
        yield from (row for row in rows if row.get("user_id") == uid)
        if len(rows) < usage.PAGE_SIZE:
            return
        cursor = rows[-1]["id"]


def _timeline(sb, uid, secondary, warnings):
    # Project just the sort keys for this account. First provider acceptance can
    # fall on a different local day from scheduling. Only fetch page bodies later.
    columns = "id,user_id,scheduled_at,status"
    if not secondary:
        columns += ",notification_deliveries(status,sent_at)"
    events = _account_rows(sb, "notification_events", columns, uid)
    attempts = defaultdict(list)
    if secondary:
        # The testing gateway allows separate reads, not embedded relations.
        events = list(events)
        for start in range(0, len(events), 100):
            for delivery in usage._fetch_by_event_ids(
                sb, "notification_deliveries", "event_id,status,sent_at,created_at",
                [e["id"] for e in events[start:start + 100]], warnings,
            ):
                attempts[delivery["event_id"]].append(delivery)

    for event in events:
        deliveries = attempts[event["id"]] if secondary else event["notification_deliveries"]
        accepted = [d for d in deliveries if d.get("status") == "accepted"]
        stamps = [usage.parse_ts(d["sent_at"]) for d in accepted if d.get("sent_at")]
        first = min(filter(None, stamps), default=None)
        sent = bool(accepted) or event["status"] in ("sent", "partial")
        state = event["status"]
        if accepted:
            state = "partial" if state == "partial" or len(accepted) < len(deliveries) else "sent"
        yield {
            "id": event["id"], "status": state, "sent": sent, "scheduled_at": event["scheduled_at"],
            "sent_at": first.isoformat() if first else None,
            "time": first or usage.parse_ts(event["scheduled_at"]),
        }

    if secondary:
        return
    try:
        for log in _account_rows(sb, "email_logs", "id,user_id,card_id,sent_at", uid):
            yield {
                "id": log["id"], "status": "email", "sent": True, "scheduled_at": None,
                "sent_at": log["sent_at"], "time": usage.parse_ts(log["sent_at"]), "card_id": log["card_id"],
            }
    except Exception:
        warnings.append("email_logs")


def _email_cards(sb, items, warnings):
    ids = [item["card_id"] for item in items if item["status"] == "email"]
    if not ids:
        return
    try:
        cards = (sb.table("feed_cards").select("id,title,summary,body,hook_line,created_at")
                 .in_("id", ids).execute().data or [])
    except Exception:
        warnings.append("feed_cards")
        return
    by_id = {card["id"]: card for card in cards}
    for item in items:
        if item["status"] != "email":
            continue
        card = by_id.get(item.pop("card_id"))
        # Old mail logs record only a reference. The global feed is replaceable.
        created = usage.parse_ts(card.get("created_at")) if card else None
        if created and created <= item["time"]:
            item["card"] = _card(card)


def fetch_history(sb, uid: str, zone: ZoneInfo, day: date | None, page: int,
                  sent_only: bool, secondary: bool, library: dict) -> dict:
    warnings = []
    timeline = []
    for event in _timeline(sb, uid, secondary, warnings):
        if not event["time"]:
            warnings.append("timestamp")
            continue
        event["day"] = event["time"].astimezone(zone).date().isoformat()
        timeline.append(event)
    timeline.sort(key=lambda e: (e["time"], e["id"]), reverse=True)
    dates = sorted({e["day"] for e in timeline}, reverse=True)
    scope = [e for e in timeline if not day or e["day"] == day.isoformat()]
    sent = [e for e in scope if e["sent"]]
    filtered = sent if sent_only else scope
    pages = max(1, (len(filtered) + PAGE_SIZE - 1) // PAGE_SIZE)
    page = min(page, pages)
    items = filtered[(page - 1) * PAGE_SIZE:page * PAGE_SIZE]
    ids = [e["id"] for e in items if e["status"] != "email"]
    details = {}
    if ids:
        columns = "id,user_id,title,body,data"
        if not secondary:
            columns += ",type,full_content"
        for extra in (",opened_at,open_source,system_push_opened_at", ",opened_at", ""):
            try:
                rows = (sb.table("notification_events").select(columns + extra).eq("user_id", uid)
                        .in_("id", ids).execute().data or [])
                break
            except Exception as exc:
                if not extra or not any(key in str(exc).lower() for key in ("opened_at", "open_source")):
                    raise
                warnings.append("open_tracking")
        details = {r["id"]: r for r in rows if r.get("user_id") == uid}

    for item in items:
        mail = item["status"] == "email"
        detail = {} if mail else details.get(item["id"], {})
        if not detail and not mail:
            warnings.append("missing_event")
        data = detail.get("data") if isinstance(detail.get("data"), dict) else {}
        category = usage._push_category({"data": data})
        if category == "other":
            category = "learning_card" if data.get("card_id") else detail.get("type", "other")
        item.update(
            category="email" if mail else category, title=detail.get("title") or "",
            body=detail.get("body") or "", full_content=detail.get("full_content") or "",
            opened_at=detail.get("opened_at"), open_source=detail.get("open_source"),
            system_push_opened_at=detail.get("system_push_opened_at"), data=data,
            has_card=mail or bool(data.get("daily_post_id") or data.get("daily_video_id") or data.get("card_id")),
            card=None,
        )
        if not secondary and category == "learning_card" and isinstance(data.get("card_id"), str):
            item["card"] = _card(library.get(data["card_id"]))
    if not secondary:
        _cards(sb, uid, items, warnings)
        _email_cards(sb, items, warnings)
    for item in items:
        for key in ("time", "data", "card_id", "sent"):
            item.pop(key, None)
    return {
        "items": items, "total": len(scope), "sent_count": len(sent), "page": page, "pages": pages,
        "days": dates, "limited": secondary, "warnings": sorted(set(warnings)),
    }
