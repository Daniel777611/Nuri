"""Transport-level checks for chat summary scope, with no external connections."""

import asyncio
from unittest.mock import AsyncMock

import httpx
import pytest
from postgrest import SyncPostgrestClient

from backend import alpha_voice_context, family_plans, main
from backend.nuri_core.turn_receipt import OWNER_KEY

CHILDREN = [{"id": "synthetic-1", "nickname": "SyntheticKid", "birth_date": "2025-01-03"}]
SESSION = "qa21-session"
UID = "qa21-owner"


def _turn(**kwargs):
    return main._Turn({"id": SESSION}, UID, {}, [], {"children": CHILDREN}, None, None, **kwargs)


@pytest.mark.parametrize("mode", ["text", "voice"])
@pytest.mark.parametrize("result", ["matches", "conflict", "denied", "blank", "no_count", "malformed"])
def test_only_query_conflict_count_in_the_owned_chat(monkeypatch, mode, result):
    seen = []

    def serve(request):
        seen.append(request)
        if result == "denied":
            return httpx.Response(403, json={"message": "unavailable"})
        if result == "blank":
            return httpx.Response(200)
        ranges = {"malformed": "*/unknown", "no_count": "*/*", "matches": "*/0", "conflict": "0-0/1"}
        return httpx.Response(200, headers={"Content-Range": ranges[result]})

    load = AsyncMock(return_value=("synthetic remembered context", 51))
    with httpx.Client(transport=httpx.MockTransport(serve), base_url="https://mock.invalid/") as client:
        sb = SyncPostgrestClient("https://mock.invalid", http_client=client)
        monkeypatch.setattr(main, "_require_chat_storage", lambda: sb)
        if mode == "text":
            actual, _ = asyncio.run(main._turn_state(_turn(summary_cursor="older"), SESSION, load))
        else:
            monkeypatch.setattr(alpha_voice_context.state_store, "load", load)
            actual = asyncio.run(alpha_voice_context._compatible_summary(sb, UID, SESSION, CHILDREN, True))

    assert len(seen) == 1 and seen[0].method == "HEAD"
    assert seen[0].headers["prefer"] == "count=exact"
    assert seen[0].url.path == "/chat_messages"
    stamp = family_plans.roster_stamp(UID, CHILDREN)
    path = f"transition->{OWNER_KEY}->metadata"
    roster = f"{path}->>roster_context"
    assert dict(seen[0].url.params) == {
        "select": "id", "session_id": f"eq.{SESSION}", "limit": "1",
        "or": (
            f'({roster}.neq."{stamp}",'
            f'and({roster}.is.null,transition->>kind.eq.realtime_voice),'
            f'and({roster}.is.null,role.eq.ai,{path}->>plan_context.neq."{stamp}"))'
        ),
    }
    assert actual == ("synthetic remembered context" if result == "matches" else "")


def test_no_probe_for_short_session_or_empty_summary(monkeypatch):
    def unexpected():
        pytest.fail("unexpected storage probe")

    monkeypatch.setattr(main, "_require_chat_storage", unexpected)
    empty = AsyncMock(return_value=("", 0))
    load = AsyncMock(return_value=("current", 21))
    assert asyncio.run(main._turn_state(_turn(), SESSION, load)) == ("current", 21)
    paged = _turn(summary_cursor="more")
    assert asyncio.run(main._turn_state(paged, SESSION, empty)) == ("", 0)
    assert asyncio.run(main._turn_state(paged, "different-chat", load)) == ("", 0)
    load.assert_awaited_once_with(SESSION)
