"""The owner-only window, with no live DB, provider or model."""
from datetime import datetime, timedelta, timezone
import json
from unittest.mock import AsyncMock

import pytest

from backend.feed import alpha_push_trial as trial
from backend.tests.test_five_daily import client  # noqa: F401

START = datetime(2026, 12, 29, 16, tzinfo=timezone.utc)


@pytest.fixture
def armed(client, monkeypatch):
    client.now = START
    monkeypatch.setattr(trial.runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(trial.service, "DEFAULT_TEST_EMAILS", "owner@example.invalid")
    client.rows["users"] = [dict(id="family-a", email="owner@example.invalid", email_verified_at="ok", daily_push=True)]
    cfg = dict(start=int(START.timestamp()), last=-1, device="current", uid="family-a")
    client.rows["app_settings"] = [dict(key=trial.KEY, value=json.dumps(cfg))]
    monkeypatch.setattr(trial.daily_post, "get_daily_post", AsyncMock(return_value={
        "state": "ready", "day": "2026-12-29", "card": dict(id="p", headline="A walk")}))
    monkeypatch.setattr(trial.daily_video, "get_daily_video", AsyncMock(return_value={
        "state": "ready", "day": "2026-12-29", "card": dict(id="v", video_id="example", title="A book")}))
    monkeypatch.setattr(trial.service, "_generate_care_event_impl", AsyncMock(side_effect=lambda *a, **kw:
        trial.service._event_row("family-a", "care", "Hello", "How was today?", "test", client.now, "Hi", {})))
    return client


@pytest.mark.anyio
async def test_single_owner_and_expiry(armed):
    for i in range(7):
        armed.now = START + timedelta(minutes=i*5)
        for _ in range(2):
            await trial.tick(armed, armed.now)
        assert armed.send.await_count == min(i+1, 6)
    assert json.loads(trial._setting(armed)) == dict(start=int(START.timestamp()), last=5, expired=True)
    assert len(armed.rows["notification_deliveries"]) == 6
    for call in armed.send.await_args_list:
        assert call.kwargs["device_token"] == "fixture-current" and call.kwargs["expiration_epoch"] == 0
    assert trial.service._sent_today(armed, "family-a", {}, armed.now, strict=True) == 0
    assert not trial.daily.too_close(armed.rows["notification_events"], armed.now)


@pytest.mark.anyio
@pytest.mark.parametrize("case", ["other", "device", "late", "off", "revoked", "quiet", "cancel", "timeout", "expired"])
async def test_no_leak_or_retry(armed, monkeypatch, case):
    if case == "other":
        armed.rows["users"][0]["email"] = "other@example.invalid"
    if case == "device":
        armed.rows["push_devices"][0]["user_id"] = "family-b"
    if case == "late":
        armed.now += timedelta(seconds=80)
    if case == "off":
        monkeypatch.setattr(trial.runtime, "alpha_features_available", lambda: False)
    if case == "revoked":
        armed.privacy.update(daily_push=False)
    if case == "quiet":
        armed.rows["notification_preferences"][0]["quiet_hours_start"] = "09:00"
    if case == "timeout":
        armed.send.side_effect = TimeoutError()
    if case in {"cancel", "expired"}:
        def before_send(*args, **kwargs):
            if case == "cancel":
                armed.rows["app_settings"].clear()
            else:
                armed.now += timedelta(minutes=5)
            return True
        monkeypatch.setattr(trial.push_policy, "queued_allowed", AsyncMock(side_effect=before_send))
    for _ in range(2):
        await trial.tick(armed, START if case == "expired" else armed.now)
    assert armed.send.await_count == int(case == "timeout")
    assert not any(r["status"] in {"queued", "sent"} for r in armed.rows.get("notification_events", []))
