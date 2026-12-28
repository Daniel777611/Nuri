"""International Alpha: independent, reviewed topics for the native For You shelf."""
from __future__ import annotations

import asyncio
import logging
import re
from datetime import timedelta
from itertools import combinations
from urllib.parse import parse_qsl, urlencode, urlsplit

from backend import runtime
from backend.feed import daily_post, delivery, family_queries, push_policy as policy, shelf_history as ledger
from backend.nuri_core import family_store

VERSION = "family-topic-shelf-v2"
# Learning-library topics and daily notifications use different vocabularies.
_TOPICS = {
    "sleep": policy.SLEEP, "food": policy.FOOD, "behavior": {"tantrums"},
    "emotion": {"tantrums", "separation"}, "language": {"first_words"},
    "development": {"walking", "tummy_time"}, "safety": {"babyproofing"},
    "connection": {"play", "dad_bonding"},
}
# These are not diagnoses. They are safe alternate topics in the absence of a request.
_GENERAL = ("connection", "safety", "development", "language")


def _source_keys(resource):
    url = urlsplit(resource["url"])
    query = [(k, v) for k, v in parse_qsl(url.query) if not k.lower().startswith("utm_")
             and k.lower() not in {"fbclid", "gclid"}]
    keys = {("url", url.hostname, url.path.rstrip("/"), urlencode(sorted(query)))}
    title = re.sub(r"\W+", "", (resource.get("title") or "").casefold())
    if title:
        keys.add(("title", title))
    return keys


def _pair_keys(pair, topic, months):
    if len(pair) != 2:
        return set()
    keys = set()
    for r in pair:
        label = f"{r.get('title') or ''} {r.get('description') or ''}"
        if not policy.fits(label, months) or (topic != "sleep" and policy.SLEEP_CONTENT.search(label)):
            return set()
        if not r.get("url"):
            return set()
        source = _source_keys(r)
        if source & keys:
            return set()
        keys.update(source)
    return keys


def final_cards(items, children, day=None):
    """Snapshot restoration can replace the ranked pair. Check what will actually ship."""
    months = family_store.age_in_months(children[0].get("birth_date"), on=day) if len(children) == 1 else None
    seen, kept = set(), []
    for item in items:
        keys = _pair_keys(item.get("resources") or [], item["topic"], months)
        if not keys or seen & keys:
            continue
        seen.update(keys)
        kept.append(item)
    return kept


async def select(uid, context, children, ranked, limit, preferred):
    """Never turn the same topic into three headlines. No new research calls."""
    now = daily_post._now()
    day = context.get("shelf_day") or now.date()
    state = context.get("state")
    if state == "unavailable" or delivery.context_requires_urgent_handoff(context):
        return []
    locale = context.get("preferred_locale") or "zh-CN"
    personal = state == "ready"
    texts = policy.current_inputs(context, now) if personal else []
    try:
        if state != "privacy_off":
            context["_daily_receipts"] = await ledger.load(uid)
        history = policy.history(runtime.get_supabase(), uid, day, now, learn=False)
        if personal:
            hist, memories = await asyncio.gather(history, family_store.load_memory_snapshot(uid))
        else:
            hist, memories = await history, []
    except Exception as exc:
        logging.getLogger(__name__).warning("Shelf eligibility unavailable: %s", type(exc).__name__)
        return []
    active = {str(c["id"]) for c in children if c.get("id")}
    memories = [r for r in memories if not r.get("child_id") or str(r["child_id"]) in active]
    muted = policy.related(family_queries.suppressed_needs(
        user_texts=texts, memories=memories) | hist.muted)
    for _, _, sent, _, topics in hist.recent:
        if timedelta(0) <= day - sent < timedelta(days=3):
            muted |= policy.related(topics)
    # Apply negatives even if the ranking missed them. A mention, profile stage,
    # old conversation or default order isn't a fresh request for intervention.
    months = family_store.age_in_months(children[0].get("birth_date"), on=day) if len(children) == 1 else None
    offset = day.toordinal() % len(_GENERAL)
    general = _GENERAL[offset:] + _GENERAL[:offset]
    prior = context.get("_daily_receipts", ({}, None))[0]
    today = prior.get(day.isoformat(), [])
    yesterday = prior.get((day - timedelta(days=1)).isoformat(), [])
    blocked = {k for r in yesterday for k in r["keys"]}
    positions = {(r["id"], r["category"]): i for i, r in enumerate(today)}
    context["_blocked_sources"] = blocked
    candidates = []
    for card in ranked:
        topic = card.get("topic")
        if topic not in _TOPICS or ("learning_card", card["id"]) in hist.rejected:
            continue
        if muted & _TOPICS[topic]:
            continue
        matched = card.get("is_conversation_match") and bool(texts)
        if topic not in general and not matched:
            continue
        if topic == "sleep" and not any(map(policy.sleep_signal, texts)):
            continue
        if topic in ("food", "behavior", "emotion") and not any(
                policy.topic_ids(t) & _TOPICS[topic] for t in texts):
            continue
        candidates.append((0 if matched else 1 + general.index(topic), card))

    options = []
    for _, card in sorted(candidates, key=lambda pair: pair[0]):
        base = dict(card)
        if context.get("child_age_context"):
            base["child_age_context"] = context["child_age_context"]
        resources = delivery.LEARNING_CONTENT_BY_ID[base["id"]]["resources"]
        # Prefer the requested lane, but never fill gaps with unverified links.
        for category in dict.fromkeys((preferred, *delivery.CONTENT_CATEGORIES)):
            topic_context = base if base.get("child_age_context") or (
                state == "ready" and base.get("is_conversation_match")) else None
            pair = delivery.reviewed_category_resource_pair(resources, locale, category, topic_context)
            keys = _pair_keys(pair, base["topic"], months)
            if not keys:
                continue
            keys.update({("id", base["id"]), ("topic", base["topic"])})
            if today and (base["id"], category) not in positions:
                continue
            if any(ledger.fingerprint(k) in blocked for k in keys):
                continue
            options.append((base, category, keys))
    if today:
        options.sort(key=lambda o: positions[(o[0]["id"], o[1])])
    elif "_daily_receipts" in context and runtime.get_supabase():
        # Sparse catalogs should not serve every eligible general topic on
        # the first launch only to return an empty shelf tomorrow.
        if not yesterday and not any(o[0].get("is_conversation_match") for o in options):
            limit = min(limit, max(1, len({o[0]["topic"] for o in options}) // 2))
    # The same reviewed source can be catalogued in two different topics.
    # Try alternative pairs instead of greedily using the only match of a
    # later topic. At most three picks from eight topics and three lanes.
    for size in range(limit, 0, -1):
        for group in combinations(options, size):
            if any(a[2] & b[2] for a, b in combinations(group, 2)):
                continue
            return [delivery.category_feed_card(base, category, locale, context_state=state)
                    for base, category, _ in group]
    return []


def label_resource(card):
    """A source guide is not an original long read, even on an old U2 wire lane."""
    article = next((r for r in card.get("resources") or [] if r.get("kind") == "article"), {})
    title = (article.get("title") or "").strip()
    if title and not card.get("content_version"):
        card.update(title=title, display_title=title, delivery_title=title,
                    headline_source="article", reading_kind="resource_guide", full_length=False)
        if article.get("description"):
            card["summary"] = article["description"]
        from backend.feed.public_selection import guide_art
        card.update(guide_art(article, card.get("preferred_locale") or card.get("locale")))


def receipt(card):
    keys = {("id", card["id"]), ("topic", card["topic"])}
    for r in card["resources"]:
        keys.update(_source_keys(r))
    return dict(id=card["id"], category=card["content_category"],
                ref=card.get("recommendation_id"), prepared=card.get("prepared_content_set_id"),
                version=card.get("content_version"), keys=sorted(map(ledger.fingerprint, keys)))


async def publish(uid, context, cards):
    clean = []
    for card in cards:
        label_resource(card)
        card["day"] = context["shelf_day"].isoformat()
        if not set(receipt(card)["keys"]).intersection(context.get("_blocked_sources", ())):
            clean.append(card)
    if not clean or "_daily_receipts" not in context:
        return clean
    try:
        choices = [(receipt(c), c) for c in clean]
        frozen = await ledger.freeze(uid, context["shelf_day"], [r for r, _ in choices],
                                     context["_daily_receipts"])
        return [card for pin in frozen for r, card in choices if r == pin]
    except Exception as exc:
        logging.getLogger(__name__).warning("Shelf receipt unavailable: %s", type(exc).__name__)
        return []
