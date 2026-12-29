"""No provider, network, notification or durable external data in these tests."""
import asyncio
import time
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest

from backend import push_service as service, runtime
from backend.feed import daily_post as dp, daily_summary as ds, five_daily as slots
from backend.feed import supply_worker as worker, supply_catalog, editorial_writer
from backend.tests.test_daily_editorial_http import flow, draft, UID, HOME, QUOTE
from backend.tests.test_daily_post import _DB

NOW = datetime(2026, 12, 25, 7, 30, tzinfo=timezone.utc)
PREFS = {"time_zone": "UTC", "enabled": True, "max_per_day": 5}


def setup_worker(monkeypatch):
    monkeypatch.setattr(worker, "enabled", lambda: True)
    monkeypatch.setattr(service, "_sent_today", lambda *a, **kw: 0)
    monkeypatch.setattr(slots, "candidates", lambda sb: {UID: PREFS})
    monkeypatch.setattr(slots, "privacy_for", AsyncMock(return_value={"language": "en", "daily_push": True}))


def test_timing_permissions_and_capped_opportunities():
    assert worker.opportunity(PREFS, NOW) == (0, NOW.date())
    assert worker.opportunity(PREFS, NOW - timedelta(minutes=31)) is None
    assert worker.opportunity(PREFS, NOW + timedelta(minutes=90)) is None
    assert worker.opportunity({**PREFS, "enabled": False}, NOW) is None
    assert worker.opportunity({**PREFS, "care_enabled": False}, NOW) is None
    assert worker.opportunity({**PREFS, "max_per_day": 2}, NOW + timedelta(hours=5)) is None
    assert worker.opportunity(PREFS, NOW + timedelta(hours=5))[0] == 2
    ahead = NOW - timedelta(hours=14)
    assert worker.opportunity({**PREFS, "time_zone": "Pacific/Kiritimati"}, ahead) == (0, NOW.date())


def test_expired_lease_cannot_overwrite_newer_draft():
    store = dp.DailyPostStore(_DB())
    rid = store.claim_new(UID, NOW.date(), NOW)
    row = store.load(UID, NOW.date())
    assert dp._retry_after(row, NOW + timedelta(seconds=270))
    later = NOW + timedelta(minutes=6)
    assert dp._retry_after(row, later) is None
    assert store.claim_existing(row, later)
    with pytest.raises(RuntimeError, match="daily_claim_lost"):
        store.finish(rid, status="empty", now=NOW)
    store.finish(rid, status="ready", now=later, card={"headline": "newer"})
    assert store.load(UID, NOW.date())["card"]["headline"] == "newer"


@pytest.mark.anyio
async def test_private_or_busy_worker_does_not_make_a_card(monkeypatch):
    setup_worker(monkeypatch)
    db = _DB()
    monkeypatch.setattr(dp, "get_daily_post", AsyncMock())
    monkeypatch.setattr(slots, "privacy_for", AsyncMock(return_value=None))
    await worker.prebuild(db, NOW, started=time.monotonic())
    slots.privacy_for.assert_awaited_once()
    await worker.prebuild(db, NOW, started=time.monotonic()-50)
    slots.privacy_for.assert_awaited_once()
    dp.get_daily_post.assert_not_awaited()


@pytest.mark.anyio
@pytest.mark.parametrize("allowed,marker", [(False, "no_permission"), (True, "daily_cap")])
async def test_skip_reason_and_no_provider_work(monkeypatch, allowed, marker):
    setup_worker(monkeypatch)
    monkeypatch.setattr(slots, "privacy_for", AsyncMock(return_value={"daily_push": allowed}))
    monkeypatch.setattr(service, "_sent_today", Mock(return_value=5))
    monkeypatch.setattr(dp, "get_daily_post", AsyncMock())
    monkeypatch.setattr(worker.xt, "emit", Mock())
    assert not await worker._build(_DB(), UID, PREFS, 0, NOW.date(), NOW)
    skip, = [call for call in worker.xt.emit.call_args_list if call.args == ("提前备稿", "skip")]
    assert skip.kwargs["result"] == marker and skip.kwargs["reason"]
    assert service._sent_today.call_count == int(allowed)
    dp.get_daily_post.assert_not_awaited()


@pytest.mark.parametrize("subtype,miss", [("visual_steps", False), ("experience", False), ("experience", True)])
def test_cron_to_same_version_home_without_dispatch(monkeypatch, flow, subtype, miss):
    setup_worker(monkeypatch)
    monkeypatch.setattr(supply_catalog, "enabled", lambda: True)
    monkeypatch.setattr(supply_catalog, "fetch", lambda: [])
    flow.draft = draft(subtype)
    flow.ctx["messages"] = [dict(role="user", text="想看亲子游戏和学步走路的活动。", created_at=NOW.isoformat())]

    async def lookup(scope, query, *args, **kw):
        assert kw["shared"] and not kw["cache_only"]
        return [SimpleNamespace(url=f"https://pub{i}.example.org/guide", lang="en",
                                title=f"Guide for {query} {i}", snippet=(QUOTE + " ") * 4) for i in range(3)]
    ds._search.side_effect = lookup
    original = editorial_writer.write_edition
    attempts = []
    async def write(**kwargs):
        attempts.append((kwargs["sources"], ds._search.await_count))
        if miss and len(attempts) == 1:
            return None
        return await original(**kwargs)
    monkeypatch.setattr(editorial_writer, "write_edition", write)
    receipts = []
    emit = worker.xt.emit
    def record(stage, status="info", **details):
        if stage == "提前备稿":
            receipts.append((status, details.get("result")))
        emit(stage, status, **details)
    monkeypatch.setattr(worker.xt, "emit", record)
    asyncio.run(worker.prebuild(flow.db, NOW, started=time.monotonic()))
    assert receipts == [("ok", "ready")]
    assert len(attempts) == (2 if miss else 1) and attempts[0] == attempts[-1]
    store = dp.DailyPostStore(flow.db)
    row = store.load(UID, NOW.date())
    assert row and row["status"] == "ready"
    assert worker._jobs(flow.db, NOW + timedelta(minutes=5)) == []
    response = flow.client.get(HOME + "?tz=UTC&locale=en").json()
    assert response["state"] == "ready"
    assert response["card"]["id"] == row["id"]
    assert flow.writes == 1
    service._queue.assert_not_awaited()


@pytest.mark.anyio
async def test_handoff_defers_and_queue_lease_recovers(monkeypatch):
    setup_worker(monkeypatch)
    sb = _DB()
    slot = NOW + timedelta(hours=1)
    assert await worker.at_slot(sb, UID, 0, slot, slot) == "defer"
    assert await worker.at_slot(sb, UID, 0, slot, slot + timedelta(minutes=31)) == "fallback"
    store = dp.DailyPostStore(sb)
    rid = store.claim_new(UID, NOW.date(), NOW)
    assert not worker._jobs(sb, NOW + timedelta(minutes=5))
    assert worker._jobs(sb, NOW + timedelta(minutes=6))
    store.finish(rid, status="ready", now=NOW, card={"headline": "ok"})
    assert await worker.at_slot(sb, UID, 0, slot, slot) == "normal"


def test_catalog_rejects_invalid_projection(monkeypatch):
    monkeypatch.setattr(supply_catalog, "enabled", lambda: True)
    sb = Mock()
    monkeypatch.setattr(runtime, "get_supabase", lambda: sb)
    for result in ([], [{"items": [{"content_type": "U1"}]}], None):
        sb.rpc.return_value.execute.return_value.data = result
        assert supply_catalog.fetch() == []
    row = dict(content_type="U1", verification_id="v", review_id="r")
    sb.rpc.return_value.execute.return_value.data = [{"items": [row]}]
    assert supply_catalog.fetch() == [row]
    sb.rpc.assert_called_with("nuri_alpha_supply_reviewed_v1", {})
