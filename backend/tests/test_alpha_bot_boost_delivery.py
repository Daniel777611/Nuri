"""Recipient selection for accelerated Alpha test bottles."""

import pytest

from backend import runtime
from backend.tests.test_alpha_community_bot_matching import (
    AUTHOR,
    BOTS,
    RECENT_FIELDS,
    VERIFIED,
    matching,
    past_delivery,
    publish,
)


pytestmark = pytest.mark.anyio


def assert_private_data_excluded(db, rank_inputs):
    assert rank_inputs == [BOTS]
    for table, fields, ids in db.reads:
        if table in {"users", "children"}:
            assert ids <= VERIFIED
        if table == "community_profiles" and fields != "user_id":
            assert not ids & {"hidden", "blocked"}


@pytest.mark.parametrize(
    "boosted,minutes,expected",
    [
        (True, 76, {"available"}),
        (True, 75, {"elsewhere"}),
        (False, 76, set()),
        (False, 360, set()),
        (False, 361, {"available"}),
    ],
)
async def test_local_priority_cross_city_fallback_and_cooldown(matching, boosted, minutes, expected):
    db, rank_inputs = matching
    past_delivery(db, "local-a", "bot-0", "available", hours=minutes / 60)
    past_delivery(db, "local-b", "bot-1", "recent", hours=1)
    # A recent bottle from a human must not consume the synthetic quota.
    past_delivery(db, "human", "recent", "available", hours=0.5)

    recipients = await publish(db, verified_bot_ids=VERIFIED, boosted=boosted)

    assert len(recipients) == 5
    assert recipients - BOTS == expected
    assert_private_data_excluded(db, rank_inputs)


async def test_boost_reserves_at_most_one_tester_slot_even_with_multiple_locals(matching):
    db, rank_inputs = matching

    recipients = await publish(db, verified_bot_ids=VERIFIED, boosted=True)

    assert len(recipients & BOTS) == 4
    assert recipients - BOTS in ({"available"}, {"recent"})
    assert_private_data_excluded(db, rank_inputs)


@pytest.mark.parametrize("barrier", ["cooldown", "outgoing_block", "read_failure"])
async def test_boost_never_bypasses_recipient_restrictions(matching, barrier):
    db, rank_inputs = matching
    if barrier == "read_failure":
        db.cooldown_unavailable = True
    else:
        past_delivery(db, "local-a", "bot-0", "available", hours=1)
        past_delivery(db, "local-b", "bot-1", "recent", hours=1)
        if barrier == "outgoing_block":
            db.rows("community_blocks").append({"blocker_id": AUTHOR, "blocked_id": "elsewhere"})
        else:
            past_delivery(db, "remote", "bot-2", "elsewhere", hours=1)

    # The remaining profiles are hidden, blocking the sender, or unverified bots.
    assert await publish(db, verified_bot_ids=VERIFIED, boosted=True) == BOTS
    assert_private_data_excluded(db, rank_inputs)


@pytest.mark.parametrize("alpha,verified_ids", [(False, VERIFIED), (True, BOTS), (True, None)])
async def test_boost_requires_alpha_and_verified_sender(matching, monkeypatch, alpha, verified_ids):
    db, rank_inputs = matching
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: alpha)

    await publish(db, verified_bot_ids=verified_ids, boosted=True)

    assert "available" in rank_inputs[0]
    assert not any(fields == RECENT_FIELDS for _, fields, _ in db.reads)
