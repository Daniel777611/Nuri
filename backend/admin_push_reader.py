"""An administrator reads the saved delivery, never the parent's live/open routes."""
from backend import usage_dashboard as usage
from backend.admin_push_history import _card, _source_url
from backend.admin_record_trace import owned
from backend.feed import daily_post, daily_video


def _text(value):
    return value.strip() if isinstance(value, str) else ""


def _sections(card):
    long_form = card.get("long_form")
    sections = card.get("sections") or (long_form.get("sections") if isinstance(long_form, dict) else [])
    return [{"title": _text(s.get("title")), "body": _text(s.get("body") or s.get("text"))}
            for s in sections if isinstance(s, dict) and _text(s.get("body") or s.get("text"))] if isinstance(sections, list) else []


def _project(card, video):
    public = _card(card)
    if not public or card.get("source_status") in {"unavailable", "removed", "blocked"}:
        return None
    public["sections"] = _sections(card)
    if video:
        vid = daily_video.video_id_of(public.get("source_url") or "")
        if not vid or vid != card.get("video_id"):
            return None
        public.update(source_url=daily_video.watch_url(vid), thumbnail_url=daily_video.thumbnail_url(vid))
    else:
        if daily_post.is_blocked(public.get("source_url", "")):
            return None
        image = _source_url(card.get("thumbnail_url") or card.get("image_url"))
        if image and daily_post.canonical_post_url(public.get("source_url", "")):
            public["thumbnail_url"] = daily_post.social_image_url(image)
    return public


def read_content(db, uid, rid):
    event = owned(db, "notification_events", "id,user_id,title,body,full_content,type,data,scheduled_at,status,created_at",
                  user_id=uid, id=rid)
    data = event.get("data") if isinstance(event.get("data"), dict) else {}
    category = usage._push_category({"data": data})
    content = _text(event.get("full_content")) or _text(event.get("body"))
    base = {"id": rid, "title": _text(event.get("title")), "content": content,
            "category": category, "scheduled_at": event.get("scheduled_at"),
            "view": "notification", "card": None}
    post, video = data.get("daily_post_id"), data.get("daily_video_id")
    if not post and not video:
        if data.get("card_id") or category in ("nearby_activity", "article", "youtube_video", "community"):
            base["view"] = "notice_only"
        return base
    base["view"] = "notice_only"
    target = post or video
    if not isinstance(target, str) or (post and video):
        return base
    table = "daily_post_cards" if post else "daily_video_cards"
    rows = (db.table(table).select("id,user_id,status,card,source_url,created_at,updated_at")
            .eq("user_id", uid).eq("id", target).limit(1).execute().data)
    if not rows:
        return base
    row = rows[0]
    raw = row.get("card")
    if (row.get("user_id") != uid or row.get("id") != target or row.get("status") != "ready"
            or not isinstance(raw, dict) or raw.get("reader_ref")
            or (row.get("source_url") and raw.get("source_url") != row["source_url"])
            or (post and daily_post.is_blocked(row.get("source_url") or ""))):
        return base
    # The same daily slot can be reclaimed. Never use a replacement or another
    # edition just because it happens to be today's card for this parent.
    for field in ("content_id", "content_version"):
        if data.get(field) and data[field] != raw.get(field):
            return base
    queued = usage.parse_ts(event.get("created_at") or event.get("scheduled_at"))
    changed = usage.parse_ts(row.get("updated_at") or row.get("created_at"))
    if queued and changed and changed > queued and not data.get("content_version"):
        return base
    card = _project(raw, bool(video))
    if card:
        base.update(view="linked_card", card=card)
    return base
