"""Synthetic content reuse checks for Alpha five-slot notifications."""
from datetime import timedelta

import pytest

from backend import push_service as service
from backend.feed import five_daily as daily
from backend.tests.test_five_daily import client  # noqa: F401 - fake DB and ports


def _history(db, *, age, status, title, body, data, uid="family-a"):
    when = db.now - age
    row = service._event_row(uid, data.get("kind", "care"), title, body, "prior", when, "", data)
    row.update(id=f"past-{len(db.rows.get('notification_events', []))}", status=status,
               updated_at=when.isoformat(), scheduled_at=when.isoformat())
    db.rows.setdefault("notification_events", []).append(row)
    return row


@pytest.mark.anyio
async def test_same_post_target_from_previous_day_uses_distinct_eligible_idea(client):
    _history(client, age=timedelta(hours=20), status="sent", title="Old title", body="Old text",
             data={"kind": "daily_post", "daily_post_id": "p"})
    assert await daily.prepare(client, "family-a", client.rows["notification_preferences"][0], client.now)
    row = client.rows["notification_events"][-1]
    assert row["data"].get("idea") == "play"
    assert row["data"].get("daily_post_id") is None


@pytest.mark.anyio
async def test_same_body_new_title_skips_care_and_previous_idea(client):
    client.now += timedelta(minutes=600)  # local 18:30, fifth slot
    _history(client, age=timedelta(hours=8), status="sent", title="Play", body="First idea",
             data={"kind": "care", "idea": "play"})
    _history(client, age=timedelta(hours=5), status="sent", title="Another title",
             body="How was today?", data={"kind": "care"})
    assert await daily.prepare(client, "family-a", client.rows["notification_preferences"][0], client.now)
    row = client.rows["notification_events"][-1]
    assert row["data"].get("idea") == "travel"
    assert row["body"] != "How was today?"


@pytest.mark.anyio
async def test_fallback_skips_an_idea_whose_text_was_already_queued(client):
    _history(client, age=timedelta(hours=4), status="queued", title="Different heading",
             body=daily.IDEAS["play"][2], data={"kind": "care"})
    _history(client, age=timedelta(hours=4), status="queued", title="Another heading",
             body="A walk", data={"kind": "daily_post", "daily_post_id": "p"})
    assert await daily.prepare(client, "family-a", client.rows["notification_preferences"][0], client.now)
    assert client.rows["notification_events"][-1]["data"].get("idea") == "travel"


@pytest.mark.anyio
async def test_delivery_rechecks_inflight_duplicate_but_excludes_self_and_other_user(client):
    prefs = client.rows["notification_preferences"][0]
    index, slot = daily.due(prefs, client.now)
    current = daily.stamp(service._event_row("family-a", "daily_post", "Current title",
                                                  "Same body", "today", slot, "", {"daily_post_id": "p"}),
                          "family-a", index, slot)
    current["id"] = "current"
    client.rows.setdefault("notification_events", []).append(current)
    assert await daily.delivery_allowed(client, "family-a", prefs, current, client.now)
    other = _history(client, age=timedelta(hours=3), status="queued", title="Different title",
                     body="Same body", data={"kind": "care"}, uid="other-family")
    assert await daily.delivery_allowed(client, "family-a", prefs, current, client.now)
    other["user_id"] = "family-a"
    assert not await daily.delivery_allowed(client, "family-a", prefs, current, client.now)
    other["status"] = "cancelled"
    assert await daily.delivery_allowed(client, "family-a", prefs, current, client.now)


@pytest.mark.anyio
async def test_delivery_rechecks_same_target_even_when_text_changed(client):
    prefs = client.rows["notification_preferences"][0]
    index, slot = daily.due(prefs, client.now)
    current = daily.stamp(service._event_row("family-a", "daily_post", "Current",
                                                  "New body", "today", slot, "", {"daily_post_id": "p"}),
                          "family-a", index, slot)
    current["id"] = "current"
    client.rows.setdefault("notification_events", []).append(current)
    _history(client, age=timedelta(hours=4), status="sent", title="Past", body="Old body",
             data={"kind": "daily_post", "daily_post_id": "p"})
    assert not await daily.delivery_allowed(client, "family-a", prefs, current, client.now)


@pytest.mark.anyio
async def test_history_query_keeps_duplicate_beyond_many_cancelled_events(client):
    prefs = client.rows["notification_preferences"][0]
    index, slot = daily.due(prefs, client.now)
    current = daily.stamp(service._event_row("family-a", "daily_post", "Current",
                                                  "Same body", "today", slot, "", {"daily_post_id": "p"}),
                          "family-a", index, slot)
    current["id"] = "current"
    client.rows.setdefault("notification_events", []).append(current)
    _history(client, age=timedelta(hours=20), status="queued", title="Past", body="Same body",
             data={"kind": "care"})
    for number in range(70):
        _history(client, age=timedelta(hours=10) - timedelta(minutes=number), status="cancelled",
                 title="Other", body=f"Other {number}", data={"kind": "care"})
    assert not await daily.delivery_allowed(client, "family-a", prefs, current, client.now)
