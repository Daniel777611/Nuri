"""Dispatch through the Python PostgREST client with a synthetic HTTP transport."""
from datetime import timedelta

import httpx
import pytest
from postgrest import SyncPostgrestClient

from backend.nuri_core import family_store
from backend.tests.test_brain_qa7_followups import FIXED, _time
from backend.tests.test_brain_qa28_delivery import delivery


def _message(text="画画", *, sid="old", at=-15, owner="u1"):
    return dict(session_id=sid, created_at=_time(at), role="user", text=text,
                chat_sessions={"user_id": owner})


def _dispatch(delivery, rows, *, expected, total="auto", status=200, draft="周三游泳怎么样？"):
    db, send = delivery
    original = db.table
    requests = []

    def respond(request):
        requests.append(request)
        headers = {}
        if total is not None:
            denominator = len(rows) if total == "auto" else total
            page = f"0-{len(rows) - 1}" if rows else "*"
            headers["Content-Range"] = f"{page}/{denominator}"
        return httpx.Response(status, headers=headers, json=rows)

    with httpx.Client(transport=httpx.MockTransport(respond)) as http:
        client = SyncPostgrestClient("https://offline.invalid", http_client=http)
        db.table = lambda name: client.table(name) if name == "chat_messages" else original(name)
        send(draft, [], expected)

    assert len(requests) == 1
    request = requests[0]
    params = request.url.params
    assert request.method == "GET"
    assert request.url.path == "/chat_messages"
    assert params["chat_sessions.user_id"] == "eq.u1"
    assert params["role"] == "eq.user"
    assert params["created_at"] == "gte." + (FIXED - timedelta(minutes=90, hours=24)).isoformat()
    assert "chat_sessions!inner(user_id)" in params["select"]
    assert "image_base64" not in params["select"]
    assert "count=exact" in request.headers["prefer"]
    assert int(params["limit"]) == family_store._CHECK_IN_TURN_LIMIT


@pytest.mark.parametrize("n", [0, 1, 20, 85, 256])
def test_complete_owner_history_allows_unrelated_messages(delivery, n):
    _dispatch(delivery, [_message() for _ in range(n)], expected=True)


@pytest.mark.parametrize("total", [None, 2, 257])
def test_missing_or_partial_count_never_proves_no_correction(delivery, total):
    _dispatch(delivery, [_message()], expected=False, total=total)


@pytest.mark.parametrize("bad", [
    {"chat_sessions": None}, {"chat_sessions": {"user_id": "u2"}},
    {"session_id": ""}, {"role": "ai"}, {"text": None}, {"created_at": "bad"},
])
def test_malformed_evidence_never_authorizes_delivery(delivery, bad):
    _dispatch(delivery, [{**_message(), **bad}], expected=False)


def test_query_error_has_no_unscoped_retry(delivery):
    _dispatch(delivery, [], expected=False, status=400)


@pytest.mark.parametrize("latest,expected", [
    ("Milo不是游泳，是画画。", False),
    ("Milo不是画画，是游泳。", True),
    ("Mila不是画画，是游泳。", False),
])
def test_newest_explicit_reversal_applies_across_sessions(delivery, latest, expected):
    rows = [
        _message(latest, sid="s1", at=-5),
        *[_message(sid=f"new-{i}") for i in range(60)],
        _message("Milo不是游泳，是画画。", at=-30),
    ]
    _dispatch(delivery, rows, expected=expected)


@pytest.mark.parametrize("same_session", [True, False])
def test_generic_resolution_must_stay_with_its_own_context(delivery, same_session):
    db, _ = delivery
    db.rows[0]["topic"] = "游泳问题"
    rows = [
        _message("已经好了", sid="old" if same_session else "new", at=-89),
        _message("Milo的游泳问题", at=-91),
    ]
    _dispatch(delivery, rows, expected=not same_session)


def test_confirmed_no_history_is_not_a_missing_count(delivery):
    _dispatch(delivery, [], expected=False, total=None)
