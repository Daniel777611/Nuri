"""Simulated clock, table and APNs; never call any external service."""
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from backend import push_service as service
from backend.feed import five_daily as daily
from backend.tests.test_local_activity_delivery import FixtureQuery, FixtureDb


class Query(FixtureQuery):
    def neq(self, field, value):
        return self._filter(field, lambda current: current != value)

    def gt(self, field, value):
        return self._filter(field, lambda current: current is not None and current > value)

    def range(self, start, end):
        assert start == 0
        return self.limit(end + 1)

    def upsert(self, patch, on_conflict, ignore_duplicates=False):
        if self.table == "notification_events":
            patch = dict(attempt_count=0, **patch)
        if self.table == "notification_deliveries":
            patch = dict(patch)
            patch[on_conflict] = patch["event_id"] + patch["device_id"]
        return super().upsert(patch, on_conflict, ignore_duplicates)


class Db(FixtureDb):
    def table(self, name):
        return Query(self.rows.setdefault(name, []), name)


@pytest.fixture
def client(monkeypatch):
    db = Db()
    db.now = datetime(2026, 12, 20, 14, 30, tzinfo=timezone.utc)
    prefs = db.rows["notification_preferences"][0]
    prefs.update(time_zone="America/Chicago", max_per_day=5, enabled=True, care_enabled=True,
                 quiet_hours_start="21:00", quiet_hours_end="08:00")
    devices = db.rows["push_devices"]
    devices[0].update(platform="ios", bundle_id=service.ALPHA_IOS_TOPIC, apns_environment="production")
    devices[1].update(platform="ios", bundle_id="another.app", apns_environment="production")
    db.privacy = dict(language="en", daily_push=True)
    monkeypatch.setattr(service, "_now", lambda: db.now)
    monkeypatch.setattr(daily.policy, "enabled", lambda: True)
    monkeypatch.setattr(daily.stores, "get_privacy", AsyncMock(return_value=db.privacy))
    monkeypatch.setattr(service, "_featured_post", AsyncMock(return_value=dict(id="p", headline="A walk")))
    monkeypatch.setattr(service, "_daily_video", AsyncMock(return_value=dict(id="v", title="A book")))
    monkeypatch.setattr(service, "generate_care_event", AsyncMock(side_effect=lambda *a, **kw:
        service._event_row("family-a", "care", "Evening", "How was today?", "test", db.now, "", {})))
    plans = [SimpleNamespace(need_id=t, age_months=14, style="", blocked=frozenset(),
                             decision={"context": "private", "personal": True})
             for t in ("play", "travel", "walking")]
    monkeypatch.setattr(daily, "idea_plans", AsyncMock(return_value=plans))
    monkeypatch.setattr(daily.policy, "queued_allowed", AsyncMock(return_value=True))
    db.send = AsyncMock(return_value=SimpleNamespace(accepted=True, apns_id="test",
                        http_status=200, reason="", latency_ms=1))
    monkeypatch.setattr(service, "_SENDERS", {"ios": SimpleNamespace(
        configured=lambda: True, send_alert=db.send)})
    return db


async def cycle(db):
    await daily.tick(db, db.now)
    return await service.dispatch_due_notifications(db, now=db.now, scope="alpha_daily")


@pytest.mark.anyio
async def test_five_unique_deliveries_even_with_retries(client):
    for slot in range(5):
        assert (await cycle(client))["sent"] == 1
        assert (await cycle(client))["claimed"] == 0
        client.now += timedelta(minutes=150)
    events = client.rows["notification_events"]
    assert len(events) == client.send.await_count == 5
    assert len({e["collapse_id"] for e in events}) == 5
    assert len({e["body"] for e in events}) == 5
    assert [e["data"]["kind"] for e in events] == ["daily_post", "care", "daily_video", "care", "care"]
    for call in client.send.await_args_list:
        assert call.kwargs["device_token"] == "fixture-current"
        assert set(call.kwargs["data"]) <= {"kind", "daily_post_id", "daily_video_id"}


@pytest.mark.anyio
@pytest.mark.parametrize("limit", [1, 3, 4, 5, 12, 0])
async def test_smaller_explicit_limits_and_no_unlimited_bursts(client, limit):
    client.rows["notification_preferences"][0]["max_per_day"] = limit
    for _ in range(5):
        await cycle(client)
        client.now += timedelta(minutes=150)
    assert client.send.await_count == min(limit or 5, 5)


@pytest.mark.anyio
async def test_late_tick_and_revoke_after_queue(client):
    start = client.now
    client.now += timedelta(minutes=60)
    assert (await cycle(client))["sent"] == 0
    client.now = start + timedelta(minutes=150)
    assert (await daily.tick(client, client.now))["queued"] == 1
    client.privacy["daily_push"] = False
    assert (await cycle(client))["sent"] == 0
    assert client.rows["notification_events"][0]["status"] == "cancelled"
    client.send.assert_not_called()


@pytest.mark.anyio
async def test_activity_claims_fourth_slot_once(client):
    client.now += timedelta(minutes=450)
    slot = daily.due(client.rows["notification_preferences"][0], client.now)[1]
    activity = service._event_row("family-a", "local_activity", "Explore", "An outing", "test", slot, "", {})
    await service._queue(client, daily.stamp(activity, "family-a", 3, slot))
    assert (await cycle(client))["claimed"] == 0
    assert len(client.rows["notification_events"]) == 1


@pytest.mark.anyio
async def test_recheck_time_zone_does_not_queue_an_earlier_slot(client):
    client.now += timedelta(minutes=150)
    assert (await daily.tick(client, client.now))["queued"] == 1
    client.rows["notification_preferences"][0]["time_zone"] = "America/Los_Angeles"
    assert (await cycle(client))["sent"] == 0
    assert (await cycle(client))["sent"] == 0
    client.send.assert_not_called()


def test_migrate_only_legacy_registration_not_manual_four(client):
    row = client.rows["notification_preferences"][0]
    stamp = "2026-12-17T14:34:12.910223+00:00"
    row.update(enabled=True, care_enabled=True, reminders_enabled=True, chat_enabled=True,
               max_per_day=4, show_preview=False, quiet_hours_start="21:00:00",
               quiet_hours_end="08:00:00", updated_at=stamp)
    assert service._preferences(client, "family-a")["max_per_day"] == 4
    client.rows["push_devices"][0]["last_seen_at"] = stamp
    assert service._preferences(client, "family-a")["max_per_day"] == 5
    assert daily.candidates(client)["family-a"]["max_per_day"] == 5
    daily.prepare_registration(client, "family-a")
    assert row["max_per_day"] == 5
    row.update(updated_at=client.now.isoformat(), max_per_day=4)
    daily.prepare_registration(client, "family-a")
    assert row["max_per_day"] == 4
    client.rows["notification_preferences"].clear()
    daily.seed_default(client, "family-a")
    assert service._preferences(client, "family-a")["max_per_day"] == 5


@pytest.mark.anyio
async def test_no_cross_channel_or_replay_after_expiry(client):
    await daily.tick(client, client.now)
    client.now += timedelta(minutes=45)
    assert (await cycle(client))["sent"] == 0
    client.rows["push_devices"][0].update(bundle_id="other.app")
    client.now += timedelta(minutes=105)
    assert (await cycle(client))["sent"] == 0
    client.send.assert_not_called()


@pytest.mark.anyio
async def test_global_daily_off_or_no_data_means_no_generation(client, monkeypatch):
    client.privacy["daily_push"] = False
    assert (await cycle(client))["sent"] == 0
    client.privacy["daily_push"] = True
    monkeypatch.setattr(service, "_sent_today", lambda *args, **kw: 5)
    assert (await cycle(client))["sent"] == 0
    service._featured_post.assert_not_called()
    client.send.assert_not_called()
