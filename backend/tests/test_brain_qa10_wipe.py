"""Synthetic authenticated wipes: no remote storage, provider or push."""
import asyncio
import time
from types import SimpleNamespace

import pytest
from fastapi import HTTPException

from backend import main
from backend.nuri_core import family, outcome
from backend.tests.test_nuri_core import _async, _ports


@pytest.fixture
def isolated(monkeypatch):
    monkeypatch.setattr(family, "_cache", {})
    monkeypatch.setattr(outcome, "_cache", {})
    for key in ("sessions", "messages", "favorites", "fav_cols", "collections"):
        monkeypatch.setattr(main.memstore, key, {})
    monkeypatch.setattr(main.memstore, "children", [])
    monkeypatch.setattr(main, "_get_supabase", lambda: None)
    monkeypatch.setattr(main.stores, "set_privacy", _async({}))
    monkeypatch.setattr(main.stores, "delete_snapshots", _async(None))
    monkeypatch.setattr(main.core_outcome_store, "delete_events", _async(None))
    return _ports(memory_context=_async("synthetic-previous"), standing_context=_async(""), follow_up_context=_async(""))


@pytest.mark.parametrize("fail_at", [None, "snapshot", "history"])
def test_wipe_evicts_only_the_requesting_family_even_after_partial_failure(isolated, monkeypatch, fail_at):
    async def scenario():
        for uid in ("qa10-a", "qa10-b"):
            for child in (None, "child1", "child2"):
                s = family.core({"children": []}, isolated, uid=uid)
                assert (await family.enrich(s, isolated, target_child_id=child)).memory_block == "synthetic-previous"
            outcome._cache[uid] = (outcome.summarize([]), time.monotonic() + 100)
            main.memstore.sessions[uid] = {"user_id": uid}
            main.memstore.messages[uid] = ["synthetic"]

        async def fail(uid):
            raise HTTPException(503, "unavailable")

        monkeypatch.setattr(main, "_delete_persistent_user_history", fail if fail_at == "history" else _async(None))
        if fail_at == "snapshot":
            monkeypatch.setattr(main.stores, "delete_snapshots", fail)
        if fail_at:
            with pytest.raises(HTTPException) as exc:
                await main.wipe_all("qa10-a")
            assert exc.value.status_code == 503
        else:
            assert await main.wipe_all("qa10-a") == {"ok": True}
        assert set(family._cache) == {("qa10-b", child) for child in ("", "child1", "child2")}
        assert set(outcome._cache) == {"qa10-b"}
        assert set(main.memstore.messages) == set(main.memstore.sessions) == {"qa10-b"}
        clean = _ports(memory_context=_async(""), standing_context=_async(""), follow_up_context=_async(""))
        state = family.core({"children": []}, clean, uid="qa10-a")
        assert not (await family.enrich(state, clean)).memory_block

    asyncio.run(scenario())


def test_storage_disappearing_after_opt_out_must_not_report_a_complete_wipe(isolated):
    with pytest.raises(HTTPException) as exc:
        asyncio.run(main.wipe_all("qa10-a"))
    assert exc.value.status_code == 503


def test_in_flight_family_and_policy_reads_cannot_repopulate_after_wipe(isolated, monkeypatch):
    async def scenario():
        family_read, policy_read, release = asyncio.Event(), asyncio.Event(), asyncio.Event()

        async def late_memory(uid, **kw):
            family_read.set()
            await release.wait()
            return "synthetic-forgotten"

        async def late_policy(_fn):
            policy_read.set()
            await release.wait()
            return SimpleNamespace(data=[{"signal": "fix", "topic": "synthetic", "directive_ids": ["d1"]}])

        ports = _ports(memory_context=late_memory, supabase=lambda: object(), to_thread=late_policy)
        state = family.core({"children": []}, ports, uid="qa10-a")
        first = asyncio.create_task(family.enrich(state, ports))
        second = asyncio.create_task(outcome.policy("qa10-a", ports))
        await asyncio.wait_for(asyncio.gather(family_read.wait(), policy_read.wait()), timeout=2)
        monkeypatch.setattr(main, "_delete_persistent_user_history", _async(None))
        await main.wipe_all("qa10-a")
        release.set()
        enriched, policy = await asyncio.gather(first, second)
        assert not enriched.memory_block and not enriched.follow_up_block
        assert not policy.samples and not policy.negative_topics
        assert not family._cache and not outcome._cache

    asyncio.run(scenario())
