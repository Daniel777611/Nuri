"""Synthetic card-context expiry checks for the shared Alpha conversation."""

from datetime import datetime, timedelta, timezone

import pytest

from backend import main


NOW = datetime(2026, 12, 23, 12, 0, tzinfo=timezone.utc)


@pytest.fixture(autouse=True)
def _fixed_clock(monkeypatch):
    monkeypatch.setattr(main.runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(main, "_now", lambda: NOW.isoformat())


def _marker(session_id: str, card_id: str, opened_at: datetime) -> dict:
    return {
        "id": f"open-{session_id}-{card_id}",
        "session_id": session_id,
        "role": "ai",
        "text": "",
        "created_at": opened_at.isoformat(),
        "transition": {"kind": main.CARD_OPENED, "card_id": card_id},
    }


def _turn(
    session_id: str,
    markers: list[dict],
    *,
    source_card_id: str | None = None,
    session_age: timedelta = timedelta(hours=1),
) -> main._Turn:
    user_msg = {
        "id": f"question-{session_id}",
        "session_id": session_id,
        "role": "user",
        "text": "请回答这轮问题",
        "created_at": NOW.isoformat(),
    }
    return main._Turn(
        session={
            "id": session_id,
            "source_card_id": source_card_id,
            "created_at": (NOW - session_age).isoformat(),
        },
        owner_uid="synthetic-parent",
        user_msg=user_msg,
        msgs=[*markers, user_msg],
        context_hints={},
        fix_text=None,
        temporal=main.core_temporal.build_context("UTC", now_utc=NOW),
    )


@pytest.mark.parametrize("age", [timedelta(), timedelta(hours=23, minutes=59), timedelta(hours=24)])
def test_new_card_remains_context_for_first_question(age):
    turn = _turn("chat-a", [_marker("chat-a", "card-new", NOW - age)])
    assert main._active_card_id(turn) == "card-new"


def test_old_card_expires_even_when_legacy_session_field_matches():
    old = NOW - timedelta(hours=24, seconds=1)
    turn = _turn(
        "chat-a",
        [_marker("chat-a", "card-old", old)],
        source_card_id="card-old",
        session_age=timedelta(days=4),
    )
    assert main._active_card_id(turn) == ""


def test_old_legacy_card_session_without_marker_also_expires():
    turn = _turn(
        "legacy-chat",
        [],
        source_card_id="card-old",
        session_age=timedelta(days=4),
    )
    assert main._active_card_id(turn) == ""


def test_recent_reopen_beats_expired_marker_even_for_same_card():
    turn = _turn(
        "chat-a",
        [
            _marker("chat-a", "card-repeat", NOW - timedelta(days=2)),
            _marker("chat-a", "card-repeat", NOW - timedelta(minutes=2)),
        ],
    )
    assert main._active_card_id(turn) == "card-repeat"


def test_latest_new_card_wins_over_earlier_card():
    turn = _turn(
        "chat-a",
        [
            _marker("chat-a", "card-one", NOW - timedelta(days=2)),
            _marker("chat-a", "card-two", NOW - timedelta(minutes=3)),
        ],
        source_card_id="card-one",
    )
    assert main._active_card_id(turn) == "card-two"


def test_card_context_stays_in_its_own_session():
    opened_in_a = _marker("chat-a", "card-a", NOW - timedelta(minutes=1))
    assert main._active_card_id(_turn("chat-a", [opened_in_a])) == "card-a"
    assert main._active_card_id(_turn("chat-b", [])) == ""
    # A mixed transcript must not turn a marker from another session into
    # evidence that the card was opened in this one.
    assert main._active_card_id(_turn("chat-b", [opened_in_a])) == ""


def test_recent_legacy_card_session_remains_supported():
    turn = _turn("legacy-chat", [], source_card_id="card-legacy")
    assert main._active_card_id(turn) == "card-legacy"
